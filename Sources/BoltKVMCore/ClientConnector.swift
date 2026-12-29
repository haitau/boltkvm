import Foundation
import AppKit

// MARK: - T3 统一客户端建连/握手/加密/配置器

// CLI.runClient、CLI.runClientRender 与 GUI ClientSession.connect 此前各自
// 手写了几乎完全相同的客户端闭环：建连（TCP/QUIC）→ onChallenge 应答 →
// onAuthOk → enableClientEncryption → 24-bit 音频协商 → 发 config → 挂
// ClipboardSync → 时钟偏移计算 → allowKeepAlive。三份拷贝已经漂移出细微
// 差别（config 失败的日志文案、challenge 缺失时的判定路径），任何协议层
// 改动都要同步三处。ClientConnector 把这条闭环收敛成一份——SessionPump
// 的同一哲学再下沉一层：调用方只传选项与回调。
//
// 刻意留在调用方的部分（三者本来就不同）：
//   - 音频接收端（AudioPlayer）的创建与生命期：CLI 渲染模式跨重连复用，
//     GUI 要挂路由变化静音回调并登记进会话字段供 teardown 使用；
//   - onFormat / onAudio / onWindow / onNotice 等统计与 UI 回调；
//   - 建连重试环（GUI 处理本地网络隐私检查未就绪的短重试）。
//
// 本文件的下半部分是 CLI 两个客户端入口（`boltkvm client` 无窗口会话与
// `--render` 渲染会话）的运行器：握手闭环归一之后，它们剩下的外壳
// （dial → timeSync → pump 装配 → 跑到断线/到点 → 收场）与 argv 解码也
// 是两份拷贝，随抽取一起并入这里；CLI.swift 只剩分发转发（入口签名
// 不变）。GUI 的 ClientSession 因代际管理与重连退避策略不同，仍然自带
// 循环，只复用 dial + ClientConnector 闭环。

/// 一次客户端连接的握手选项。字段与三份旧实现的内联变量一一对应。
struct ClientConnectOptions {
    /// nil = 沿用 CLI 的密钥解析链（--key / $BOLTKVM_KEY / ~/.boltkvm-key）；
    /// GUI 显式传入主机上保存的密钥文本（应用不因缺密钥退出，只在状态栏报错）。
    var secret: String?
    /// 随握手发出的 config（nil = 全 0：由服务端自选流尺寸）。
    var requestedConfig: SessionConfig?
    /// 参与 24-bit 音频协商并创建接收端（GUI：勾了音频；CLI：--audio / --audio-record）。
    var wantsAudio = false
    /// 写进 config 的显式音频选择字节（CLI 的 record-only 诊断路径用）。
    var audioRequest: AudioRequest = .unselected
    /// authOk 后挂 ClipboardSync。
    var shareClipboard = true
    var clipboardMaxItemBytes = 512 << 20
    var clipboardMaxTransferBytes: Int64 = 0
    /// CLI 验证钩子：握手完成后发一个裸 command（语义命令的验证路径；
    /// 普通客户端运行从不发送）。
    var remoteAction: UInt8?
}

final class ClientConnector: @unchecked Sendable {
    // MARK: 建连

    /// T10 的 --transport 语义：tcp 直走 LegacyTCPTransport（线序与 T10 前
    /// 逐字节一致）；quic 只走 QUICTransport（失败即失败，不回退）；
    /// auto 先试 QUIC（引擎可用时），瞬态窗口内可按 `quicRetries` 优先重试 QUIC，
    /// 全部失败后写明具体 QUIC 失败原因再降级回 TCP。
    ///
    /// P2：`quicRetrySleep` 是重试间隔的可注入实现——默认 nil 回退
    /// Thread.sleep（CLI 行为不变）；GUI 注入 ClientSession 的可唤醒
    /// sleepInterruptible，关窗换代后立即中止 dial 而不是睡满整段才在
    /// 下一轮 shouldContinue 退出。抛错（如 ECANCELED）会让 dial 立即失败上抛。
    static func dial(host: String, port: UInt16, choice: ServerTransportChoice,
                     quicRetries: Int = 1, quicRetryDelayMs: UInt64 = 500,
                     quicTimeoutSeconds: Double = 6,
                     shouldContinue: (() -> Bool)? = nil,
                     quicRetrySleep: ((Double) throws -> Void)? = nil) throws -> SessionTransport {
        switch choice {
        case .tcp:
            let t = LegacyTCPTransport(try tcpConnect(host: host, port: port))
            log("connected to \(host):\(port)")
            return t
        case .quic:
            let t = try QUICTransport.connect(host: host, port: port, timeoutSeconds: quicTimeoutSeconds)
            log("connected to \(host):\(port) (QUIC, TLS 1.3)")
            return t
        case .auto:
            if quicTransportAvailable {
                let attempts = max(1, quicRetries)
                var lastError: Error?
                for attempt in 1...attempts {
                    if let shouldContinue, !shouldContinue() {
                        throw POSIXError(.ECANCELED)
                    }
                    do {
                        let t = try QUICTransport.connect(host: host, port: port, timeoutSeconds: quicTimeoutSeconds)
                        log("connected to \(host):\(port) (QUIC, TLS 1.3)")
                        return t
                    } catch {
                        lastError = error
                        let detail = Self.describeDialError(error)
                        if attempt < attempts {
                            log("transport: QUIC 建连尝试 \(attempt)/\(attempts) 失败（\(detail)）；\(quicRetryDelayMs)ms 后重试 QUIC")
                            if let quicRetrySleep {
                                try quicRetrySleep(Double(quicRetryDelayMs) / 1000.0)
                            } else {
                                Thread.sleep(forTimeInterval: Double(quicRetryDelayMs) / 1000.0)
                            }
                        }
                    }
                }
                let reason = lastError.map(Self.describeDialError) ?? "unknown"
                log("transport: QUIC 不可用（已尝试 \(attempts) 次，原因：\(reason)）；降级回退 TCP")
            } else {
                log("transport: 当前系统不支持 QUIC（需要 macOS 26+）；使用 TCP")
            }
            let t = LegacyTCPTransport(try tcpConnect(host: host, port: port))
            log("connected to \(host):\(port)")
            return t
        }
    }

    private static func describeDialError(_ error: Error) -> String {
        if let q = error as? QUICTransportError { return q.description }
        let ns = error as NSError
        return "\(ns.domain)#\(ns.code): \(ns.localizedDescription)"
    }

    /// GUI 的传输选择：环境变量 `BOLTKVM_CLIENT_TRANSPORT=auto|quic`，默认
    /// tcp（现网零回归）。放在环境变量而不是主机设置项：设置项要动
    /// Prefs/设置面板（超出 T3 的文件边界），而 QUIC 双端压测（T10 的转正
    /// 依据）本来就需要 CLI 与 GUI 用同一语义各跑一遍；等压测通过、QUIC
    /// 有资格转正时再落设置面板。未设置/未知值一律静默落回 tcp。
    static func choice(fromEnvironment raw: String?) -> ServerTransportChoice {
        switch raw {
        case "quic": return .quic
        case "auto": return .auto
        default: return .tcp
        }
    }

    // MARK: 握手

    let options: ClientConnectOptions
    let transport: SessionTransport
    /// 断线诊断：challenge 已应答却没走到 authOk ≈ 密钥被服务端拒绝
    /// （旧三份实现里的 sawChallenge / sentAuthResponse 合一）。
    private(set) var receivedChallenge = false
    /// onAuthOk 入口即置位：加密中途失败不能被误判成「密钥错误」。
    private(set) var authenticated = false
    private(set) var clipboard: ClipboardSync?
    private var challengeNonce: Data?
    private var challengeKey: Data?
    private var authSentAt: Int64 = 0
    private var askedInitialMute = false
    private weak var pump: SessionPump?

    /// 协商出的音频线格式（config 发出后判定）；wantsAudio == false 时
    /// 不回调。调用方在此创建自己的 AudioPlayer；GUI 版本可能因代际取消
    /// 抛 ECANCELED（窗口已关/会话已换代时不再发布播放器），所以是
    /// throwing 回调——抛错会中止 onAuthOk 主体，会话按断线处理。
    var onAudioWireFormat: ((AudioWireFormat) throws -> Void)?
    /// ClipboardSync 建好即交引用（GUI 要在断线 teardown 时 stop）。
    var onClipboardCreated: ((ClipboardSync) -> Void)?
    /// onAuthOk 主体开始前的调用方门（GUI 的代际取消检查：窗口已关或
    /// 会话已换代时抛 ECANCELED，加密不再继续装）。
    var onHandshakeBegin: (() throws -> Void)?
    /// 握手成功、本端派生密钥确立后回调一次（参数是该派生密钥）。GUI 用它
    /// 把指纹前缀记到保存主机上做发现行对账；CLI 不关心。
    var onAuthenticated: ((Data) -> Void)?

    init(transport: SessionTransport, options: ClientConnectOptions) {
        self.transport = transport
        self.options = options
    }

    /// 把握手闭环装到 pump 上。调用方随后再挂自己的 onFormat / onAudio /
    /// onWindow 等回调，然后照常 pump.run()。
    func install(on pump: SessionPump) {
        self.pump = pump
        pump.requireAuthenticatedTransport = true
        pump.onClipboard = { [weak self] in self?.clipboard?.handleClipboard($0) }
        pump.onFileTransfer = { [weak self] in self?.clipboard?.handleFile($0) }
        pump.onChallenge = { [weak self] payload in
            guard let self else { return }
            receivedChallenge = true
            authSentAt = Int64(Date().timeIntervalSince1970 * 1_000_000)
            let derived = try respondToAuthChallenge(conn: transport, payload: payload, secret: options.secret)
            challengeNonce = derived.transportSalt
            challengeKey = derived.key
        }
        pump.onAuthOk = { [weak self] header, payload in
            try self?.finishHandshake(header: header, payload: payload)
        }
    }

    /// onAuthOk 主体。顺序与三份旧实现逐段对应：加密 → config → 远端动作
    /// → 音频 → 剪贴板 → 时钟偏移 → timeSync → keep-alive → 钩子。
    private func finishHandshake(header: PacketHeader, payload: Data) throws {
        authenticated = true
        try onHandshakeBegin?()
        // 没答过 challenge 就来的 authOk 是流氓服务端：不装密钥直接拒绝——
        // 否则剪贴板等明文回调会跑起来（与旧 GUI 判定等价：装不上密钥时
        // hasSessionCipher 的守卫同样抛 EPROTO）。
        guard let challengeNonce, let challengeKey else { throw POSIXError(.EPROTO) }
        let flags = authOkFlags(payload)
        try enableClientEncryption(
            conn: transport, nonce: challengeNonce, key: challengeKey,
            forwardSecrecy: flags & FLAG_SUPPORTS_KEY_EXCHANGE != 0,
            preferAESGCM: flags & FLAG_SUPPORTS_AES_GCM != 0,
            preferChunkedAEAD: flags & FLAG_SUPPORTS_CHUNKED_AEAD != 0)
        guard transport.hasSessionCipher else { throw POSIXError(.EPROTO) }
        log("auth ok")
        // 认证通过 = 本端派生密钥与被控端同一把：它的指纹前缀与被控端
        // Bonjour 广播的 TXT `fp` 同源，GUI 靠这一条做「发现行 vs 保存行」
        // 的同机对账（mDNS 解析出的 IP 与保存 IP 不一致也能并成一行）。
        onAuthenticated?(challengeKey)
        // 音频格式在服务端开始采集前协商：老服务端不发能力位、不认 config，
        // 双方维持 int16；config 发送失败也只降级，不结束会话。
        let supportsAudio24 = flags & FLAG_SUPPORTS_AUDIO_24 != 0
        let supportsConfig = payload.count >= 1 && payload[payload.startIndex] == 1
        var use24 = false
        if supportsConfig {
            var config = options.requestedConfig
                ?? SessionConfig(width: 0, height: 0, quality: 0, color: .standard)
            if options.wantsAudio, supportsAudio24 {
                config.audio = .int24
            }
            config.audioRequest = options.audioRequest
            do {
                try transport.send(packet(type: .config, payload: config.encode()))
                use24 = options.wantsAudio && supportsAudio24 && config.audio == .int24
                log("sent config \(config.width)x\(config.height) audio=\(use24 ? "int24" : "int16") request=\(config.audioRequest)")
            } catch {
                use24 = false
                log("could not send config: \(error)")
            }
        }
        if let action = options.remoteAction {
            do {
                try transport.send(packet(type: .command, payload: Data([action])))
                log("remote action: sent \(action)")
            } catch {
                log("remote action: send failed: \(error)")
            }
        }
        if options.wantsAudio {
            try onAudioWireFormat?(use24 ? .int24 : .int16)
        }
        if options.shareClipboard {
            // T11：ClipboardSync 以 SessionTransport 为底座——QUIC 会话的
            // 客户端侧数据走 bulk 流；TCP 会话行为与 T10 前逐字节一致。
            let sync = ClipboardSync(transport: transport, enabled: true,
                                     maxItemBytes: options.clipboardMaxItemBytes,
                                     maxTransferBytes: options.clipboardMaxTransferBytes)
            sync.start()
            // P0：服务端的 .capability 通告（serveAcceptedSession → ClipboardSync.start()
            // 即发）此前在客户端无人消费，首个入站 Offer 之前 peerPromiseCapable 恒
            // false，主控端复制的内存条目被 poll 的 guard 静默丢弃。capability 是认证
            // 后包，SessionPump 帧处理严格有序（authOk 同步跑完 finishHandshake 才置
            // authenticated，更早到达只会被 requireSession 以 EPROTO 断会话），此刻
            // handler 必已就位；直接弱捕获 sync 接线，不经 self?.clipboard 中转。
            pump?.onCapability = { [weak sync] in sync?.handleCapability($0) }
            clipboard = sync
            onClipboardCreated?(sync)
        }
        // 握手期时钟偏移：authOk 是服务端还没有一帧可排队时就写好的，
        // 用它算出的 offset 比第一条 timeSync 往返干净。
        if supportsConfig, payload.count >= 9, authSentAt > 0 {
            let t2 = payload.readInt64BE(payload.startIndex + 1)
            let t3 = Int64(Date().timeIntervalSince1970 * 1_000_000)
            pump?.decoder.setClockOffset(t2 - (authSentAt + t3) / 2,
                                         rttMs: Double(t3 - authSentAt) / 1000.0)
        }
        // 加密 ping：证明 client→server 方向也能解密，不只是 server→client。
        try? transport.send(timeSyncRequest())
        pump?.allowKeepAlive()
    }

    // MARK: 会话内共享小件

    /// 首个音频包到达时请服务端静音本地输出（三方同款）。不在首个视频帧
    /// 就静音：服务端可能没开 --audio，没有音频流时静音白静音；首个真实
    /// 音频包才证明采集源在工作。接收端建好才发，一次会话只发一次。
    func requestLocalMuteOnce(playsAudio: Bool, sinkReady: Bool, transport: SessionTransport) {
        guard playsAudio, sinkReady, !askedInitialMute else { return }
        do {
            try transport.send(packet(type: .command,
                                      payload: Data([RemoteAction.muteLocalOutput.rawValue])))
            askedInitialMute = true
            log("audio: asked server to mute local output (first audio packet)")
        } catch {
            log("audio: could not send local mute request: \(error)")
        }
    }

    /// 会话收场：停剪贴板同步（幂等；对齐旧实现收尾段的 clipboard stop）。
    func stopClipboard() {
        clipboard?.stop()
        clipboard = nil
    }
}

// MARK: - CLI 客户端运行器（boltkvm client / boltkvm client --render）

/// CLI 两个客户端入口共用的 argv 解码（T3 前在 CLI.swift 里各写一份）。
/// host/port/seconds/audio/剪贴板/--request-size 的语义与原实现逐字一致。
struct ClientLaunchOptions {
    let host: String
    let port: UInt16
    let seconds: Double
    let playsAudio: Bool
    /// --audio-record 的路径；nil = 不录音。
    let recordPath: String?
    /// 参与 24-bit 协商（--audio 或 --audio-record 任一即真）。
    let wantsAudio: Bool
    /// `--mic`: capture the local default microphone and send `.micAudio`.
    let sendsMic: Bool
    let audioRequest: AudioRequest
    let shareClipboard: Bool
    /// --request-size 2560x1440（-quality/-color）：config 包的 CLI 验证路径。
    let requested: SessionConfig?
    private let args: [String]

    init(_ args: [String]) {
        self.args = args
        host = argValue(args, "--host", "127.0.0.1")
        port = UInt16(argInt(args, "--port", 7474))
        seconds = Double(argInt(args, "--seconds", 20))
        let record = argValue(args, "--audio-record", "")
        playsAudio = args.contains("--audio")
        recordPath = record.isEmpty ? nil : record
        wantsAudio = playsAudio || !record.isEmpty
        sendsMic = args.contains("--mic")
        audioRequest = playsAudio
            ? .selected
            : (record.isEmpty ? .unselected : .recordOnly)
        shareClipboard = !args.contains("--no-clipboard")
        requested = parseRequestSize(args)
    }

    /// 协商出线格式后的 CLI 音频接收端（两个入口同款工厂）。
    func makeAudioSink(format: AudioWireFormat) -> AudioPlayer {
        AudioPlayer(play: playsAudio, recordPath: recordPath, wireFormat: format)
    }

    /// 握手选项（剪贴板上限从 argv 解；headless 额外带 --remote-action）。
    func connectOptions(remoteAction: UInt8? = nil) -> ClientConnectOptions {
        ClientConnectOptions(
            secret: nil,
            requestedConfig: requested,
            wantsAudio: wantsAudio,
            audioRequest: audioRequest,
            shareClipboard: shareClipboard,
            clipboardMaxItemBytes: clipboardMaxItemBytes(args),
            clipboardMaxTransferBytes: clipboardMaxTransferBytes(args),
            remoteAction: remoteAction)
    }
}

extension ClientConnector {
    /// 一次客户端尝试的公共外壳（headless 与渲染共用）：dial → 预握手
    /// timeSync → pump + 握手闭环装配 → 跑到断线/到点 → 剪贴板收场。
    /// 传输的 close 留给调用方（渲染重连环与 headless 收尾统计的关闭时机
    /// 不同）；装配段（dial、timeSync）失败会在这里顺手关掉再抛，防 fd
    /// 泄漏。`onRunError` 非 nil 时（headless），pump.run 的传输错误按
    /// 「正常收尾」处理并回调——--lock-on-exit 还要经未关闭的传输发出
    /// 去；渲染路径传 nil，错误上抛（传输已关）给重连环判型。
    private static func runAttempt(host: String, port: UInt16, choice: ServerTransportChoice,
                                   options: ClientConnectOptions, deadline: DispatchTime?,
                                   wireAudio: @escaping (AudioWireFormat, SessionTransport, ClientConnector) throws -> Void,
                                   configure: @escaping (SessionPump, SessionTransport, ClientConnector) -> Void,
                                   onRunError: ((Error) -> Void)? = nil) throws ->
        (connector: ClientConnector, transport: SessionTransport, decoder: VideoDecoder, pump: SessionPump) {
        let transport = try ClientConnector.dial(host: host, port: port, choice: choice)
        // 预握手 timeSync 属于「装配」段：这里失败（连接秒断）按致命处理，
        // 顺手关传输再抛——渲染路径进重连环、headless 走 exit 1，与旧实现
        // 一致；pump.run 的传输错误才受 onRunError 语义管辖。
        do {
            try transport.send(timeSyncRequest())
        } catch {
            transport.close()
            throw error
        }
        let decoder = VideoDecoder()
        let connector = ClientConnector(transport: transport, options: options)
        let pump = SessionPump(transport: transport, decoder: decoder)
        do {
            connector.install(on: pump)
            connector.onAudioWireFormat = { [weak connector] fmt in
                guard let connector else { return }
                try wireAudio(fmt, transport, connector)
            }
            configure(pump, transport, connector)
            try pump.run(deadline: deadline)
        } catch {
            if let onRunError {
                onRunError(error)
            } else {
                transport.close()
                throw error
            }
        }
        connector.stopClipboard()
        return (connector, transport, decoder, pump)
    }

    /// `boltkvm client`（无窗口裸客户端）：argv → 建连（T10 语义）→ 握手
    /// 闭环 → 跑到断线或 --seconds 到点 → 收尾统计与 --lock-on-exit。
    /// 传输/握手起不来是致命错误（exit 1）；会话中途断开算正常收尾
    /// （log "client read error" 后照走收尾，与旧实现一致）。
    public static func runHeadlessClient(_ args: [String]) async {
        let launch = ClientLaunchOptions(args)
        // T10：--transport tcp|quic|auto（默认 tcp）。auto 先试 QUIC，
        // 起不来（对端不是 QUIC / 端口不通 / 非 macOS 26+）再回 TCP。
        let transportChoice = CLI.parseTransportChoice(argValue(args, "--transport", "tcp"))
        // `--remote-action N` sends one `command` packet carrying rawValue N
        // right after the handshake. This is the CLI's verification path for
        // the semantic commands (missionControl=1, showDesktop=2, spaceLeft=4,
        // spaceRight=5, lockScreen=10); a plain client run never sends one.
        let remoteAction: UInt8? = {
            let raw = argInt(args, "--remote-action", -1)
            guard (0...Int(UInt8.max)).contains(raw) else { return nil }
            return UInt8(raw)
        }()
        let lockOnExit = args.contains("--lock-on-exit")
        var audio: AudioPlayer?
        var mic: MicrophoneCapture?
        do {
            let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(launch.seconds * 1_000_000_000)
            let session = try ClientConnector.runAttempt(
                host: launch.host, port: launch.port, choice: transportChoice,
                options: launch.connectOptions(remoteAction: remoteAction),
                deadline: DispatchTime(uptimeNanoseconds: deadline),
                wireAudio: { fmt, transport, _ in
                    audio = launch.makeAudioSink(format: fmt)
                    installPauseOnRouteChange(audio, transport: transport)
                },
                configure: { pump, transport, connector in
                    pump.onNotice = { log("server notice: \($0)") }
                    pump.onFormat = { _ in
                        if launch.sendsMic && mic == nil {
                            let capture = MicrophoneCapture(transport: transport)
                            mic = capture
                            capture.start()
                        }
                    }
                    pump.onAudio = { payload in
                        connector.requestLocalMuteOnce(playsAudio: launch.playsAudio,
                                                       sinkReady: audio != nil, transport: transport)
                        audio?.enqueue(payload)
                    }
                    pump.onLongWindow = { packets, received in
                        log("loop.win packets=\(packets) received=\(received)")
                    }
                },
                onRunError: { log("client read error: \($0)") })
            audio?.finish()
            mic?.stop()
            session.decoder.report()
            log("received frames=\(session.pump.frames) lastType=\(String(describing: session.pump.lastType))")
            // `--lock-on-exit`: this run is ending on purpose, so ask the
            // controlled Mac to lock (A-6). Default stays off so loopback and
            // self-test runs never lock the machine they run on. Only a
            // session that got past the handshake may lock: a rejected or
            // failed connection is not a disconnect worth locking over.
            if let action = lockCommandOnDisconnect(enabled: lockOnExit), session.connector.authenticated {
                do {
                    try session.transport.send(packet(type: .command, payload: Data([action.rawValue])))
                    log("lock: asked the server to lock the screen (--lock-on-exit)")
                } catch {
                    log("lock: lock request failed: \(error)")
                }
            }
            session.transport.close()
            exit(0)
        } catch {
            mic?.stop()
            log("client error: \(error)")
            exit(1)
        }
    }

    /// `boltkvm client --render`：无边框全屏窗口里的长跑会话（AGENTS.md
    /// 验证节奏里的「针对性短跑」主力）。装配与统计留在渲染会话自己手里，
    /// 建连/握手/音频/剪贴板走与 headless 相同的外壳与闭环。
    @MainActor
    public static func runRenderClient(_ args: [String]) async {
        let launch = ClientLaunchOptions(args)
        // T10：渲染客户端同样吃 --transport（此前重连环硬编码 .tcp，
        // `--render --transport quic` 被静默忽略成 TCP——2026-12-16 双机
        // 长验 A6 轮实测发现）。语义与 headless 一致：quic 失败即失败。
        let transportChoice = CLI.parseTransportChoice(argValue(args, "--transport", "tcp"))
        let switchMode = args.contains("--switch-mode")
        let wantsInput = args.contains("--input")
        let reconnect = args.contains("--reconnect")
        var audio: AudioPlayer?
        var mic: MicrophoneCapture?
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.delegate = RenderSession.shared
        RenderSession.shared.start(switchMode: switchMode)

        DispatchQueue.global(qos: .userInitiated).async {
            let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(launch.seconds * 1_000_000_000)
            var lastDecoder: VideoDecoder?
            var packets = 0
            var frames = 0
            var reconnects = 0
            var winBytes = 0
            var winFrames = 0
            var lastBeat = DispatchTime.now().uptimeNanoseconds
            while DispatchTime.now().uptimeNanoseconds < deadline {
                var conn: SessionTransport?
                // catch 里判「密钥被拒」（challenge 已答、authOk 未到）。
                var connector: ClientConnector?
                do {
                    let session = try ClientConnector.runAttempt(
                        host: launch.host, port: launch.port, choice: transportChoice,
                        options: launch.connectOptions(),
                        deadline: DispatchTime(uptimeNanoseconds: deadline),
                        wireAudio: { fmt, transport, _ in
                            // 渲染进程跨重连复用接收端：线格式没变不重建。
                            if audio == nil || audio?.wireFormat != fmt {
                                audio?.finish()
                                audio = launch.makeAudioSink(format: fmt)
                            }
                            installPauseOnRouteChange(audio, transport: transport)
                        },
                        configure: { pump, transport, link in
                            conn = transport
                            connector = link
                            pump.decoder.renderer = RenderSession.shared.renderer
                            lastDecoder = pump.decoder
                            var inputStarted = false
                            pump.onNotice = { log("server notice: \($0)") }
                            pump.onFormat = { _ in
                                if wantsInput && !inputStarted {
                                    inputStarted = true
                                    DispatchQueue.main.async {
                                        RenderSession.shared.restartInput(
                                            transport: transport, audioSelected: launch.playsAudio)
                                    }
                                }
                                if launch.sendsMic && mic == nil {
                                    let capture = MicrophoneCapture(transport: transport)
                                    mic = capture
                                    capture.start()
                                }
                            }
                            pump.onAudio = { payload in
                                link.requestLocalMuteOnce(playsAudio: launch.playsAudio,
                                                          sinkReady: audio != nil, transport: transport)
                                audio?.enqueue(payload)
                            }
                            pump.onWindow = { window in
                                packets += window.packets
                                frames += window.frames
                                winBytes += window.bytes
                                winFrames += window.frames
                                let beatNow = DispatchTime.now().uptimeNanoseconds
                                if beatNow - lastBeat >= 60_000_000_000 {
                                    let secs = Double(beatNow - lastBeat) / 1e9
                                    let mbps = secs > 0 ? Double(winBytes) * 8 / secs / 1e6 : 0
                                    let kbFrame = winFrames > 0 ? Double(winBytes) / Double(winFrames) / 1024 : 0
                                    let budget = Renderer.budgetMs
                                    lastBeat = beatNow
                                    log(String(format: "loop.win packets=%d frames=%d reconnects=%d mbps=%.1f kbFrame=%.0f budget=%.0fms",
                                               packets, frames, reconnects, mbps, kbFrame, budget))
                                    winBytes = 0
                                    winFrames = 0
                                }
                            }
                        })
                    session.transport.close()
                    mic?.stop()
                    mic = nil
                    break
                } catch {
                    if let connector, connector.receivedChallenge, !connector.authenticated {
                        log("auth rejected by server: check ~/.boltkvm-key on both ends (not retrying)")
                        break
                    }
                    reconnects += 1
                    log("client render error: \(error) (reconnect \(reconnects))")
                    conn?.close()
                    mic?.stop()
                    mic = nil
                    DispatchQueue.main.async { RenderSession.shared.stopInput() }
                    if !reconnect { break }
                    Thread.sleep(forTimeInterval: 1.0)
                }
            }
            sleep(1)
            audio?.finish()
            mic?.stop()
            lastDecoder?.report()
            DispatchQueue.main.async {
                NSApplication.shared.terminate(nil)
            }
        }
        NSApplication.shared.run()
    }
}

// MARK: - CLI 客户端共用小件（随闭环一起搬出 CLI.swift）

/// A-2: the CLI client uses the same route-change pause hook as the GUI
/// client, so a headless session behaves like the app when headphones move.
func installPauseOnRouteChange(_ audio: AudioPlayer?, transport: SessionTransport) {
    guard audio != nil else { return }
    func sendPause(_ reason: String) {
        do {
            try transport.send(packet(type: .command,
                                      payload: Data([RemoteAction.pauseMedia.rawValue])))
            log("audio: \(reason); asked server to pause media")
        } catch {
            log("audio: could not send pause request: \(error)")
        }
    }
    audio?.onOutputRouteChange = { sendPause("output route changed") }
}

/// 4 GB is the protocol's hard ceiling for one non-file item; larger user
/// values are clamped instead of overflowing the UInt32 length field. The
/// server's accept path (serveAcceptedSession) reads the same two flags.
func clipboardMaxItemBytes(_ args: [String]) -> Int {
    min(max(1, argInt(args, "--clipboard-max-mb", 512)), 4095) << 20
}

/// 0 means "disk minus the reserve". Cap the user value so the GB→byte shift
/// cannot overflow.
func clipboardMaxTransferBytes(_ args: [String]) -> Int64 {
    Int64(min(max(0, argInt(args, "--clipboard-max-gb", 0)), 1_000_000)) << 30
}

/// `--request-size 2560x1440` exercises the config packet from the CLI.
func parseRequestSize(_ args: [String]) -> SessionConfig? {
    let raw = argValue(args, "--request-size", "")
    let parts = raw.split(separator: "x").compactMap { Int($0) }
    guard parts.count == 2 else { return nil }
    let quality = UInt8(argInt(args, "--request-quality", 1))
    let color: ColorMode = argValue(args, "--color", "standard") == "wide" ? .wide : .standard
    return SessionConfig(width: parts[0], height: parts[1], quality: quality, color: color)
}
