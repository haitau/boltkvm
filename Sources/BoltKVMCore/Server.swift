import Foundation
import CoreMedia
import CoreVideo
import CoreGraphics
import CoreImage
import ImageIO
import UniformTypeIdentifiers
import ScreenCaptureKit
import VideoToolbox
import AVFoundation
import Darwin
import IOKit.pwr_mgt

final class Server: NSObject, SCStreamOutput {
    /// Capture (streaming) size, fixed per session: resolution/quality changes
    /// take the destroy-and-recreate/reconnect path (no mid-session
    /// reconfigure since the T4 hot-switch retirement).
    private(set) var captureWidth: Int
    private(set) var captureHeight: Int
    let codec: VideoCodec
    /// T10：面向 SessionTransport（TCPConnection / LegacyTCPTransport /
    /// QUICTransport）。分流发送走 `StreamClass.streamClass(for:)` 的路由——
    /// QUIC 上 format/frame/tileFrame 同在 video 流、认证与输入在 control 流；
    /// TCP 上调用逐字节落到原来的 TCPConnection 实现，线序不变。
    let connection: SessionTransport
    let dumpPath: String?
    /// When the virtual display is ours, capture exactly that one instead of
    /// guessing by area (the machine may also have a physical screen attached).
    let preferredDisplayID: CGDirectDisplayID?
    /// Whether a missing preferred display may fall back to the largest
    /// shareable screen. Defaults to `true` for `--virtual-display external`
    /// (legacy behaviour); the CLI forces `false` for the builtin virtual
    /// display, because silently streaming the operator's own desktop instead
    /// of the intended virtual one is exactly the privacy failure T1 exists
    /// to prevent.
    let allowFallbackDisplay: Bool
    let audioEnabled: Bool
    /// Clipboard sharing is on by default; `--no-clipboard` turns it off.
    let clipboardEnabled: Bool
    /// Mute the controlled Mac's output while a client listens. Off by default:
    /// the default A-1 path pauses the current Now Playing app instead, leaving
    /// the device's mute/volume state untouched.
    let muteLocalOutput: Bool
    private let clipboardMaxItemBytes: Int
    private let clipboardMaxTransferBytes: Int64
    var clipboard: ClipboardSync?
    /// T7: hardware cursor shape tracker (30 Hz seed poll, packet per shape
    /// change). Started with the session, stopped on teardown.
    private var cursorTracker: ServerCursorTracker?
    var localMute: AudioOutputMute?
    /// Mute requested by the controller for this session after it actually
    /// selected audio. Kept separate from the explicit `--local-mute` opt-in so
    /// stop() restores whichever one is active.
    var clientAudioMute: AudioOutputMute?
    /// True between `muteLocalOutput` and `unmuteLocalOutput`/session end,
    /// even when muting the device failed. The cleanup path uses it to pause
    /// the Now Playing app before restoring the controlled Mac's output.
    var clientAudioActive = false
    var clientAudioEnding = false
    var clientAudioMuteLock = NSLock()
    private var dumped = false

    let audioFormat: AudioWireFormat
    var audioTarget: AVAudioFormat {
        AVAudioFormat(commonFormat: audioFormat == .int16 ? .pcmFormatInt16 : .pcmFormatInt32,
                      sampleRate: 48_000, channels: 2, interleaved: true)!
    }
    var audioConverter: AVAudioConverter?
    var audioSourceFormat: AVAudioFormat?
    var audioPackets = 0
    var audioBytes = 0
    var audioLoggedSource = false
    var audioConversionErrorLogged = false

    private var stream: SCStream?
    /// SCK 采样回调队列。stop() 先停采集、在这两个队列上做同步屏障等
    /// 在途回调退出，再释放 hybrid/gpu-raw/VT 资源，避免回调访问已复位状态。
    private var captureQueue: DispatchQueue?
    private var audioQueue: DispatchQueue?
    /// stop() 置位后采样回调直接返回，防止停采集期间的迟到回调继续编码/发送。
    private var stoppingCapture = false
    /// gpu-raw 单测注入真实 ProRes 编码器用的可写点（生产只由 start() 赋值）。
    var session: VTCompressionSession?
    let sendQueue = DispatchQueue(label: "boltkvm.send")
    /// Frames allowed to sit between encoder output and the socket. Above this
    /// the newest frame is dropped: a slow client must cost quality, not memory
    /// (a stalled client used to queue ~190 MB/s until the process died).
    let sendCap = 4
    /// gpu-raw 上调到 16 MiB：4K 35% 脏区约 714 块 × 16,388 B ≈ 11.16 MiB
    /// 的分片总量要能整体在队；其他 codec 维持 8 MiB 不变。
    let sendByteCap: Int
    var queuedBytes = 0
    var forceKeyframe = false
    let lock = NSLock()

    var inFlight: DispatchSemaphore
    struct FeedStamp { let host: UInt64; let wall: Int64 }
    var feedTimes: [Int64: FeedStamp] = [:]

    var captured = 0
    var encoded = 0
    /// 实际产生画面更新的帧数：VT 整帧编码成功或一帧无损/裸块分片发出各计
    /// 一次。hybrid/gpu-raw 在 tile 模式下静默期 `encoded` 不增长，fps 统计
    /// 与 `fps < 10` 采集节流告警必须以此为口径，否则会被误判为无输出。
    var displayUpdates = 0
    var sent = 0
    var dropped = 0
    var bytes = 0
    var keyframes = 0
    var latencySum: Double = 0
    var latencyCount = 0
    var pending = 0
    var formatKey: String?
    var closed = false
    var displayBounds = CGRect.zero
    var inputCount = 0
    /// Where the last injected event went; releases on disconnect use it.
    var lastMousePoint: CGPoint?
    /// Modifier bits the remote is currently holding, as far as our injections
    /// are concerned (updated from the client's own event flags).
    var injectedFlags: UInt64 = 0
    /// Which modifier keys we actually pressed on the remote. Tracking the key
    /// (not just the bit) is what lets a right-hand ⌃ be released by its own
    /// key up instead of being mistaken for the left one.
    var heldModifiers = Set<CGKeyCode>()
    /// Every non-modifier key we posted down and have not released. Without
    /// this, a held letter survives a disconnect and repeats forever.
    var pressedKeys = Set<CGKeyCode>()
    /// `inject()` runs on the reader thread, `releaseInjectedInput()` can be
    /// called from the send queue when a write fails; without this a release
    /// can be followed by a late key-down and leave the remote stuck.
    let injectLock = NSLock()
    var keyCount = 0
    var scrollCount = 0
    var heartbeatTimer: DispatchSourceTimer?
    private var activity: NSObjectProtocol?
    let lockState = NSLock()
    var disconnectedFlag = false
    var startTime = DispatchTime.now().uptimeNanoseconds

    // MARK: T9 hybrid 4:4:4 (dirty-rect tiles + HEVC Low-Latency)
    //
    // Only used when `codec == .hybrid444` — every hevc/prores422 session
    // keeps its pre-T9 code path untouched.

    /// Adaptive dual-mode state machine (T8-calibrated: enter tiles < 15%
    /// sustained 0.5 s, exit immediately > 30%, lossless refine after 200 ms
    /// of quiet following lossy output). Env-tunable via
    /// BOLTKVM_DIRTYRECT_ENTER_PCT / _EXIT_PCT / _HOLD_MS / _REFINE_MS.
    var dirtyState = DirtyAreaModeStateMachine()
    /// Persistent scratch for the tile encoder (packs dirty rows before LZ4).
    /// Owned by the capture queue's tile path; the Lossless Refine encodes on
    /// its own queue and must not race this scratch, so it carries a second
    /// instance (`refineEncoder`).
    let dirtyEncoder = DirtyRectEncoder()
    /// Scratch for the refine path (refine timer queue only).
    let refineEncoder = DirtyRectEncoder()
    /// Counters for the tile path; `bytes`/`sent` deliberately include tile
    /// traffic so the mbps figure stays honest, tiles get their own lines.
    var tilesSent = 0
    var tilesDropped = 0
    var tilesBytes = 0
    /// Latest captured frame, retained so the Lossless Refine can re-read its
    /// pixels ~200 ms later (capture delivers nothing while the picture is
    /// static). Hybrid sessions pin exactly one extra buffer of SCK's pool.
    var lastPixelBuffer: CVPixelBuffer?
    /// Increments per captured frame; the refine send re-checks it so a frame
    /// that landed while the refine was being encoded cannot be regressed by
    /// older tile bytes going out after it.
    var frameGeneration: UInt64 = 0
    /// True while a Lossless Refine is being encoded/sent; capture frames
    /// cancel it (stale content must never follow fresh content).
    var refineInFlight = false
    var refineTimer: DispatchSourceTimer?
    var refineTimerQueue: DispatchQueue?

    // MARK: gpu-raw（GPU 脏块裸传）
    //
    // Only used when `codec == .gpuRawTile` — hevc/prores/hybrid sessions keep
    // their exact pre-gpu-raw code paths.

    /// GPU 脏块 differ（Metal compute + 4 槽环形 MTLBuffer）。首帧惰性创建，
    /// stop() 经 takeGpuRawTeardownState() 置 nil 释放。
    var gpuRawDiffer: GpuDirtyTileDiffer?
    /// 首帧 ProRes 锚定完成后为 true；false 时下一帧重新锚定（防黑底花屏）。
    var gpuRawHasBaseline = false
    /// gpu-raw 统计（reportLine 的 rawTiles=... 行）；`bytes`/`sent` 照旧把
    /// 裸块流量算进总账，mbps 才诚实。
    var rawTilesSent = 0
    var rawTilesDropped = 0
    var rawTilesBytes = 0
    /// 走 ProRes 整帧的帧数（首帧锚定 + overflow/ringBusy 回退）。
    var gpuRawProResFrames = 0
    /// gpu-raw 整帧（锚定/回退）投递结果信箱，按 pts.value 索引。
    /// 2026-12-15 6K 实测：ProRes 被 VT 接受后还会在 `onEncoded` 里被
    /// sendCap/sendByteCap 拥塞丢弃（会话里 22 帧），只凭 VT 返回值推进基线
    /// 会让客户端永久缺失整幅、与后续裸块混帧。handleGpuRawFrame 登记信箱
    /// 并等 `onEncoded` 回报实际入队结果后才决定是否 seed 基线。
    var gpuRawEncodeBoxes: [Int64: GpuRawEncodeBox] = [:]

    /// Unicode 提交文本注入器（可替换以便单测钉住 chunk/flags，不影响真实
    /// CGEvent 投递）。默认走 `postUnicodeText`。
    var unicodeTextInjector: ((String, UInt64) -> Void)?

    // MARK: auto-hybrid-prores（GPU diff + LZ4 脏块 + ProRes 422 动态回退，opt-in）

    /// GPU 差分引擎（与 gpu-raw 同实现，但脏块经 LZ4 压缩走 tileFrame）。
    var autoHybridDiffer: GpuDirtyTileDiffer?
    /// 是否已有已确认送达的 GPU 基线；false 时下一帧走 ProRes 整帧锚定。
    var autoHybridHasBaseline = false
    /// Metal 不可用：整场会话留在 ProRes 帧，避免每帧重试创建 differ。
    var autoHybridDifferUnavailable = false
    var autoHybridProResFrames = 0
    var autoHybridAnchorFrames = 0
    var autoHybridNoChangeFrames = 0
    /// 上一次回退原因（P2-3a：reason 变化或距上次该 reason 日志 ≥2s 才打，
    /// 其余只累加 suppressed；走 tiles 后清 nil 重新武装变化检测）。
    var autoHybridLastFallbackReason: String?
    /// P2-3b：逐 reason 回退计数（统计行 autoFallback= 段），夜间长验判断
    /// 回退震荡是否真实发生。
    var autoHybridFallbackCounts: [String: Int] = [:]
    /// P2-3a：每个 reason 上次打回退日志的单调时钟（uptimeNanoseconds）。
    var autoHybridLastFallbackLogTimes: [String: UInt64] = [:]
    /// P2-3a：被 2s 限频压掉的回退日志条数。
    var autoHybridSuppressedFallbackLogs = 0
    /// P2-3c：软超（仅脏区占比或仅 LZ4 耗时超预算）连续帧计数；连续第 2 帧
    /// 仍超预算才回退。任一帧无软超走 tiles、或发生回退/锚定时清零。
    var autoHybridSoftOvershootStreak = 0
    let autoHybridMaxDirtyPct = AutoHybridPolicy.maxDirtyPct()
    let autoHybridMaxCompressedBytes = AutoHybridPolicy.maxCompressedBytes()
    let autoHybridMaxLZ4Micros = AutoHybridPolicy.maxLZ4Micros()
    /// 统一帧生命周期账本：frameID/baselineID/kind/capturePTS/admission。
    var frameLedger = FrameLedger()

    /// A single tileFrame payload must fit the wire cap; the Lossless Refine
    /// chunker keeps payloads below this (TCPConnection.maxPayload is 16 MB).
    static let maxTileChunkBytes = 8 << 20

    /// How the stream is coloured. `.wide` asks ScreenCaptureKit for Display P3
    /// in 10-bit 4:2:2 and tags the ProRes bitstream accordingly; `.standard`
    /// keeps the 8-bit BT.709 path every previous build used. Fixed per
    /// session since the T4 hot-switch retirement.
    private(set) var colorMode: ColorMode

    /// Runs when the controller deliberately ends the session and asks this Mac
    /// to lock (A-6). Production default is `lockScreenImmediate`; tests inject
    /// a counting closure. Failure to lock must not tear the session down.
    let lockScreen: () -> Void

    /// T6b: control-plane mirrors of existing log points; both optional and
    /// nil in every GUI/test path, so behaviour is unchanged unless the CLI's
    /// server mode installs them. `onStats` fires exactly where the
    /// `stats captured=...` line is logged (the encode callback's report
    /// cadence and the session-end report); `onPermissionWarning` fires
    /// beside the two input-injection permission warnings (startup preflight
    /// and the 60 s runtime monitor). They run on whatever thread runs that
    /// log point; the helper's control-plane send is thread-safe and drops
    /// silently when no app is connected. Read-only beside the log points —
    /// no new locking, nothing on the onEncoded critical sections.
    var onStats: ((_ fps: Double, _ mbps: Double, _ encLatMs: Double) -> Void)?
    var onPermissionWarning: ((_ message: String) -> Void)?

    init(width: Int, height: Int, codec: VideoCodec, connection: SessionTransport, dumpPath: String?,
         audioEnabled: Bool = false, audioFormat: AudioWireFormat = .int16,
         preferredDisplayID: CGDirectDisplayID? = nil, allowFallbackDisplay: Bool = true,
         colorMode: ColorMode = .standard, clipboardEnabled: Bool = true,
         muteLocalOutput: Bool = false, clipboardMaxItemBytes: Int = ClipboardSync.defaultMaxItemBytes,
         clipboardMaxTransferBytes: Int64 = 0,
         lockScreenHandler: @escaping () -> Void = lockScreenImmediate) {
        self.colorMode = colorMode
        self.clipboardEnabled = clipboardEnabled
        // T9: hybrid sessions capture BGRA (the tile path locks the same
        // buffer the HEVC encoder reads — zero-copy, no pixel-format
        // conversion). 10-bit wide gamut has no BGRA equivalent, so a hybrid
        // session is pinned to the 8-bit standard pipeline (10-bit tiles are
        // a reserved future variant; the renderer carries the interface).
        // gpu-raw 与 hybrid 同样锁定 8-bit BGRA 标准管线（裸块就是原生
        // 屏幕像素，无像素格式转换；10-bit 宽色域没有 BGRA 等价物）。
        if codec.usesTiles || codec.usesGpuRawTiles {
            self.colorMode = .standard
        }
        if codec == .hybridProRes, ProcessInfo.processInfo.environment["BOLTKVM_DIRTYRECT_HOLD_MS"] == nil {
            var params = DirtyAreaModeStateMachine.Params.fromEnvironment()
            params.enterHoldNanos = 100_000_000
            self.dirtyState = DirtyAreaModeStateMachine(params: params)
        }
        self.muteLocalOutput = muteLocalOutput
        self.clipboardMaxItemBytes = min(max(1, clipboardMaxItemBytes), Int(UInt32.max) - 1024)
        self.clipboardMaxTransferBytes = max(0, clipboardMaxTransferBytes)
        // A logical size can be odd (1728×1117); VideoToolbox wants even.
        let even = evenVideoSize(width: width, height: height)
        self.captureWidth = even.width
        self.audioEnabled = audioEnabled
        self.audioFormat = audioFormat
        self.captureHeight = even.height
        self.codec = codec
        self.connection = connection
        self.dumpPath = dumpPath
        self.preferredDisplayID = preferredDisplayID
        self.allowFallbackDisplay = allowFallbackDisplay
        // Injectable so the regression tests can drive the `.command` dispatch
        // with a counting closure and never lock a real screen (A-6).
        self.lockScreen = lockScreenHandler
        // gpu-raw 与 hybrid 一样 inFlight=1：裸块分片前要排空在途视频帧，
        // 单许可证让排空只需等一帧。
        self.inFlight = DispatchSemaphore(value: (codec.usesTiles || codec.usesGpuRawTiles) ? 1 : (codec == .prores422 ? 2 : 4))
        self.sendByteCap = codec == .gpuRawTile ? 16 << 20 : 8 << 20
        super.init()
    }

    /// Which screen `start()` may capture. Extracted as a pure decision so the
    /// tests can pin the T1 guard without ScreenCaptureKit: the fallback to the
    /// largest display is only legal when `allowFallbackDisplay` says so.
    enum CaptureDisplayChoice: Equatable {
        /// The preferred display id is present in SCShareableContent.
        case preferred(CGDirectDisplayID)
        /// No preferred id (or fallback explicitly allowed): largest display.
        case largest
        /// A builtin virtual display that vanished: refuse loudly instead of
        /// streaming the operator's physical screen.
        case refuseFallback
    }

    static func chooseCaptureDisplay(preferredDisplayID: CGDirectDisplayID?,
                                     shareableDisplayIDs: [CGDirectDisplayID],
                                     allowFallbackDisplay: Bool) -> CaptureDisplayChoice {
        if let id = preferredDisplayID, shareableDisplayIDs.contains(id) {
            return .preferred(id)
        }
        if preferredDisplayID != nil {
            return allowFallbackDisplay ? .largest : .refuseFallback
        }
        return .largest
    }

    /// Error thrown when the builtin virtual display is gone and fallback is
    /// forbidden. Domain `boltkvm` like the other start() failures.
    static let refuseFallbackError = NSError(
        domain: "boltkvm", code: 1002,
        userInfo: [NSLocalizedDescriptionKey: "builtin virtual display missing; refusing to fall back to physical screen"])

    func start() async throws {
        signal(SIGPIPE, SIG_IGN)
        // 被控端必须保持虚拟屏不熄屏：ASLEEP 后 ScreenCaptureKit 停帧。
        // 此处保留 display-sleep 断言，勿与 GUI 客户端会话统一。
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleDisplaySleepDisabled, .latencyCritical],
            reason: "boltkvm server capture/encode"
        )
        if !CGPreflightScreenCaptureAccess() {
            throw NSError(domain: "boltkvm", code: 1001, userInfo: [NSLocalizedDescriptionKey: "Screen Recording permission missing; launch the server from the authorized GUI app (or grant it in System Settings > Privacy & Security > Screen Recording)"])
        }
        if !CGPreflightPostEventAccess() {
            log("warning: Accessibility/post-event permission missing; input injection will fail")
            onPermissionWarning?("input injection permission missing; clicks/keys will not reach this Mac")
            sendNotice("被控端输入注入权限失效：点击/按键无法控制被控端。请在被控端「系统设置 → 隐私与安全性 → 辅助功能」重新允许 BoltKVM，然后重启被控端的 BoltKVM。(input injection disabled)")
        }
        if clipboardEnabled {
            // T11：剪贴板面向 SessionTransport——TCP 会话行为不变，QUIC 会话
            // 的剪贴板从本任务起点亮（bulk 流传数据、control 流传能力通告与
            // 懒拉取请求）。对 v0.18.0 旧对端的线序等价性由能力协商保证：
            // 旧对端不回应 capability 包，剪贴板始终走旧急切路径。
            let sync = ClipboardSync(transport: connection, enabled: true,
                                     maxItemBytes: clipboardMaxItemBytes,
                                     maxTransferBytes: clipboardMaxTransferBytes)
            sync.start()
            clipboard = sync
        }
        startClockResponder()
        startHeartbeat()
        startPermissionMonitor()

        var s: VTCompressionSession?
        // M1 measurement: hardware HEVC without low-latency rate control gave
        // 57fps vs 51fps with it, at the same ~18ms encode latency. The bridge
        // has ample bandwidth, so we prefer the higher frame rate.
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let vtCodec: CMVideoCodecType = codec.videoSubCodecIsProRes ? kCMVideoCodecType_AppleProRes422 : kCMVideoCodecType_HEVC
        // ProRes hardware engines exist only on the Pro/Max/Ultra tier (M1 Pro
        // and later Pro-class chips); HEVC hardware exists on every Apple
        // Silicon Mac. Passing only the Enable hint used to let a base M1/M2/M3
        // fall back to the *software* ProRes encoder silently — it cannot hold
        // 6K60 and the symptom was "mystery lag". Probe with hardware required
        // first: success is a confirmed hardware encoder, failure gets an
        // explicit log line and a client notice before retrying with the hint.
        let codecName = codec.videoSubCodecIsProRes ? "ProRes 422" : "HEVC"
        func createSession(requireHardware: Bool) -> (status: OSStatus, session: VTCompressionSession?) {
            var spec: [CFString: Any] = [
                kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true,
            ]
            if requireHardware {
                spec[kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder] = true
            }
            // T9 hybrid: HEVC Low-Latency rate control — the documented knob
            // (macOS 11.3+) for the encoder's low-latency mode; the pipeline
            // depth of 1 matches the hybrid inFlight budget. Set for BOTH the
            // hardware probe and the fallback so the mode is unconditional.
            if codec == .hybrid444 {
                spec[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true
            }
            var created: VTCompressionSession?
            let st = VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                width: Int32(captureWidth),
                height: Int32(captureHeight),
                codecType: vtCodec,
                encoderSpecification: spec as CFDictionary,
                imageBufferAttributes: nil,
                compressedDataAllocator: nil,
                outputCallback: { refcon, _, status, flags, sampleBuffer in
                    let server = Unmanaged<Server>.fromOpaque(refcon!).takeUnretainedValue()
                    server.onEncoded(status: status, flags: flags, sampleBuffer: sampleBuffer)
                },
                refcon: refcon,
                compressionSessionOut: &created
            )
            return (st, created)
        }
        let probe = createSession(requireHardware: true)
        if probe.status == noErr, let created = probe.session {
            s = created
            log("encoder: hardware \(codecName) encoder confirmed")
        } else {
            s = nil
            log("warning: no hardware \(codecName) encoder on this Mac; falling back to software — expect dropped frames at high resolution (base-tier Apple Silicon: use --codec hevc)")
            sendNotice("本机没有 \(codecName) 硬件编码引擎，已回退软件编码：高分辨率下可能明显丢帧。基础款 M1/M2/M3 建议主控端改用 HEVC（--codec hevc）。(software encoder fallback)")
            let fallback = createSession(requireHardware: false)
            guard fallback.status == noErr, let created = fallback.session else {
                throw NSError(domain: "boltkvm", code: Int(fallback.status),
                              userInfo: [NSLocalizedDescriptionKey: "VTCompressionSessionCreate \(fallback.status)"])
            }
            s = created
        }
        guard let liveSession = s else {
            throw NSError(domain: "boltkvm", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "encoder session missing after probe"])
        }
        session = liveSession

        var props: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_ExpectedFrameRate: 60,
        ]
        if colorMode == .wide {
            // Tag the bitstream so the decoder does not have to guess: P3
            // primaries, BT.709 transfer and YCbCr matrix (what Apple uses for
            // P3 video), matching what the shader inverts on the client.
            props[kVTCompressionPropertyKey_ColorPrimaries] = kCVImageBufferColorPrimaries_P3_D65
            props[kVTCompressionPropertyKey_TransferFunction] = kCVImageBufferTransferFunction_ITU_R_709_2
            props[kVTCompressionPropertyKey_YCbCrMatrix] = kCVImageBufferYCbCrMatrix_ITU_R_709_2
        }
        if codec == .hevc || codec == .hybrid444 {
            props[kVTCompressionPropertyKey_AllowFrameReordering] = false
            props[kVTCompressionPropertyKey_ProfileLevel] = kVTProfileLevel_HEVC_Main_AutoLevel
            props[kVTCompressionPropertyKey_MaxKeyFrameInterval] = 60
            props[kVTCompressionPropertyKey_AverageBitRate] = 120_000_000
        }
        // (hybrid444's EnableLowLatencyRateControl goes into the encoder
        // specification at session creation — that is where this SDK exposes
        // the knob; see createSession below.)
        for (k, v) in props {
            let rst = VTSessionSetProperty(liveSession, key: k, value: v as CFTypeRef)
            if rst != noErr { log("encoder property \(k) -> \(rst)") }
        }

        // A sleeping display makes SCShareableContent report zero displays, which
        // surfaces as the opaque "no display" error. Declaring user activity wakes
        // it; retry briefly because the wake is asynchronous.
        var content: SCShareableContent? = nil
        for attempt in 0..<5 {
            var assertionID: IOPMAssertionID = 0
            IOPMAssertionDeclareUserActivity(
                "boltkvm: wake display for capture" as CFString,
                kIOPMUserActiveLocal, &assertionID)
            if attempt > 0 { log("no display yet; waking display and retrying (\(attempt))") }
            do {
                let c = try await shareableContentWithTimeout()
                if !c.displays.isEmpty { content = c; break }
            } catch {
                log("shareable content attempt \(attempt) failed: \(error.localizedDescription)")
                if attempt == 4 { throw error }
            }
            try? await Task.sleep(nanoseconds: 700_000_000)
        }
        guard let content else {
            throw NSError(domain: "boltkvm", code: 1, userInfo: [NSLocalizedDescriptionKey: "no display (display asleep and would not wake; try caffeinate -disu on the server)"])
        }
        func area(_ d: SCDisplay) -> Int {
            let m = CGDisplayCopyDisplayMode(d.displayID)
            return (m?.pixelWidth ?? d.width) * (m?.pixelHeight ?? d.height)
        }
        let chosen: SCDisplay?
        switch Self.chooseCaptureDisplay(preferredDisplayID: preferredDisplayID,
                                         shareableDisplayIDs: content.displays.map(\.displayID),
                                         allowFallbackDisplay: allowFallbackDisplay) {
        case .preferred(let id):
            chosen = content.displays.first { $0.displayID == id }
        case .largest:
            if preferredDisplayID != nil {
                log("capture display \(preferredDisplayID!) not in SCShareableContent; falling back to largest")
            }
            chosen = content.displays.max(by: { area($0) < area($1) })
        case .refuseFallback:
            // T1: the builtin virtual display is ours alone — capturing the
            // operator's physical desktop instead would be a privacy failure,
            // so fail the session (the helper exits via the display-lost path
            // or the CLI's rebuild guard) rather than pick any other screen.
            log("capture display \(preferredDisplayID!) not in SCShareableContent; refusing to fall back to the physical screen")
            throw Self.refuseFallbackError
        }
        guard let display = chosen else {
            throw NSError(domain: "boltkvm", code: 1, userInfo: [NSLocalizedDescriptionKey: "no display"])
        }
        let mode = CGDisplayCopyDisplayMode(display.displayID)
        displayBounds = CGDisplayBounds(display.displayID)
        log("capture display id=\(display.displayID) points=\(display.width)x\(display.height) pixel=\(mode?.pixelWidth ?? -1)x\(mode?.pixelHeight ?? -1) -> \(captureWidth)x\(captureHeight) bounds=\(displayBounds)")

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.width = captureWidth
        config.height = captureHeight
        // Wide gamut needs 4:2:2 10-bit and a P3 working space; ScreenCaptureKit
        // converts the screen into it, and ProRes 422 is 10-bit natively.
        // T9 hybrid: BGRA — the tile path locks the very buffer the HEVC
        // encoder consumes, so the tiles are native screen pixels with no
        // conversion, and the encoder takes BGRA input directly.
        config.pixelFormat = (codec.usesTiles || codec.usesGpuRawTiles)
            ? kCVPixelFormatType_32BGRA
            : (colorMode == .wide
                ? kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
                : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        if colorMode == .wide {
            config.colorSpaceName = CGColorSpace.displayP3
        }
        if codec.usesTiles && !codec.usesGpuDiffTiles {
            let p = dirtyState.params
            let sub = codec == .hybridProRes ? "ProRes 422" : "HEVC low-latency"
            log("codec: \(codec == .hybridProRes ? "hybrid-prores" : "hybrid") 4:4:4 (lossless dirty-rect tiles + \(sub); standard 8-bit BGRA); enter <\(String(format: "%.0f", p.enterThreshold * 100))%% hold \(p.enterHoldNanos / 1_000_000)ms, exit >\(String(format: "%.0f", p.exitThreshold * 100))%%, refine quiet \(p.refineQuietNanos / 1_000_000)ms")
        }
        if codec.usesGpuDiffTiles {
            log("codec: auto-hybrid-prores (GPU-diffed 64x64 LZ4 dirty tiles + ProRes 422 fallback; standard 8-bit BGRA); tile budget <=\(autoHybridMaxDirtyPct)%% soft (differ hard cap \(min(100, autoHybridMaxDirtyPct * 2))%%, 2-frame hysteresis) / \(autoHybridMaxCompressedBytes) bytes / \(autoHybridMaxLZ4Micros)us")
        }
        if codec.usesGpuRawTiles {
            log("codec: gpu-raw (GPU-diffed raw 64x64 BGRA tiles + ProRes 422 fallback; standard 8-bit BGRA)")
        }
        log("colour: \((codec.usesTiles || codec.usesGpuRawTiles) ? "hybrid BGRA 8-bit" : colorMode == .wide ? "wide gamut (Display P3, 10-bit 4:2:2)" : "standard (BT.709, 8-bit 4:2:0)")")
        config.minimumFrameInterval = CMTime(value: 0, timescale: 1)
        config.queueDepth = 8
        // Do not paint the remote cursor into the stream. The client already has
        // a cursor at the very position it forwards, so a second (lagging) one
        // arrives ~30-40 ms late and jitters over the local one — it reads as
        // "the mouse is jumping around" (reported 2026-10-22).
        config.showsCursor = false
        config.capturesAudio = audioEnabled
        if audioEnabled {
            config.sampleRate = 48_000
            config.channelCount = 2
            config.excludesCurrentProcessAudio = true
        }

        let stream = SCStream(filter: filter, configuration: config, delegate: nil)
        let captureQ = DispatchQueue(label: "boltkvm.capture", qos: .userInteractive)
        let audioQ = DispatchQueue(label: "boltkvm.audio", qos: .userInteractive)
        lock.lock(); stoppingCapture = false; lock.unlock()
        captureQueue = captureQ
        audioQueue = audioQ
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQ)
        if audioEnabled {
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQ)
        }
        try await stream.startCapture()
        self.stream = stream
        startTime = DispatchTime.now().uptimeNanoseconds
        log("capture started; waiting for frames")
        // Do not pause the controlled Mac's Now Playing app here. The server
        // may be started with --audio while the controller has not selected
        // audio for this host; pausing on capture start would then stop the
        // remote user's music for a stream nobody is listening to. The client
        // sends an explicit pauseMedia command only after it has enabled its
        // audio player for this session.
        if audioEnabled && muteLocalOutput {
            let mute = AudioOutputMute()
            if mute.start() {
                localMute = mute
            } else {
                log("audio: local mute requested, but this output cannot be muted; leaving it audible")
            }
        }
        // T7: capture draws no cursor (showsCursor stays false above), so the
        // client gets the real shape over PacketType.cursor instead. The
        // tracker resolves CGS via dlsym and degrades on its own (CGS bitmap →
        // NSCursor bitmap → no packets); installing it is always safe.
        // T1(p1)：tracker 面向 SessionTransport——QUIC 会话与 TCP 一样启用
        // 硬件光标同步（T10 遗留缺口在此补齐，不再有 tcpConnection 降级分支）。
        let tracker = ServerCursorTracker(transport: connection)
        tracker.start()
        cursorTracker = tracker
        log("cursor: \(CGSCursorSupport.describe())")
        // T9: capture goes quiet when the picture is static, so the Lossless
        // Refine (200 ms quiet after lossy output) needs its own clock.
        if codec.usesTiles && !codec.usesGpuDiffTiles {
            startRefineTimer()
        }
    }

    private func dumpFrame(_ pb: CVPixelBuffer) {
        guard let path = dumpPath else { return }
        let ci = CIImage(cvPixelBuffer: pb)
        let ctx = CIContext(options: nil)
        guard let cg = ctx.createCGImage(ci, from: ci.extent) else {
            log("dump: createCGImage failed")
            return
        }
        let url = URL(fileURLWithPath: path)
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            log("dump: destination failed")
            return
        }
        CGImageDestinationAddImage(dest, cg, nil)
        log("dump: \(path) \(cg.width)x\(cg.height) ok=\(CGImageDestinationFinalize(dest))")
    }


    func stop() async {
        let audioState = takeClientAudioState()
        // 生命周期顺序：先停采集并在采样队列上同步等待在途回调退出，再拆
        // hybrid/gpu-raw/VT 资源。旧顺序先释放 differ/基线再停采集，停采集
        // 期间的迟到回调仍会进入 handleHybridFrame/handleGpuRawFrame，访问
        // 已复位的基线或重建 differ。
        let activeStream = markCaptureStopping()
        if let activeStream {
            try? await activeStream.stopCapture()
        }
        drainCaptureCallbacks()
        if audioState.active {
            // The client may have closed its window without sending a pause
            // (crash, network loss, or a race with the explicit command). Do
            // not unmute a Mac whose music is still playing.
            log("audio: client ended with audio active; pausing media before unmute")
            await MainActor.run { performRemoteAction(.pauseMedia) }
            // MediaRemote accepting the command is not the same as the player
            // being stopped. Keep the device muted until Now Playing reports
            // paused; unmuting on the same tick leaks a short burst.
            if audioState.mute != nil || localMute != nil {
                let confirmed = await waitForMediaPause()
                if confirmed {
                    log("audio: Now Playing confirmed paused; restoring output")
                } else {
                    log("audio: pause not confirmed; holding output mute a little longer")
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
            }
        }
        localMute?.stop()
        localMute = nil
        audioState.mute?.stop()
        clipboard?.stop()
        clipboard = nil
        cursorTracker?.stop()
        cursorTracker = nil
        // T9: kill the refine timer and drop the retained frame first, so no
        // tick can start a new refine while capture is being torn down.
        // (Swift's CF bridging releases the strong references automatically.)
        let hybrid = takeHybridTeardownState()
        hybrid.timer?.cancel()
        // gpu-raw（T4）：释放 differ 与 4 槽环形 MTLBuffer 引用（锁外释放）。
        _ = takeGpuRawTeardownState()
        // auto-hybrid-prores：释放差分管线与基线状态（锁外释放）。
        _ = takeAutoHybridTeardownState()
        if let session {
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(session)
        }
        stream = nil
        session = nil
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
        if let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
    }

    /// stop() 入口：置采集停止标志并返回待停的 stream（锁内取用，避开
    /// Swift 6 对 async 体内直接加锁的限制）。
    private func markCaptureStopping() -> SCStream? {
        lock.lock()
        stoppingCapture = true
        closed = true
        lock.unlock()
        return stream
    }

    /// 在采样队列上做同步屏障：SCK 停止后可能仍有已入队回调，必须等它们
    /// 全部返回到达屏障点，随后的资源释放才安全。
    private func drainCaptureCallbacks() {
        captureQueue?.sync {}
        audioQueue?.sync {}
        captureQueue = nil
        audioQueue = nil
    }

    // MARK: SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        lock.lock()
        let stopping = stoppingCapture
        lock.unlock()
        if stopping { return }
        if type == .audio {
            if audioEnabled, CMSampleBufferIsValid(sampleBuffer) { handleAudio(sampleBuffer) }
            return
        }
        guard type == .screen, CMSampleBufferIsValid(sampleBuffer),
              let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        captured += 1
        feedTimes[Int64(pts.value)] = FeedStamp(host: now, wall: Int64(Date().timeIntervalSince1970 * 1_000_000))
        // Bound the map even if a frame never reaches the encoder callback: at
        // 60 fps an unbounded one is a slow leak for a session left open all day.
        if feedTimes.count > 600, let oldest = feedTimes.keys.min() {
            feedTimes.removeValue(forKey: oldest)
        }
        let shouldDump = dumpPath != nil && !dumped && captured == 30
        if shouldDump { dumped = true }
        // gpu-raw: the periodic stats line rides the ProRes encode callback
        // (`encoded % 120`), which a quiet gpu-raw session barely reaches —
        // `encoded` only counts anchor/fallback frames. Pump it off the
        // capture cadence too, or the rawTiles counters stay invisible
        // until session end (observed 2026-12-15 dual-machine run).
        let shouldReport = (codec.usesGpuRawTiles
            || codec.usesGpuDiffTiles
            || (codec.usesTiles && dirtyState.mode == .tiles)) && captured % 240 == 0
        lock.unlock()
        if shouldDump { dumpFrame(pb) }
        if shouldReport { reportLine() }

        // gpu-raw: GPU diff against the acknowledged baseline decides raw
        // tiles vs ProRes fallback (Server+GpuRaw.swift). Hybrid sessions
        // branch per frame via the dirty-area state machine. hevc/prores422
        // sessions reach neither branch, so their capture path is
        // byte-identical to before.
        if codec.usesGpuRawTiles {
            handleGpuRawFrame(pb: pb, pts: pts)
            return
        }
        if codec.usesGpuDiffTiles {
            handleAutoHybridProResFrame(pb: pb, pts: pts)
            return
        }
        if codec.usesTiles {
            handleHybridFrame(sampleBuffer, pb: pb, pts: pts)
            return
        }
        encodeWithVideoToolbox(pb: pb, pts: pts)
    }

    /// Shared capture-callback tail: admit the frame into the encoder's
    /// concurrency budget and submit it to VideoToolbox (forcing a keyframe
    /// when one is pending — client IDR requests and congestion recovery).
    /// Extracted verbatim from the pre-T9 callback so both the hevc/prores
    /// path and the hybrid video sub-mode share exactly the same semantics.
    ///
    /// T5(P1)：返回本帧**是否真正投递进了 VideoToolbox**（仅
    /// `VTCompressionSessionEncodeFrame == noErr` 为 true）。gpu-raw 的锚定/
    /// 回退路径拿它做基线门禁：inFlight 拥塞、session 缺席或 VT 报错都意味着
    /// 本帧从未到达客户端，基线绝不能指向它，否则静态画面会永久卡在丢帧
    /// 前的旧内容。既有调用方全部忽略返回值（@discardableResult 保零告警）。
    @discardableResult
    func encodeWithVideoToolbox(pb: CVPixelBuffer, pts: CMTime) -> Bool {
        if inFlight.wait(timeout: .now()) == .timedOut {
            lock.lock(); dropped += 1; feedTimes.removeValue(forKey: Int64(pts.value)); lock.unlock()
            return false
        }
        guard let session else {
            // T1: the timed-out wait above still took a permit; without this
            // signal the encoder's concurrency budget shrinks by one for every
            // frame arriving after stop() cleared the session, until capture
            // effectively stops delivering.
            inFlight.signal()
            lock.lock(); feedTimes.removeValue(forKey: Int64(pts.value)); lock.unlock()
            return false
        }
        // NSLock is not reentrant: takeKeyframeRequest does its own locking.
        let force = takeKeyframeRequest()
        let props: CFDictionary? = force
            ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
            : nil
        let st = VTCompressionSessionEncodeFrame(
            session, imageBuffer: pb,
            presentationTimeStamp: pts, duration: CMTime(value: 1, timescale: 60),
            frameProperties: props, sourceFrameRefcon: nil, infoFlagsOut: nil
        )
        if st != noErr {
            inFlight.signal()
            lock.lock(); dropped += 1; feedTimes.removeValue(forKey: Int64(pts.value)); lock.unlock()
            return false
        }
        return true
    }

}
