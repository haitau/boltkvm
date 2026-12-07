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
    /// Capture (streaming) size. `reconfigureCapture` (T5) updates these
    /// mid-session when the picture shape changes without a reconnect.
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
    private var clipboard: ClipboardSync?
    /// T7: hardware cursor shape tracker (30 Hz seed poll, packet per shape
    /// change). Started with the session, stopped on teardown.
    private var cursorTracker: ServerCursorTracker?
    private var localMute: AudioOutputMute?
    /// Mute requested by the controller for this session after it actually
    /// selected audio. Kept separate from the explicit `--local-mute` opt-in so
    /// stop() restores whichever one is active.
    private var clientAudioMute: AudioOutputMute?
    /// True between `muteLocalOutput` and `unmuteLocalOutput`/session end,
    /// even when muting the device failed. The cleanup path uses it to pause
    /// the Now Playing app before restoring the controlled Mac's output.
    private var clientAudioActive = false
    private var clientAudioEnding = false
    private var clientAudioMuteLock = NSLock()
    private var dumped = false

    private let audioFormat: AudioWireFormat
    private var audioTarget: AVAudioFormat {
        AVAudioFormat(commonFormat: audioFormat == .int16 ? .pcmFormatInt16 : .pcmFormatInt32,
                      sampleRate: 48_000, channels: 2, interleaved: true)!
    }
    private var audioConverter: AVAudioConverter?
    private var audioSourceFormat: AVAudioFormat?
    private var audioPackets = 0
    private var audioBytes = 0
    private var audioLoggedSource = false
    private var audioConversionErrorLogged = false

    private var stream: SCStream?
    private var session: VTCompressionSession?
    /// The display `start()` chose, kept so `reconfigureCapture` can re-read
    /// the bounds after a display mode flip and injected input keeps landing
    /// on the right spot.
    private var captureDisplayID: CGDirectDisplayID?
    private let sendQueue = DispatchQueue(label: "boltkvm.send")
    /// Frames allowed to sit between encoder output and the socket. Above this
    /// the newest frame is dropped: a slow client must cost quality, not memory
    /// (a stalled client used to queue ~190 MB/s until the process died).
    private let sendCap = 4
    private let sendByteCap = 8 << 20
    private var queuedBytes = 0
    private var forceKeyframe = false
    private let lock = NSLock()

    private var inFlight: DispatchSemaphore
    private struct FeedStamp { let host: UInt64; let wall: Int64 }
    private var feedTimes: [Int64: FeedStamp] = [:]

    private var captured = 0
    private var encoded = 0
    private var sent = 0
    private var dropped = 0
    private var bytes = 0
    private var keyframes = 0
    private var latencySum: Double = 0
    private var latencyCount = 0
    private var pending = 0
    private var formatKey: String?
    private var closed = false
    private var displayBounds = CGRect.zero
    private var inputCount = 0
    /// Where the last injected event went; releases on disconnect use it.
    private var lastMousePoint: CGPoint?
    /// Modifier bits the remote is currently holding, as far as our injections
    /// are concerned (updated from the client's own event flags).
    private var injectedFlags: UInt64 = 0
    private var keyCount = 0
    private var scrollCount = 0
    private var heartbeatTimer: DispatchSourceTimer?
    private var activity: NSObjectProtocol?
    private let lockState = NSLock()
    private var disconnectedFlag = false
    private var startTime = DispatchTime.now().uptimeNanoseconds

    // MARK: T9 hybrid 4:4:4 (dirty-rect tiles + HEVC Low-Latency)
    //
    // Only used when `codec == .hybrid444` — every hevc/prores422 session
    // keeps its pre-T9 code path untouched.

    /// Adaptive dual-mode state machine (T8-calibrated: enter tiles < 15%
    /// sustained 0.5 s, exit immediately > 30%, lossless refine after 200 ms
    /// of quiet following lossy output). Env-tunable via
    /// BOLTKVM_DIRTYRECT_ENTER_PCT / _EXIT_PCT / _HOLD_MS / _REFINE_MS.
    private var dirtyState = DirtyAreaModeStateMachine()
    /// Persistent scratch for the tile encoder (packs dirty rows before LZ4).
    /// Owned by the capture queue's tile path; the Lossless Refine encodes on
    /// its own queue and must not race this scratch, so it carries a second
    /// instance (`refineEncoder`).
    private let dirtyEncoder = DirtyRectEncoder()
    /// Scratch for the refine path (refine timer queue only).
    private let refineEncoder = DirtyRectEncoder()
    /// Counters for the tile path; `bytes`/`sent` deliberately include tile
    /// traffic so the mbps figure stays honest, tiles get their own lines.
    private var tilesSent = 0
    private var tilesDropped = 0
    private var tilesBytes = 0
    /// Latest captured frame, retained so the Lossless Refine can re-read its
    /// pixels ~200 ms later (capture delivers nothing while the picture is
    /// static). Hybrid sessions pin exactly one extra buffer of SCK's pool.
    private var lastPixelBuffer: CVPixelBuffer?
    /// Increments per captured frame; the refine send re-checks it so a frame
    /// that landed while the refine was being encoded cannot be regressed by
    /// older tile bytes going out after it.
    private var frameGeneration: UInt64 = 0
    /// True while a Lossless Refine is being encoded/sent; capture frames
    /// cancel it (stale content must never follow fresh content).
    private var refineInFlight = false
    private var refineTimer: DispatchSourceTimer?
    private var refineTimerQueue: DispatchQueue?

    /// A single tileFrame payload must fit the wire cap; the Lossless Refine
    /// chunker keeps payloads below this (TCPConnection.maxPayload is 16 MB).
    static let maxTileChunkBytes = 8 << 20

    /// How the stream is coloured. `.wide` asks ScreenCaptureKit for Display P3
    /// in 10-bit 4:2:2 and tags the ProRes bitstream accordingly; `.standard`
    /// keeps the 8-bit BT.709 path every previous build used. Reconfigured
    /// mid-session by `reconfigureCapture` (T5) together with the size.
    private(set) var colorMode: ColorMode

    /// Runs when the controller deliberately ends the session and asks this Mac
    /// to lock (A-6). Production default is `lockScreenImmediate`; tests inject
    /// a counting closure. Failure to lock must not tear the session down.
    let lockScreen: () -> Void

    /// T5: mid-session `.config` requests. The CLI installs this only when the
    /// operator opted into experimental hot switching (BOLTKVM_VD_HOT_SWITCH=1,
    /// see docs/reports/2026-12-07-vd-modeswitch-panic.md). Given a client's
    /// new resolution/quality/colour wish it flips the display mode in place
    /// (main thread) and returns the new streaming size, or nil when the
    /// request cannot be honoured without a display rebuild — those stay
    /// reconnect-only, because tearing the display down mid-session would kill
    /// the capture stream this method exists to keep alive. Without the flag
    /// the handler is nil and mid-session config frames are ignored, exactly
    /// as before T5.
    var sessionConfigHandler: ((SessionConfig) async -> (width: Int, height: Int, color: ColorMode)?)?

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
        if codec == .hybrid444 {
            self.colorMode = .standard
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
        // HEVC needs ~4 frames in flight to sustain 60fps (its encoder
        // pipeline is ~20ms). ProRes is ~9ms, so two are enough and keep the
        // queue shorter. T9 hybrid: the video sub-mode is HEVC Low-Latency
        // with exactly 1 frame in flight (lead ruling) — EnableLowLatencyRate
        // Control keeps its pipeline at depth 1, so one permit matches it.
        self.inFlight = DispatchSemaphore(value: codec == .prores422 ? 2 : (codec == .hybrid444 ? 1 : 4))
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
        let vtCodec: CMVideoCodecType = codec == .prores422 ? kCMVideoCodecType_AppleProRes422 : kCMVideoCodecType_HEVC
        // ProRes hardware engines exist only on the Pro/Max/Ultra tier (M1 Pro
        // and later Pro-class chips); HEVC hardware exists on every Apple
        // Silicon Mac. Passing only the Enable hint used to let a base M1/M2/M3
        // fall back to the *software* ProRes encoder silently — it cannot hold
        // 6K60 and the symptom was "mystery lag". Probe with hardware required
        // first: success is a confirmed hardware encoder, failure gets an
        // explicit log line and a client notice before retrying with the hint.
        let codecName = codec == .prores422 ? "ProRes 422" : "HEVC"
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
        captureDisplayID = display.displayID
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
        config.pixelFormat = codec == .hybrid444
            ? kCVPixelFormatType_32BGRA
            : (colorMode == .wide
                ? kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
                : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        if colorMode == .wide {
            config.colorSpaceName = CGColorSpace.displayP3
        }
        if codec == .hybrid444 {
            let p = dirtyState.params
            log("codec: hybrid 4:4:4 (lossless dirty-rect tiles + HEVC low-latency; standard 8-bit BGRA); enter <\(String(format: "%.0f", p.enterThreshold * 100))%% hold \(p.enterHoldNanos / 1_000_000)ms, exit >\(String(format: "%.0f", p.exitThreshold * 100))%%, refine quiet \(p.refineQuietNanos / 1_000_000)ms")
        }
        log("colour: \(codec == .hybrid444 ? "hybrid BGRA 8-bit" : colorMode == .wide ? "wide gamut (Display P3, 10-bit 4:2:2)" : "standard (BT.709, 8-bit 4:2:0)")")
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
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: DispatchQueue(label: "boltkvm.capture", qos: .userInteractive))
        if audioEnabled {
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: DispatchQueue(label: "boltkvm.audio", qos: .userInteractive))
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
        // T10: the tracker still speaks to a TCPConnection; on a QUIC session
        // it degrades the same way clipboard does above.
        if let tcp = connection.tcpConnection {
            let tracker = ServerCursorTracker(connection: tcp)
            tracker.start()
            cursorTracker = tracker
            log("cursor: \(CGSCursorSupport.describe())")
        } else {
            log("cursor: 光标形状同步暂不支持 QUIC 传输；远程端使用渲染内建光标")
        }
        // T9: capture goes quiet when the picture is static, so the Lossless
        // Refine (200 ms quiet after lossy output) needs its own clock.
        if codec == .hybrid444 {
            startRefineTimer()
        }
    }

    // MARK: T9 hybrid frame path

    /// 50 ms tick: send a full-frame Lossless Refine once the picture has
    /// been quiet long enough after lossy (HEVC) output. Encoding runs off
    /// the capture queue; the send re-checks the frame generation so a frame
    /// that arrived meanwhile cannot be regressed by stale tile bytes.
    private func startRefineTimer() {
        let q = DispatchQueue(label: "boltkvm.refine", qos: .utility)
        refineTimerQueue = q
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 0.2, repeating: 0.05)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            self.pumpLosslessRefine()
        }
        t.resume()
        refineTimer = t
    }

    private func pumpLosslessRefine() {
        guard !isDisconnected else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        guard !closed,
              !refineInFlight,
              DirtyRectPathGuard.tileEmissionAllowed(negotiatedCodec: codec),
              dirtyState.refineDue(nowNanos: now),
              let pb = lastPixelBuffer else {
            lock.unlock()
            return
        }
        refineInFlight = true
        let generation = frameGeneration
        lock.unlock()

        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            // Full-frame refresh, split into bands: bounded scratch memory and
            // chunked payloads (one rect is never split across payloads).
            let bands = DirtyRectMerger.fullFrameBands(width: self.captureWidth, height: self.captureHeight)
            let payloads = self.refineEncoder.encode(pixelBuffer: pb, rects: bands,
                                                     mergeRects: false,
                                                     maxChunkBytes: Self.maxTileChunkBytes)
            var chunks: [(payload: Data, bytes: Int)] = []
            if let payloads, !payloads.isEmpty {
                for p in payloads where p.count <= Self.maxTileChunkBytes + TileFrameLayout.rectCountBytes {
                    chunks.append((p, p.count))
                }
            }
            self.lock.lock()
            // A capture frame since the decision means fresher content is on
            // its way; sending the older pixels now would visibly regress it.
            let stale = self.frameGeneration != generation
            if stale || chunks.isEmpty || self.closed {
                self.refineInFlight = false
                self.lock.unlock()
                if chunks.isEmpty && !stale {
                    self.lock.lock(); self.tilesDropped += 1; self.lock.unlock()
                    log("refine: encode failed; retrying on the next quiet tick")
                }
                return
            }
            self.lock.unlock()
            self.sendTileChunks(chunks, ptsMicros: Int64(Date().timeIntervalSince1970 * 1_000_000))
            self.lock.lock()
            self.refineInFlight = false
            self.dirtyState.noteRefineSent()
            self.lock.unlock()
            log("refine: full-frame lossless refresh sent (\(chunks.count) tile packets)")
        }
    }

    /// Sends pre-encoded tileFrame payloads through the shared send queue with
    /// the same closed/queue-byte guards the frame path uses. Callers must
    /// NOT hold `lock` (the queue admission below takes it).
    private func sendTileChunks(_ chunks: [(payload: Data, bytes: Int)], ptsMicros: Int64) {
        for chunk in chunks {
            let length = chunk.payload.count
            lock.lock()
            if closed {
                tilesDropped += 1
                lock.unlock()
                return
            }
            if queuedBytes + length > sendByteCap {
                tilesDropped += 1
                lock.unlock()
                continue
            }
            queuedBytes += length
            lock.unlock()
            let header = PacketHeader(type: .tileFrame, flags: 0, ptsMicros: ptsMicros,
                                      payloadLength: UInt32(length))
            sendQueue.async { [weak self] in
                guard let self else { return }
                do {
                    try self.connection.send(header: header, payload: chunk.payload)
                    self.lock.lock()
                    self.sent += 1
                    self.tilesSent += 1
                    self.tilesBytes += length
                    self.bytes += length
                    self.queuedBytes -= length
                    self.lock.unlock()
                } catch {
                    self.lock.lock()
                    self.queuedBytes -= length
                    self.closed = true
                    self.lock.unlock()
                    self.signalDisconnect()
                }
            }
        }
    }

    // MARK: mid-session reconfigure (T5)

    /// Blocking bridge so the synchronous read loop can drive the async
    /// reconfigure without restructuring the loop (the loop stays the single
    /// owner of input injection ordering). Blocks for the switch duration
    /// (~0.1 s quality-only, ~0.5 s with a display mode flip); heartbeat and
    /// frame sends continue on the send queue, so the connection stays alive.
    private func handleSessionConfigSync(_ payload: Data) {
        guard let cfg = SessionConfig.decode(payload) else { return }
        let done = DispatchSemaphore(value: 0)
        Task { [weak self] in
            await self?.handleSessionConfig(cfg)
            done.signal()
        }
        done.wait()
    }

    private func handleSessionConfig(_ cfg: SessionConfig) async {
        guard let handler = sessionConfigHandler else { return }
        guard cfg.width > 0, cfg.height > 0 else { return }
        guard let next = await handler(cfg) else {
            log("config: \(cfg.width)x\(cfg.height) cannot be applied mid-session; asking the client to reconnect")
            sendNotice("分辨率/画质变更需要主控端重连后生效（该档位不支持热切）。(reconnect needed for this resolution)")
            return
        }
        guard !isDisconnected else { return }
        do {
            try await reconfigureCapture(width: next.width, height: next.height, colorMode: next.color)
        } catch {
            log("config: reconfigure to \(next.width)x\(next.height) failed: \(error); session continues at \(captureWidth)x\(captureHeight)")
            sendNotice("分辨率切换失败，保持当前画质继续推流。(resolution switch failed, stream continues)")
        }
    }

    /// T5: hot-switch the capture pipeline to a new size and/or colour mode
    /// without dropping the connection. The display-side mode flip is the
    /// experimental part (env-gated upstream); this method itself only
    /// retargets capture + encoder, which is also what a quality/colour-only
    /// mid-session change needs. Order of operations is what makes this
    /// safe:
    /// 1. flush + retire the old VTCompressionSession — CompleteFrames returns
    ///    only after every in-flight output callback has run, so afterwards no
    ///    frame of the old shape can be enqueued;
    /// 2. publish the new captureWidth/Height/colorMode and clear formatKey —
    ///    onEncoded builds `format` packets from these under the same lock, and
    ///    the cleared key makes the next encoded frame carry a fresh format
    ///    packet (new SPS/PPS + new size) before its frame, which is what the
    ///    client's SessionPump reconfigures the decoder on;
    /// 3. SCStream.updateConfiguration retargets capture geometry (same
    ///    display, same content filter);
    /// 4. a fresh VTCompressionSession at the new size takes over.
    /// Frames arriving between 1 and 4 are dropped (a few frames, tens of
    /// milliseconds) rather than encoded at a stale size. The TCP session,
    /// heartbeat and input forwarding never stop.
    func reconfigureCapture(width newWidth: Int, height newHeight: Int,
                            colorMode newColorMode: ColorMode) async throws {
        guard !isDisconnected else { return }
        let even = evenVideoSize(width: newWidth, height: newHeight)
        guard even.width != captureWidth || even.height != captureHeight || newColorMode != colorMode else {
            log("config: \(newWidth)x\(newHeight) matches the current stream; nothing to reconfigure")
            return
        }
        guard let stream else {
            throw NSError(domain: "boltkvm", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "no capture stream to reconfigure"])
        }

        let oldSession = takeEncoderSession()
        if let oldSession {
            VTCompressionSessionCompleteFrames(oldSession, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(oldSession)
        }

        let gone = publishStreamShape(width: even.width, height: even.height, colorMode: newColorMode)
        guard !gone else { return }

        let config = makeStreamConfiguration(width: even.width, height: even.height)
        try await stream.updateConfiguration(config)

        let created = makeEncoderSession(width: even.width, height: even.height)
        guard let newSession = created.session else {
            throw NSError(domain: "boltkvm", code: Int(created.status),
                          userInfo: [NSLocalizedDescriptionKey: "VTCompressionSessionCreate \(created.status) during reconfigure"])
        }
        applyEncoderProperties(newSession)

        installEncoderSession(newSession)
        if let id = captureDisplayID {
            displayBounds = CGDisplayBounds(id)
        }
        log("capture reconfigured: \(captureWidth)x\(captureHeight) \(colorMode == .wide ? "wide gamut" : "standard") (encoder \(created.hardware ? "hardware" : "software")); next frame carries the new format")
    }

    // NSLock is not usable from async contexts (Swift 6 flags it as an error);
    // the reconfigure steps below take the state out under synchronous helpers
    // exactly like stop() does with takeClientAudioState().

    /// Takes the live encoder session out (the caller flushes and invalidates
    /// it). After this returns, no frame of the old shape can be enqueued.
    private func takeEncoderSession() -> VTCompressionSession? {
        lock.lock()
        defer { lock.unlock() }
        let old = session
        session = nil
        return old
    }

    /// Publishes the new stream shape and clears the format key so the next
    /// encoded frame carries a fresh `format` packet. Returns whether the
    /// session already closed underneath us.
    private func publishStreamShape(width: Int, height: Int, colorMode newColorMode: ColorMode) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        captureWidth = width
        captureHeight = height
        colorMode = newColorMode
        formatKey = nil
        return closed
    }

    private func installEncoderSession(_ newSession: VTCompressionSession) {
        lock.lock()
        defer { lock.unlock() }
        session = newSession
    }

    /// Same SCStreamConfiguration fields start() uses; T5 keeps a copy so the
    /// startup path stays untouched while mid-session switches get the exact
    /// same pixel format / colour space / cursor / audio decisions.
    private func makeStreamConfiguration(width: Int, height: Int) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.pixelFormat = codec == .hybrid444
            ? kCVPixelFormatType_32BGRA
            : (colorMode == .wide
                ? kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
                : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        if colorMode == .wide {
            config.colorSpaceName = CGColorSpace.displayP3
        }
        config.minimumFrameInterval = CMTime(value: 0, timescale: 1)
        config.queueDepth = 8
        config.showsCursor = false
        config.capturesAudio = audioEnabled
        if audioEnabled {
            config.sampleRate = 48_000
            config.channelCount = 2
            config.excludesCurrentProcessAudio = true
        }
        return config
    }

    /// Same encoder creation and probing order as start(): hardware-required
    /// first, hint-only fallback second. Unlike start() there is no client
    /// notice for the software fallback — an encoder that was hardware at
    /// session start stays hardware here, and the log carries the diagnosis.
    private func makeEncoderSession(width: Int, height: Int) -> (status: OSStatus, session: VTCompressionSession?, hardware: Bool) {
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let vtCodec: CMVideoCodecType = codec == .prores422 ? kCMVideoCodecType_AppleProRes422 : kCMVideoCodecType_HEVC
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
                width: Int32(width),
                height: Int32(height),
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
        if probe.status == noErr, let session = probe.session {
            return (noErr, session, true)
        }
        log("reconfigure: no hardware encoder probe hit (\(probe.status)); retrying with the hint")
        let fallback = createSession(requireHardware: false)
        return (fallback.status, fallback.session, false)
    }

    /// Encoder properties — the exact set start() applies (T4's measured
    /// no-reordering HEVC at 60 fps, P3 tagging for wide colour).
    private func applyEncoderProperties(_ target: VTCompressionSession) {
        var props: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_ExpectedFrameRate: 60,
        ]
        if colorMode == .wide {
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
        for (k, v) in props {
            let rst = VTSessionSetProperty(target, key: k, value: v as CFTypeRef)
            if rst != noErr { log("encoder property \(k) -> \(rst)") }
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

    private func startHeartbeat() {
        let t = DispatchSource.makeTimerSource(queue: sendQueue)
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock(); let gone = self.closed; self.lock.unlock()
            if gone { return }
            do {
                try self.connection.send(packet(type: .heartbeat, ptsMicros: Int64(Date().timeIntervalSince1970 * 1_000_000), payload: Data()))
            } catch {
                self.signalDisconnect()
            }
        }
        t.resume()
        heartbeatTimer = t
    }

    /// ScreenCaptureKit's first enumeration after a fresh virtual display can
    /// simply never call back: the client then sits at "connecting" forever and
    /// only a helper restart helps. Race it against a timeout so a stuck call
    /// becomes a retry instead of a hung session.
    private func shareableContentWithTimeout(seconds: Double = 5) async throws -> SCShareableContent {
        try await withThrowingTaskGroup(of: SCShareableContent.self) { group in
            group.addTask {
                try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw NSError(domain: "boltkvm", code: 7,
                              userInfo: [NSLocalizedDescriptionKey: "shareable content timed out after \(Int(seconds))s"])
            }
            guard let first = try await group.next() else {
                throw NSError(domain: "boltkvm", code: 7,
                              userInfo: [NSLocalizedDescriptionKey: "shareable content produced nothing"])
            }
            group.cancelAll()
            return first
        }
    }

    private func startClockResponder() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            while true {
                do {
                    let (h, payload) = try self.connection.recvFrame()
                    if h.type == .timeSync {
                        let t1 = h.ptsMicros
                        let t2 = Int64(Date().timeIntervalSince1970 * 1_000_000)
                        var echo = Data()
                        echo.appendInt64BE(t1)
                        try self.connection.send(packet(type: .timeSync, ptsMicros: t2, payload: echo))
                        _ = payload
                    } else if h.type == .input {
                        if let ev = InputEvent.decode(payload) {
                            self.inject(ev)
                        }
                    } else if h.type == .command {
                        self.handleCommand(payload)
                    } else if h.type == .config {
                        // T5: a config frame after the session started is a
                        // mid-session resolution/quality/colour request. Old
                        // behaviour ignored it; with a handler installed it
                        // hot-switches capture without dropping the socket.
                        self.handleSessionConfigSync(payload)
                    } else if h.type == .clipboard {
                        self.clipboard?.handleClipboard(payload)
                    } else if h.type == .clipboardRequest {
                        // T11 懒拉取请求（promise request 帧）。
                        self.clipboard?.handleClipboard(payload)
                    } else if h.type == .fileTransfer {
                        self.clipboard?.handleFile(payload)
                    } else if h.type == .capability {
                        // T11 能力通告：对端声明支持懒拉取。旧对端不发送。
                        self.clipboard?.handleCapability(payload)
                    }
                } catch {
                    // A connection closed by the write side (send timeout,
                    // client quit) surfaces here as EBADF/ECONNRESET; that is
                    // an ordinary disconnect, not something worth a log line.
                    if let e = error as? POSIXError,
                       e.code == .EBADF || e.code == .ECONNRESET || e.code == .ENOTCONN || e.code == .EPIPE {
                        log("session: client disconnected")
                    } else {
                        log("session: read loop ended: \(error)")
                    }
                    self.signalDisconnect()
                    break
                }
            }
        }
    }

    /// `.command` dispatch: the first payload byte is a `RemoteAction`. Kept
    /// internal (not folded into the read loop) so the regression tests can
    /// drive it directly with injected closures; an unknown byte from a newer
    /// client is ignored, which is what keeps old servers alive across
    /// versions. A-6: `.lockScreen` runs the injected closure — a deliberate
    /// disconnect of the controller locks this Mac; the generic actions stay on
    /// the synthetic-event path.
    func handleCommand(_ payload: Data) {
        guard let raw = payload.first, let action = RemoteAction(rawValue: raw) else { return }
        switch action {
        case .muteLocalOutput:
            setClientAudioActive(true)
        case .unmuteLocalOutput:
            setClientAudioActive(false)
        case .lockScreen:
            lockScreen()
        case .requestKeyframe:
            // Client-side HEVC drop (decode queue full / decode failure):
            // re-anchor the stream with a forced keyframe on the next captured
            // frame. Harmless for ProRes (every frame is an I-frame) and never
            // sent by ProRes clients.
            log("encoder: keyframe requested by client")
            lock.lock()
            forceKeyframe = true
            lock.unlock()
        default:
            performRemote(action)
        }
    }

    /// Consumes a pending keyframe request (client IDR request or the encode
    /// path's congestion recovery). True exactly once per request, so tests can
    /// drive `.requestKeyframe` without touching the VT callback.
    func takeKeyframeRequest() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let wasSet = forceKeyframe
        forceKeyframe = false
        return wasSet
    }

    /// Re-checks the input-injection permission every 60 s for the lifetime of
    /// the session. The startup preflight (2026-11-02 mini incident) only speaks
    /// once, into a log nobody watches: a TCC reset at runtime silently killed
    /// every click and keystroke while video kept flowing. On a healthy → broken
    /// (or broken → healthy) transition the server now tells the client over the
    /// `.notice` channel, which the GUI surfaces in its status line.
    private func startPermissionMonitor() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            var lastOK = CGPreflightPostEventAccess()
            while !self.isDisconnected {
                Thread.sleep(forTimeInterval: 60)
                if self.isDisconnected { break }
                let ok = CGPreflightPostEventAccess()
                guard ok != lastOK else { continue }
                lastOK = ok
                if ok {
                    log("permission monitor: input injection available again")
                    self.sendNotice("被控端输入注入权限已恢复（input injection restored）。")
                } else {
                    log("permission monitor: input injection permission lost at runtime; clicks/keys will not reach the remote")
                    self.onPermissionWarning?("input injection permission lost at runtime; clicks/keys will not reach the remote")
                    self.sendNotice("被控端输入注入权限失效：点击/按键无法控制被控端。请在被控端「系统设置 → 隐私与安全性 → 辅助功能」重新允许 BoltKVM，然后重启被控端的 BoltKVM。(input injection disabled)")
                }
            }
        }
    }

    /// Best-effort server → client text notice. Send failures (a closing
    /// connection) are the teardown itself and are ignored.
    private func sendNotice(_ text: String) {
        do {
            try connection.send(packet(type: .notice, payload: Data(text.utf8)))
        } catch {
            log("notice send failed: \(error)")
        }
    }

    var isDisconnected: Bool {
        lockState.lock(); let v = disconnectedFlag; lockState.unlock(); return v
    }

    private func signalDisconnect() {
        lockState.lock()
        let first = !disconnectedFlag
        disconnectedFlag = true
        lockState.unlock()
        if first {
            log("session: client disconnected")
            releaseInjectedInput()
        }
    }

    /// A client that goes away mid-chord leaves the remote with the key or
    /// button still down (clicks then behave as drags, and a stuck ⌃ turns the
    /// next click into a right click). Release everything we may have posted.
    private func releaseInjectedInput() {
        injectLock.lock()
        defer { injectLock.unlock() }
        let point = lastMousePoint ?? CGPoint(x: displayBounds.midX, y: displayBounds.midY)
        // Release the keys we actually pressed (either hand), not just the left
        // ones: a right ⌘ held at disconnect would stay down otherwise.
        var keys = heldModifiers
        keys.formUnion(pressedKeys)
        if keys.isEmpty { keys = Set<CGKeyCode>([55, 56, 58, 59]) }
        for code in keys {
            guard let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) else { continue }
            e.flags = []
            e.post(tap: .cghidEventTap)
        }
        heldModifiers.removeAll()
        pressedKeys.removeAll()
        injectedFlags = 0
        let ups: [(CGEventType, CGMouseButton)] = [
            (.leftMouseUp, .left), (.rightMouseUp, .right), (.otherMouseUp, .center),
        ]
        for (type, button) in ups {
            CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: button)?
                .post(tap: .cghidEventTap)
        }
    }

    /// System-UI actions: post the shortcut into the HID stream (no TCC needed).
    private func performRemote(_ action: RemoteAction) {
        log("command: \(action)")
        DispatchQueue.main.async {
            performRemoteAction(action)
        }
    }

    /// Modifier key codes and their bit in the flags word (both sides of the
    /// keyboard: left control and right control set the same bit).
    private static let modifierKeys: [(key: CGKeyCode, bit: UInt64)] = [
        (55, 0x100000), (54, 0x100000),  // command
        (56, 0x020000), (60, 0x020000),  // shift
        (58, 0x080000), (61, 0x080000),  // option
        (59, 0x040000), (62, 0x040000),  // control
    ]

    /// One key per bit, used when the client reports a bit we are not holding.
    private static let canonicalModifiers: [(key: CGKeyCode, bit: UInt64)] = [
        (55, 0x100000), (56, 0x020000), (58, 0x080000), (59, 0x040000),
    ]

    /// Which modifier keys we actually pressed on the remote. Tracking the key
    /// (not just the bit) is what lets a right-hand ⌃ be released by its own
    /// key up instead of being mistaken for the left one.
    private var heldModifiers = Set<CGKeyCode>()
    /// Every non-modifier key we posted down and have not released. Without
    /// this, a held letter survives a disconnect and repeats forever.
    private var pressedKeys = Set<CGKeyCode>()
    /// `inject()` runs on the reader thread, `releaseInjectedInput()` can be
    /// called from the send queue when a write fails; without this a release
    /// can be followed by a late key-down and leave the remote stuck.
    private let injectLock = NSLock()

    private func modifierBit(of key: CGKeyCode) -> UInt64 {
        Self.modifierKeys.first { $0.key == key }?.bit ?? 0
    }

    private func postModifier(_ key: CGKeyCode, down: Bool, flags: UInt64) {
        guard let e = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down) else { return }
        e.flags = CGEventFlags(rawValue: flags)
        e.post(tap: .cghidEventTap)
    }

    /// Make the remote's held modifiers match the flags the client had when it
    /// sent this event. A plain left click must not arrive as a control-click
    /// (which macOS shows as a right click) just because a key-up went missing;
    /// the same sync makes ⌘-click and ⇧-click behave like they did locally.
    private func syncModifiers(to flags: UInt64) {
        let mask: UInt64 = 0x1F0000  // cmd/shift/caps/option/control
        let want = flags & mask
        for key in Array(heldModifiers) {
            let bit = modifierBit(of: key)
            if bit == 0 || want & bit == 0 {
                postModifier(key, down: false, flags: want)
                heldModifiers.remove(key)
            }
        }
        for (key, bit) in Self.canonicalModifiers where want & bit != 0 {
            if !heldModifiers.contains(where: { modifierBit(of: $0) == bit }) {
                postModifier(key, down: true, flags: want)
                heldModifiers.insert(key)
            }
        }
        injectedFlags = (injectedFlags & ~mask) | want
    }

    /// Record a modifier key we injected directly (flagsChanged/keyDown path).
    private func noteModifierKey(_ key: CGKeyCode, flags: UInt64) {
        let bit = modifierBit(of: key)
        guard bit != 0 else { return }
        if flags & bit != 0 { heldModifiers.insert(key) } else { heldModifiers.remove(key) }
    }

    private func inject(_ ev: InputEvent) {
        injectLock.lock()
        defer { injectLock.unlock() }
        // A late event after the disconnect release would leave the key down
        // with no later sweep to fix it.
        guard !isDisconnected else { return }
        let p = CGPoint(
            x: displayBounds.minX + ev.x * displayBounds.width,
            y: displayBounds.minY + ev.y * displayBounds.height
        )
        inputCount += 1
        lastMousePoint = p
        if ev.type == .keyDown || ev.type == .keyUp || ev.type == .flagsChanged { keyCount += 1 }
        if inputCount % 120 == 0 { log("input events=\(inputCount) keys=\(keyCount)") }

        switch ev.type {
        case .keyDown, .keyUp:
            syncModifiers(to: ev.flags)
            let code = CGKeyCode(ev.keyCode)
            guard let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: ev.type == .keyDown) else { return }
            e.flags = CGEventFlags(rawValue: ev.flags)
            if ev.isRepeat { e.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
            e.post(tap: .cghidEventTap)
            if ev.type == .keyDown { pressedKeys.insert(code) } else { pressedKeys.remove(code) }
        case .flagsChanged:
            guard let e = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(ev.keyCode), keyDown: true) else { return }
            e.type = .flagsChanged
            e.flags = CGEventFlags(rawValue: ev.flags)
            e.post(tap: .cghidEventTap)
            injectedFlags = ev.flags
            noteModifierKey(CGKeyCode(ev.keyCode), flags: ev.flags)
        case .mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDragged,
             .rightMouseDown, .rightMouseUp, .rightMouseDragged,
             .otherMouseDown, .otherMouseUp, .otherMouseDragged:
            let type: CGEventType
            let button: CGMouseButton
            switch ev.type {
            case .mouseMoved: type = .mouseMoved; button = .left
            case .leftMouseDown: type = .leftMouseDown; button = .left
            case .leftMouseUp: type = .leftMouseUp; button = .left
            case .leftMouseDragged: type = .leftMouseDragged; button = .left
            case .rightMouseDown: type = .rightMouseDown; button = .right
            case .rightMouseUp: type = .rightMouseUp; button = .right
            case .rightMouseDragged: type = .rightMouseDragged; button = .right
            case .otherMouseDown: type = .otherMouseDown; button = .center
            case .otherMouseUp: type = .otherMouseUp; button = .center
            case .otherMouseDragged: type = .otherMouseDragged; button = .center
            default: return
            }
            syncModifiers(to: ev.flags)
            guard let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: button) else { return }
            e.setIntegerValueField(.mouseEventButtonNumber, value: Int64(ev.button))
            e.flags = CGEventFlags(rawValue: ev.flags)
            if ev.type != .mouseMoved && ev.type != .leftMouseDragged && ev.type != .rightMouseDragged && ev.type != .otherMouseDragged {
                // A double-click is two down/up pairs; the second pair must carry
                // click state 2 or the remote app sees two single clicks.
                e.setIntegerValueField(.mouseEventClickState, value: Int64(max(1, ev.clickCount)))
            }
            e.post(tap: .cghidEventTap)
        case .scroll:
            scrollCount += 1
            if scrollCount <= 10 { log("scroll \(scrollCount) phase=\(ev.phase) momentum=\(ev.momentum) dx=\(ev.scrollX) dy=\(ev.scrollY)") }
            let dy = Int32(max(-1_000_000, min(1_000_000, ev.scrollY)))
            let dx = Int32(max(-1_000_000, min(1_000_000, ev.scrollX)))
            guard let e = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) else { return }
            e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            e.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(ev.phase))
            e.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(ev.momentum))
            e.post(tap: .cghidEventTap)
        }
    }

    /// Stop() is async; taking the state out under a synchronous helper keeps
    /// NSLock out of the async body (Swift 6 flags that as an error).
    private func takeClientAudioState() -> (active: Bool, mute: AudioOutputMute?) {
        clientAudioMuteLock.lock()
        defer { clientAudioMuteLock.unlock() }
        let state = (clientAudioActive, clientAudioMute)
        clientAudioActive = false
        clientAudioEnding = true
        clientAudioMute = nil
        return state
    }

    /// T9: hybrid teardown state (refine timer + retained frame), taken out
    /// synchronously for the same reason as takeClientAudioState. The caller
    /// releases the returned buffer outside every lock — an in-flight refine
    /// encode holds its own strong reference, so the buffer outlives it.
    private func takeHybridTeardownState() -> (timer: DispatchSourceTimer?, buffer: CVPixelBuffer?) {
        lock.lock()
        defer { lock.unlock() }
        let t = refineTimer
        refineTimer = nil
        refineTimerQueue = nil
        let pb = lastPixelBuffer
        lastPixelBuffer = nil
        dirtyState = DirtyAreaModeStateMachine()
        refineInFlight = false
        return (t, pb)
    }

    private func setClientAudioActive(_ active: Bool) {
        clientAudioMuteLock.lock()
        defer { clientAudioMuteLock.unlock() }
        guard !clientAudioEnding else {
            // A mute command already queued on the socket can be processed while
            // stop() is waiting for Now Playing to pause. Ignoring it prevents a
            // fresh mute after the state has been restored.
            log("audio: ignoring client audio command; session is ending")
            return
        }
        if active {
            clientAudioActive = true
            guard clientAudioMute == nil, localMute == nil else { return }
            let mute = AudioOutputMute()
            if mute.start() {
                clientAudioMute = mute
                log("audio: client selected audio; local output is muted")
            } else {
                log("audio: client selected audio, but local output could not be muted; remote audio continues")
            }
        } else {
            clientAudioActive = false
            if let mute = clientAudioMute {
                mute.stop()
                clientAudioMute = nil
                log("audio: client audio ended; restored controlled Mac output")
            }
        }
    }

    func stop() async {
        let audioState = takeClientAudioState()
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
        if let stream {
            try? await stream.stopCapture()
        }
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

    // MARK: SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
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
        lock.unlock()
        if shouldDump { dumpFrame(pb) }

        // T9: hybrid sessions branch per frame — the dirty-area state machine
        // picks the lossless tile path or the HEVC Low-Latency video path.
        // hevc/prores422 sessions never reach this branch, so their capture
        // path is byte-identical to pre-T9.
        if codec == .hybrid444 {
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
    private func encodeWithVideoToolbox(pb: CVPixelBuffer, pts: CMTime) {
        if inFlight.wait(timeout: .now()) == .timedOut {
            lock.lock(); dropped += 1; feedTimes.removeValue(forKey: Int64(pts.value)); lock.unlock()
            return
        }
        guard let session else {
            // T1: the timed-out wait above still took a permit; without this
            // signal the encoder's concurrency budget shrinks by one for every
            // frame arriving after stop() cleared the session, until capture
            // effectively stops delivering.
            inFlight.signal()
            lock.lock(); feedTimes.removeValue(forKey: Int64(pts.value)); lock.unlock()
            return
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
        }
    }

    /// T9 hybrid per-frame dispatch: read the dirty rects (macOS 27 sample
    /// attachments — T8 measured the SCStreamUpdateFrame* keys and that the
    /// coordinates are already capture-buffer pixels), run the adaptive
    /// state machine, then either send lossless tiles or hand the frame to
    /// HEVC Low-Latency.
    private func handleHybridFrame(_ sbuf: CMSampleBuffer, pb: CVPixelBuffer, pts: CMTime) {
        let now = DispatchTime.now().uptimeNanoseconds
        // Keep the latest frame alive for the Lossless Refine (capture goes
        // quiet when the picture is static; the refine re-reads these pixels
        // later). Swift's CF bridging retains `pb` on assignment and releases
        // the previous buffer, which may drop the pool's last reference — that
        // runs outside the critical section by construction (plain assignment).
        let previous = lastPixelBuffer
        lock.lock()
        lastPixelBuffer = pb
        frameGeneration += 1
        lock.unlock()
        _ = previous  // released here, outside the lock

        let rawRects = DirtyRectsAttachment.rects(
            fromSampleAttachments: CMSampleBufferGetSampleAttachmentsArray(sbuf, createIfNecessary: false) as? [[CFString: Any]])

        lock.lock()
        let bounds = DirtyRect(x: 0, y: 0, width: captureWidth, height: captureHeight)
        lock.unlock()
        let merged = DirtyRectMerger.merge(rawRects, bounds: bounds)
        lock.lock()
        let transition = dirtyState.observe(
            dirtyFraction: DirtyRectMerger.dirtyFraction(merged, bounds: bounds), nowNanos: now)
        let mode = dirtyState.mode
        lock.unlock()
        switch transition {
        case .enterTiles:
            log("hybrid: dirty area below threshold sustained \(dirtyState.params.enterHoldNanos / 1_000_000)ms; switching to lossless tiles")
        case .exitToVideo:
            log("hybrid: dirty area above exit threshold; back to HEVC low-latency (keyframe forced)")
            // The client's HEVC reference chain must re-anchor after a tile
            // stretch: the very first video-mode frame is an IDR.
            lock.lock(); forceKeyframe = true; lock.unlock()
        case .none:
            break
        }

        if mode == .tiles {
            sendDirtyRectTiles(rawRects: rawRects, merged: merged, pb: pb, pts: pts)
        } else {
            encodeWithVideoToolbox(pb: pb, pts: pts)
            // HEVC output is lossy; when the picture quiets down the refine
            // timer owes the client a lossless refresh.
            lock.lock()
            dirtyState.noteEncodedVideoFrame(nowNanos: DispatchTime.now().uptimeNanoseconds)
            lock.unlock()
        }
    }

    /// The tile sub-path of a hybrid session. Encodes the frame's merged
    /// dirty rects losslessly and ships them as tileFrame packets; a frame
    /// with no dirty rects sends nothing. Falls back to HEVC if the buffer is
    /// not BGRA8 (can only happen outside the pinned pipeline).
    private func sendDirtyRectTiles(rawRects: [DirtyRect], merged: [DirtyRect],
                                    pb: CVPixelBuffer, pts: CMTime) {
        // Wire-order guard: an HEVC frame encoded just before the state
        // machine settled on tiles may still be inside VideoToolbox. Drain it
        // so lossy pixels encoded BEFORE this tile frame cannot land on the
        // wire AFTER it (stale lossy content over fresh lossless content).
        // Capped at one low-latency encode; if it never surfaces, the next
        // exit keyframe/refine repairs.
        _ = inFlight.wait(timeout: .now() + 0.05)
        inFlight.signal()
        // Same latency bookkeeping as the frame path (feedTimes stamped at
        // capture; the entry is ours to consume — no VT output will look it
        // up). The capture wall stamp becomes the packet's ptsMicros so the
        // client's recv-latency metrics work for tiles too.
        var micros = Int64(Date().timeIntervalSince1970 * 1_000_000)
        lock.lock()
        if let feed = feedTimes.removeValue(forKey: Int64(pts.value)) {
            latencySum += Double(DispatchTime.now().uptimeNanoseconds - feed.host) / 1e6
            latencyCount += 1
            micros = feed.wall
        }
        // Belt-and-braces: a session that is not hybrid444 must never emit
        // type 17, no matter what call path reaches here.
        let drainOK = DirtyRectPathGuard.tileEmissionAllowed(negotiatedCodec: codec)
        lock.unlock()
        guard drainOK, !merged.isEmpty else { return }

        guard let payloads = dirtyEncoder.encode(pixelBuffer: pb, rects: rawRects) else {
            lock.lock(); tilesDropped += 1; lock.unlock()
            encodeWithVideoToolbox(pb: pb, pts: pts)
            lock.lock()
            dirtyState.noteEncodedVideoFrame(nowNanos: DispatchTime.now().uptimeNanoseconds)
            lock.unlock()
            return
        }
        sendTileChunks(payloads.map { ($0, $0.count) }, ptsMicros: micros)
    }

    // MARK: audio

    /// ScreenCaptureKit hands back the display's audio in whatever format the
    /// system picked; convert once to the fixed wire format (48 kHz, 2 ch,
    /// int16 interleaved) so the client can schedule buffers untouched.
    private func handleAudio(_ sbuf: CMSampleBuffer) {
        guard let fmt = CMSampleBufferGetFormatDescription(sbuf),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmt),
              let src = AVAudioFormat(streamDescription: asbd) else { return }
        let frames = AVAudioFrameCount(CMSampleBufferGetNumSamples(sbuf))
        guard frames > 0 else { return }

        if audioSourceFormat != src {
            audioSourceFormat = src
            audioConverter = AVAudioConverter(from: src, to: audioTarget)
            lock.lock()
            let firstTime = !audioLoggedSource
            audioLoggedSource = true
            lock.unlock()
            if firstTime {
                let target = audioFormat == .int16 ? "int16" : "int24"
                log("audio source: \(Int(src.sampleRate)) Hz \(src.channelCount) ch interleaved=\(src.isInterleaved) float=\(src.commonFormat == .pcmFormatFloat32) target=\(target)")
            }
        }
        guard audioConverter != nil,
              let inBuf = AVAudioPCMBuffer(pcmFormat: src, frameCapacity: frames) else { return }
        inBuf.frameLength = frames
        let copyStatus = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sbuf, at: 0, frameCount: Int32(frames), into: inBuf.mutableAudioBufferList)
        guard copyStatus == noErr else { return }

        let capacity = AVAudioFrameCount(Double(frames) * audioTarget.sampleRate / src.sampleRate) + 1024
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: audioTarget, frameCapacity: capacity) else { return }
        guard let converter = audioConverter else { return }
        // The simple convert(to:from:) overload is not valid for sample-rate
        // conversion (44.1 kHz devices are common); it throws -50 and the packet
        // used to vanish silently. Feed the converter through the block API.
        var supplied = false
        var conversionError: NSError?
        _ = converter.convert(to: outBuf, error: &conversionError) { _, status in
            if supplied {
                // Do NOT use .endOfStream: it permanently ends this converter,
                // so only the first ScreenCaptureKit buffer would ever produce
                // audio. .noDataNow says "no more input for now" and leaves the
                // converter reusable for the next buffer.
                status.pointee = .noDataNow
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return inBuf
        }
        if let conversionError {
            if !audioConversionErrorLogged {
                audioConversionErrorLogged = true
                log("audio: conversion from \(Int(src.sampleRate)) Hz failed: \(conversionError.localizedDescription)")
            }
            return
        }

        let n = Int(outBuf.frameLength)
        guard n > 0 else { return }
        let data: Data
        if audioFormat == .int16 {
            guard let ch = outBuf.int16ChannelData else { return }
            data = Data(bytes: ch[0], count: n * 4)
        } else {
            guard let ch = outBuf.int32ChannelData else { return }
            data = AudioPCM24.pack(UnsafeBufferPointer(start: ch[0], count: n * 2))
        }
        lock.lock()
        audioPackets += 1
        audioBytes += data.count
        let dead = closed
        lock.unlock()
        guard !dead else { return }
        let micros = Int64(Date().timeIntervalSince1970 * 1_000_000)
        sendQueue.async { [weak self] in
            guard let self else { return }
            do { try self.connection.send(packet(type: .audio, ptsMicros: micros, payload: data)) }
            catch {
                self.lock.lock(); self.closed = true; self.lock.unlock()
                self.signalDisconnect()
            }
        }
    }

    // MARK: VT output

    private func onEncoded(status: OSStatus, flags: VTEncodeInfoFlags, sampleBuffer: CMSampleBuffer?) {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        if flags.contains(.frameDropped) { dropped += 1 }
        let sbuf = sampleBuffer
        let ok = sbuf != nil && status == noErr
        if ok { encoded += 1 }
        lock.unlock()

        // T4: everything between the two critical sections below reads only
        // the sample buffer VideoToolbox handed us — no Server state. The
        // frame copy (CMBlockBufferCopyDataBytes) and the parameter-set probe
        // are the slowest calls on this path (hundreds of microseconds for a
        // 200 KB ProRes frame); holding Server.lock across them also stalled
        // the capture and input threads that share it, so they now run
        // unlocked. `inFlight` is still signalled exactly once per callback on
        // every path (T1's permit-leak fix stays intact — there are no early
        // returns here).
        var sets: [Data] = []
        // nil = this frame carried no format description; no format packet is
        // considered for it (same as the old `if let fmt` gate).
        var formatKeyCandidate: String?
        var length = 0
        var data = Data()
        var dataOK = false
        var isKey = false
        var pts = CMTime.invalid
        if ok, let sbuf {
            if let fmt = CMSampleBufferGetFormatDescription(sbuf) {
                if codec == .hevc || codec == .hybrid444 { sets = Self.extractParameterSets(fmt) ?? [] }
                formatKeyCandidate = codec == .prores422
                    ? "prores"
                    : sets.map { $0.map { String(format: "%02x", $0) }.joined() }.joined(separator: "|")
            }
            if let dataBuffer = CMSampleBufferGetDataBuffer(sbuf) {
                length = CMBlockBufferGetDataLength(dataBuffer)
                var copy = Data(count: length)
                let copyStatus = copy.withUnsafeMutableBytes { raw -> OSStatus in
                    guard let base = raw.baseAddress else { return -1 }
                    return CMBlockBufferCopyDataBytes(dataBuffer, atOffset: 0, dataLength: length, destination: base)
                }
                if copyStatus == noErr {
                    data = copy
                    dataOK = true
                }
            }
            let attachments = CMSampleBufferGetSampleAttachmentsArray(sbuf, createIfNecessary: false) as? [[CFString: Any]]
            let notSync = attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false
            isKey = !notSync
            pts = CMSampleBufferGetPresentationTimeStamp(sbuf)
        }

        // Second critical section: statistics, queue admission and the format
        // key check-and-set — all shared state, all cheap. The sendQueue
        // enqueues deliberately stay inside: the queue is serial, so enqueueing
        // under the lock preserves the exact format-before-frame packet order
        // the pre-T4 code had (dispatching after unlock could let a new format
        // packet overtake an in-flight frame of the previous format). The
        // actual socket writes run on the queue, outside this lock.
        lock.lock()
        if ok, let candidate = formatKeyCandidate,
           ((codec == .hevc || codec == .hybrid444) && !sets.isEmpty) || codec == .prores422,
           candidate != formatKey {
            formatKey = candidate
            // hybrid444 rides the same packet: the codec field IS the tile
            // negotiation — a client that decodes it must expect type-17
            // tiles; an old client fails the decode and the session was never
            // started as hybrid in the first place.
            let f = StreamFormat(width: captureWidth, height: captureHeight, codec: codec,
                              parameterSets: sets, color: colorMode)
            sendQueue.async { [weak self] in
                guard let self else { return }
                do {
                    try self.connection.send(packet(type: .format, payload: f.encode()))
                    log("sent format \(self.captureWidth)x\(self.captureHeight) params=\(sets.count)")
                } catch {
                    self.lock.lock(); self.closed = true; self.lock.unlock()
                    self.signalDisconnect()
                }
            }
        }
        if dataOK {
            var micros = Int64(Date().timeIntervalSince1970 * 1_000_000)
            if let feed = feedTimes.removeValue(forKey: Int64(pts.value)) {
                latencySum += Double(now - feed.host) / 1e6
                latencyCount += 1
                micros = feed.wall
            }
            // T9 hybrid: an HEVC frame on the wire means lossy pixels the
            // static-quiet Lossless Refine must later wash away. Same locked
            // section as the admission logic — the state machine is cheap.
            if codec == .hybrid444 {
                dirtyState.noteEncodedVideoFrame(nowNanos: now)
            }
            bytes += length
            if isKey { keyframes += 1 }
            if closed {
                dropped += 1
            } else {
                pending += 1
                queuedBytes += length
                if pending > sendCap || queuedBytes > sendByteCap {
                    // Congested: drop this frame instead of letting the
                    // send queue grow. ProRes frames are independent;
                    // HEVC keyframes come every 60 frames, so dropping
                    // one costs ~1 s of artefacts and we ask the encoder
                    // for a fresh keyframe right away.
                    pending -= 1
                    queuedBytes -= length
                    dropped += 1
                    // Any dropped HEVC frame leaves a hole until the
                    // next IDR (~1 s of artefacts), so ask for one
                    // whether or not the dropped frame was a keyframe.
                    if codec == .hevc { forceKeyframe = true }
                } else {
                    let header = PacketHeader(type: .frame, flags: isKey ? 1 : 0,
                                              ptsMicros: micros, payloadLength: UInt32(length))
                    sendQueue.async { [weak self] in
                        guard let self else { return }
                        do {
                            // T4: header and payload are sealed and written
                            // as-is — no header+payload concatenation, no
                            // dropFirst copy on the frame path.
                            try self.connection.send(header: header, payload: data)
                            self.lock.lock(); self.sent += 1; self.pending -= 1; self.queuedBytes -= length; self.lock.unlock()
                        } catch {
                            self.lock.lock(); self.pending -= 1; self.queuedBytes -= length; self.closed = true; self.lock.unlock()
                            self.signalDisconnect()
                        }
                    }
                }
            }
        }
        lock.unlock()
        inFlight.signal()

        if encoded > 0 && encoded % 120 == 0 {
            reportLine()
        }
    }

    private static func extractParameterSets(_ fmt: CMFormatDescription) -> [Data]? {
        var count = 0
        var probePtr: UnsafePointer<UInt8>?
        var probeSize = 0
        let first = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
            fmt, parameterSetIndex: 0,
            parameterSetPointerOut: &probePtr, parameterSetSizeOut: &probeSize,
            parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil
        )
        guard first == noErr, count > 0 else { return nil }
        var sets: [Data] = []
        for i in 0..<count {
            var ptr: UnsafePointer<UInt8>?
            var size = 0
            let st = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                fmt, parameterSetIndex: i,
                parameterSetPointerOut: &ptr, parameterSetSizeOut: &size,
                parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
            )
            if st == noErr, let ptr { sets.append(Data(bytes: ptr, count: size)) }
        }
        return sets.isEmpty ? nil : sets
    }

    func reportLine() {
        lock.lock()
        let c = captured, e = encoded, s = sent, d = dropped, b = bytes, k = keyframes
        let t = tilesSent, td = tilesDropped, tb = tilesBytes
        let lat = latencyCount > 0 ? latencySum / Double(latencyCount) : 0
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - startTime) / 1e9
        let modeLine: String
        if codec == .hybrid444 {
            modeLine = dirtyState.mode == .tiles ? " tiles" : " video"
        } else {
            modeLine = ""
        }
        lock.unlock()
        let fps = elapsed > 0 ? Double(e) / elapsed : 0
        let mbps = elapsed > 0 ? Double(b) * 8 / elapsed / 1e6 : 0
        let audioLine = audioEnabled ? String(format: " audio=%d pkts/%.1fMbps", audioPackets, elapsed > 0 ? Double(audioBytes) * 8 / elapsed / 1e6 : 0) : ""
        let tileLine = codec == .hybrid444
            ? String(format: " tiles=%d sent/%d dropped/%.1fMbps", t, td, elapsed > 0 ? Double(tb) * 8 / elapsed / 1e6 : 0)
            : ""
        log(String(format: "stats captured=%d encoded=%d sent=%d dropped=%d key=%d fps=%.1f bitrate=%.1fMbps encLat=%.2fms%@%@", c, e, s, d, k, fps, mbps, lat, tileLine, modeLine) + audioLine)
        // T6b: the same numbers onto the control plane, same cadence — no
        // separate timer, so the stream never pays for the control feed.
        onStats?(fps, mbps, lat)
        // A virtual display that came up "asleep" gets ~1-2 fps from
        // ScreenCaptureKit no matter what the remote is doing, which looks like
        // "app 自动降帧" but is a capture-side state. Say which state it is in.
        if fps < 10, let id = preferredDisplayID, id != 0 {
            let asleep = CGDisplayIsAsleep(id) != 0
            let active = CGDisplayIsActive(id) != 0
            log("capture throttle: display=\(id) active=\(active) asleep=\(asleep) frames=\(c)")
            if asleep { wakeDisplay() }
        }
        if lat > 12 { log("WARNING: encode latency \(String(format: "%.1f", lat))ms exceeds 12ms budget") }
        if e > 0 && Double(d) / Double(e + d) > 0.01 { log("WARNING: drop ratio exceeds 1%") }
    }
}
