import Foundation
import Network

/// The packet loop both clients share: authenticate, then feed the decoder and
/// report counters. Everything UI- or CLI-specific — state changes, config
/// requests, stats formatting — is a callback, so the wire behaviour lives in
/// one place instead of two nearly identical loops (B8).
///
/// T10：传输无关。TCP 会话走原单循环路径（逐字节原行为）；QUICTransport
/// 会话走多流并发收包——四条流各一个读取线程，一条打满的 bulk/视频流不再
/// 队头阻塞 control（audio/clipboard 的消费与 T8 探针的多流隔离同构）。
final class SessionPump {
    /// Traffic since the previous `onWindow` call (roughly one second).
    /// `frames` counts `.frame` packets only; `updates` also counts each
    /// distinct tileFrame/rawTileFrame display update (multi-chunk frames share
    /// one ptsMicros and count once), so hybrid/gpu-raw sessions report a
    /// truthful fps instead of 0 on quiet video stretches.
    struct Window {
        let packets: Int
        let frames: Int
        let updates: Int
        let bytes: Int
        let seconds: Double

        init(packets: Int, frames: Int, updates: Int? = nil, bytes: Int, seconds: Double) {
            self.packets = packets
            self.frames = frames
            self.updates = updates ?? frames
            self.bytes = bytes
            self.seconds = seconds
        }

        var fps: Double { seconds > 0 ? Double(updates) / seconds : 0 }
        var mbps: Double { seconds > 0 ? Double(bytes) * 8 / seconds / 1e6 : 0 }
    }

    var onChallenge: ((Data) throws -> Void)?
    var onAuthOk: ((PacketHeader, Data) throws -> Void)?
    var onFormat: ((StreamFormat) -> Void)?
    var onAudio: ((Data) -> Void)?
    var onClipboard: ((Data) -> Void)?
    var onFileTransfer: ((Data) -> Void)?
    /// 对端能力通告（T11 `.capability`，payload: version+flags）。仅记录用；
    /// 不消费通告的对端行为与 T10 前完全一致。帧处理严格有序（TCP 单循环、
    /// QUIC 阶段一握手都在读者启动前同步接线 handler），普通可选闭包即可。
    var onCapability: ((Data) -> Void)?
    /// Server → client operational notice (`.notice`, UTF-8 text): e.g. the
    /// input-injection permission was lost at runtime and clicks/keys will not
    /// reach the remote until it is re-granted.
    var onNotice: ((String) -> Void)?
    /// Server → client hardware cursor shape (T7, `.cursor`): fired with the
    /// decoded `CursorPacket` whenever the remote's cursor shape changed. The
    /// GUI client applies it as a native `NSCursor`; the CLI leaves it nil and
    /// the packet is simply dropped after decode. Malformed payloads (oversized
    /// dimensions, truncated PNG) never fire the callback.
    var onCursor: ((CursorPacket) -> Void)?
    var onWindow: ((Window) -> Void)?
    /// Lifetime totals every 60 s; the CLI smoke test uses it to prove the loop
    /// is still alive on a quiet screen.
    var onLongWindow: ((_ packets: Int, _ frames: Int) -> Void)?
    /// Clock for the 1 s / 60 s window boundaries. Production uses the monotonic
    /// uptime clock; tests inject a controllable one so the window assertion does
    /// not depend on runner scheduling (the boundary is only checked after a
    /// packet arrives, so a >1 s stall between packets used to emit a trailing
    /// empty window that overwrote the test's captured window).
    var windowClock: () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }
    /// Set by real GUI/CLI clients. Tests that drive the pump with raw packets
    /// leave it false; production paths must not accept frames before auth.
    var requireAuthenticatedTransport = false
    private var authenticated = false
    private let keepAliveLock = NSLock()
    private var keepAliveAllowed = false

    let decoder: VideoDecoder
    /// T10：SessionTransport 而非 TCPConnection。TCP 会话由调用方包一层
    /// LegacyTCPTransport，QUIC 会话直传（tcpConnection == nil 触发多流路径）。
    private let transport: SessionTransport
    private(set) var lastType: PacketType?
    /// Lifetime totals, for the caller's final report. 多流模式下由读者线程
    /// 在锁内更新。
    private(set) var packets = 0
    private(set) var frames = 0
    /// R-2 measurement: when the client asked for a keyframe (HEVC drop path)
    /// and the next keyframe arrives, log the request→keyframe latency. That
    /// bounds the visible corruption window after a client-side drop. Written
    /// from the decoder callback thread, read from the packet loop, hence the
    /// lock.
    private let keyframeRequestLock = NSLock()
    private var keyframeRequestSentAt: UInt64 = 0
    /// 多流模式的共享计数锁（packets/frames/win*/lastType）。
    private let counterLock = NSLock()

    init(transport: SessionTransport, decoder: VideoDecoder) {
        self.transport = transport
        self.decoder = decoder
        installDecoderKeyframeHook()
    }

    /// A client-side HEVC drop (decode queue full / decode failure) leaves
    /// the reference chain broken until the next IDR (~1 s of artefacts).
    /// VideoDecoder rate-limits the decision; here we only forward it as a
    /// `requestKeyframe` command once the session is encrypted. Old servers
    /// ignore the unknown command byte, so this stays version-safe.
    private func installDecoderKeyframeHook() {
        decoder.onRequestKeyframe = { [weak self] in
            guard let self, self.transport.hasSessionCipher else { return }
            do {
                try self.transport.send(packet(type: .command,
                                               payload: Data([RemoteAction.requestKeyframe.rawValue])))
                self.keyframeRequestLock.lock()
                self.keyframeRequestSentAt = DispatchTime.now().uptimeNanoseconds
                self.keyframeRequestLock.unlock()
                log("client requested keyframe/re-anchor from server")
            } catch {
                log("hevc: keyframe request send failed: \(error)")
            }
        }
    }

    /// Keyframe-after-request measurement (see `keyframeRequestSentAt`).
    private func noteKeyframeArrival(_ header: PacketHeader) {
        guard header.flags & 1 != 0 else { return }
        keyframeRequestLock.lock()
        let sentAt = keyframeRequestSentAt
        keyframeRequestSentAt = 0
        keyframeRequestLock.unlock()
        guard sentAt != 0 else { return }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - sentAt) / 1e6
        log("hevc: keyframe arrived \(String(format: "%.0f", ms)) ms after client request")
    }

    /// Runs until the connection fails or `deadline` passes. Throws the socket
    /// error so the caller can decide whether it means "wrong key" (CLI/app
    /// state) or an ordinary disconnect.
    func run(deadline: DispatchTime? = nil) throws {
        // Keep-alive in the client→server direction: the server's read loop only
        // sees input when the user acts, so without a periodic packet an idle
        // session would look dead to a read timeout.
        let ping = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "boltkvm.clock.ping"))
        ping.schedule(deadline: .now() + 3, repeating: 3)
        ping.setEventHandler { [weak self, transport] in
            // The handshake swaps ciphers; a ping sealed with the old key is
            // rejected by the peer and tears down a valid session.
            guard self?.allowsKeepAlive == true else { return }
            _ = try? transport.send(timeSyncRequest())
        }
        ping.resume()
        defer { ping.cancel() }

        // QUIC 会话（无 TCP 底座）走多流并发收包；TCP 会话保持原单循环，
        // 行为与 T10 之前完全一致。
        if transport.tcpConnection == nil {
            return try runMultiStream(deadline: deadline)
        }

        var winPackets = 0, winFrames = 0, winUpdates = 0, winBytes = 0
        var last = windowClock()
        var lastLong = last
        while true {
            if let deadline, DispatchTime.now() >= deadline { return }
            // 每帧独立 autoreleasepool：防止长驻收包线程的隐式池滞留
            // Foundation/CoreMedia/VideoToolbox 临时桥接对象（T2 内存治理）。
            try autoreleasepool {
                let (header, payload) = try transport.recvFrame()
                // 计数（packets/lastType/窗口总量）统一在 handleFrame 的锁内做，
                // TCP 与 QUIC 两条路径口径一致。
                try handleFrame(header, payload,
                                window: &winPackets, winFrames: &winFrames,
                                winUpdates: &winUpdates, winBytes: &winBytes)
            }
            let now = windowClock()
            if now - last >= 1_000_000_000 {
                onWindow?(Window(packets: winPackets, frames: winFrames, updates: winUpdates,
                                 bytes: winBytes, seconds: Double(now - last) / 1e9))
                winPackets = 0; winFrames = 0; winUpdates = 0; winBytes = 0
                last = now
            }
            if now - lastLong >= 60_000_000_000 {
                lastLong = now
                onLongWindow?(packets, frames)
            }
        }
    }

    /// QUIC 多流并发收包。握手阶段（onChallenge/onAuthOk 的驱动）仍由本线程
    /// 的归并读完成——认证帧全在 control 流上，握手路径与 TCP 逐字节一致；
    /// authOk 处理完之后才放四路读者并行，之后按 StreamClass 过滤消费归并
    /// 队列：bulk 打满不再拖住 audio/control 的处理（T8 多流隔离的意义所在）。
    /// T2 超时语义：四条流**各自**独立耐受 recvTimeout——audio/video/bulk
    /// 空闲超时（ETIMEDOUT）继续循环等待，用户 10 秒不复制剪贴板/不开音频
    /// 不再是会话死刑；control 流超时（对端可能已消失）或任一流遇到真正
    /// 致命错误（EOF/ECONNRESET/协议错误）才记录 firstError 并立即
    /// transport.close() 唤醒其余读者，防止 group.wait() 挂死。
    private func runMultiStream(deadline: DispatchTime?) throws {
        var firstError: Error?
        // 阶段一：握手（归并读；此刻线上只有 control 帧）。测试驱动的裸
        // pump（requireAuthenticatedTransport == false）没有握手，直接进
        // 阶段二，避免等一个不会来的 authOk。
        if requireAuthenticatedTransport {
            while !isAuthenticated {
                if let deadline, DispatchTime.now() >= deadline { return }
                try autoreleasepool {
                    let (header, payload) = try transport.recvFrame()
                    var w = 0; var f = 0; var u = 0; var b = 0
                    try handleFrame(header, payload, window: &w, winFrames: &f,
                                    winUpdates: &u, winBytes: &b)
                }
            }
            // allowKeepAlive 在 onAuthOk 回调里被调用；这里再兜底一次，保证
            // 认证完成时间同步 ping 一定放行。
            allowKeepAlive()
        }

        // 阶段二：四路读者并行。
        let group = DispatchGroup()
        let errorLock = NSLock()
        let classes = StreamClass.allCases
        for cls in classes {
            group.enter()
            DispatchQueue.global(qos: cls == .video || cls == .control ? .userInitiated : .utility).async {
                [weak self] in
                defer { group.leave() }
                guard let self else { return }
                // 辅助流（audio/video/bulk）空闲超时不算断线；control 流是
                // 会话命脉，超时即按致命错误收场（T2 任务单 Change 2）。
                let auxiliary = cls != .control
                while true {
                    do {
                        // 每帧独立 autoreleasepool：GCD 并发队列工作线程在块返回前
                        // 不会排空线程级池；无此围栏时每帧视频载荷桥接对象永久滞留
                        // （实测 6K ProRes 60fps 64s 泄漏 18.3 GB）。
                        try autoreleasepool {
                            let (header, payload) = try self.transport.recvFrame(from: cls)
                            var w = 0; var f = 0; var u = 0; var b = 0
                            try self.handleFrame(header, payload,
                                                 window: &w, winFrames: &f,
                                                 winUpdates: &u, winBytes: &b)
                        }
                    } catch {
                        if auxiliary, Self.isIdleTimeout(error) { continue }
                        // 断线/协议错误：记住第一个错误作为 run() 的抛出值，
                        // 并关传输唤醒其余三条读者立刻收场（先到者定错型，
                        // 后到者 firstError 已被占）。deadline 到点走的是上面
                        // 的 close-then-return，不经过这里。
                        errorLock.lock()
                        if firstError == nil { firstError = error }
                        errorLock.unlock()
                        self.transport.close()
                        return
                    }
                }
            }
        }

        // 窗口统计从循环搬到这里：多流模式下 1 s 定时器汇总共享计数。
        var last = windowClock()
        var lastLong = last
        while true {
            if let deadline, DispatchTime.now() >= deadline {
                // 与 TCP 路径同语义：到点正常返回，先关传输好让读者收场。
                transport.close()
                _ = group.wait(timeout: .now() + 5)
                return
            }
            let waitResult = group.wait(timeout: .now() + 0.2)
            if waitResult == .success { break }
            let now = windowClock()
            if now - last >= 1_000_000_000 {
                let (wp, wf, wu, wb) = takeWindowCounters()
                onWindow?(Window(packets: wp, frames: wf, updates: wu,
                                 bytes: wb, seconds: Double(now - last) / 1e9))
                last = now
            }
            if now - lastLong >= 60_000_000_000 {
                lastLong = now
                counterLock.lock()
                let (p, f) = (packets, frames)
                counterLock.unlock()
                onLongWindow?(p, f)
            }
        }
        errorLock.lock()
        let err = firstError
        errorLock.unlock()
        if let err {
            // ECONNRESET（对端正常关闭/close）与 TCP 单循环的收场一致：抛出，
            // 由调用方判型。
            throw err
        }
    }

    /// 空闲超时判型：QUIC 归并读超时抛 POSIXError(.ETIMEDOUT)；底层 NWError
    /// 与 NSError(POSIX domain) 形态归一进来（与 normalizeTransportError 的
    /// 判型面一致）。真正的 EOF/ECONNRESET/协议错误不在其列。
    private static func isIdleTimeout(_ error: Error) -> Bool {
        if let p = error as? POSIXError { return p.code == .ETIMEDOUT }
        if let nw = error as? NWError, case .posix(.ETIMEDOUT) = nw { return true }
        if let ns = error as NSError?, ns.domain == NSPOSIXErrorDomain, ns.code == Int(ETIMEDOUT) {
            return true
        }
        return false
    }

    private func takeWindowCounters() -> (packets: Int, frames: Int, updates: Int, bytes: Int) {
        counterLock.lock()
        defer { counterLock.unlock() }
        let p = winPacketsTotal
        let f = winFramesTotal
        let u = winUpdatesTotal
        let b = winBytesTotal
        winPacketsTotal = 0
        winFramesTotal = 0
        winUpdatesTotal = 0
        winBytesTotal = 0
        return (p, f, u, b)
    }
    private var winPacketsTotal = 0
    private var winFramesTotal = 0
    private var winUpdatesTotal = 0
    private var winBytesTotal = 0
    /// 上一帧 tile/rawTile 更新的 ptsMicros（判重用；多分片共享同一 pts）。
    private var lastTileUpdatePtsMicros: Int64 = .min

    /// 包类型分派：TCP 单循环与 QUIC 多流读者共用。流的等级由发送端路由
    /// 决定（format/frame/tileFrame 同在 video 流上保持 T9 线序），这里不再
    /// 校验等级——等级错了也只是语义错序，帧本身仍被完整校验/解密。
    private func handleFrame(_ header: PacketHeader, _ payload: Data,
                             window: inout Int, winFrames: inout Int,
                             winUpdates: inout Int, winBytes: inout Int) throws {
        counterLock.lock()
        lastType = header.type
        packets += 1
        winPacketsTotal += 1
        winBytesTotal += payload.count
        counterLock.unlock()
        window += 1
        winBytes += payload.count
        switch header.type {
        case .command, .input, .config, .authExchange, .authResponse, .heartbeat, .unknown, .micAudio:
            break  // client never receives these, needs no action, or predates us
        case .authChallenge:
            try onChallenge?(payload)
        case .authOk:
            try onAuthOk?(header, payload)
            counterLock.lock()
            authenticated = true
            counterLock.unlock()
        case .format:
            try requireSession()
            if let f = StreamFormat.decode(payload) {
                try decoder.configure(f)
                onFormat?(f)
            }
        case .frame:
            try requireSession()
            counterLock.lock()
            frames += 1
            winFramesTotal += 1
            winUpdatesTotal += 1
            counterLock.unlock()
            winFrames += 1
            winUpdates += 1
            noteKeyframeArrival(header)
            decoder.decode(payload, ptsMicros: header.ptsMicros)
        case .tileFrame:
            // T9 hybrid 4:4:4: lossless dirty-rect patches. The decoder
            // drops them unless a hybrid444 format packet was configured
            // (the wire contract: tiles only exist on negotiated
            // sessions), so a non-hybrid session that somehow received
            // type 17 cannot touch the screen. This case exists because
            // PacketType gained an enum member and the switch must stay
            // exhaustive — the pump adds no logic of its own beyond the
            // session gate.
            try requireSession()
            noteTileDisplayUpdate(ptsMicros: header.ptsMicros, winUpdates: &winUpdates)
            decoder.handleTileFrame(payload: payload, ptsMicros: header.ptsMicros)
        case .rawTileFrame:
            // gpu-raw (T3)：与 .tileFrame 同构——会话门禁后原样转交解码器，
            // 泵不加自己的逻辑。未协商 gpuRawTile 的会话在
            // handleRawTileFrame 里（RawTileCodec.validate 之前）就被静默
            // 丢弃，type 20 不可能触碰屏幕。
            try requireSession()
            noteTileDisplayUpdate(ptsMicros: header.ptsMicros, winUpdates: &winUpdates)
            decoder.handleRawTileFrame(payload: payload, ptsMicros: header.ptsMicros)
        case .audio:
            try requireSession()
            onAudio?(payload)
        case .clipboard:
            try requireSession()
            onClipboard?(payload)
        case .fileTransfer:
            try requireSession()
            onFileTransfer?(payload)
        case .capability:
            // T11 能力通告：与 clipboard/fileTransfer 同为会话内包，认证后
            // 才可能出现；handler 在 authOk 接线阶段已就位，直接调用。
            try requireSession()
            onCapability?(payload)
        case .clipboardRequest:
            // T11 懒拉取请求（payload 是 promise request 帧）。分派进既有
            // onClipboard 回调：GUI/CLI 现有接线零改动即可把请求送到
            // ClipboardSync，旧对端永远不会收到这个类型。
            try requireSession()
            onClipboard?(payload)
        case .notice:
            if let text = String(data: payload, encoding: .utf8), !text.isEmpty {
                onNotice?(text)
            }
        case .cursor:
            // T7: only after the session is sealed, like every other
            // server→client content packet. A payload that fails the
            // CursorPacket validation (oversized dimensions, length
            // mismatch) is dropped silently — an old-style forged or
            // corrupt frame must not disturb the session.
            try requireSession()
            if let cursorPacket = CursorPacket.decode(payload) {
                onCursor?(cursorPacket)
            }
        case .timeSync:
            handleTimeSync(header, payload, decoder: decoder)
        }
    }

    /// 一帧 tile/rawTile 可能被拆成多个分包，共享同一个 capture ptsMicros；
    /// 有效展示更新按 pts 去重计数，避免大脏区把 fps 成倍放大。
    private func noteTileDisplayUpdate(ptsMicros: Int64, winUpdates: inout Int) {
        counterLock.lock()
        let fresh = ptsMicros != lastTileUpdatePtsMicros
        if fresh {
            lastTileUpdatePtsMicros = ptsMicros
            winUpdatesTotal += 1
        }
        counterLock.unlock()
        if fresh { winUpdates += 1 }
    }

    /// Called after the client has installed its session ciphers.
    func allowKeepAlive() {
        keepAliveLock.lock()
        keepAliveAllowed = true
        keepAliveLock.unlock()
    }

    private var isAuthenticated: Bool {
        counterLock.lock()
        defer { counterLock.unlock() }
        return authenticated
    }

    private var allowsKeepAlive: Bool {
        keepAliveLock.lock()
        defer { keepAliveLock.unlock() }
        return keepAliveAllowed
    }

    private func requireSession() throws {
        guard requireAuthenticatedTransport else { return }
        counterLock.lock()
        let ok = authenticated
        counterLock.unlock()
        guard ok, transport.hasSessionCipher else { throw POSIXError(.EPROTO) }
    }
}
