import Foundation

/// A latency observation stamped with the monotonic clock (nanoseconds).
struct LatencySample: Equatable {
    let at: UInt64
    let ms: Double
}

/// Distribution of the samples inside a time window (nearest-rank percentiles).
struct LatencySummary: Equatable {
    var count = 0
    var p50 = 0.0
    var p95 = 0.0
    var p99 = 0.0
    var max = 0.0
    var avg = 0.0

    static let zero = LatencySummary()

    static func percentile(_ sorted: [Double], _ fraction: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let rank = Int((Double(sorted.count) * fraction).rounded(.up)) - 1
        return sorted[Swift.max(0, Swift.min(rank, sorted.count - 1))]
    }

    static func summarize(_ samples: [LatencySample], now: UInt64, windowNanos: UInt64) -> LatencySummary {
        let cutoff = now > windowNanos ? now - windowNanos : 0
        let values = samples.filter { $0.at >= cutoff && $0.at <= now }.map(\.ms).sorted()
        guard let last = values.last else { return .zero }
        return LatencySummary(count: values.count,
                              p50: percentile(values, 0.50),
                              p95: percentile(values, 0.95),
                              p99: percentile(values, 0.99),
                              max: last,
                              avg: values.reduce(0, +) / Double(values.count))
    }
}

/// Cumulative counters at one instant. Window deltas are derived from two
/// points so fps/bitrate reflect recent state instead of the session mean.
struct ServerStatsPoint: Equatable {
    var at: UInt64 = 0
    var captured = 0
    var encoded = 0
    var sent = 0
    var dropped = 0
    var bytes = 0
    var displayUpdates = 0
    var keyframes = 0
    var audioPackets = 0
    var audioBytes = 0
}

/// Difference between two cumulative snapshots; rates divide by the actual span.
struct ServerStatsDelta: Equatable {
    var spanSeconds = 0.0
    var captured = 0
    var encoded = 0
    var sent = 0
    var dropped = 0
    var bytes = 0
    var displayUpdates = 0
    var keyframes = 0
    var audioPackets = 0
    var audioBytes = 0

    var fps: Double { spanSeconds > 0 ? Double(displayUpdates) / spanSeconds : 0 }
    var mbps: Double { spanSeconds > 0 ? Double(bytes) * 8 / spanSeconds / 1e6 : 0 }
}

/// History of cumulative snapshots used to derive the short (timer tick) and
/// 60 s rolling windows at report time. `record` is called after a report; one
/// report is in flight at a time (`Server.reportLock`).
struct ServerStatsWindows {
    private(set) var history: [ServerStatsPoint] = []
    private let retentionNanos: UInt64 = 70_000_000_000

    mutating func record(_ point: ServerStatsPoint) {
        history.append(point)
        // Leave a baseline older than the 60 s boundary for the next report.
        while history.count > 2, point.at > history[1].at,
              point.at - history[1].at > retentionNanos {
            history.removeFirst()
        }
        if history.count > 128 { history.removeFirst(history.count - 128) }
    }

    private func delta(from baseline: ServerStatsPoint?, to current: ServerStatsPoint) -> ServerStatsDelta {
        guard let baseline, current.at > baseline.at else { return ServerStatsDelta() }
        return ServerStatsDelta(
            spanSeconds: Double(current.at - baseline.at) / 1e9,
            captured: max(0, current.captured - baseline.captured),
            encoded: max(0, current.encoded - baseline.encoded),
            sent: max(0, current.sent - baseline.sent),
            dropped: max(0, current.dropped - baseline.dropped),
            bytes: max(0, current.bytes - baseline.bytes),
            displayUpdates: max(0, current.displayUpdates - baseline.displayUpdates),
            keyframes: max(0, current.keyframes - baseline.keyframes),
            audioPackets: max(0, current.audioPackets - baseline.audioPackets),
            audioBytes: max(0, current.audioBytes - baseline.audioBytes))
    }

    /// Last report → now (one 2 s timer interval).
    func shortDelta(current: ServerStatsPoint) -> ServerStatsDelta {
        delta(from: history.last, to: current)
    }

    /// Window of `windowNanos`. Early in a session there may be no snapshot at
    /// the boundary yet: fall back to the earliest retained point (so the
    /// output is "since start" and `spanSeconds` tells the true span).
    func windowDelta(_ windowNanos: UInt64, current: ServerStatsPoint) -> ServerStatsDelta {
        let target = current.at > windowNanos ? current.at - windowNanos : 0
        let baseline = history.last(where: { $0.at <= target }) ?? history.first
        return delta(from: baseline, to: current)
    }
}

/// DispatchSemaphore with an observable count of currently held permits.
/// The wait/signal API is identical to the semaphore so every existing call
/// site keeps its shape; the stats line can now show in-flight frames.
final class InFlightGate: @unchecked Sendable {
    private let semaphore: DispatchSemaphore
    private let lock = NSLock()
    private var count = 0
    let budget: Int

    init(value: Int) {
        self.budget = value
        self.semaphore = DispatchSemaphore(value: value)
    }

    var inFlight: Int {
        lock.lock(); defer { lock.unlock() }
        return count
    }

    func wait(timeout: DispatchTime) -> DispatchTimeoutResult {
        let result = semaphore.wait(timeout: timeout)
        guard result == .success else { return result }
        lock.lock(); count += 1; lock.unlock()
        return result
    }

    func signal() {
        lock.lock()
        if count > 0 { count -= 1 }
        lock.unlock()
        semaphore.signal()
    }
}

/// 1% drop-ratio warning predicate. The denominator must count every display
/// update (tile updates included), not just VideoToolbox frames: in
/// auto-hybrid mode `encoded` only counts ProRes anchor/fallback frames, so a
/// 4-drop startup transient over 19 encoded frames looked like >1% forever and
/// printed a warning every 2 s for the whole 8h soak (14401 false alarms,
/// 2026-12-20). Returns true only when dropped > 0 and dropped/(updates+dropped)
/// strictly exceeds 1%.
func dropRatioExceedsOnePercent(dropped: Int, updates: Int) -> Bool {
    let total = updates + dropped
    guard dropped > 0, total > 0 else { return false }
    return Double(dropped) / Double(total) > 0.01
}
