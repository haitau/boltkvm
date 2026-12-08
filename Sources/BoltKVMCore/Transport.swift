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
    /// 底层 TCP 连接（如果有）；QUIC 会话上为 nil。输入/剪贴板组件已全部
    /// 面向 SessionTransport，不再读该属性——它只服务 SessionPump 的
    /// 单流/多流分派与测试断言。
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
// / QUIC.Stream）只出现在下方 @available(macOS 26.0, *) 的 QUICListener 与
// QUICEngine 内；QUICListener 满足 QUICListenerHandle（服务端监听，T2 拆分），
// QUICEngine 是纯会话对象、直接满足 SessionTransport（签名里没有 macOS 26
// 类型）。无门控门面只持有 existential 转发（Swift 的 stored property 不能带
// 可用性标注）；运行时 #available 检查只在工厂入口出现一次。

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
    /// 调用（auto 模式的轮询切片），close 释放端口。T2 拆分后返回 QUICListener
    /// ——监听与单次会话是两个对象，会话级 close 不再触碰监听。
    static func prepareListener(port: UInt16, bindSpec: String,
                                txtRecord: [String: String]?) throws -> Handle {
        guard #available(macOS 26.0, *) else { throw QUICTransportError.unavailable }
        guard let identity = makeQUICIdentity() else { throw QUICTransportError.identityUnavailable }
        let listener = QUICListener()
        try listener.startListener(port: port, bindSpec: bindSpec, identity: identity, txtRecord: txtRecord)
        return listener
    }
}

/// 一条 QUIC 会话的完整状态（T2 拆分后每连接一个实例；监听侧状态整体在
/// QUICListener）：每流一条串行发送管道 + 一对 HKDF 子密钥，入站帧重组解密
/// 后进共享归并队列。sendCiphers/recvCiphers/registeredLanes/connection 随
/// 实例天然会话私有，跨会话污染从结构上消失。wire 帧形状与 TCP 逐字节一致
/// （20 字节头 + seal(body) + tag），认证握手原样跑在 control 流上。
@available(macOS 26.0, *)
final class QUICEngine: SessionTransport, @unchecked Sendable {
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
    // NSCondition 一把锁兼护队列状态并挂条件等待：帧到达/EOF/错误即
    // broadcast()，等待方各自按「本等级有帧或已结束」谓词复查——跨流错唤醒
    // 不再空睡（T2：旧单信号量实现里错唤醒最高空等 1,000 ms）。
    private let mergedCondition = NSCondition()
    private var mergedQueue: [(streamClass: StreamClass, header: PacketHeader, payload: Data)] = []
    private var mergedEOF = false
    private var mergedError: Error?
    private let stateLock = NSLock()
    private var recvTimeout: Int = TCPConnection.sessionRecvTimeout
    private nonisolated(unsafe) var connection: NetworkConnection<QUIC>?
    private var closedFlag = false
    private let readerLock = NSLock()
    private var readerTasks: [Task<Void, Never>] = []
    private(set) var negotiatedTLSVersion: UInt16 = 0

    init(isClient: Bool) {
        self.isClient = isClient
        var queues: [StreamClass: DispatchQueue] = [:]
        for cls in StreamClass.allCases {
            queues[cls] = DispatchQueue(label: "boltkvm.quic.send.\(cls)")
        }
        sendQueues = queues
    }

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

    /// 提交一帧（header + ciphertext + tag 分片提交）。取 sendCiphers[cls]、
    /// seal 与流上写入全在本流的串行 queue.sync 内完成：「取 nonce → 加密 →
    /// 发出」严格原子串行——并发写同一流时后 seal 的帧不可能先上线（nonce
    /// 乱序会让对端解密失败断连；T2 反向验证即用并发 .control 测试钉住），
    /// 与 TCPConnection 的「seal 与写同锁」语义一致；bulk 打满时自然形成背压
    /// （超时由 idleTimeout 30 s 兜底）。
    private func submit(on cls: StreamClass, headerData: Data, body: Data) throws {
        guard let queue = sendQueues[cls] else { throw POSIXError(.EBADF) }
        nonisolated(unsafe) var thrown: Error?
        let sem = DispatchSemaphore(value: 0)
        queue.sync {
            cipherLock.lock()
            let cipher = sendCiphers[cls]
            cipherLock.unlock()
            let (sealedHeader, sealedBody, sealedTag) =
                cipher.map { $0.seal(header: headerData, body: body) } ?? (headerData, body, Data())
            // ChaChaPoly.SealedBox.ciphertext 是 combined 的切片（startIndex=12）：
            // 分片 subdata 用绝对索引，必须先 Data(...) 拷贝重定基，否则 slice 上
            // 0..<count 直接越界崩溃（2026-12-07 实测）。
            let headData = Data(sealedHeader), bodyData = Data(sealedBody), tagData = Data(sealedTag)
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
        mergedCondition.lock()
        mergedQueue.append((cls, header, payload))
        mergedCondition.broadcast()
        mergedCondition.unlock()
    }

    private func noteSessionEOF(_ error: Error?) {
        mergedCondition.lock()
        mergedEOF = true
        if let error, mergedError == nil { mergedError = error }
        mergedCondition.broadcast()
        mergedCondition.unlock()
    }

    /// 归并读公共循环：`match` 取第一帧（归并读）或按等级过滤（多流并发收包
    /// ——一条大视频帧不会拖住 audio/bulk 的消费）。超时 ETIMEDOUT，会话结束
    /// ECONNRESET。等待挂在条件变量上，谓词是「本等级有帧或已 EOF/出错」：
    /// 其他流的帧到达会 broadcast 唤醒，但本等级无帧时立即回睡且**等满剩余
    /// 时限**（T2：删掉旧实现 `min(1000, ...)` 的 1 秒兜底上限，目标线程
    /// 毫秒级唤醒，不再有空睡上限）。归并语义不变：流内顺序不变、跨流到达
    /// 序即归并序；握手阶段无过滤读不受影响。
    private func recvFrame(where match: (StreamClass) -> Bool) throws -> (PacketHeader, Data) {
        stateLock.lock(); let timeout = recvTimeout; stateLock.unlock()
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(0, timeout)) * 1_000_000_000
        mergedCondition.lock()
        defer { mergedCondition.unlock() }
        while true {
            if let idx = mergedQueue.firstIndex(where: { match($0.streamClass) }) {
                let next = mergedQueue.remove(at: idx)
                return (next.header, next.payload)
            }
            let dead = mergedEOF, err = mergedError
            if let err { throw err }
            if dead { throw POSIXError(.ECONNRESET) }
            let now = DispatchTime.now().uptimeNanoseconds
            if now >= deadline { throw POSIXError(.ETIMEDOUT) }
            mergedCondition.wait(until: Date().addingTimeInterval(Double(deadline - now) / 1e9))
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
        mergedCondition.lock()
        defer { mergedCondition.unlock() }
        while true {
            let hasData = !mergedQueue.isEmpty || mergedEOF
            if hasData { return true }
            let now = DispatchTime.now().uptimeNanoseconds
            if now >= deadline { return false }
            mergedCondition.wait(until: Date().addingTimeInterval(Double(deadline - now) / 1e9))
        }
    }

    func setRecvTimeout(_ seconds: Int) {
        stateLock.lock(); recvTimeout = max(0, seconds); stateLock.unlock()
    }

    /// 幂等关闭**本会话**：每条流走自己的发送管道发优雅 FIN（尽力而为），
    /// 随后结束本连接的读者任务。T2 拆分后 close 不再触碰监听任务——
    /// QUICListener 继续接受下一次连接（首个客户端断开不再杀死监听）。
    /// 新绑定没有显式 cancel——连接级关闭 = 四条流 endOfStream，对端读者
    /// 随之 EOF。
    func close() {
        stateLock.lock()
        let first = !closedFlag
        closedFlag = true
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

    /// accept 侧把就绪的 QUIC 连接接入**本会话引擎**。`conn.inboundStreams`
    /// 是「流序列结束才返回」的阻塞调用，整个注册过程挂到后台任务；四条流
    /// 的 1 字节标签全部登记完即回调 onComplete（QUICListener 据此把引擎
    /// 入队并 signal 唤醒 waitConnection，T2：信号量替代 acceptGeneration
    /// 轮询）——调用方在此之前不能发帧。注册中途出错回调 onAbandoned，
    /// 让监听方释放这半接入的引擎。
    func adopt(connection conn: NetworkConnection<QUIC>,
               onComplete: @escaping @Sendable (QUICEngine) -> Void,
               onAbandoned: @escaping @Sendable (QUICEngine) -> Void) {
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
                    if complete { onComplete(self) }
                }
            } catch {
                // 连接被关/坏流：结束会话（读方以 ECONNRESET 收场），并让
                // 监听方丢弃这个未就位的引擎。
                if let self {
                    self.noteSessionEOF(POSIXError(.ECONNRESET))
                    onAbandoned(self)
                }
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
        // 监听侧 endpoint(for:port:) 同款安全写法：坏端口显式报错，不强制解包。
        guard let quicPort = NWEndpoint.Port(rawValue: port) else {
            throw QUICTransportError.streamSetupFailed("bad port \(port)")
        }
        let conn = NetworkConnection<QUIC>(
            to: NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: quicPort),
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

// MARK: - QUICListener（服务端监听，T2 拆分）

/// 服务端 QUIC 监听句柄：证书与 NetworkListener 只装配一次；每条接入的连接
/// 创建**全新** QUICEngine——sendCiphers/recvCiphers/registeredLanes/connection
/// 随实例会话私有，跨会话污染从结构上消失。四条流标签登记完毕的引擎进 FIFO
/// 队列并 signal，waitConnection 在信号量上取队首（T2：删掉 acceptGeneration
/// + usleep(20 ms) 轮询）。监听级 close 只结束监听任务；会话级 QUICTransport
/// .close() 只关本连接的引擎——首个客户端断开不再永久杀死监听（T2 修复：
/// 同一 QUICListenerHandle 可反复重连）。
@available(macOS 26.0, *)
final class QUICListener: QUICListenerHandle, @unchecked Sendable {
    private var listener: NetworkListener<QUIC>?
    private nonisolated(unsafe) var listenerRunner: Task<Void, Never>?
    private let ready = DispatchSemaphore(value: 0)
    private let acceptLock = NSLock()
    private nonisolated(unsafe) var listenerFailed: Error?
    /// 接入中（四条流未登记完）的会话引擎：监听在此持有强引用直到就位或
    /// 废弃——连接处理器返回后，连接由 adopt 任务与这份引用共同保活（与
    /// 单引擎时代「监听句柄全程持有引擎」的存活保证等价；处理器提前返回
    /// 会被框架拆连接，T8 探针记录）。
    private var adopting: [QUICEngine] = []
    /// 已就位等待取走的会话引擎，FIFO。
    private var readyQueue: [QUICEngine] = []
    private let acceptSignal = DispatchSemaphore(value: 0)

    /// 实际绑定的 UDP 端口（port 0 = 内核分配；回环测试用它拿端口）。
    var boundPort: UInt16? { listener?.port?.rawValue }

    /// 装配并启动监听（Bonjour TXT 可选）。证书与监听只装配一次，waitConnection
    /// 可按小超时反复调用（auto 模式的轮询切片）。
    func startListener(port: UInt16, bindSpec: String, identity: sec_identity_t,
                       txtRecord: [String: String]?) throws {
        let params = NWParameters()
        params.requiredLocalEndpoint = try QUICEngine.endpoint(for: try resolveBindAddress(bindSpec), port: port)
        // 不设 allowLocalEndpointReuse：实测它与 QUIC 连接的路径选择冲突
        // （accept 出来的连接 waiting(ENETDOWN)，握手 ETIMEDOUT）。端口占用
        // 让监听直接失败（auto 模式按瞬时错误重试）。
        let made: NetworkListener<QUIC>
        if let txtRecord {
            var serviceTXT = NWTXTRecord()
            for (k, v) in txtRecord { serviceTXT.setEntry(.string(v), for: k) }
            made = try NetworkListener<QUIC>(
                for: .bonjour(name: nil, type: DiscoveryConstants.serviceType, txtRecord: serviceTXT),
                using: .parameters(initialParameters: params) { QUICEngine.makeOptions(identity: identity, trustPeer: false) })
        } else {
            made = try NetworkListener<QUIC>(
                for: nil,
                using: .parameters(initialParameters: params) { QUICEngine.makeOptions(identity: identity, trustPeer: false) })
        }
        listener = made
        made.onStateUpdate { [weak self] _, state in
            switch state {
            case .ready: self?.ready.signal()
            case .failed(let e): self?.markListenerFailed(e)
            default: break
            }
        }
        // 连接处理器为每条连接造一个全新 QUICEngine 并登记进 adopting（监听
        // 持有强引用），随即返回；就位/废弃回调都由监听侧收敛。
        let runner = Task { [weak self] in
            do {
                try await made.run { [weak self] conn in
                    guard let self else { return }
                    let engine = QUICEngine(isClient: false)
                    self.registerAdopting(engine)
                    engine.adopt(connection: conn) { [weak self] session in
                        self?.sessionBecameReady(session)
                    } onAbandoned: { [weak self] session in
                        self?.sessionAbandoned(session)
                    }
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
        acceptSignal.signal()   // 唤醒可能正挂在 waitConnection 上的调用方
    }

    /// 连接处理器（async 上下文）登记接入中的引擎；锁收在同步方法内。
    private func registerAdopting(_ engine: QUICEngine) {
        acceptLock.lock()
        adopting.append(engine)
        acceptLock.unlock()
    }

    /// 四条流标签登记完毕：从接入中名单移入 FIFO 就位队列并 signal。
    private func sessionBecameReady(_ engine: QUICEngine) {
        acceptLock.lock()
        adopting.removeAll { $0 === engine }
        readyQueue.append(engine)
        acceptLock.unlock()
        acceptSignal.signal()
    }

    /// 注册中途出错：从接入中名单释放（引擎自身已 noteSessionEOF）。
    private func sessionAbandoned(_ engine: QUICEngine) {
        acceptLock.lock()
        adopting.removeAll { $0 === engine }
        acceptLock.unlock()
    }

    /// 等一条连接 + 四条流就位；nil = 超时或监听已失败（监听继续活着，可
    /// 再等）。在信号量上等队首就位连接，无轮询、无固定唤醒间隔。
    func waitConnection(timeoutSeconds: Double) throws -> QUICTransport? {
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(0.05, timeoutSeconds) * 1e9)
        while true {
            acceptLock.lock()
            let next = readyQueue.isEmpty ? nil : readyQueue.removeFirst()
            let failed = listenerFailed != nil
            acceptLock.unlock()
            if let next { return QUICTransport(engine: next) }
            if failed { return nil }
            let now = DispatchTime.now().uptimeNanoseconds
            if now >= deadline { return nil }
            _ = acceptSignal.wait(timeout: .now() + Double(deadline - now) / 1e9)
        }
    }

    /// 幂等关闭监听：结束监听任务、丢掉未取走的会话引用。已交付出去的
    /// 会话引擎归各自 QUICTransport 所有，不受影响。
    func close() {
        acceptLock.lock()
        let runner = listenerRunner
        listenerRunner = nil
        adopting = []
        readyQueue = []
        acceptLock.unlock()
        runner?.cancel()
    }
}
