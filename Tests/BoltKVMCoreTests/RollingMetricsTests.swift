import XCTest
@testable import BoltKVMCore
import Darwin

/// Rolling-window stats: percentile math, window cutoffs, and the in-flight
/// gauge. Pure value-type tests — no display, no Metal, no virtual screen.
final class RollingMetricsTests: XCTestCase {
    func testLatencySummaryNearestRankPercentiles() {
        let now: UInt64 = 10_000_000_000
        let samples = (1...100).map { LatencySample(at: now - 100, ms: Double($0)) }
        let s = LatencySummary.summarize(samples, now: now, windowNanos: 1_000_000_000)
        XCTAssertEqual(s.count, 100)
        XCTAssertEqual(s.p50, 50, accuracy: 0.0001)
        XCTAssertEqual(s.p95, 95, accuracy: 0.0001)
        XCTAssertEqual(s.p99, 99, accuracy: 0.0001)
        XCTAssertEqual(s.max, 100, accuracy: 0.0001)
        XCTAssertEqual(s.avg, 50.5, accuracy: 0.0001)
    }

    func testLatencySummaryDropsSamplesOutsideWindowAndFutureSamples() {
        let now: UInt64 = 10_000_000_000
        let samples = [
            LatencySample(at: now - 3_000_000_000, ms: 999),        // outside 2 s
            LatencySample(at: now - 1_500_000_000, ms: 20),
            LatencySample(at: now - 1_000_000_000, ms: 10),
            LatencySample(at: now + 1_000_000, ms: 30),             // future: must not count
        ]
        let two = LatencySummary.summarize(samples, now: now, windowNanos: 2_000_000_000)
        XCTAssertEqual(two.count, 2)
        XCTAssertEqual(two.max, 20, accuracy: 0.0001)
        XCTAssertEqual(two.p95, 20, accuracy: 0.0001)

        let none = LatencySummary.summarize([], now: now, windowNanos: 2_000_000_000)
        XCTAssertEqual(none, .zero)
    }

    func testServerStatsWindowsRatesUseActualSpan() {
        var w = ServerStatsWindows()
        w.record(ServerStatsPoint(at: 1_000_000_000))
        var p = ServerStatsPoint(at: 3_000_000_000)
        p.captured = 120; p.encoded = 110; p.sent = 100; p.dropped = 5
        p.bytes = 30_000_000; p.displayUpdates = 118; p.keyframes = 2
        p.audioPackets = 10; p.audioBytes = 2_000

        let short = w.shortDelta(current: p)
        XCTAssertEqual(short.spanSeconds, 2, accuracy: 0.000001)
        XCTAssertEqual(short.fps, 59, accuracy: 0.000001)
        XCTAssertEqual(short.mbps, 120, accuracy: 0.000001)
        XCTAssertEqual(short.dropped, 5)
        XCTAssertEqual(short.keyframes, 2)
        XCTAssertEqual(short.audioPackets, 10)
        XCTAssertEqual(short.audioBytes, 2_000)

        // No previous snapshot: zero delta, never a division by zero.
        XCTAssertEqual(ServerStatsWindows().shortDelta(current: p), ServerStatsDelta())
    }

    func testServerStatsWindowsSixtySecondWindowPicksApproximateBaseline() {
        var w = ServerStatsWindows()
        w.record(ServerStatsPoint(at: 0))
        var p10 = ServerStatsPoint(at: 10_000_000_000); p10.captured = 100; p10.displayUpdates = 100
        w.record(p10)
        var p70 = ServerStatsPoint(at: 70_000_000_000); p70.captured = 700; p70.displayUpdates = 700
        w.record(p70)
        var p72 = ServerStatsPoint(at: 72_000_000_000); p72.captured = 720; p72.displayUpdates = 720

        let sixty = w.windowDelta(60_000_000_000, current: p72)
        // Newest snapshot at or before 12 s is the 10 s point.
        XCTAssertEqual(sixty.spanSeconds, 62, accuracy: 0.000001)
        XCTAssertEqual(sixty.captured, 620)
        XCTAssertEqual(sixty.displayUpdates, 620)
        XCTAssertEqual(sixty.fps, 10, accuracy: 0.000001)
    }

    func testInFlightGateTracksAcquiredPermits() {
        let gate = InFlightGate(value: 2)
        XCTAssertEqual(gate.inFlight, 0)
        XCTAssertEqual(gate.budget, 2)

        XCTAssertEqual(gate.wait(timeout: .now()), .success)
        XCTAssertEqual(gate.inFlight, 1)
        XCTAssertEqual(gate.wait(timeout: .now()), .success)
        XCTAssertEqual(gate.inFlight, 2)
        XCTAssertEqual(gate.wait(timeout: .now()), .timedOut, "no permit: count must not move")
        XCTAssertEqual(gate.inFlight, 2)

        gate.signal()
        XCTAssertEqual(gate.inFlight, 1)
        XCTAssertEqual(gate.wait(timeout: .now()), .success)
        XCTAssertEqual(gate.inFlight, 2)
        gate.signal()
        gate.signal()
        XCTAssertEqual(gate.inFlight, 0)
    }

    /// 2026-12-20 8h soak: auto-hybrid encoded=19 (ProRes only), dropped=4
    /// produced 14401 false "drop ratio exceeds 1%" warnings because tiles were
    /// not in the denominator. Use display updates and the short window.
    func testDropRatioWarningCountsTileUpdatesInDenominator() {
        XCTAssertFalse(dropRatioExceedsOnePercent(dropped: 0, updates: 2_000_000))
        // Old denominator: 4/(19+4) > 1% despite 1.7M display updates.
        XCTAssertFalse(dropRatioExceedsOnePercent(dropped: 4, updates: 1_727_969))
        // A real 4-drop burst inside a 120-update window is >1%.
        XCTAssertTrue(dropRatioExceedsOnePercent(dropped: 4, updates: 120))
        // Exactly 1% is not "exceeds 1%".
        XCTAssertFalse(dropRatioExceedsOnePercent(dropped: 1, updates: 99))
        XCTAssertTrue(dropRatioExceedsOnePercent(dropped: 2, updates: 99))
        XCTAssertTrue(dropRatioExceedsOnePercent(dropped: 1, updates: 0))
    }

    /// reportLine: one onStats callback per call (legacy hook), plus one 2 s and
    /// one 60 s JSONL row with the rolling fields the soak analysis needs.
    func testReportLineAppendsTwoWindowJSONLRowsAndKeepsLegacyHook() throws {
        var pair: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair), 0)
        defer { close(pair[1]) }
        let conn = TCPConnection(fd: pair[0])
        let server = Server(width: 64, height: 64, codec: .prores422, connection: conn,
                            dumpPath: nil, allowFallbackDisplay: false)
        defer { conn.close() }
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("boltkvm-stats-\(UUID().uuidString).jsonl").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        server.statsJSONPath = path

        var hookCalls = 0
        server.onStats = { _, _, _ in hookCalls += 1 }
        server.reportLine()
        XCTAssertEqual(hookCalls, 1, "legacy onStats hook fires once per reportLine")

        let text = try String(contentsOfFile: path, encoding: .utf8)
        let rows: [[String: Any]] = text.split(separator: "\n").compactMap { line in
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) else { return nil }
            return obj as? [String: Any]
        }
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.compactMap { $0["win_s"] as? Int }, [2, 60])
        for row in rows {
            for key in ["t", "span_s", "captured", "encoded", "sent", "dropped",
                        "fps", "mbps", "enc_n", "enc_p50_ms", "enc_p95_ms", "enc_p99_ms",
                        "enc_avg_ms", "enc_max_ms", "queue_depth", "queue_bytes",
                        "in_flight", "in_flight_budget", "send_cap",
                        "qwait_n", "qwait_p50_ms", "qwait_p95_ms",
                        "send_n", "send_p50_ms", "send_p95_ms"] {
                XCTAssertNotNil(row[key], "missing JSONL key \(key)")
            }
        }
    }
}
