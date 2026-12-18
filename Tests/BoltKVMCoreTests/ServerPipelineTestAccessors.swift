@testable import BoltKVMCore

/// Test-only accessors that keep the historical `Server.<field>` names used by
/// the existing regression suite. They live in the test target on purpose:
/// production code must go through the active pipeline object (`pipe.field`),
/// never through a codec-dispatching computed property that silently returns
/// zero (or ignores a write) when the codec does not match.
extension Server {
    var autoHybridDiffer: GpuDirtyTileDiffer? {
        get { autoHybridPipeline?.differ }
        set { autoHybridPipeline?.differ = newValue }
    }

    var autoHybridHasBaseline: Bool {
        get { autoHybridPipeline?.hasBaseline ?? false }
        set { autoHybridPipeline?.hasBaseline = newValue }
    }

    var autoHybridDifferUnavailable: Bool {
        get { autoHybridPipeline?.differUnavailable ?? false }
        set { autoHybridPipeline?.differUnavailable = newValue }
    }

    var autoHybridProResFrames: Int {
        get { autoHybridPipeline?.proResFrames ?? 0 }
        set { autoHybridPipeline?.proResFrames = newValue }
    }

    var autoHybridAnchorFrames: Int {
        get { autoHybridPipeline?.anchorFrames ?? 0 }
        set { autoHybridPipeline?.anchorFrames = newValue }
    }

    var autoHybridNoChangeFrames: Int {
        get { autoHybridPipeline?.noChangeFrames ?? 0 }
        set { autoHybridPipeline?.noChangeFrames = newValue }
    }

    var autoHybridLastFallbackReason: String? {
        get { autoHybridPipeline?.lastFallbackReason }
        set { autoHybridPipeline?.lastFallbackReason = newValue }
    }

    var autoHybridFallbackCounts: [String: Int] {
        get { autoHybridPipeline?.fallbackCounts ?? [:] }
        set { autoHybridPipeline?.fallbackCounts = newValue }
    }

    var autoHybridLastFallbackLogTimes: [String: UInt64] {
        get { autoHybridPipeline?.lastFallbackLogTimes ?? [:] }
        set { autoHybridPipeline?.lastFallbackLogTimes = newValue }
    }

    var autoHybridSuppressedFallbackLogs: Int {
        get { autoHybridPipeline?.suppressedFallbackLogs ?? 0 }
        set { autoHybridPipeline?.suppressedFallbackLogs = newValue }
    }

    var autoHybridSoftOvershootStreak: Int {
        get { autoHybridPipeline?.softOvershootStreak ?? 0 }
        set { autoHybridPipeline?.softOvershootStreak = newValue }
    }

    var frameLedger: FrameLedger {
        get { autoHybridPipeline?.frameLedger ?? FrameLedger() }
        set { autoHybridPipeline?.frameLedger = newValue }
    }

    var gpuRawDiffer: GpuDirtyTileDiffer? {
        get { gpuRawPipeline?.differ }
        set { gpuRawPipeline?.differ = newValue }
    }

    var gpuRawHasBaseline: Bool {
        get { gpuRawPipeline?.hasBaseline ?? false }
        set { gpuRawPipeline?.hasBaseline = newValue }
    }

    var rawTilesSent: Int {
        get { gpuRawPipeline?.rawTilesSent ?? 0 }
        set { gpuRawPipeline?.rawTilesSent = newValue }
    }

    var rawTilesDropped: Int {
        get { gpuRawPipeline?.rawTilesDropped ?? 0 }
        set { gpuRawPipeline?.rawTilesDropped = newValue }
    }

    var rawTilesBytes: Int {
        get { gpuRawPipeline?.rawTilesBytes ?? 0 }
        set { gpuRawPipeline?.rawTilesBytes = newValue }
    }

    var gpuRawProResFrames: Int {
        get { gpuRawPipeline?.proResFrames ?? 0 }
        set { gpuRawPipeline?.proResFrames = newValue }
    }

    var dirtyState: DirtyAreaModeStateMachine {
        get { hybridPipeline?.dirtyState ?? DirtyAreaModeStateMachine() }
        set { hybridPipeline?.dirtyState = newValue }
    }

    var tilesSent: Int {
        get { hybridPipeline?.tilesSent ?? autoHybridPipeline?.tilesSent ?? 0 }
        set {
            if let p = hybridPipeline { p.tilesSent = newValue }
            else if let p = autoHybridPipeline { p.tilesSent = newValue }
        }
    }

    var tilesDropped: Int {
        get { hybridPipeline?.tilesDropped ?? autoHybridPipeline?.tilesDropped ?? 0 }
        set {
            if let p = hybridPipeline { p.tilesDropped = newValue }
            else if let p = autoHybridPipeline { p.tilesDropped = newValue }
        }
    }

    var tilesBytes: Int {
        get { hybridPipeline?.tilesBytes ?? autoHybridPipeline?.tilesBytes ?? 0 }
        set {
            if let p = hybridPipeline { p.tilesBytes = newValue }
            else if let p = autoHybridPipeline { p.tilesBytes = newValue }
        }
    }
}
