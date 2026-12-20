import Foundation
import CoreMedia
import CoreVideo

/// Snapshot of strategy-specific counters taken under `Server.lock` and
/// formatted outside the lock by `VideoEncodingPipeline.formatStats`.
///
/// 每策略只带自己的计数器（不再是把所有策略字段并集在一起的扁平 struct）：
/// 新策略加字段时不会被迫扩到其他策略的命名空间里。
enum VideoPipelineStatsSnapshot {
    /// PureVideoPipeline（hevc / prores422）：没有策略特有计数器。
    case none
    /// SCDirtyRectHybridPipeline（hybrid444 / hybridProRes）。
    case hybrid(tilesSent: Int, tilesDropped: Int, tilesBytes: Int, modeSuffix: String)
    /// GpuRawPipeline。
    case gpuRaw(rawTilesSent: Int, rawTilesDropped: Int, rawTilesBytes: Int, proResFrames: Int)
    /// AutoHybridProResPipeline。
    case autoHybrid(tilesSent: Int, tilesDropped: Int, tilesBytes: Int,
                    proResFrames: Int, anchorFrames: Int, noChangeFrames: Int,
                    frameID: UInt64, baselineID: UInt64,
                    fallbackCounts: [String: Int], fallbackSuppressed: Int)
}

/// Strategy protocol encapsulating per-codec video encoding state, frame
/// dispatch, keyframe/re-anchor handling, stats reporting, and teardown.
///
/// Extracting the 4 concrete pipelines (`PureVideoPipeline`,
/// `SCDirtyRectHybridPipeline`, `GpuRawPipeline`, `AutoHybridProResPipeline`)
/// out of `Server` eliminates scattered `if codec.uses...` branches across
/// capture, command dispatch, VT callback, stats, and teardown so adding a new
/// encoding mode cannot silently miss a lifecycle or re-anchor guard.
/// Every hook is a required conformance (no protocol-extension defaults): a
/// new strategy has to state explicitly what it does at each lifecycle point.
protocol VideoEncodingPipeline: AnyObject {
    /// True when capture must stay on 8-bit BGRA (tile / raw-tile paths lock
    /// the capture buffer directly with no pixel-format conversion).
    var requiresBGRA8StandardColor: Bool { get }
    /// Encoder concurrency semaphore budget (`inFlight`).
    var inFlightBudget: Int { get }
    /// Send-queue byte cap for congestion admission.
    var sendByteCap: Int { get }

    func logStartupBanner(codec: VideoCodec)
    func start(on server: Server)
    func handleFrame(_ sampleBuffer: CMSampleBuffer, pb: CVPixelBuffer, pts: CMTime, on server: Server)
    /// Called under `server.lock` when the client sends `.requestKeyframe`.
    func onKeyframeRequestedLocked()
    /// Called under `server.lock` in `Server.onEncoded` after a video frame is
    /// extracted from VideoToolbox.
    func onVideoFrameEncodedLocked(nowNanos: UInt64)
    /// Called outside `server.lock` after `inFlight.signal()` in `onEncoded` so
    /// GPU-baseline pipelines can observe whether an anchor/fallback ProRes
    /// frame actually entered `sendQueue`.
    func completeVideoEncodeAdmission(ptsValue: Int64, admitted: Bool, on server: Server)
    /// Called under `server.lock` to copy counters for `reportLine()`.
    func snapshotStatsLocked() -> VideoPipelineStatsSnapshot
    /// Formats the strategy-specific stats segments outside `server.lock`.
    func formatStats(snapshot: VideoPipelineStatsSnapshot, elapsed: Double) -> (detail: String, modeSuffix: String)
    /// Tears down timers, retained buffers, GPU differs, and pending encode
    /// boxes synchronously (safe to call from `async func Server.stop()`).
    func stop(on server: Server)
}

enum VideoEncodingPipelineFactory {
    static func make(for codec: VideoCodec) -> VideoEncodingPipeline {
        switch codec {
        case .hevc, .prores422:
            return PureVideoPipeline(codec: codec)
        case .hybrid444, .hybridProRes:
            return SCDirtyRectHybridPipeline(codec: codec)
        case .gpuRawTile:
            return GpuRawPipeline()
        case .autoHybridProRes:
            return AutoHybridProResPipeline()
        }
    }
}

// MARK: - Shared GPU ProRes Admission Gate

/// Tracks in-flight ProRes anchor/fallback frames for GPU-diffed pipelines
/// (`gpu-raw` and `auto-hybrid-prores`) so baseline seeding only happens once
/// `Server.onEncoded` confirms the frame actually entered `sendQueue`.
final class GpuProResAdmissionGate {
    final class EncodeBox {
        let semaphore = DispatchSemaphore(value: 0)
        var admitted = false
    }

    /// Keyed by `Int64(pts.value)`; guarded by `server.lock`.
    var boxes: [Int64: EncodeBox] = [:]

    func encodeAndWait(_ pb: CVPixelBuffer, pts: CMTime, on server: Server, logPrefix: String) -> Bool {
        let key = Int64(pts.value)
        let box = EncodeBox()
        server.lock.lock(); boxes[key] = box; server.lock.unlock()
        guard server.encodeWithVideoToolbox(pb: pb, pts: pts) else {
            server.lock.lock(); boxes.removeValue(forKey: key); server.lock.unlock()
            return false
        }
        if box.semaphore.wait(timeout: .now() + .milliseconds(250)) == .timedOut {
            server.lock.lock(); boxes.removeValue(forKey: key); server.lock.unlock()
            log("\(logPrefix): ProRes frame admission timed out; baseline held")
            return false
        }
        return box.admitted
    }

    func completeAdmission(ptsValue: Int64, admitted: Bool, on server: Server) {
        server.lock.lock()
        var box = boxes.removeValue(forKey: ptsValue)
        if box == nil, ptsValue == 0, boxes.count == 1, let onlyKey = boxes.keys.first {
            box = boxes.removeValue(forKey: onlyKey)
        }
        server.lock.unlock()
        if let box {
            box.admitted = admitted
            box.semaphore.signal()
        }
    }

    func drainAllLocked() -> [EncodeBox] {
        let pending = Array(boxes.values)
        boxes.removeAll()
        return pending
    }
}

// MARK: - 1. PureVideoPipeline (hevc / prores422)

final class PureVideoPipeline: VideoEncodingPipeline {
    let codec: VideoCodec

    init(codec: VideoCodec) {
        self.codec = codec
    }

    var requiresBGRA8StandardColor: Bool { false }
    var inFlightBudget: Int { codec == .prores422 ? 2 : 4 }
    var sendByteCap: Int { 8 << 20 }

    func logStartupBanner(codec: VideoCodec) {}

    func handleFrame(_ sampleBuffer: CMSampleBuffer, pb: CVPixelBuffer, pts: CMTime, on server: Server) {
        server.encodeWithVideoToolbox(pb: pb, pts: pts)
    }

    // No codec-specific hooks apply to a pure video stream; every method is
    // spelled out instead of relying on protocol defaults so a future strategy
    // cannot silently inherit a no-op for a lifecycle/re-anchor hook.
    func start(on server: Server) {}
    func onKeyframeRequestedLocked() {}
    func onVideoFrameEncodedLocked(nowNanos: UInt64) {}
    func completeVideoEncodeAdmission(ptsValue: Int64, admitted: Bool, on server: Server) {}
    func snapshotStatsLocked() -> VideoPipelineStatsSnapshot { .none }
    func formatStats(snapshot: VideoPipelineStatsSnapshot, elapsed: Double) -> (detail: String, modeSuffix: String) {
        ("", "")
    }
    func stop(on server: Server) {}
}

// MARK: - 2. SCDirtyRectHybridPipeline (hybrid444 / hybridProRes)

final class SCDirtyRectHybridPipeline: VideoEncodingPipeline {
    let codec: VideoCodec
    var dirtyState: DirtyAreaModeStateMachine
    let dirtyEncoder = DirtyRectEncoder()
    let refineEncoder = DirtyRectEncoder()
    var tilesSent = 0
    var tilesDropped = 0
    var tilesBytes = 0
    var lastPixelBuffer: CVPixelBuffer?
    var frameGeneration: UInt64 = 0
    var refineInFlight = false
    var refineTimer: DispatchSourceTimer?
    var refineTimerQueue: DispatchQueue?

    init(codec: VideoCodec) {
        self.codec = codec
        if codec == .hybridProRes, ProcessInfo.processInfo.environment["BOLTKVM_DIRTYRECT_HOLD_MS"] == nil {
            var params = DirtyAreaModeStateMachine.Params.fromEnvironment()
            params.enterHoldNanos = 100_000_000
            self.dirtyState = DirtyAreaModeStateMachine(params: params)
        } else {
            self.dirtyState = DirtyAreaModeStateMachine()
        }
    }

    var requiresBGRA8StandardColor: Bool { true }
    var inFlightBudget: Int { 1 }
    var sendByteCap: Int { 8 << 20 }

    func logStartupBanner(codec: VideoCodec) {
        let p = dirtyState.params
        let sub = codec == .hybridProRes ? "ProRes 422" : "HEVC low-latency"
        log("codec: \(codec == .hybridProRes ? "hybrid-prores" : "hybrid") 4:4:4 (lossless dirty-rect tiles + \(sub); standard 8-bit BGRA); enter <\(String(format: "%.0f", p.enterThreshold * 100))%% hold \(p.enterHoldNanos / 1_000_000)ms, exit >\(String(format: "%.0f", p.exitThreshold * 100))%%, refine quiet \(p.refineQuietNanos / 1_000_000)ms")
    }

    func start(on server: Server) {
        server.startRefineTimer()
    }

    func handleFrame(_ sampleBuffer: CMSampleBuffer, pb: CVPixelBuffer, pts: CMTime, on server: Server) {
        server.handleHybridFrame(sampleBuffer, pb: pb, pts: pts)
    }

    func onKeyframeRequestedLocked() {
        dirtyState.forceVideoMode()
    }

    func onVideoFrameEncodedLocked(nowNanos: UInt64) {
        dirtyState.noteEncodedVideoFrame(nowNanos: nowNanos)
    }

    func completeVideoEncodeAdmission(ptsValue: Int64, admitted: Bool, on server: Server) {}

    func snapshotStatsLocked() -> VideoPipelineStatsSnapshot {
        .hybrid(tilesSent: tilesSent, tilesDropped: tilesDropped, tilesBytes: tilesBytes,
                modeSuffix: dirtyState.mode == .tiles ? " tiles" : " video")
    }

    func formatStats(snapshot: VideoPipelineStatsSnapshot, elapsed: Double) -> (detail: String, modeSuffix: String) {
        guard case let .hybrid(tilesSent, tilesDropped, tilesBytes, modeSuffix) = snapshot else {
            return ("", "")
        }
        let tileLine = String(format: " tiles=%d sent/%d dropped/%.1fMbps",
                              tilesSent, tilesDropped,
                              elapsed > 0 ? Double(tilesBytes) * 8 / elapsed / 1e6 : 0)
        return (tileLine, modeSuffix)
    }

    func stop(on server: Server) {
        let state = server.takeHybridTeardownState()
        state.timer?.cancel()
        _ = state.buffer
    }
}

// MARK: - 3. GpuRawPipeline (gpuRawTile)

final class GpuRawPipeline: VideoEncodingPipeline {
    var differ: GpuDirtyTileDiffer?
    var hasBaseline = false
    var rawTilesSent = 0
    var rawTilesDropped = 0
    var rawTilesBytes = 0
    var proResFrames = 0
    let admissionGate = GpuProResAdmissionGate()

    var requiresBGRA8StandardColor: Bool { true }
    var inFlightBudget: Int { 1 }
    var sendByteCap: Int { 16 << 20 }

    func logStartupBanner(codec: VideoCodec) {
        log("codec: gpu-raw (GPU-diffed raw 64x64 BGRA tiles + ProRes 422 fallback; standard 8-bit BGRA)")
    }

    func start(on server: Server) {}

    func handleFrame(_ sampleBuffer: CMSampleBuffer, pb: CVPixelBuffer, pts: CMTime, on server: Server) {
        server.handleGpuRawFrame(pb: pb, pts: pts)
    }

    func onKeyframeRequestedLocked() {
        hasBaseline = false
    }

    func onVideoFrameEncodedLocked(nowNanos: UInt64) {}

    func completeVideoEncodeAdmission(ptsValue: Int64, admitted: Bool, on server: Server) {
        admissionGate.completeAdmission(ptsValue: ptsValue, admitted: admitted, on: server)
    }

    func snapshotStatsLocked() -> VideoPipelineStatsSnapshot {
        .gpuRaw(rawTilesSent: rawTilesSent, rawTilesDropped: rawTilesDropped,
                rawTilesBytes: rawTilesBytes, proResFrames: proResFrames)
    }

    func formatStats(snapshot: VideoPipelineStatsSnapshot, elapsed: Double) -> (detail: String, modeSuffix: String) {
        guard case let .gpuRaw(rawTilesSent, rawTilesDropped, rawTilesBytes, proResFrames) = snapshot else {
            return ("", "")
        }
        let rawLine = String(format: " rawTiles=%d sent/%d dropped/%.1fMbps proresFallback=%d",
                             rawTilesSent, rawTilesDropped,
                             elapsed > 0 ? Double(rawTilesBytes) * 8 / elapsed / 1e6 : 0,
                             proResFrames)
        return (rawLine, " gpu-raw")
    }

    func stop(on server: Server) {
        _ = server.takeGpuRawTeardownState()
    }
}

// MARK: - 4. AutoHybridProResPipeline (autoHybridProRes)

final class AutoHybridProResPipeline: VideoEncodingPipeline {
    let dirtyEncoder = DirtyRectEncoder()
    var tilesSent = 0
    var tilesDropped = 0
    var tilesBytes = 0
    var differ: GpuDirtyTileDiffer?
    var hasBaseline = false
    var differUnavailable = false
    var proResFrames = 0
    var anchorFrames = 0
    var noChangeFrames = 0
    var lastFallbackReason: String?
    var fallbackCounts: [String: Int] = [:]
    var lastFallbackLogTimes: [String: UInt64] = [:]
    var suppressedFallbackLogs = 0
    var softOvershootStreak = 0
    let maxDirtyPct = Server.AutoHybridPolicy.maxDirtyPct()
    let maxCompressedBytes = Server.AutoHybridPolicy.maxCompressedBytes()
    let maxLZ4Micros = Server.AutoHybridPolicy.maxLZ4Micros()
    var frameLedger = FrameLedger()
    let admissionGate = GpuProResAdmissionGate()

    var requiresBGRA8StandardColor: Bool { true }
    var inFlightBudget: Int { 1 }
    var sendByteCap: Int { 8 << 20 }

    func logStartupBanner(codec: VideoCodec) {
        log("codec: auto-hybrid-prores (GPU-diffed 64x64 LZ4 dirty tiles + ProRes 422 fallback; standard 8-bit BGRA); tile budget <=\(maxDirtyPct)%% soft (differ hard cap \(min(100, maxDirtyPct * 2))%%, 2-frame hysteresis) / \(maxCompressedBytes) bytes / \(maxLZ4Micros)us")
    }

    func start(on server: Server) {}

    func handleFrame(_ sampleBuffer: CMSampleBuffer, pb: CVPixelBuffer, pts: CMTime, on server: Server) {
        server.handleAutoHybridProResFrame(pb: pb, pts: pts)
    }

    func onKeyframeRequestedLocked() {
        hasBaseline = false
    }

    func onVideoFrameEncodedLocked(nowNanos: UInt64) {}

    func completeVideoEncodeAdmission(ptsValue: Int64, admitted: Bool, on server: Server) {
        admissionGate.completeAdmission(ptsValue: ptsValue, admitted: admitted, on: server)
    }

    func snapshotStatsLocked() -> VideoPipelineStatsSnapshot {
        .autoHybrid(tilesSent: tilesSent, tilesDropped: tilesDropped, tilesBytes: tilesBytes,
                    proResFrames: proResFrames, anchorFrames: anchorFrames,
                    noChangeFrames: noChangeFrames,
                    frameID: frameLedger.nextFrameID &- 1, baselineID: frameLedger.baselineID,
                    fallbackCounts: fallbackCounts,
                    fallbackSuppressed: suppressedFallbackLogs)
    }

    func formatStats(snapshot: VideoPipelineStatsSnapshot, elapsed: Double) -> (detail: String, modeSuffix: String) {
        guard case let .autoHybrid(tilesSent, tilesDropped, tilesBytes, proResFrames, anchorFrames,
                                   noChangeFrames, frameID, baselineID, fallbackCounts,
                                   fallbackSuppressed) = snapshot else {
            return ("", "")
        }
        let tileLine = String(format: " tiles=%d sent/%d dropped/%.1fMbps",
                              tilesSent, tilesDropped,
                              elapsed > 0 ? Double(tilesBytes) * 8 / elapsed / 1e6 : 0)
        let autoLine = String(format: " autoProRes=%d anchor=%d noChange=%d frames=%d baseline=%d",
                              proResFrames, anchorFrames, noChangeFrames, frameID, baselineID)
        let autoFallbackLine = " " + Server.AutoHybridPolicy.fallbackStatsLine(counts: fallbackCounts)
            + " autoFallbackSuppressed=\(fallbackSuppressed)"
        return (tileLine + autoLine + autoFallbackLine, " auto-hybrid-prores")
    }

    func stop(on server: Server) {
        _ = server.takeAutoHybridTeardownState()
    }
}
