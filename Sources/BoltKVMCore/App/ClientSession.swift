import AppKit
import Foundation

/// Client-side connection engine: connect → auth → decode → present, plus input
/// forwarding and audio. Same wire logic as `boltkvm client --render`, minus the
/// borderless fullscreen window the CLI builds for long runs.
/// GUI 客户端会话的 activity 选项。故意不含 display-sleep 断言：
/// `.userInitiated` 已持有 `PreventUserIdleSystemSleep` 并禁用 App Nap，熄屏后
/// TCP/QUIC 会话不断、唤醒即恢复；屏幕常亮只属于被控端虚拟屏采集（虚拟屏
/// ASLEEP 会让 ScreenCaptureKit 停帧）与 CLI 无人值守压测。单测钉住此集合，
/// 防止后续「对齐 CLI 渲染端写法」时把 display-sleep 断言加回来。
enum ClientSessionActivityPolicy {
    static let options: ProcessInfo.ActivityOptions = [.userInitiated, .latencyCritical]
}

final class ClientSession: @unchecked Sendable {
    enum State: Equatable {
        case idle
        case connecting
        case reconnecting(Int)
        case streaming
        case failed(String)

        var text: String {
            switch self {
            case .idle: return L.t("client.state.idle")
            case .connecting: return L.t("client.state.connecting")
            case .reconnecting(let attempt): return L.f("client.state.reconnecting", attempt)
            case .streaming: return L.t("client.state.streaming")
            case .failed(let why): return L.f("client.state.failed", why)
            }
        }
    }

    enum ActiveTransport: String, Equatable, Sendable {
        case quic = "QUIC"
        case tcp = "TCP"
    }

    var onState: ((State) -> Void)?
    var onStats: ((String) -> Void)?
    /// 实际生效的传输层（建连后回调 QUIC/TCP，断开或重连清为 nil）。
    var onTransport: ((ActiveTransport?) -> Void)?
    /// Fires after the connection task has fully unwound (success or failure),
    /// so the window can stop its timers and offer 连接 again.
    var onEnd: (() -> Void)?

    private(set) var renderer: Renderer
    /// T7: 远端硬件光标同步。收 `.cursor` 包重建 `NSCursor`，指针在画面内时
    /// 主线程应用；会话任何形式的结束都还原箭头。ClientController 通过它
    /// 注入指针上下文（画面内 / HUD 命中）。
    let cursorApplier = ClientCursorApplier()
    /// 专用阻塞会话线程（脱离 Swift Concurrency 协作线程池，彻底消除
    /// `pump.run()` / `DispatchSemaphore.wait` 阻塞协作线程）。
    private var workerThread: Thread?
    private let sleepCondition = NSCondition()
    /// T3：内部连接类型从 TCPConnection 换成 SessionTransport。默认仍是
    /// TCP（LegacyTCPTransport 透传，线序零回归）；经环境变量
    /// BOLTKVM_CLIENT_TRANSPORT=auto|quic 显式启用 QUIC/auto（取舍见
    /// ClientConnector.choice(fromEnvironment:)）。输入捕获等仍以
    /// TCPConnection 为底座的组件经 tcpConnection 取底座，QUIC 会话显式降级。
    private var conn: SessionTransport?
    private var input: InputCapture?
    private var windowInput: WindowInputCapture?
    /// Window the remote picture is drawn into; when set, input is captured
    /// with a local NSEvent monitor (no Input Monitoring permission needed).
    weak var inputView: NSView?
    private var audio: AudioPlayer?
    private var mic: MicrophoneCapture?
    /// A route change mutes Pro's whole default output (not just BoltKVM's
    /// player) until the device has settled. AudioOutputMute saves and restores
    /// the exact mute/volume state.
    private var routeSystemMute: AudioOutputMute?
    private var routeSystemMuteTimer: DispatchWorkItem?
    private let audioRouteLock = NSLock()
    private var lastRoutePauseAt: UInt64 = 0
    private var clipboard: ClipboardSync?
    private var decoder: VideoDecoder?
    private(set) var state: State = .idle
    private(set) var activeTransport: ActiveTransport?
    /// 会话期间的 activity assertion：只防止 App Nap 与系统空闲睡眠，保证
    /// 远控会话的进程调度不被降级；不阻止本机显示休眠。
    private var activity: NSObjectProtocol?
    /// Bumped by every connect/disconnect. A detached task compares it after
    /// each blocking step: a window closed or a role switched mid-connect must
    /// not leave a live session behind that nobody can disconnect.
    private var generation = 0
    private let lifecycleLock = NSLock()

    /// 会话开始时挂 activity（connect 在主线程调用，begin/end 无需额外锁）。
    private func beginSessionActivity() {
        endSessionActivity()
        activity = ProcessInfo.processInfo.beginActivity(
            options: ClientSessionActivityPolicy.options,
            reason: "BoltKVM remote session")
    }

    private func endSessionActivity() {
        guard let activity else { return }
        self.activity = nil
        ProcessInfo.processInfo.endActivity(activity)
    }

    init(renderer: Renderer) {
        self.renderer = renderer
        // A previous client run killed during a route change may have left the
        // marker behind; put Pro's output back before this session starts.
        AudioOutputMute.restoreStaleState()
    }

    var isActive: Bool {
        lifecycleLock.lock(); defer { lifecycleLock.unlock() }
        return workerThread != nil
    }

    private func sleepInterruptible(_ seconds: Double, generation gen: Int) -> Bool {
        let until = Date().addingTimeInterval(seconds)
        sleepCondition.lock()
        defer { sleepCondition.unlock() }
        while isCurrent(gen) && Date() < until {
            sleepCondition.wait(until: until)
        }
        return isCurrent(gen)
    }

    private func wakeSleepers() {
        sleepCondition.lock()
        sleepCondition.broadcast()
        sleepCondition.unlock()
    }

    private func setActiveTransport(_ transport: ActiveTransport?) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.activeTransport = transport
            self.onTransport?(transport)
        }
    }

    private func bumpGeneration() -> Int {
        lifecycleLock.lock()
        generation += 1
        let g = generation
        lifecycleLock.unlock()
        return g
    }

    private func isCurrent(_ g: Int) -> Bool {
        lifecycleLock.lock()
        let ok = g == generation
        lifecycleLock.unlock()
        return ok
    }

    /// What the server should stream, when the user picked a size for this host.
    var requestedConfig: SessionConfig?
    /// Real stream size, reported once the server describes its format.
    var onFormat: ((Int, Int, ColorMode) -> Void)?
    /// 状态行提示：服务器 `.notice`（如被控端输入注入权限失效）与本地剪贴板
    /// 失败（`ClipboardSync.onFailure`）共用，客户端状态行显示。主线程投递。
    var onNotice: ((String) -> Void)?
    /// 缺密钥分支的测试注入点：nil（默认）= 走真实解析（`secret` 参数 →
    /// $BOLTKVM_KEY → ~/.boltkvm-key）；非 nil 时它的返回值替代真实解析
    /// （返回 nil 即强制走「缺密钥早退」分支）。注意 ProcessInfo.environment
    /// 是进程首次访问时的快照，测试里 setenv 改 BOLTKVM_KEY/HOME 不见得能被
    /// resolveAuthSecret 看见，所以直接注入回调而不是清环境变量。
    var authSecretProvider: (() -> String?)?

    /// T3：GUI 会话的传输选择。优先级：每主机设置（SavedHost.transport，T6b
    /// 产品化）> 环境变量 BOLTKVM_CLIENT_TRANSPORT（T3 兼容）> tcp。
    private static func transportChoice(explicit: ServerTransportChoice?) -> ServerTransportChoice {
        explicit ?? ClientConnector.choice(fromEnvironment:
            ProcessInfo.processInfo.environment["BOLTKVM_CLIENT_TRANSPORT"])
    }

    func connect(host: String, port: UInt16, secret: String?, forwardInput: Bool, playAudio: Bool,
                 sendMic: Bool = false,
                 shareClipboard: Bool = true, transportChoice: ServerTransportChoice? = nil) {
        disconnect()
        beginSessionActivity()
        let gen = bumpGeneration()
        // --key on the CLI, $BOLTKVM_KEY, then ~/.boltkvm-key; the app never exits
        // when the key is missing, it just reports it in the status line. R-4: the
        // auth key is derived at challenge time from the raw secret plus the salt
        // the challenge carries, so this holds the secret text, not a stretched key.
        let resolvedSecret = authSecretProvider != nil
            ? authSecretProvider?()
            : resolveAuthSecret([])
        guard let storedSecret = secret ?? resolvedSecret else {
            // 提前 return 前已挂 activity，必须同样收尾：释放防休眠断言，并
            // 通知窗口停止计时器/恢复连接入口（与 finish(gen:) 收尾路径一致）。
            endSessionActivity()
            setState(.failed(L.t("client.key.missing")))
            DispatchQueue.main.async { [weak self] in self?.onEnd?() }
            return
        }
        let resolvedChoice = Self.transportChoice(explicit: transportChoice)
        let wantsMic = sendMic
        let thread = Thread { [weak self] in
            guard let self, self.isCurrent(gen) else { return }
            var attempt = 0
            // A resolution change restarts the controlled Mac's capture helper,
            // so the session ends even though this window is still open.
            // Without this loop the window kept the last frame forever; retrying
            // turns that into a short "reconnecting" pause.
            while self.isCurrent(gen) {
                if attempt > 0 {
                    self.setState(.reconnecting(attempt))
                    // 0.5 s, 1 s, 2 s, 4 s, then 5 s between attempts.
                    let delay = min(5.0, 0.5 * Double(1 << min(attempt - 1, 4)))
                    guard self.sleepInterruptible(delay, generation: gen) else { return }
                }
                attempt += 1
                var audio: AudioPlayer?
                var connector: ClientConnector?
                var authRejected = false
                var endedNormally = false
                do {
                    self.setState(.connecting)
                    self.setActiveTransport(nil)
                    // The first socket of a freshly launched app can be refused
                    // by the Local Network privacy check ("No route to host")
                    // while the check is still settling; retry briefly instead
                    // of showing an error the user would read as "server down".
                    // auto 模式下在瞬态窗口内优先多次重试 QUIC（避免首试失败即刻
                    // 静默回退 TCP），全部失败后再显式记因降级 TCP。
                    var connection: SessionTransport?
                    let isAuto = resolvedChoice == .auto
                    for connectAttempt in 1...3 {
                        if !self.isCurrent(gen) { return }
                        do {
                            connection = try ClientConnector.dial(
                                host: host, port: port, choice: resolvedChoice,
                                quicRetries: isAuto ? 3 : 1,
                                quicRetryDelayMs: 600,
                                quicTimeoutSeconds: isAuto ? 2.5 : 6.0,
                                shouldContinue: { [weak self] in self?.isCurrent(gen) == true },
                                // P2：重试间隔改走可唤醒 sleep——关窗/换代时
                                // 立刻以 ECANCELED 中止，不再等满 600ms。
                                quicRetrySleep: { [weak self] seconds in
                                    guard let self, self.sleepInterruptible(seconds, generation: gen) else {
                                        throw POSIXError(.ECANCELED)
                                    }
                                })
                            break
                        } catch {
                            if !self.isCurrent(gen) { return }
                            if connectAttempt == 3 { throw error }
                            log("connect: attempt \(connectAttempt) failed (\(error.localizedDescription)); retrying")
                            guard self.sleepInterruptible(0.6, generation: gen) else { return }
                        }
                    }
                    guard let c = connection else { return }
                    // The user may have closed the window while the handshake was
                    // settling; publishing the connection now would make it outlive
                    // the session that owns it.
                    guard self.isCurrent(gen) else { c.close(); return }
                    self.conn = c
                    self.setActiveTransport(c.tcpConnection == nil ? .quic : .tcp)
                    defer { c.close() }
                    try c.send(timeSyncRequest())
                    let decoder = VideoDecoder()
                    decoder.renderer = self.renderer
                    self.decoder = decoder
                    var wantInput = forwardInput
                    // T3：握手闭环（challenge → 加密 → 24-bit 协商 → config →
                    // 剪贴板 → 时钟偏移 → keep-alive）收敛进 ClientConnector；
                    // GUI 特有的部分以选项/回调表达：代际取消门、路由变化静音、
                    // HUD 统计与状态栏。
                    let link = ClientConnector(transport: c, options: ClientConnectOptions(
                        secret: storedSecret,
                        requestedConfig: self.requestedConfig,
                        wantsAudio: playAudio,
                        audioRequest: playAudio ? .selected : .unselected,
                        shareClipboard: shareClipboard,
                        clipboardMaxItemBytes: Prefs.clipboardMaxMB << 20,
                        clipboardMaxTransferBytes: Int64(Prefs.clipboardMaxGB) << 30))
                    connector = link
                    link.onHandshakeBegin = { [weak self] in
                        guard let self, self.isCurrent(gen) else {
                            throw POSIXError(.ECANCELED)
                        }
                    }
                    link.onAudioWireFormat = { fmt in
                        let player = AudioPlayer(play: true, recordPath: nil, wireFormat: fmt)
                        audio = player
                        self.audio = player
                        // A close can race authOk. Do not publish a player
                        // after the generation that owns this task is gone.
                        guard self.isCurrent(gen) else {
                            self.audio = nil
                            player.finish()
                            throw POSIXError(.ECANCELED)
                        }
                        self.installAudioRouteCallbacks(player, connection: c)
                        log("audio: wire format \(fmt == .int24 ? "int24" : "int16") at 48 kHz")
                    }
                    link.onClipboardCreated = { [weak self] sync in
                        guard let self else { return }
                        self.clipboard = sync
                        // 剪贴板失败不再只写日志：接到状态行提示（与服务器
                        // notice 同一条通道），过期会话的迟到回调丢弃。
                        sync.onFailure = { [weak self] message in
                            DispatchQueue.main.async { [weak self] in
                                guard let self, self.isCurrent(gen) else { return }
                                self.onNotice?("剪贴板：" + message)
                            }
                        }
                    }
                    link.onAuthenticated = { derivedKey in
                        // 指纹前缀与服务端广播的 TXT `fp` 同源（见
                        // ClientConnector.onAuthenticated）：归到匹配的保存主机上，
                        // 列表的「发现行 vs 保存行」对账从此有据可依。
                        let prefix = String(PSK.fingerprint(derivedKey).prefix(8))
                        DispatchQueue.main.async {
                            HostStore.shared.rememberFingerprint(prefix, endpointHost: host,
                                                                 endpointPort: port)
                        }
                    }
                    let pump = SessionPump(transport: c, decoder: decoder)
                    link.install(on: pump)
                    pump.onNotice = { [weak self] text in
                        DispatchQueue.main.async { [weak self] in
                            guard let self, self.isCurrent(gen) else { return }
                            self.onNotice?(text)
                        }
                    }
                    // T7: 远端光标形态。包在 pump 线程解码完成后跳主线程应用；
                    // 与视频/输入互不阻塞（形态包只在变化时到达）。
                    pump.onCursor = { [weak self] pkt in
                        self?.cursorApplier.handle(packet: pkt)
                    }
                    pump.onFormat = { format in
                        guard self.isCurrent(gen) else { return }
                        let size = (format.width, format.height)
                        DispatchQueue.main.async {
                            self.renderer.setColorMode(format.color)
                            self.onFormat?(size.0, size.1, format.color)
                        }
                        self.setState(.streaming)
                        if wantInput {
                            wantInput = false
                            DispatchQueue.main.async { self.startInput(conn: c) }
                        }
                        if wantsMic && self.mic == nil {
                            let capture = MicrophoneCapture(transport: c)
                            capture.onFailure = { [weak self] why in
                                DispatchQueue.main.async { self?.onNotice?("麦克风：" + why) }
                            }
                            self.mic = capture
                            capture.start()
                        }
                    }
                    pump.onAudio = { payload in
                        guard self.isCurrent(gen) else { return }
                        // Do not mute on the first video frame: the server may
                        // have been launched without --audio, in which case
                        // there is no audio stream and muting would silence the
                        // controlled Mac for nothing. The first real audio
                        // packet proves the source is active.
                        link.requestLocalMuteOnce(playsAudio: playAudio,
                                                  sinkReady: audio != nil, transport: c)
                        audio?.enqueue(payload)
                    }
                    pump.onWindow = { window in
                        // The host is already in the connect bar; the toolbar only
                        // carries the live numbers. This runs on the pump thread and
                        // the handler touches NSTextFields, so hop to main.
                        let text = String(format: "%.0f fps · %.0f Mbps", window.fps, window.mbps)
                        DispatchQueue.main.async { self.onStats?(text) }
                    }
                    try pump.run()
                    endedNormally = true
                } catch {
                    if self.isCurrent(gen) {
                        // A reset right after we answered the challenge almost
                        // always means the key is wrong: the server closes without
                        // a word and retrying would only repeat the failure.
                        if let connector, connector.receivedChallenge, !connector.authenticated {
                            authRejected = true
                            self.setState(.failed(L.f("client.state.badKey", error.localizedDescription)))
                        } else {
                            log("session: \(error.localizedDescription); reconnecting")
                        }
                    }
                }
                // Per-attempt teardown. Keep the window and the renderer alive;
                // the next attempt reuses them. Only the generation that owns
                // these fields may clear them: disconnect() can install a new
                // session before this worker unwinds.
                if self.isCurrent(gen) {
                    self.conn = nil
                    self.setActiveTransport(nil)
                    self.decoder?.report()
                    self.decoder = nil
                    self.input?.stop()
                    self.input = nil
                    self.windowInput?.stop()
                    self.windowInput = nil
                    self.mic?.stop()
                    self.mic = nil
                    self.clipboard?.stop()
                    self.clipboard = nil
                    self.endRouteSystemMute()
                    self.audio?.finish()
                    self.audio = nil
                    // 断线瞬间必须把远端光标还给本地 UI（pop + 还原箭头）。
                    self.cursorApplier.endSession()
                }
                if authRejected { break }
                if !self.isCurrent(gen) { return }
                if endedNormally { log("server closed the session; reconnecting") }
            }
            self.finish(gen: gen)
        }
        thread.name = "boltkvm.client.session"
        thread.qualityOfService = .userInitiated
        lifecycleLock.lock()
        workerThread = thread
        lifecycleLock.unlock()
        thread.start()
    }

    /// Unwind a connection task: whatever ended it, the session must not stay
    /// "active" with a dead connection and a timer still polling it.
    private func finish(gen: Int) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isCurrent(gen) else { return }
            self.lifecycleLock.lock()
            self.workerThread = nil
            self.lifecycleLock.unlock()
            self.conn = nil
            self.activeTransport = nil
            self.onTransport?(nil)
            self.input?.stop()
            self.input = nil
            self.windowInput?.stop()
            self.windowInput = nil
            self.mic?.stop()
            self.mic = nil
            self.clipboard?.stop()
            self.clipboard = nil
            self.endRouteSystemMute()
            self.audio?.finish()
            self.audio = nil
            self.decoder = nil
            self.cursorApplier.endSession()
            self.endSessionActivity()
            self.onStats?("")
            if case .failed = self.state {} else { self.setState(.idle) }
            self.onEnd?()
        }
    }

    private func startInput(conn: SessionTransport) {
        guard input == nil, windowInput == nil else { return }
        if let view = inputView {
            let capture = WindowInputCapture(transport: conn, view: view, audioSelected: audio != nil)
            capture.aspectProvider = { [weak self] in self?.renderer.imageAspect ?? 0 }
            if capture.start() {
                windowInput = capture
                return
            }
        }
        let capture = InputCapture(transport: conn, audioSelected: audio != nil)
        if capture.start() {
            input = capture
        } else {
            log("input: not started (Input Monitoring permission?)")
        }
    }

    /// Turn pointer/keyboard forwarding on or off mid-session (toolbar 控制).
    func setInputEnabled(_ enabled: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let conn = self.conn, self.isActive else { return }
            if enabled {
                self.startInput(conn: conn)
            } else {
                self.windowInput?.stop()
                self.windowInput = nil
                self.input?.stop()
                self.input = nil
            }
            // 转发开关改变指针上下文（provider 读 isForwardingInput）：关掉时
            // pop 还原箭头；重新打开时直接从 seed 缓存重放，无需等服务端在
            // 下一次形态变化时重推。
            self.cursorApplier.refresh()
        }
    }

    var isForwardingInput: Bool { windowInput != nil || input != nil }

    /// Ask the remote to perform a system-UI action (Mission Control, …).
    /// Keystrokes cannot do this: macOS ignores synthetic events for its own
    /// hotkeys, so the server performs the action itself.
    /// Route callbacks are installed from a method rather than nested inside
    /// the auth closure: the auth closure already captures self/c strongly, and
    /// a nested [weak self] would both warn and obscure the ownership.
    private func installAudioRouteCallbacks(_ audio: AudioPlayer, connection c: SessionTransport) {
        audio.onOutputRouteChangeBegan = { [weak self] in
            self?.beginRouteSystemMute()
        }
        audio.onOutputRouteChange = { [weak self, weak c] in
            guard let self, let c else { return }
            // One route change can produce several CoreAudio notifications.
            // Pause the remote media once, not on every notification.
            let now = DispatchTime.now().uptimeNanoseconds
            self.audioRouteLock.lock()
            let due = now &- self.lastRoutePauseAt >= 2_000_000_000
            if due { self.lastRoutePauseAt = now }
            self.audioRouteLock.unlock()
            guard due else { return }
            do {
                try c.send(packet(type: .command,
                                  payload: Data([RemoteAction.pauseMedia.rawValue])))
                log("audio: output route changed; asked server to pause media")
            } catch {
                log("audio: could not send pause request: \(error)")
            }
        }
    }

    /// Mute Pro's whole default output while the audio device is changing.
    /// This intentionally stops other local apps too, per the 2026-10-28
    /// requirement; the saved state is restored after the route settles.
    private func beginRouteSystemMute() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isActive else { return }
            if self.routeSystemMute == nil {
                let mute = AudioOutputMute()
                if mute.start() {
                    self.routeSystemMute = mute
                    log("audio: muted Pro system output during route change")
                } else {
                    log("audio: could not mute Pro system output during route change")
                }
            }
            self.routeSystemMuteTimer?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.endRouteSystemMute()
            }
            self.routeSystemMuteTimer = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
        }
    }

    private func endRouteSystemMute() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.routeSystemMuteTimer?.cancel()
            self.routeSystemMuteTimer = nil
            guard let mute = self.routeSystemMute else { return }
            mute.stop()
            self.routeSystemMute = nil
            log("audio: restored Pro system output after route change")
        }
    }

    func sendCommand(_ action: RemoteAction) {
        guard let conn, isActive else { return }
        do {
            try conn.send(packet(type: .command, payload: Data([action.rawValue])))
            log("command: sent \(action)")
        } catch {
            log("command: send failed: \(error)")
        }
    }

    /// 把已提交的文本作为 Unicode 键盘事件注入远端（不碰远端剪贴板）。
    /// payload：[action, flags(8B BE), UTF-8 text]；command 走 critical 队列，
    /// 文本很短却丢了就会变成「粘贴没反应」，不能排在视频积压后面。
    func sendUnicodeText(_ text: String, flags: UInt64) {
        guard let conn, isActive, !text.isEmpty else { return }
        let bytes = text.utf8.count
        guard let payload = UnicodeTextWire.makePayload(text, flags: flags) else {
            log("input: unicode text rejected (\(bytes) bytes); use clipboard")
            return
        }
        do {
            try conn.send(packet(type: .command, payload: payload))
            log("input: sent unicode text (\(bytes) bytes)")
        } catch {
            log("input: unicode text send failed: \(error)")
        }
    }

    /// Closing the controller is an intentional disconnect, not a dropped
    /// network. If this session was playing the remote's audio, pause its Now
    /// Playing app first; otherwise the controlled Mac's output is unmuted on
    /// teardown and the music abruptly resumes on its speaker (R5).
    ///
    /// `connect()` also calls this before replacing a session, so an old
    /// session with audio selected gets the same treatment.
    func disconnect(pauseRemoteMedia: Bool = true) {
        if pauseRemoteMedia, audio != nil, isActive {
            sendCommand(.pauseMedia)
        }
        endRouteSystemMute()
        _ = bumpGeneration()
        lifecycleLock.lock()
        let oldThread = workerThread
        workerThread = nil
        lifecycleLock.unlock()
        oldThread?.cancel()
        wakeSleepers()
        conn?.close()
        conn = nil
        activeTransport = nil
        onTransport?(nil)
        input?.stop()
        input = nil
        windowInput?.stop()
        windowInput = nil
        mic?.stop()
        mic = nil
        clipboard?.stop()
        clipboard = nil
        // AVAudioEngine teardown can wait on the audio control queue; closing
        // the window must not block AppKit's main thread on it.
        let player = audio
        audio = nil
        DispatchQueue.global(qos: .userInitiated).async {
            player?.finish()
        }
        decoder?.report()
        decoder = nil
        // 主动断开（关窗/切主机/shutdown、connect 复用会话前）走不到
        // finish(gen:)：连接 task 已被 cancel，恢复循在代际检查处直接
        // return，每轮 teardown 里的 endSession 对这条路径不可达。这里
        // 显式 pop 远端光标并清空 seed 缓存，把指针还给本地 UI。
        cursorApplier.endSession()
        endSessionActivity()
        // Presentation is a separate leg from decoding: report it too, otherwise
        // "connected, frames arriving" can hide a black window.
        renderer.report()
        setState(.idle)
        onStats?("")
    }

    private func setState(_ state: State) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.state = state
            self.onState?(state)
        }
    }
}
