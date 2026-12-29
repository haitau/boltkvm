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
        case .format, .frame, .tileFrame, .rawTileFrame: return .video
        case .audio, .micAudio: return .audio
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

/// 进程内自签证书缓存（2 天有效期内缓存 24 小时）：服务端重启重试或
/// 单测多次 `prepareListener` 不必每次重生成 RSA 密钥与自签证书。
private final class QUICIdentityCache: @unchecked Sendable {
    static let shared = QUICIdentityCache()
    private let lock = NSLock()
    private var cached: (identity: sec_identity_t, expiresAt: Date)?

    func getOrCreate(_ factory: () -> sec_identity_t?) -> sec_identity_t? {
        let now = Date()
        lock.lock()
        if let entry = cached, entry.expiresAt > now {
            lock.unlock()
            return entry.identity
        }
        lock.unlock()
        guard let created = factory() else { return nil }
        lock.lock()
        cached = (created, now.addingTimeInterval(24 * 3600))
        lock.unlock()
        return created
    }
}

/// 运行时自签证书：进程内生成 RSA 密钥 + 自签 X.509（见
/// QUICSelfSignedIdentity.swift）——不写磁盘、不碰钥匙串、不 fork openssl。
/// TLS 1.3 只管链路加密；机器身份由其上的应用层 PSK 握手仲裁。
/// 失败返回 nil，调用方降级（auto 回 TCP，quic 报错退出）。
func makeQUICIdentity() -> sec_identity_t? {
    QUICIdentityCache.shared.getOrCreate {
        makeInProcessQUICIdentity()
    }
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

enum QUICTransportError: Error, LocalizedError, CustomStringConvertible {
    case unavailable           // macOS < 26 或引擎未装配
    case handshakeTimeout(detail: String? = nil)
    case streamSetupFailed(String)
    case identityUnavailable

    var description: String {
        switch self {
        case .unavailable:
            return "QUIC transport requires macOS 26+ (classic NWProtocolQUIC has no client-stream API)"
        case .handshakeTimeout(let detail):
            if let detail, !detail.isEmpty {
                return "QUIC handshake timed out (\(detail))"
            }
            return "QUIC handshake timed out"
        case .streamSetupFailed(let why): return "QUIC stream setup failed: \(why)"
        case .identityUnavailable: return "QUIC self-signed identity could not be created"
        }
    }

    var errorDescription: String? { description }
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

    init(engine: any SessionTransport) { self.engine = engine }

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

    /// 异步客户端建连：纯 async/await，零 DispatchSemaphore 阻塞。
    static func connectAsync(host: String, port: UInt16, timeoutSeconds: Double = 6) async throws -> QUICTransport {
        guard #available(macOS 26.0, *) else { throw QUICTransportError.unavailable }
        do {
            let made = try await QUICEngine.connectAsClient(host: host, port: port, timeoutSeconds: timeoutSeconds)
            return QUICTransport(engine: made)
        } catch {
            throw normalizeTransportError(error)
        }
    }

    /// 客户端发起（供非 Swift 协作线程池的同步调用方使用，如 CLI / 专用会话
    /// 线程 / 单测）：连一条 QUIC 连接，开满四条流并打上等级标签。失败（对端
    /// 不是 QUIC / 端口不通 / 握手超时）直接抛错；auto 语义由调用方降级到 TCP。
    static func connect(host: String, port: UInt16, timeoutSeconds: Double = 6) throws -> QUICTransport {
        guard #available(macOS 26.0, *) else { throw QUICTransportError.unavailable }
        let sem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var made: (any SessionTransport)?
        nonisolated(unsafe) var thrown: Error?
        Task.detached(priority: .userInitiated) {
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
