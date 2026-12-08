import Foundation
import Network
import Security
import CryptoKit

// MARK: - T10 传输抽象
//
// SessionTransport 是 Server / SessionPump / 握手助手看到的唯一接口，TCP 与
// QUIC 在这一层之后不可区分。TCP 路径（v0.18.0 线序、心跳、认证、T4 fd 安全）
// 逐字节保持不变；QUIC 是显式选项（--transport quic / auto），仅 macOS 26+
// 可用——客户端发起多流只有 26+ 的 Swift 绑定有入口。双端实测完成之前 QUIC
// 不得成为默认；多流隔离数据见 docs/reports/2026-12-07-m3-spikes.md。

/// 一条会话连接里的逻辑流等级。QUIC 上是四条独立双向流；TCP 上复用单条流，
/// 靠帧头 type 区分（线序与 T10 之前一致）。
enum StreamClass: UInt8, CaseIterable, Equatable {
    case control = 0   // 最高优：输入、命令、光标、心跳、时钟、认证、config、notice
    case audio = 1
    case video = 2     // format/frame/tileFrame 必须同流同序（T9 tiles 线序前提）
    case bulk = 3      // 剪贴板与文件

    /// 流上第一个字节（T8 探针 'C'/'A'/'V'/'B' 约定），接收端按它挂流。
    var tag: UInt8 {
        switch self {
        case .control: return UInt8(ascii: "C")
        case .audio: return UInt8(ascii: "A")
        case .video: return UInt8(ascii: "V")
        case .bulk: return UInt8(ascii: "B")
        }
    }

    static func fromTag(_ byte: UInt8) -> StreamClass? {
        StreamClass.allCases.first { $0.tag == byte }
    }

    /// 包类型 → 流等级（纯函数，测试钉住）：认证全在 control（时序不能被
    /// bulk 插队）；capability/clipboardRequest 走 control——请求不能排在
    /// 它触发的 bulk 传输后面。
    static func streamClass(for type: PacketType) -> StreamClass {
        switch type {
        case .format, .frame, .tileFrame: return .video
        case .audio: return .audio
        case .clipboard, .fileTransfer: return .bulk
        case .heartbeat, .timeSync, .input, .command, .authChallenge, .authResponse,
             .authOk, .authExchange, .config, .notice, .cursor, .unknown,
             .capability, .clipboardRequest:
            return .control
        }
    }
}

/// 一条已认证（或待认证）会话的传输抽象。语义基线：send 顺序 == 线序
/// （nonce 顺序 == 线序）；recvFrame 返回完整一帧（20 字节头 + payload，按
/// FLAG_ENCRYPTED 解密）；setSessionCiphers 一次性原子安装（authOk 之后），
/// 不会观察到半 re-key 状态。
protocol SessionTransport: AnyObject {
    /// 底层 TCP 连接（如果有）。仍以 TCPConnection 为参数的组件只在非 nil 时
    /// 挂接；QUIC 会话上为 nil，组件显式降级并打日志，而不是静默丢弃。
    var tcpConnection: TCPConnection? { get }
    /// 发送一整帧（packet(...) 的结果）。
    func send(_ data: Data) throws
    /// T4 帧快速路径：header/payload 分量直发，不拼整帧。
    func send(header pkt: PacketHeader, payload: Data) throws
    /// 读一帧；合并所有入站流（QUIC 四路归并），流内顺序不变。
    func recvFrame() throws -> (PacketHeader, Data)
    /// 按流等级读一帧（QUIC 多流并发收包；TCP 上等价于 recvFrame）。
    func recvFrame(from streamClass: StreamClass) throws -> (PacketHeader, Data)
    /// 最多等 `seconds` 秒看有没有数据可读（不消费）。握手里的可选帧等待。
    func waitReadable(seconds: Int) -> Bool
    /// 会话读超时（秒）；静默 10 秒 = 对端消失。
    func setRecvTimeout(_ seconds: Int)
    func setSessionCiphers(send: SessionCipher?, recv: SessionCipher?)
    /// 双向都装了会话密钥才算 true；跳过握手的对端不能发明文帧。
    var hasSessionCipher: Bool { get }
    /// TLS 协商版本（tls_protocol_version_t rawValue；0x0304 = TLS 1.3）。
    /// TCP 路径无 TLS，默认 0；QUIC 回环测试用它钉住 TLS 1.3。
    var negotiatedTLSVersion: UInt16 { get }
    /// 幂等关闭；进行中的 I/O 以错误收场而不是永远挂着。
    func close()
}

extension SessionTransport {
    /// 单流传输（TCP）的默认实现：所有等级都从同一条流读。
    func recvFrame(from streamClass: StreamClass) throws -> (PacketHeader, Data) {
        try recvFrame()
    }
    var negotiatedTLSVersion: UInt16 { 0 }
}

// MARK: - LegacyTCPTransport

/// TCPConnection 的透传包装：每个调用原样转发，线序与直接使用 TCPConnection
/// 完全一致（QUICTransportTests 有逐项等价回归）。
final class LegacyTCPTransport: SessionTransport, @unchecked Sendable {
    let connection: TCPConnection

    init(_ connection: TCPConnection) { self.connection = connection }

    var tcpConnection: TCPConnection? { connection }
    func send(_ data: Data) throws { try connection.send(data) }
    func send(header pkt: PacketHeader, payload: Data) throws {
        try connection.send(header: pkt, payload: payload)
    }
    func recvFrame() throws -> (PacketHeader, Data) { try connection.recvFrame() }
    func waitReadable(seconds: Int) -> Bool { connection.waitReadable(seconds: seconds) }
    func setRecvTimeout(_ seconds: Int) { connection.setRecvTimeout(seconds) }
    func setSessionCiphers(send: SessionCipher?, recv: SessionCipher?) {
        connection.setSessionCiphers(send: send, recv: recv)
    }
    var hasSessionCipher: Bool { connection.hasSessionCipher }
    func close() { connection.close() }
}

// MARK: - QUIC 每流子密钥与自签身份

/// QUIC 四路的会话子密钥：输入与 TCP 路径相同（握手导出的方向密钥），再用
/// HKDF 展开一次，info 带流等级与方向——各流独立 nonce 空间永不撞车（同密钥
/// 同 nonce 复用对 ChaCha20-Poly1305 是致命的）。握手协议一个字节都没变。
func deriveStreamKeys(sessionKey: SymmetricKey, streamClass: StreamClass,
                       infoSuffix: String) -> SymmetricKey {
    let ikm = sessionKey.withUnsafeBytes { Data($0) }
    return HKDF<SHA256>.deriveKey(
        inputKeyMaterial: SymmetricKey(data: ikm),
        salt: Data("boltkvm quic stream".utf8),
        info: Data("boltkvm quic \(streamClass.rawValue) \(infoSuffix)".utf8),
        outputByteCount: 32)
}

/// 运行时自签证书（openssl → 临时 PKCS#12 → SecPKCS12Import），用完即删，
/// 不落盘不入库。TLS 1.3 只管链路加密；机器身份由其上的应用层 PSK 握手仲裁。
/// 失败返回 nil，调用方降级（auto 回 TCP，quic 报错退出）。
func makeQUICIdentity() -> sec_identity_t? {
    let openssl = ["/usr/bin/openssl", "/opt/homebrew/bin/openssl", "/usr/local/bin/openssl"]
        .first { FileManager.default.isExecutableFile(atPath: $0) }
    guard let openssl else {
        log("quic: openssl CLI not found; QUIC transport unavailable")
        return nil
    }
    let dir = NSTemporaryDirectory() + "boltkvm-quic-cert-\(Int.random(in: 100_000...999_999))"
    let key = dir + "/key.pem", crt = dir + "/cert.pem", p12 = dir + "/bundle.p12"
    let pass = "boltkvm-quic-identity"

    func run(_ args: [String], step: String) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: openssl)
        p.arguments = args
        let errPipe = Pipe()
        p.standardError = errPipe
        p.standardOutput = FileHandle.nullDevice
        do { try p.run() } catch {
            log("quic: openssl \(step) spawn failed: \(error)")
            return false
        }
        p.waitUntilExit()
        if p.terminationStatus != 0 {
            let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            log("quic: openssl \(step) exited \(p.terminationStatus): \(err.suffix(300))")
        }
        return p.terminationStatus == 0
    }

    let created = (try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)) != nil
    defer { try? FileManager.default.removeItem(atPath: dir) }
    guard created,
          run(["req", "-x509", "-newkey", "rsa:2048", "-nodes",
               "-keyout", key, "-out", crt, "-days", "2",
               "-subj", "/CN=boltkvm-quic", "-sha256"], step: "req"),
          run(["pkcs12", "-export", "-inkey", key, "-in", crt,
               "-out", p12, "-passout", "pass:\(pass)", "-name", "boltkvm-quic"], step: "pkcs12")
    else { return nil }
    let data = (try? Data(contentsOf: URL(fileURLWithPath: p12))) ?? Data()
    guard !data.isEmpty else { return nil }
    var items: CFArray?
    let status = SecPKCS12Import(data as CFData,
                                 [kSecImportExportPassphrase as String: pass] as CFDictionary, &items)
    guard status == errSecSuccess,
          let identity = (items as? [[String: Any]])?.first?[kSecImportItemIdentity as String] as! SecIdentity? else {
        log("quic: SecPKCS12Import failed (\(status))")
        return nil
    }
    return sec_identity_create(identity)
}

// MARK: - QUICTransport（无门控门面）
//
// 编译期门控：macOS 26 绑定类型（NetworkListener<QUIC> / NetworkConnection<QUIC>
// / QUIC.Stream）只出现在下方 @available(macOS 26.0, *) 的 QUICEngine 内；
// QUICEngine 直接满足 SessionTransport / QUICListenerHandle（签名里没有
// macOS 26 类型）。无门控门面只持有一个 existential 转发（Swift 的 stored
// property 不能带可用性标注）；运行时 #available 检查只在工厂入口出现一次。

var quicTransportAvailable: Bool {
    if #available(macOS 26.0, *) { return true }
    return false
}

enum QUICTransportError: Error, CustomStringConvertible {
    case unavailable           // macOS < 26 或引擎未装配
    case handshakeTimeout
    case streamSetupFailed(String)
    case identityUnavailable

    var description: String {
        switch self {
        case .unavailable:
            return "QUIC transport requires macOS 26+ (classic NWProtocolQUIC has no client-stream API)"
        case .handshakeTimeout: return "QUIC handshake timed out"
        case .streamSetupFailed(let why): return "QUIC stream setup failed: \(why)"
        case .identityUnavailable: return "QUIC self-signed identity could not be created"
        }
    }
}

/// NWError / NSError(POSIX domain) → POSIXError，QUIC 路径与 TCP 路径的失败
/// 语义对齐（调用方按 ECONNRESET/EACCES 判型不用写两套）；DNS/TLS 错误不是
/// POSIX 语义，原样上抛。
func normalizeTransportError(_ error: Error) -> Error {
    if let p = error as? POSIXError { return p }
    if let nw = error as? NWError {
        switch nw {
        case .posix(let code): return POSIXError(code)
        default: return error
        }
    }
    if let posixCode = (error as NSError?)?.code, error._domain == NSPOSIXErrorDomain,
       let code = POSIXErrorCode(rawValue: Int32(truncatingIfNeeded: posixCode)) {
        return POSIXError(code)
    }
    return error
}

/// macOS 26 监听句柄的下游接口（QUICTransport.Handle 的本体；server-only
/// 成员，客户端引擎不经过这里）。
protocol QUICListenerHandle: AnyObject {
    /// 等一条连接 + 四条流就位；nil = 超时（监听继续活着，可再等）。
    func waitConnection(timeoutSeconds: Double) throws -> QUICTransport?
    /// 实际绑定的 UDP 端口（port 0 = 内核分配；回环测试用它拿端口）。
    var boundPort: UInt16? { get }
    func close()
}

final class QUICTransport: SessionTransport, @unchecked Sendable {
    private let engine: any SessionTransport   // QUICEngine，仅在 macOS 26 工厂装配

    fileprivate init(engine: any SessionTransport) { self.engine = engine }

    var tcpConnection: TCPConnection? { nil }
    var hasSessionCipher: Bool { engine.hasSessionCipher }
    var negotiatedTLSVersion: UInt16 { engine.negotiatedTLSVersion }
    func send(_ data: Data) throws { try engine.send(data) }
    func send(header pkt: PacketHeader, payload: Data) throws { try engine.send(header: pkt, payload: payload) }
    func recvFrame() throws -> (PacketHeader, Data) { try engine.recvFrame() }
    func recvFrame(from streamClass: StreamClass) throws -> (PacketHeader, Data) {
        try engine.recvFrame(from: streamClass)
    }
    func waitReadable(seconds: Int) -> Bool { engine.waitReadable(seconds: seconds) }
    func setRecvTimeout(_ seconds: Int) { engine.setRecvTimeout(seconds) }
    func setSessionCiphers(send: SessionCipher?, recv: SessionCipher?) {
        engine.setSessionCiphers(send: send, recv: recv)
    }
    func close() { engine.close() }

    typealias Handle = any QUICListenerHandle

    /// 客户端发起：连一条 QUIC 连接，开满四条流并打上等级标签。失败（对端
    /// 不是 QUIC / 端口不通 / 握手超时）直接抛错；auto 语义由调用方降级到 TCP。
    static func connect(host: String, port: UInt16, timeoutSeconds: Double = 6) throws -> QUICTransport {
        guard #available(macOS 26.0, *) else { throw QUICTransportError.unavailable }
        let sem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var made: (any SessionTransport)?
        nonisolated(unsafe) var thrown: Error?
        Task {
            do {
                made = try await QUICEngine.connectAsClient(host: host, port: port, timeoutSeconds: timeoutSeconds)
            } catch {
                thrown = normalizeTransportError(error)
            }
            sem.signal()
        }
        sem.wait()
        if let thrown { throw thrown }
        guard let made else { throw QUICTransportError.streamSetupFailed("engine missing") }
        return QUICTransport(engine: made)
    }

    /// 长驻监听句柄：证书与监听只装配一次，waitConnection 可按小超时反复
    /// 调用（auto 模式的轮询切片），close 释放端口。
    static func prepareListener(port: UInt16, bindSpec: String,
                                txtRecord: [String: String]?) throws -> Handle {
        guard #available(macOS 26.0, *) else { throw QUICTransportError.unavailable }
        guard let identity = makeQUICIdentity() else { throw QUICTransportError.identityUnavailable }
        let engine = QUICEngine(isClient: false)
        try engine.startListener(port: port, bindSpec: bindSpec, identity: identity, txtRecord: txtRecord)
        return engine
    }
}

/// 一条 QUIC 会话（服务端含监听）的完整状态：证书与 NetworkListener 只装配
/// 一次、连接逐条接入同一引擎；每流一条串行发送管道 + 一对 HKDF 子密钥，
/// 入站帧重组解密后进共享归并队列。wire 帧形状与 TCP 逐字节一致（20 字节头
/// + seal(body) + tag），认证握手原样跑在 control 流上。
@available(macOS 26.0, *)
final class QUICEngine: SessionTransport, QUICListenerHandle, @unchecked Sendable {
    /// 单次 stream.send 分片上限：T8 实测 ≥1 MiB 偶发 ETIMEDOUT，256 KiB 全程
    /// 稳定（docs/reports/2026-12-07-m3-spikes.md 偏差记录 5）。
    static let sendChunkBytes = 256 * 1024

    var tcpConnection: TCPConnection? { nil }   // QUIC 会话没有底层 TCP 连接
    private let isClient: Bool
    private let sendQueues: [StreamClass: DispatchQueue]   // 每流串行发送管道
    private let cipherLock = NSLock()
    private var sendCiphers: [StreamClass: SessionCipher] = [:]
    private var recvCiphers: [StreamClass: SessionCipher] = [:]
    private let streamLock = NSLock()
    private var streams: [StreamClass: QUIC.Stream<QUICStream>] = [:]
    private var registeredLanes: Set<StreamClass> = []
    // 归并入站队列：服务端/握手按到达顺序消费，客户端多流按等级过滤，不并存。
    private let mergedLock = NSLock()
    private var mergedQueue: [(streamClass: StreamClass, header: PacketHeader, payload: Data)] = []
    private var mergedEOF = false
    private var mergedError: Error?
    private let mergedSignal = DispatchSemaphore(value: 0)
    private let stateLock = NSLock()
    private var recvTimeout: Int = TCPConnection.sessionRecvTimeout
    private nonisolated(unsafe) var connection: NetworkConnection<QUIC>?
    private nonisolated(unsafe) var listenerRunner: Task<Void, Never>?
    private var closedFlag = false
    private let readerLock = NSLock()
    private var readerTasks: [Task<Void, Never>] = []
    private(set) var negotiatedTLSVersion: UInt16 = 0
    // 监听侧状态（server-only）。acceptGeneration 在每条连接的四条流就位时 +1。
    private var listener: NetworkListener<QUIC>?
    private let ready = DispatchSemaphore(value: 0)
    private let acceptLock = NSLock()
    private nonisolated(unsafe) var listenerFailed: Error?
    private var acceptGeneration = 0

    init(isClient: Bool) {
        self.isClient = isClient
        var queues: [StreamClass: DispatchQueue] = [:]
        for cls in StreamClass.allCases {
            queues[cls] = DispatchQueue(label: "boltkvm.quic.send.\(cls)")
        }
        sendQueues = queues
    }

    // MARK: server listener

    /// 装配并启动监听（Bonjour TXT 可选）。证书与监听只装配一次，waitConnection
    /// 可按小超时反复调用（auto 模式的轮询切片）。
    func startListener(port: UInt16, bindSpec: String, identity: sec_identity_t,
                       txtRecord: [String: String]?) throws {
        let params = NWParameters()
        params.requiredLocalEndpoint = try Self.endpoint(for: try resolveBindAddress(bindSpec), port: port)
        // 不设 allowLocalEndpointReuse：实测它与 QUIC 连接的路径选择冲突
        // （accept 出来的连接 waiting(ENETDOWN)，握手 ETIMEDOUT）。端口占用
        // 让监听直接失败（auto 模式按瞬时错误重试）。
        let made: NetworkListener<QUIC>
        if let txtRecord {
            var serviceTXT = NWTXTRecord()
            for (k, v) in txtRecord { serviceTXT.setEntry(.string(v), for: k) }
            made = try NetworkListener<QUIC>(
                for: .bonjour(name: nil, type: DiscoveryConstants.serviceType, txtRecord: serviceTXT),
                using: .parameters(initialParameters: params) { Self.makeOptions(identity: identity, trustPeer: false) })
        } else {
            made = try NetworkListener<QUIC>(
                for: nil,
                using: .parameters(initialParameters: params) { Self.makeOptions(identity: identity, trustPeer: false) })
        }
        listener = made
        made.onStateUpdate { [weak self] _, state in
            switch state {
            case .ready: self?.ready.signal()
            case .failed(let e): self?.markListenerFailed(e)
            default: break
            }
        }
        // 连接处理器闭包持有 engine 到会话结束（处理器提前返回会被框架拆连接
        // ——握手能过、数据能发，~100ms 后两端 ETIMEDOUT）。
        let runner = Task { [weak self] in
            do {
                try await made.run { [weak self] conn in
                    guard let self else { return }
                    await self.adopt(connection: conn)
                }
            } catch {
                self?.markListenerFailed(error)
            }
        }
        listenerRunner = runner
        guard ready.wait(timeout: .now() + 5) == .success, listenerFailed == nil else {
            runner.cancel()
            throw listenerFailed ?? QUICTransportError.streamSetupFailed("listener not ready")
        }
    }

    private func markListenerFailed(_ error: Error) {
        acceptLock.lock()
        if listenerFailed == nil { listenerFailed = error }
        acceptLock.unlock()
        ready.signal()
    }

    /// 等一条连接 + 四条流就位；nil = 超时或监听已失败（监听继续活着，可再等）。
    func waitConnection(timeoutSeconds: Double) throws -> QUICTransport? {
        acceptLock.lock()
        let gen = acceptGeneration
        let failed = listenerFailed != nil
        acceptLock.unlock()
        if failed { return nil }
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(0.05, timeoutSeconds) * 1e9)
        func adopted() -> Bool {
            acceptLock.lock(); defer { acceptLock.unlock() }
            return acceptGeneration > gen
        }
        while !adopted(), DispatchTime.now().uptimeNanoseconds < deadline {
            usleep(20_000)
        }
        return adopted() ? QUICTransport(engine: self) : nil
    }

    /// 实际绑定的 UDP 端口（port 0 = 内核分配；回环测试用它拿端口）。
    var boundPort: UInt16? { listener?.port?.rawValue }

    // MARK: ciphers

    var hasSessionCipher: Bool {
        // 四路的 recv 子密钥都装好了才算（与 TCPConnection 的双向判定对应）。
        cipherLock.lock(); defer { cipherLock.unlock() }
        return StreamClass.allCases.allSatisfy { sendCiphers[$0] != nil && recvCiphers[$0] != nil }
    }

    /// 一次性安装（与 TCPConnection.setSessionCiphers 同协议点：authOk 之后）。
    /// 客户端发送用 c2s、服务端用 s2c，两端派生规则对称，各流密钥一致。
    func setSessionCiphers(send: SessionCipher?, recv: SessionCipher?) {
        guard let send, let recv, let sendRaw = send.rawKey, let recvRaw = recv.rawKey else { return }
        cipherLock.lock()
        for cls in StreamClass.allCases {
            sendCiphers[cls] = SessionCipher(key: deriveStreamKeys(
                sessionKey: sendRaw, streamClass: cls, infoSuffix: isClient ? "c2s" : "s2c"))
            recvCiphers[cls] = SessionCipher(key: deriveStreamKeys(
                sessionKey: recvRaw, streamClass: cls, infoSuffix: isClient ? "s2c" : "c2s"))
        }
        cipherLock.unlock()
    }

    // MARK: send

    func send(header pkt: PacketHeader, payload: Data) throws {
        try submit(on: StreamClass.streamClass(for: pkt.type),
                   headerData: PacketHeader(type: pkt.type, flags: pkt.flags, ptsMicros: pkt.ptsMicros,
                                            payloadLength: UInt32(payload.count)).encode(),
                   body: payload)
    }

    func send(_ frame: Data) throws {
        guard frame.count >= HEADER_SIZE,
              let head = PacketHeader.decode(frame.prefix(HEADER_SIZE)) else {
            // 不可解的头没有流等级可路由：按 control 直通（普通会话不会走到）。
            try submit(on: .control, headerData: frame, body: Data())
            return
        }
        let body = frame.subdata(in: HEADER_SIZE..<frame.count)
        try submit(on: StreamClass.streamClass(for: head.type),
                   headerData: PacketHeader(type: head.type, flags: head.flags,
                                            ptsMicros: head.ptsMicros,
                                            payloadLength: UInt32(body.count)).encode(),
                   body: body)
    }

    /// 提交一个已 seal 的帧（header + ciphertext + tag 分片提交）。queue.sync
    /// 保证同一流上调用顺序 == 线上字节顺序，与 TCPConnection 的「seal 与写
    /// 同锁」语义一致；bulk 打满时自然形成背压（超时由 idleTimeout 30 s 兜底）。
    private func submit(on cls: StreamClass, headerData: Data, body: Data) throws {
        guard let queue = sendQueues[cls] else { throw POSIXError(.EBADF) }
        cipherLock.lock()
        let cipher = sendCiphers[cls]
        cipherLock.unlock()
        let (sealedHeader, sealedBody, sealedTag) =
            cipher.map { $0.seal(header: headerData, body: body) } ?? (headerData, body, Data())
        // ChaChaPoly.SealedBox.ciphertext 是 combined 的切片（startIndex=12）：
        // 分片 subdata 用绝对索引，必须先 Data(...) 拷贝重定基，否则 slice 上
        // 0..<count 直接越界崩溃（2026-12-07 实测）。
        let headData = Data(sealedHeader), bodyData = Data(sealedBody), tagData = Data(sealedTag)
        nonisolated(unsafe) var thrown: Error?
        let sem = DispatchSemaphore(value: 0)
        queue.sync {
            streamLock.lock()
            let s = streams[cls]
            streamLock.unlock()
            let task = Task {
                do {
                    guard let s else { throw POSIXError(.EBADF) }
                    try await s.send(headData)
                    var offset = 0
                    while offset < bodyData.count {
                        let end = min(offset + Self.sendChunkBytes, bodyData.count)
                        try await s.send(bodyData.subdata(in: offset..<end))
                        offset = end
                    }
                    if !tagData.isEmpty { try await s.send(tagData) }
                } catch { thrown = normalizeTransportError(error) }
                sem.signal()
            }
            sem.wait()
            _ = task
        }
        if let thrown { throw thrown }
    }

    // MARK: receive（归并队列）

    private func pushMerged(cls: StreamClass, header: PacketHeader, payload: Data) {
        mergedLock.lock()
        mergedQueue.append((cls, header, payload))
        mergedLock.unlock()
        mergedSignal.signal()
    }

    private func noteSessionEOF(_ error: Error?) {
        mergedLock.lock()
        mergedEOF = true
        if let error, mergedError == nil { mergedError = error }
        mergedLock.unlock()
        mergedSignal.signal()
    }

    /// 归并读公共循环：`match` 取第一帧（归并读）或按等级过滤（多流并发收包
    /// ——一条大视频帧不会拖住 audio/bulk 的消费）。超时 ETIMEDOUT，会话结束
    /// ECONNRESET。
    private func recvFrame(where match: (StreamClass) -> Bool) throws -> (PacketHeader, Data) {
        stateLock.lock(); let timeout = recvTimeout; stateLock.unlock()
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(0, timeout)) * 1_000_000_000
        while true {
            mergedLock.lock()
            if let idx = mergedQueue.firstIndex(where: { match($0.streamClass) }) {
                let next = mergedQueue.remove(at: idx)
                mergedLock.unlock()
                return (next.header, next.payload)
            }
            let dead = mergedEOF, err = mergedError
            mergedLock.unlock()
            if let err { throw err }
            if dead { throw POSIXError(.ECONNRESET) }
            let now = DispatchTime.now().uptimeNanoseconds
            if now >= deadline { throw POSIXError(.ETIMEDOUT) }
            let remainingMs = Int((deadline - now) / 1_000_000)
            _ = mergedSignal.wait(timeout: .now() + Double(min(1000, max(1, remainingMs))) / 1000.0)
        }
    }

    /// 归并读：所有流的帧按到达顺序出队（服务端读循环 + 客户端握手阶段）。
    func recvFrame() throws -> (PacketHeader, Data) {
        try recvFrame(where: { _ in true })
    }

    /// 按流等级读：只出队该等级的帧（SessionPump 的多流并发收包）。
    func recvFrame(from cls: StreamClass) throws -> (PacketHeader, Data) {
        try recvFrame(where: { $0 == cls })
    }

    func waitReadable(seconds: Int) -> Bool {
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(0, seconds)) * 1_000_000_000
        while true {
            mergedLock.lock()
            let hasData = !mergedQueue.isEmpty || mergedEOF
            mergedLock.unlock()
            if hasData { return true }
            let now = DispatchTime.now().uptimeNanoseconds
            if now >= deadline { return false }
            let remainingMs = Int((deadline - now) / 1_000_000)
            _ = mergedSignal.wait(timeout: .now() + Double(min(1000, max(1, remainingMs))) / 1000.0)
        }
    }

    func setRecvTimeout(_ seconds: Int) {
        stateLock.lock(); recvTimeout = max(0, seconds); stateLock.unlock()
    }

    /// 幂等关闭：每条流走自己的发送管道发优雅 FIN（尽力而为），随后结束
    /// 监听任务与读者任务。新绑定没有显式 cancel——连接级关闭 = 四条流
    /// endOfStream，对端读者随之 EOF。
    func close() {
        stateLock.lock()
        let first = !closedFlag
        closedFlag = true
        let runner = listenerRunner
        listenerRunner = nil
        stateLock.unlock()
        guard first else { return }
        streamLock.lock()
        let streams = self.streams
        self.streams = [:]
        registeredLanes = []
        streamLock.unlock()
        for (cls, s) in streams {
            sendQueues[cls]?.async { Task { try? await s.send(Data(), endOfStream: true) } }
        }
        runner?.cancel()
        noteSessionEOF(POSIXError(.ECONNRESET))
        readerLock.lock()
        let tasks = readerTasks
        readerTasks = []
        readerLock.unlock()
        for t in tasks { t.cancel() }
    }

    // MARK: 入站流读取

    /// 从缓冲头剥出一个完整帧。payloadLength 已含 16B 认证 tag（与
    /// TCPConnection.recvFrame 一致——多加 16 会让读端永远等不到帧尾）；
    /// 不完整返回 nil，超上限抛 EBADMSG。
    private static func popFrame(_ carry: inout Data) throws -> (header: PacketHeader, headerData: Data, body: Data)? {
        guard carry.count >= HEADER_SIZE,
              let head = PacketHeader.decode(carry.prefix(HEADER_SIZE)) else { return nil }
        let bodyLen = Int(head.payloadLength)
        guard head.payloadLength <= UInt32(TCPConnection.maxPayload) else { throw POSIXError(.EBADMSG) }
        guard carry.count >= HEADER_SIZE + bodyLen else { return nil }
        // dropFirst/prefix + Data(...) 重定基：carry 会一直 removeSubrange，
        // 绝对索引迟早踩 slice 陷阱。
        let hd = Data(carry.prefix(HEADER_SIZE))
        let body = Data(carry.dropFirst(HEADER_SIZE).prefix(bodyLen))
        carry = Data(carry.dropFirst(HEADER_SIZE + bodyLen))
        return (head, hd, body)
    }

    /// 帧解密：加密帧必须已装 recv 子密钥；装了密钥之后来的明文帧是协议
    /// 错误——与 TCPConnection.recvFrame 的判定一致。
    private func decrypt(_ head: PacketHeader, _ hd: Data, _ body: Data, cls: StreamClass) throws -> Data {
        cipherLock.lock()
        let cipher = recvCiphers[cls]
        cipherLock.unlock()
        if head.flags & FLAG_ENCRYPTED != 0 {
            guard let cipher else { throw POSIXError(.EPROTO) }
            return try cipher.open(header: hd, body: body)
        }
        guard cipher == nil else { throw POSIXError(.EPROTO) }
        return body
    }

    /// 一条入站流的读取循环：按帧长重组、解密、派发进归并队列。流内顺序
    /// 保持；跨流到达顺序即归并顺序。FIN 前压着的整帧照常交付（与 TCP 一致）。
    private func pumpStream(_ stream: QUIC.Stream<QUICStream>, cls: StreamClass) {
        let task = Task { [weak self] in
            var carry = Data()
            do {
                while true {
                    let (chunk, meta): (Data, QUICStream.Metadata)
                    do {
                        (chunk, meta) = try await stream.receive(atLeast: 1, atMost: 1 << 20)
                    } catch let e as POSIXError where e.code == .ETIMEDOUT {
                        continue    // 空闲流 receive 超时：继续等（真断开不是这个错误）。
                    } catch let e as NWError {
                        if case .posix(.ETIMEDOUT) = e { continue }
                        throw e
                    }
                    carry.append(chunk)
                    while let (head, hd, body) = try Self.popFrame(&carry) {
                        guard let plain = try self?.decrypt(head, hd, body, cls: cls) else { return }
                        self?.pushMerged(cls: cls, header: head, payload: plain)
                    }
                    if meta.endOfStream { break }
                }
                self?.noteSessionEOF(nil)
            } catch {
                // 连接被关（close/对端断开）或坏流：读方以 ECONNRESET 收场。
                self?.noteSessionEOF(POSIXError(.ECONNRESET))
            }
        }
        track(task)
    }

    private func track(_ task: Task<Void, Never>) {
        readerLock.lock()
        readerTasks.append(task)
        if readerTasks.count > 64 { readerTasks.removeFirst(readerTasks.count - 32) }
        readerLock.unlock()
    }

    // MARK: server accept

    /// accept 侧把就绪的 QUIC 连接接入引擎。`conn.inboundStreams` 是「流序列
    /// 结束才返回」的阻塞调用，整个注册过程挂到后台任务；四条流的 1 字节
    /// 标签全部登记完即解除 waitConnection 的等待——调用方在此之前不能发帧。
    func adopt(connection conn: NetworkConnection<QUIC>) {
        stateLock.lock(); connection = conn; stateLock.unlock()
        let task = Task { [weak self] in
            do {
                try await conn.inboundStreams { [weak self] stream in
                    guard let self else { return }
                    let (tagData, _) = try await stream.receive(exactly: 1)
                    guard let tag = tagData.first, let cls = StreamClass.fromTag(tag) else { return }
                    self.streamLock.lock()
                    self.streams[cls] = stream
                    let fresh = self.registeredLanes.insert(cls).inserted
                    let complete = self.registeredLanes.count == StreamClass.allCases.count
                    self.streamLock.unlock()
                    guard fresh else { return }
                    self.pumpStream(stream, cls: cls)
                    if complete {
                        self.acceptLock.lock()
                        self.acceptGeneration += 1
                        self.acceptLock.unlock()
                    }
                }
            } catch {
                // 连接被关/坏流：结束会话（读方以 ECONNRESET 收场）。
                self?.noteSessionEOF(POSIXError(.ECONNRESET))
            }
        }
        track(task)
    }

    // MARK: shared QUIC options（T8 探针口径）

    static func makeOptions(identity: sec_identity_t?, trustPeer: Bool) -> QUIC {
        var q = QUIC(alpn: ["boltkvm-quic"])
        // idleTimeout 单位是毫秒：T8 探针写 30 恰好靠 10ms 间隔的持续流量活着
        // 没暴露；会话里认证/键入停顿远超 30ms 会把连接直接掐死——30 秒兜底。
        q = q.idleTimeout(30_000)
            .initialMaxData(1 << 30)
            .initialMaxStreamDataBidirectionalLocal(16 << 20)
            .initialMaxStreamDataBidirectionalRemote(16 << 20)
            .initialMaxBidirectionalStreams(8)
            .initialMaxUnidirectionalStreams(8)
        q = q.tls.peerAuthentication(.none)
        if let id = identity { q = q.tls.localIdentity(id) }
        if trustPeer {
            // 机器身份由其上的应用层 PSK 握手仲裁；TLS 只需信任这张运行时自签证书。
            q = q.tls.certificateValidator { _, _ in true }
        }
        return q
    }

    static func endpoint(for target: BindTarget, port: UInt16) throws -> NWEndpoint {
        guard let quicPort = NWEndpoint.Port(rawValue: port) else {
            throw QUICTransportError.streamSetupFailed("bad port \(port)")
        }
        let addr = ipv4String(target.addr)
        // 回环地址必须绑 .any：QUIC 对字面 127.0.0.1 走不出可用路径
        //（waiting(ENETDOWN) → 连接 ETIMEDOUT）；T8 探针的可用口径就是 .any。
        if addr.hasPrefix("127.") {
            return NWEndpoint.hostPort(host: .ipv4(.any), port: quicPort)
        }
        return NWEndpoint.hostPort(host: NWEndpoint.Host(addr), port: quicPort)
    }

    // MARK: client connect

    static func connectAsClient(host: String, port: UInt16, timeoutSeconds: Double) async throws -> QUICEngine {
        let engine = QUICEngine(isClient: true)
        let conn = NetworkConnection<QUIC>(
            to: NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!),
            using: { makeOptions(identity: nil, trustPeer: true) })
        engine.stateLock.lock(); engine.connection = conn; engine.stateLock.unlock()
        let t0 = DispatchTime.now().uptimeNanoseconds
        _ = conn.start()
        while conn.state != .ready {
            if case .failed(let e) = conn.state {
                throw QUICTransportError.streamSetupFailed("\(e)")
            }
            if case .cancelled = conn.state {
                throw QUICTransportError.streamSetupFailed("cancelled")
            }
            if Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e9 > timeoutSeconds {
                // 新绑定没有显式 cancel；放弃连接引用即可（调用方拿到错误后
                // 要么退出要么回 TCP，引擎对象随后释放）。
                throw QUICTransportError.handshakeTimeout
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        engine.negotiatedTLSVersion =
            sec_protocol_metadata_get_negotiated_tls_protocol_version(conn.securityProtocolMetadata).rawValue
        // 四条流：control → audio → video → bulk，各带 1 字节等级标签。
        // 客户端建流只有 macOS 26+ 绑定这一条路（T8 结论）。
        for cls in StreamClass.allCases {
            let stream = try await conn.openStream()
            try await stream.send(Data([cls.tag]))
            engine.streamLock.lock(); engine.streams[cls] = stream; engine.streamLock.unlock()
            engine.pumpStream(stream, cls: cls)
        }
        return engine
    }
}
