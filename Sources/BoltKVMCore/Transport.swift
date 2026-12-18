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

/// 进程内自签证书缓存（2 天有效期内缓存 24 小时）：服务端重启重试或
/// 单测多次 `prepareListener` 不必反复拉起两次 openssl 子进程，缩短监听就绪窗口。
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

/// 运行时自签证书（openssl → 临时 PKCS#12 → SecPKCS12Import），临时文件用完
/// 即删；导入必须是**仅进程内存**（见 quicIdentityImportOptions）。TLS 1.3 只
/// 管链路加密；机器身份由其上的应用层 PSK 握手仲裁。
/// 失败返回 nil，调用方降级（auto 回 TCP，quic 报错退出）。
func makeQUICIdentity() -> sec_identity_t? {
    QUICIdentityCache.shared.getOrCreate {
        makeFreshQUICIdentity()
    }
}

/// SecPKCS12Import 的选项。
///
/// macOS 上 SecPKCS12Import 的默认行为是把导入的证书**和私钥写进默认（登录）
/// 钥匙串**，且没有对应清理：每次建 QUIC 身份都会多一张 `boltkvm-quic` 证书。
/// 每个测试进程 / 每次 QUIC 会话各来一张 → 登录钥匙串里积累了 700+ 张过期
/// 测试证书，链评估的候选池被它们污染（2026-12-18 排查 22.7 万次失败时发现）。
/// macOS 15+ 的 kSecImportToMemoryOnly 让导入结果只留在进程内存；本项目最低
/// 部署目标就是 macOS 15，所以无条件设置。P0 回归见
/// `QUICTransportTests.testQUICIdentityImportStaysInProcessMemoryOnly`。
func quicIdentityImportOptions(passphrase: String) -> [String: Any] {
    [
        kSecImportExportPassphrase as String: passphrase,
        kSecImportToMemoryOnly as String: true,
    ]
}

private func makeFreshQUICIdentity() -> sec_identity_t? {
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
                                 quicIdentityImportOptions(passphrase: pass) as CFDictionary, &items)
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

/// 一条 QUIC 会话的完整状态（T2 拆分后每连接一个实例；监听侧状态整体在
/// QUICListener）：每流一条串行发送管道 + 一对 HKDF 子密钥，入站帧重组解密
/// 后进共享归并队列。sendCiphers/recvCiphers/registeredLanes/connection 随
/// 实例天然会话私有，跨会话污染从结构上消失。wire 帧形状与 TCP 逐字节一致
/// （20 字节头 + seal(body) + tag），认证握手原样跑在 control 流上。
/// 一次性收口 gate：macOS 26 `NetworkListener.run` 把底层连接的生命周期绑
/// 在连接处理器上（处理器返回即拆连接，T8 探针），而 `NetworkConnection`
/// 没有公开的 cancel/close API（WebSocket 专属 close 除外），析构拆除又
/// 依赖引用清零——`inboundStreams` 桥接对 Swift 任务取消的响应在部分系统
/// 上滞后数秒。adopt 处理器因此不直接 `await` 桥接任务，而是等本 gate：
/// 「引擎 close()」或「桥接任务自行结束」先到先触发，处理器随即返回、
/// 框架立即拆连接并连带终结桥接任务。
private final class AdoptGate: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func fire() {
        lock.lock()
        let resume = waiters
        waiters = []
        fired = true
        lock.unlock()
        for cont in resume { cont.resume() }
    }

    func wait() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                lock.lock()
                if fired {
                    lock.unlock()
                    cont.resume()
                } else {
                    waiters.append(cont)
                    lock.unlock()
                }
            }
        } onCancel: {
            // 仅当竞速已由另一方胜出时本 handler 才会被取消——fire 对已
            // 触发的 gate 是幂等 no-op，不会误伤其他等待者。
            self.fire()
        }
    }
}

@available(macOS 26.0, *)
final class QUICEngine: SessionTransport, @unchecked Sendable {
    /// 单次 stream.send 分片上限：T8 实测 ≥1 MiB 偶发 ETIMEDOUT，256 KiB 全程
    /// 稳定（docs/reports/2026-12-07-m3-spikes.md 偏差记录 5）。
    static let sendChunkBytes = 256 * 1024

    /// 每条流的入站有界容量上限：慢消费者只反压对应单流（借 QUIC 单流流控），
    /// 绝不阻塞其他流（如 control 心跳/输入）也不允许内存无界堆积。
    struct LaneLimits: Sendable {
        let maxFrames: Int
        let maxBytes: Int
    }

    static let defaultLaneLimits: [StreamClass: LaneLimits] = [
        .control: LaneLimits(maxFrames: 256, maxBytes: 4 << 20),
        .audio:   LaneLimits(maxFrames: 128, maxBytes: 4 << 20),
        .video:   LaneLimits(maxFrames: 16,  maxBytes: 96 << 20),
        .bulk:    LaneLimits(maxFrames: 64,  maxBytes: 32 << 20),
    ]

    /// 单测观测钩子：除常规 stderr `log(...)` 外，同步回调一份结构化 QUIC 诊断日志。
    private static let logObserverLock = NSLock()
    private nonisolated(unsafe) static var _diagnosticLogObserver: ((String) -> Void)?
    internal static var diagnosticLogObserver: ((String) -> Void)? {
        get {
            logObserverLock.lock(); defer { logObserverLock.unlock() }
            return _diagnosticLogObserver
        }
        set {
            logObserverLock.lock()
            _diagnosticLogObserver = newValue
            logObserverLock.unlock()
        }
    }

    internal static func logDiagnostic(_ message: String) {
        log(message)
        logObserverLock.lock()
        let observer = _diagnosticLogObserver
        logObserverLock.unlock()
        observer?(message)
    }

    /// 格式化底层错误（保留 NWError 分支、错误域、错误码与描述），禁止静默丢弃上下文。
    internal static func describeError(_ error: Error) -> String {
        if let nw = error as? NWError {
            switch nw {
            case .posix(let code):
                let msg = String(cString: strerror(code.rawValue))
                return "NWError.posix(\(code.rawValue) \(msg))"
            case .dns(let code):
                return "NWError.dns(\(code))"
            case .tls(let status):
                return "NWError.tls(OSStatus=\(status))"
            default:
                return "NWError(\(nw))"
            }
        }
        let ns = error as NSError
        return "domain=\(ns.domain) code=\(ns.code) desc=\(ns.localizedDescription)"
    }

    /// `.waiting(err)` 中属于对端明确不可达/端口无监听的错误：立刻失败，不再干等超时。
    internal static func isTerminalWaitingError(_ error: NWError) -> Bool {
        switch error {
        case .posix(let code):
            return code == .ECONNREFUSED
        case .dns:
            return true
        default:
            return false
        }
    }

    private final class SendRequest: @unchecked Sendable {
        let headerData: Data
        let body: Data
        private let onComplete: @Sendable (Error?) -> Void
        private let lock = NSLock()
        private var finished = false

        init(headerData: Data, body: Data, onComplete: @escaping @Sendable (Error?) -> Void) {
            self.headerData = headerData
            self.body = body
            self.onComplete = onComplete
        }

        func finish(_ error: Error?) {
            lock.lock()
            guard !finished else { lock.unlock(); return }
            finished = true
            lock.unlock()
            onComplete(error)
        }
    }

    var tcpConnection: TCPConnection? { nil }   // QUIC 会话没有底层 TCP 连接
    private let isClient: Bool
    private let laneLimits: [StreamClass: LaneLimits]
    private let cipherLock = NSLock()
    /// T3：QUIC 底层强制跑在 TLS 1.3 上，不再叠加每帧应用层 ChaChaPoly/AES-GCM
    /// 双重加密。这里保留认证完成门卫：未调用 `setSessionCiphers` 前严格为
    /// false，调用后置为 true，保证 `SessionPump.requireSession()` 对未认证
    /// 对端的帧拦截语义与 TCP 一致。
    private var sessionAuthenticated = false
    private let streamLock = NSLock()
    private var streams: [StreamClass: QUIC.Stream<QUICStream>] = [:]
    private var sendContinuations: [StreamClass: AsyncStream<SendRequest>.Continuation] = [:]
    private var pendingSends: [StreamClass: [SendRequest]] = [:]
    private var writerTasks: [Task<Void, Never>] = []
    private var registeredLanes: Set<StreamClass> = []
    // 归并入站队列：服务端/握手按到达顺序消费，客户端多流按等级过滤，不并存。
    // NSCondition 一把锁兼护队列状态、每流有界配额并挂条件等待：帧到达/EOF/错误即
    // broadcast()，等待方各自按「本等级有帧或已结束」谓词复查；入站满载时经
    // `spaceWaiters` 挂起 async 续体（不阻塞 Swift 协作线程池）。
    private let mergedCondition = NSCondition()
    private var mergedQueue: [(streamClass: StreamClass, header: PacketHeader, payload: Data)] = []
    private var queuedFrames: [StreamClass: Int] = [:]
    private var queuedBytes: [StreamClass: Int] = [:]
    private var spaceWaiters: [StreamClass: [CheckedContinuation<Void, Never>]] = [:]
    private var mergedEOF = false
    private var mergedError: Error?
    private let stateLock = NSLock()
    private var recvTimeout: Int = TCPConnection.sessionRecvTimeout
    private nonisolated(unsafe) var connection: NetworkConnection<QUIC>?
    private var closedFlag = false
    /// adopt 处理器的收口 gate（见 adopt）：close() 与 adopt 任务自身结束
    /// 先到者唤醒处理器，使其返回以触发框架拆除连接。
    private var adoptGate: AdoptGate?
    private let readerLock = NSLock()
    private var readerTasks: [Task<Void, Never>] = []
    private(set) var negotiatedTLSVersion: UInt16 = 0

    init(isClient: Bool, laneLimits: [StreamClass: LaneLimits] = QUICEngine.defaultLaneLimits) {
        self.isClient = isClient
        self.laneLimits = laneLimits
    }

    // MARK: ciphers (TLS 1.3 single-layer encryption gate)

    var hasSessionCipher: Bool {
        // 未完成应用层 PSK 认证前严格为 false；完成后为 true（链路加密由
        // QUIC 强制 TLS 1.3 承担，避免应用层重复 AEAD 双重加密）。
        cipherLock.lock(); defer { cipherLock.unlock() }
        return sessionAuthenticated
    }

    /// 一次性安装会话认证状态（与 TCPConnection.setSessionCiphers 同协议点：
    /// authOk 之后）。QUIC 底层已强制启用 TLS 1.3，这里不再做每帧应用层二次
    /// 加密，仅确立认证门卫。
    func setSessionCiphers(send: SessionCipher?, recv: SessionCipher?) {
        cipherLock.lock()
        sessionAuthenticated = (send != nil && recv != nil)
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
        let body = frame.dropFirst(HEADER_SIZE)
        try submit(on: StreamClass.streamClass(for: head.type),
                   headerData: PacketHeader(type: head.type, flags: head.flags,
                                            ptsMicros: head.ptsMicros,
                                            payloadLength: UInt32(body.count)).encode(),
                   body: body)
    }

    /// 为刚注册的 QUIC 流装配单条常驻异步发送协程：同流所有写入经 FIFO
    /// `AsyncStream` 严格有序发出，零每帧 Task 分配、零协作线程池信号量阻塞。
    private func registerStream(_ stream: QUIC.Stream<QUICStream>, for cls: StreamClass) -> (fresh: Bool, complete: Bool) {
        var reqStream: AsyncStream<SendRequest>?
        streamLock.lock()
        streams[cls] = stream
        let fresh = registeredLanes.insert(cls).inserted
        let complete = registeredLanes.count == StreamClass.allCases.count
        if fresh {
            let (asyncStream, continuation) = AsyncStream<SendRequest>.makeStream()
            sendContinuations[cls] = continuation
            reqStream = asyncStream
        }
        streamLock.unlock()

        if let reqStream {
            let writer = Task.detached(priority: cls == .video || cls == .control ? .userInitiated : .utility) { [weak self] in
                for await req in reqStream {
                    do {
                        try await stream.send(req.headerData)
                        let base = req.body.startIndex
                        let total = req.body.count
                        if total > 0 && total <= Self.sendChunkBytes {
                            try await stream.send(req.body)
                        } else if total > 0 {
                            var offset = 0
                            while offset < total {
                                let end = min(offset + Self.sendChunkBytes, total)
                                try await stream.send(req.body[(base + offset)..<(base + end)])
                                offset = end
                            }
                        }
                        self?.removePendingSend(req, cls: cls)
                        req.finish(nil)
                    } catch {
                        let norm = normalizeTransportError(error)
                        Self.logDiagnostic("quic: error [phase=send stream=\(cls) tag=0x\(String(cls.tag, radix: 16))] \(Self.describeError(error))")
                        self?.removePendingSend(req, cls: cls)
                        req.finish(norm)
                    }
                }
                // close() 结束续体后尽力发优雅 FIN。
                try? await stream.send(Data(), endOfStream: true)
            }
            streamLock.lock()
            writerTasks.append(writer)
            streamLock.unlock()
        }
        return (fresh, complete)
    }

    private func removePendingSend(_ req: SendRequest, cls: StreamClass) {
        streamLock.lock()
        pendingSends[cls]?.removeAll { $0 === req }
        streamLock.unlock()
    }

    private func enqueueSend(on cls: StreamClass, headerData: Data, body: Data,
                             completion: @escaping @Sendable (Error?) -> Void) {
        stateLock.lock()
        let isClosed = closedFlag
        stateLock.unlock()
        if isClosed {
            completion(POSIXError(.ECONNRESET))
            return
        }
        let req = SendRequest(headerData: headerData, body: body, onComplete: completion)
        streamLock.lock()
        guard let cont = sendContinuations[cls] else {
            streamLock.unlock()
            completion(POSIXError(.EBADF))
            return
        }
        pendingSends[cls, default: []].append(req)
        let result = cont.yield(req)
        if case .terminated = result {
            pendingSends[cls]?.removeAll { $0 === req }
            streamLock.unlock()
            completion(POSIXError(.ECONNRESET))
            return
        }
        streamLock.unlock()
    }

    /// 异步发送入口：零阻塞挂起直到单流 writer 完成。
    func submitAsync(on cls: StreamClass, headerData: Data, body: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            enqueueSend(on: cls, headerData: headerData, body: body) { error in
                if let error { cont.resume(throwing: error) }
                else { cont.resume() }
            }
        }
    }

    /// 提交一帧（T3：TLS 1.3 单层加密，不再叠加应用层 seal 与整帧拷贝）。
    /// 同流所有写入由每流常驻异步 writer 按 FIFO 发出，保持流内严格有序；
    /// 载荷超过 `sendChunkBytes`（256 KiB）时以零拷贝切片分块发送。
    private func submit(on cls: StreamClass, headerData: Data, body: Data) throws {
        nonisolated(unsafe) var thrown: Error?
        let sem = DispatchSemaphore(value: 0)
        enqueueSend(on: cls, headerData: headerData, body: body) { error in
            thrown = error
            sem.signal()
        }
        sem.wait()
        if let thrown { throw thrown }
    }

    // MARK: receive（有界归并队列 + 单流异步背压）

    internal var queuedFrameCount: Int {
        mergedCondition.lock(); defer { mergedCondition.unlock() }
        return mergedQueue.count
    }

    internal func queuedCount(for cls: StreamClass) -> Int {
        mergedCondition.lock(); defer { mergedCondition.unlock() }
        return queuedFrames[cls, default: 0]
    }

    private func canAcceptLocked(cls: StreamClass, payloadBytes: Int) -> Bool {
        let limit = laneLimits[cls] ?? LaneLimits(maxFrames: 64, maxBytes: 32 << 20)
        let curFrames = queuedFrames[cls, default: 0]
        if curFrames == 0 { return true } // 空队列保证单帧大包不死锁
        let curBytes = queuedBytes[cls, default: 0]
        return curFrames < limit.maxFrames && (curBytes + payloadBytes) <= limit.maxBytes
    }

    /// 同步尝试入队：队列未满则立刻入队并返回 true；已满返回 false 由异步调用方挂起。
    private func tryPushMerged(cls: StreamClass, header: PacketHeader, payload: Data) -> Bool? {
        mergedCondition.lock()
        defer { mergedCondition.unlock() }
        if mergedEOF { return nil }
        guard canAcceptLocked(cls: cls, payloadBytes: payload.count) else { return false }
        mergedQueue.append((cls, header, payload))
        queuedFrames[cls, default: 0] += 1
        queuedBytes[cls, default: 0] += payload.count
        mergedCondition.broadcast()
        return true
    }

    private func isMergedAlive() -> Bool {
        mergedCondition.lock(); defer { mergedCondition.unlock() }
        return !mergedEOF
    }

    private func awaitLaneSpace(cls: StreamClass, payloadBytes: Int) async -> Bool {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            mergedCondition.lock()
            if mergedEOF || canAcceptLocked(cls: cls, payloadBytes: payloadBytes) {
                mergedCondition.unlock()
                cont.resume()
                return
            }
            spaceWaiters[cls, default: []].append(cont)
            mergedCondition.unlock()
        }
        return isMergedAlive()
    }

    /// 异步入队（供 `pumpStream` 及单测使用）：当本流达到有界上限时挂起
    /// 协程（不阻塞协作线程），消费者取帧或会话 EOF 后自动恢复。
    internal func pushMergedAsync(cls: StreamClass, header: PacketHeader, payload: Data) async {
        while !Task.isCancelled {
            switch tryPushMerged(cls: cls, header: header, payload: payload) {
            case .some(true):
                return
            case .none:
                return
            case .some(false):
                let alive = await awaitLaneSpace(cls: cls, payloadBytes: payload.count)
                if !alive { return }
            }
        }
    }

    internal func noteSessionEOF(_ error: Error?) {
        mergedCondition.lock()
        mergedEOF = true
        if let error, mergedError == nil { mergedError = error }
        let waiters = spaceWaiters.values.flatMap { $0 }
        spaceWaiters.removeAll()
        mergedCondition.broadcast()
        mergedCondition.unlock()
        for cont in waiters { cont.resume() }
    }

    /// 归并读公共循环：`match` 取第一帧（归并读）或按等级过滤（多流并发收包
    /// ——一条大视频帧不会拖住 audio/bulk 的消费）。超时 ETIMEDOUT，会话结束
    /// 返回保留的原始错误（优雅 EOF 返回 ECONNRESET）。出队后按流唤醒反压
    /// 中的入站协程。
    private func recvFrame(where match: (StreamClass) -> Bool) throws -> (PacketHeader, Data) {
        stateLock.lock(); let timeout = recvTimeout; stateLock.unlock()
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(0, timeout)) * 1_000_000_000
        mergedCondition.lock()
        while true {
            if let idx = mergedQueue.firstIndex(where: { match($0.streamClass) }) {
                let next = mergedQueue.remove(at: idx)
                let cls = next.streamClass
                queuedFrames[cls] = max(0, queuedFrames[cls, default: 0] - 1)
                queuedBytes[cls] = max(0, queuedBytes[cls, default: 0] - next.payload.count)
                let toResume = spaceWaiters.removeValue(forKey: cls) ?? []
                mergedCondition.unlock()
                for cont in toResume { cont.resume() }
                return (next.header, next.payload)
            }
            let dead = mergedEOF, err = mergedError
            if let err {
                mergedCondition.unlock()
                throw err
            }
            if dead {
                mergedCondition.unlock()
                throw POSIXError(.ECONNRESET)
            }
            let now = DispatchTime.now().uptimeNanoseconds
            if now >= deadline {
                mergedCondition.unlock()
                throw POSIXError(.ETIMEDOUT)
            }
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

    private func isClosed() -> Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return closedFlag
    }

    /// 监听侧出队判定：已 close() 或入站流已 EOF 的引擎不可再交付给调用方
    /// （连接在排队期间被对端关掉/自身关闭），否则 waitConnection 会把一条
    /// 死会话当新连接交出去。
    internal func isAcceptableForListener() -> Bool {
        if isClosed() { return false }
        mergedCondition.lock()
        let eof = mergedEOF
        mergedCondition.unlock()
        return !eof
    }

    private func setConnection(_ conn: NetworkConnection<QUIC>?) {
        stateLock.lock()
        connection = conn
        stateLock.unlock()
    }

    /// 幂等关闭**本会话**：结束所有发送续体（writer 自动补发优雅 FIN）、唤醒
    /// 全部阻塞中的发送方/接收方/反压协程，并释放底层连接引用触发析构取消。
    /// T2 拆分后 close 不再触碰监听任务——QUICListener 继续接受下一次连接。
    func close() {
        stateLock.lock()
        let first = !closedFlag
        closedFlag = true
        let gate = adoptGate
        adoptGate = nil
        let activeConn = connection
        connection = nil
        stateLock.unlock()
        gate?.fire()
        guard first else { return }
        streamLock.lock()
        let conts = Array(sendContinuations.values)
        sendContinuations = [:]
        let pending = pendingSends.values.flatMap { $0 }
        pendingSends = [:]
        let activeStreams = Array(streams.values)
        let writers = writerTasks
        writerTasks = []
        streams = [:]
        registeredLanes = []
        streamLock.unlock()
        for c in conts { c.finish() }
        for req in pending { req.finish(POSIXError(.ECONNRESET)) }
        _ = writers
        // 仅在存在已建流时为优雅 FIN 保活连接片刻，随后释放引用触发底层关闭；
        // 握手超时/失败场景无流，activeConn 随函数返回立即析构取消。
        if let activeConn, !activeStreams.isEmpty {
            Task.detached(priority: .utility) {
                for s in activeStreams {
                    try? await s.send(Data(), endOfStream: true)
                }
                try? await Task.sleep(nanoseconds: 50_000_000)
                _ = activeConn
            }
        }
        noteSessionEOF(POSIXError(.ECONNRESET))
        readerLock.lock()
        let tasks = readerTasks
        readerTasks = []
        readerLock.unlock()
        for t in tasks { t.cancel() }
    }

    // MARK: 入站流读取

    /// 从缓冲游标位置剥出一个完整帧（T3：读写游标替代每帧 O(N) 拷贝）。
    /// 不完整返回 nil；坏魔数/版本或超 `maxPayload` 抛 `EBADMSG`。
    /// 当 `readOffset` 到达末尾或累计已消费 >= 64 KiB 且超过缓冲一半时才
    /// 一次性紧缩，避免高频小包/连续视频帧反复搬移尾部。
    internal static func popFrame(_ carry: inout Data, readOffset: inout Int) throws -> (header: PacketHeader, body: Data)? {
        let available = carry.count - readOffset
        guard available >= HEADER_SIZE else { return nil }
        let base = carry.startIndex + readOffset
        guard let head = PacketHeader.decode(carry[base..<(base + HEADER_SIZE)]) else {
            throw POSIXError(.EBADMSG)
        }
        let bodyLen = Int(head.payloadLength)
        guard head.payloadLength <= UInt32(TCPConnection.maxPayload) else { throw POSIXError(.EBADMSG) }
        let frameLen = HEADER_SIZE + bodyLen
        guard available >= frameLen else { return nil }
        let body = Data(carry[(base + HEADER_SIZE)..<(base + frameLen)])
        readOffset += frameLen
        if readOffset == carry.count {
            carry.removeAll(keepingCapacity: true)
            readOffset = 0
        } else if readOffset >= 65_536 && readOffset * 2 >= carry.count {
            carry.removeSubrange(carry.startIndex..<(carry.startIndex + readOffset))
            readOffset = 0
        }
        return (head, body)
    }

    /// T3 帧校验：QUIC 链路已由强制 TLS 1.3 加密，不再做应用层二次解密。
    /// 若跨版本对端发来带 `FLAG_ENCRYPTED` 的帧，明确以 `EPROTO` 拒收，
    /// 绝不静默把密文当明文交上层。
    private func verifyIncomingFrame(_ head: PacketHeader, _ body: Data) throws -> Data {
        if head.flags & FLAG_ENCRYPTED != 0 {
            throw POSIXError(.EPROTO)
        }
        return body
    }

    /// 统一记录流错误并保留原始错误类型上抛，禁止静默替换为无上下文 ECONNRESET。
    internal func recordStreamError(_ error: Error, phase: String, cls: StreamClass?) {
        let normalized = normalizeTransportError(error)
        let streamInfo: String
        if let cls {
            streamInfo = "stream=\(cls) tag=0x\(String(cls.tag, radix: 16))"
        } else {
            streamInfo = "stream=none"
        }
        if !(isClosed() && (error is CancellationError || (normalized as? POSIXError)?.code == .ECANCELED)) {
            Self.logDiagnostic("quic: error [phase=\(phase) \(streamInfo)] \(Self.describeError(error))")
        }
        noteSessionEOF(normalized)
    }

    /// 一条入站流的读取循环：按帧长重组、校验、经有界反压入队。流内顺序
    /// 保持；跨流到达顺序即归并顺序。FIN 前压着的整帧照常交付（与 TCP 一致）。
    private func pumpStream(_ stream: QUIC.Stream<QUICStream>, cls: StreamClass) {
        let task = Task { [weak self] in
            var carry = Data()
            var readOffset = 0
            do {
                while true {
                    let (chunk, meta): (Data, QUICStream.Metadata)
                    do {
                        (chunk, meta) = try await stream.receive(atLeast: 1, atMost: 1 << 20)
                    } catch let e as POSIXError where e.code == .ETIMEDOUT {
                        continue    // 空闲流 receive 超时：继续等（真断开不是这个错误）。
                    } catch let e as NWError {
                        if case .posix(.ETIMEDOUT) = e { continue }
                        if case .posix(.ENOTCONN) = e {
                            // macOS Network.framework QUIC stream.receive(atLeast: 1) 在对端
                            // 优雅 FIN/关连且无剩余字节时抛 ENOTCONN(57)；先留结构化诊断日志，
                            // 再按对端 EOF 收场（与 TCP recv()==0 → ECONNRESET 语义对齐）。
                            Self.logDiagnostic("quic: peer closed stream [phase=pumpStream stream=\(cls) tag=0x\(String(cls.tag, radix: 16))] \(Self.describeError(e))")
                            break
                        }
                        throw e
                    }
                    carry.append(chunk)
                    while let (head, body) = try Self.popFrame(&carry, readOffset: &readOffset) {
                        guard let self else { return }
                        let plain = try self.verifyIncomingFrame(head, body)
                        await self.pushMergedAsync(cls: cls, header: head, payload: plain)
                    }
                    if meta.endOfStream { break }
                }
                self?.noteSessionEOF(nil)
            } catch {
                self?.recordStreamError(error, phase: "pumpStream", cls: cls)
            }
        }
        track(task)
    }

    private func track(_ task: Task<Void, Never>) {
        readerLock.lock()
        readerTasks.append(task)
        if readerTasks.count > 64 { readerTasks.removeFirst(readerTasks.count - 32) }
        readerLock.unlock()
        if isClosed() {
            task.cancel()
        }
    }

    // MARK: server accept

    /// accept 侧把就绪的 QUIC 连接接入**本会话引擎**并保持挂起至连接结束或
    /// 本会话 `close()`。`NetworkListener<QUIC>.run` 的连接处理器闭包决定
    /// 底层连接的生命周期——处理器提前返回会被框架拆连接（T8 探针记录：
    /// 握手能过、~100ms 后两端 ETIMEDOUT）。这里仍用受 `readerTasks` 追踪的
    /// Task 运行 `conn.inboundStreams`，并在当前 async 上下文 `await task.value`：
    /// 既保证连接处理器在会话存活期内不提前返回，又保证 `engine.close()` 能
    /// 立即取消 `inboundStreams` 让处理器干净退出、不影响同监听的后续重连。
    /// 四条流的 1 字节标签全部登记完即回调 onComplete（QUICListener 据此把
    /// 引擎入队并 signal 唤醒 waitConnection）。
    func adopt(connection conn: NetworkConnection<QUIC>,
               onComplete: @escaping @Sendable (QUICEngine) -> Void,
               onAbandoned: @escaping @Sendable (QUICEngine) -> Void) async {
        setConnection(conn)
        let gate = AdoptGate()
        stateLock.lock()
        if closedFlag {
            // 引擎已关闭还来连接（竞态尾巴）：处理器直接返回，框架拆连接。
            stateLock.unlock()
            return
        }
        adoptGate = gate
        stateLock.unlock()
        let task = Task { [weak self] in
            defer { gate.fire() }
            do {
                try await conn.inboundStreams { [weak self] stream in
                    guard let self else { return }
                    let (tagData, _) = try await stream.receive(exactly: 1)
                    guard let tag = tagData.first, let cls = StreamClass.fromTag(tag) else {
                        let rawTag = tagData.first.map { String(format: "0x%02x", $0) } ?? "empty"
                        Self.logDiagnostic("quic: error [phase=adopt tag=\(rawTag)] unknown stream class tag")
                        throw POSIXError(.EPROTO)
                    }
                    let (fresh, complete) = self.registerStream(stream, for: cls)
                    guard fresh else { return }
                    self.pumpStream(stream, cls: cls)
                    if complete { onComplete(self) }
                }
            } catch {
                if let self {
                    self.recordStreamError(error, phase: "adopt", cls: nil)
                    onAbandoned(self)
                }
            }
        }
        track(task)
        // 处理器等 gate 而非桥接任务：close() 先到则处理器立即返回、框架
        // 随即拆连接（桥接任务被取消后随连接终结释放）；桥接自行结束
        // （对端断开/坏标签）则 defer 触发同一 gate。
        await gate.wait()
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

    /// 建连状态机单次续体收敛盒（供 `connectAsClient` 与单测共用）：
    /// 显式处理 `.waiting(err)`（记录诊断日志、可判定不可达的立即失败）、
    /// `.failed(err)`、`.cancelled` 与超时，确保续体严格只 resume 一次。
    internal final class ConnectAwaiter: @unchecked Sendable {
        private let lock = NSLock()
        private let endpointLabel: String
        private var continuation: CheckedContinuation<Void, Error>?
        private var pendingResult: Result<Void, Error>?
        private var finished = false
        private(set) var lastWaitingError: NWError?

        init(endpointLabel: String) {
            self.endpointLabel = endpointLabel
        }

        func install(_ cont: CheckedContinuation<Void, Error>) {
            lock.lock()
            if let result = pendingResult {
                pendingResult = nil
                lock.unlock()
                cont.resume(with: result)
                return
            }
            continuation = cont
            lock.unlock()
        }

        func handleState(_ state: NetworkChannel<QUIC>.State) {
            switch state {
            case .ready:
                resolve(.success(()))
            case .failed(let err):
                QUICEngine.logDiagnostic("quic: connect failed [phase=connect endpoint=\(endpointLabel)] \(QUICEngine.describeError(err))")
                resolve(.failure(normalizeTransportError(err)))
            case .cancelled:
                QUICEngine.logDiagnostic("quic: connect cancelled [phase=connect endpoint=\(endpointLabel)]")
                resolve(.failure(QUICTransportError.streamSetupFailed("cancelled")))
            case .waiting(let err):
                lock.lock()
                lastWaitingError = err
                lock.unlock()
                QUICEngine.logDiagnostic("quic: connect waiting [phase=connect endpoint=\(endpointLabel)] \(QUICEngine.describeError(err))")
                if QUICEngine.isTerminalWaitingError(err) {
                    resolve(.failure(normalizeTransportError(err)))
                }
            case .setup, .preparing:
                break
            @unknown default:
                break
            }
        }

        /// P2：超时覆盖到哪个阶段。.ready 前 = connect；.ready 后的四流建流
        /// 阶段 = streams（超时兜底延伸后需要区分诊断口径）。
        private var phase = "connect"   // guarded by lock

        func enterStreamsPhase() {
            lock.lock()
            phase = "streams"
            lock.unlock()
        }

        func handleTimeout() {
            lock.lock()
            let waitErr = lastWaitingError
            let phase = self.phase
            lock.unlock()
            let detail = waitErr.map { "waiting: \(QUICEngine.describeError($0))" }
            QUICEngine.logDiagnostic("quic: connect timeout [phase=\(phase) endpoint=\(endpointLabel)] \(detail ?? "no response")")
            resolve(.failure(QUICTransportError.handshakeTimeout(detail: detail)))
        }

        /// 超时收场的错误详情：建流阶段超时时挂起的 openStream 以拆连接错误
        /// 返回，catch 侧统一按 handshakeTimeout(detail) 上抛。
        func timeoutDetail() -> String? {
            lock.lock(); defer { lock.unlock() }
            return lastWaitingError.map { "waiting: \(QUICEngine.describeError($0))" }
        }

        func handleCancelled() {
            resolve(.failure(CancellationError()))
        }

        private func resolve(_ result: Result<Void, Error>) {
            lock.lock()
            guard !finished else { lock.unlock(); return }
            finished = true
            let cont = continuation
            continuation = nil
            if cont == nil {
                pendingResult = result
            }
            lock.unlock()
            cont?.resume(with: result)
        }
    }

    /// connectAsClient 的收口盒：建流工作协程、超时任务与调用方取消三方
    /// 竞速，结果严格只取第一个。迟到的成功必须自行 close 引擎（调用方已
    /// 按超时/取消收场，不能把迟到的会话泄漏给任何人）。
    final class ConnectFinishBox: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Result<QUICEngine, Error>, Never>?
        private var pending: Result<QUICEngine, Error>?
        private var resolved = false

        /// 等待结果（先 install 后产出，与先产出后 install 两种时序都正确）。
        func awaitResult(_ cont: CheckedContinuation<Result<QUICEngine, Error>, Never>) {
            lock.lock()
            if let p = pending {
                pending = nil
                lock.unlock()
                cont.resume(returning: p)
                return
            }
            continuation = cont
            lock.unlock()
        }

        /// 成功收口；false = 已有结果先行，本次引擎由调用方就地关闭。
        @discardableResult
        func succeed(_ engine: QUICEngine) -> Bool {
            guard resolve(.success(engine)) else { return false }
            return true
        }

        /// 失败收口；false = 已有结果先行（丢弃即可）。
        @discardableResult
        func fail(_ error: Error) -> Bool {
            resolve(.failure(error))
        }

        private func resolve(_ result: Result<QUICEngine, Error>) -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard !resolved else { return false }
            resolved = true
            if let cont = continuation {
                continuation = nil
                cont.resume(returning: result)
            } else {
                pending = result
            }
            return true
        }
    }

    static func connectAsClient(host: String, port: UInt16, timeoutSeconds: Double) async throws -> QUICEngine {
        let engine = QUICEngine(isClient: true)
        guard let quicPort = NWEndpoint.Port(rawValue: port) else {
            throw QUICTransportError.streamSetupFailed("bad port \(port)")
        }
        let endpointLabel = "\(host):\(port)"
        let conn = NetworkConnection<QUIC>(
            to: NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: quicPort),
            using: { makeOptions(identity: nil, trustPeer: true) })
        let awaiter = ConnectAwaiter(endpointLabel: endpointLabel)
        // onStateUpdate 不强捕获 conn，确保超时/失败时 conn 引用归零即析构取消底层 nw_connection。
        conn.onStateUpdate { _, state in
            awaiter.handleState(state)
        }
        let timeoutNs = UInt64(max(0.05, timeoutSeconds) * 1_000_000_000)
        // P2：超时此前只覆盖到连接 .ready——timeoutTask 在 .ready 即被取消，
        // 四条流的 openStream/首字节发送没有兜底，对端 .ready 后不接受流
        // （或保持连接却永不授予流额度）时建连协程连同同步包装层的信号量
        // 一起无限悬挂。现在整个「.ready → TLS 1.3 校验 → 四流建流」作为
        // 工作协程与超时竞速：超时先行则调用方立即收到 handshakeTimeout。
        //
        // 新 NetworkConnection API 没有公开的 cancel——挂起中的 openStream
        // 调用帧持有连接引用，无法外部拆除。残留的挂起协程不阻塞调用方，
        // 随连接 idleTimeout（makeOptions 的 30s 兜底）自然消亡；迟到的成
        // 功由收口盒就地 close 引擎，不向调用方泄漏半死会话。
        let finish = ConnectFinishBox()
        let work = Task.detached(priority: .userInitiated) {
            do {
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                        awaiter.install(cont)
                        _ = conn.start()
                        // 避免 start() 同步推进状态与 install 之间的竞态。
                        let current = conn.state
                        if current != .setup && current != .preparing {
                            awaiter.handleState(current)
                        }
                    }
                } onCancel: {
                    awaiter.handleCancelled()
                }
                conn.onStateUpdate { _, _ in }
                awaiter.enterStreamsPhase()

                engine.setConnection(conn)
                engine.negotiatedTLSVersion =
                    sec_protocol_metadata_get_negotiated_tls_protocol_version(conn.securityProtocolMetadata).rawValue
                guard engine.negotiatedTLSVersion == 0x0304 else {
                    throw QUICTransportError.streamSetupFailed("TLS 1.3 required, got 0x\(String(engine.negotiatedTLSVersion, radix: 16))")
                }
                // 四条流：control → audio → video → bulk，各带 1 字节等级标签。
                for cls in StreamClass.allCases {
                    let stream = try await conn.openStream()
                    try await stream.send(Data([cls.tag]))
                    _ = engine.registerStream(stream, for: cls)
                    engine.pumpStream(stream, cls: cls)
                }
                if !finish.succeed(engine) {
                    // 超时/取消已先行收场：迟到的引擎就地关闭，不泄漏。
                    engine.close()
                }
            } catch {
                conn.onStateUpdate { _, _ in }
                engine.close()
                finish.fail(error)
            }
        }
        let timeoutTask = Task.detached(priority: .userInitiated) {
            try? await Task.sleep(nanoseconds: timeoutNs)
            guard !Task.isCancelled else { return }
            // 先记日志并解除 .ready 前挂起的内层续体（其收口错误同为
            // handshakeTimeout），再收口外层——保证调用方返回前诊断日志
            // 已经落盘；输掉竞速时 resolve 是 no-op，仅多一条日志可读性
            // 代价，由 finish.fail 的返回值吸收。
            awaiter.handleTimeout()
            _ = finish.fail(QUICTransportError.handshakeTimeout(detail: awaiter.timeoutDetail()))
        }
        // 三方竞速的外层等待：建流完成 / 超时 / 调用方取消，先到先得。
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Result<QUICEngine, Error>, Never>) in
                finish.awaitResult(cont)
            }
        } onCancel: {
            finish.fail(CancellationError())
        }
        timeoutTask.cancel()
        work.cancel()
        switch result {
        case .success(let made):
            return made
        case .failure(let error):
            // 内部超时竞速会把超时误报成裸 CancellationError（timeout 先
            // fail handshakeTimeout、work.cancel 又让取消路径 fail
            // CancellationError，谁先抢到锁谁赢）——外层任务并未被取消时
            // 它必是内部产物，翻译回可诊断的 handshakeTimeout。
            if error is CancellationError, !Task.isCancelled {
                throw QUICTransportError.handshakeTimeout(detail: awaiter.timeoutDetail())
            }
            throw error
        }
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
        // NetworkListener 默认 newConnectionLimit=1（承袭 NWListener 语义）：
        // 一条连接在途——包括拆除尚未完成——时，后续连接只完成传输握手、
        // 不派发连接处理器。上一会话拆除偏慢的系统（macos-26 runner 的
        // 回环重连用例）上表现为：重连握手成功但应用层 authChallenge 永远
        // 不来，客户端 recv 等满超时。放宽到 16 以匹配会话排队/重连风暴
        // 模型（引擎侧 readyQueue 本就有界）。
        made.newConnectionLimit(16)
        listener = made
        made.onStateUpdate { [weak self] _, state in
            switch state {
            case .ready: self?.ready.signal()
            case .failed(let e): self?.markListenerFailed(e)
            default: break
            }
        }
        // 连接处理器为每条连接造一个全新 QUICEngine 并登记进 adopting（监听
        // 持有强引用），await adopt 保持处理器存活至会话结束或 close()——
        // 处理器提前返回会被 NetworkListener 拆连接（T8 探针记录：~100ms
        // 后两端 ETIMEDOUT）。就位/废弃回调由监听侧收敛。
        let runner = Task { [weak self] in
            do {
                try await made.run { [weak self] conn in
                    guard let self else { return }
                    let engine = QUICEngine(isClient: false)
                    self.registerAdopting(engine)
                    await engine.adopt(connection: conn) { [weak self] session in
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

    /// 已就位但等待取走的会话数（单测观测）。
    internal var pendingReadyCount: Int {
        acceptLock.lock(); defer { acceptLock.unlock() }
        return readyQueue.count
    }

    /// 等一条连接 + 四条流就位；nil = 超时或监听已失败（监听继续活着，可
    /// 再等）。在信号量上等队首就位连接，无轮询、无固定唤醒间隔。
    /// 出队时跳过已关闭/已 EOF 的引擎（排队期间对端断开或引擎被 close），
    /// 并回收它们留下的 acceptSignal 计数，避免把死会话交付出去或让后续
    /// 等待被陈旧信号空转唤醒。
    func waitConnection(timeoutSeconds: Double) throws -> QUICTransport? {
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(0.05, timeoutSeconds) * 1e9)
        while true {
            acceptLock.lock()
            var next: QUICEngine?
            var dead: [QUICEngine] = []
            while !readyQueue.isEmpty {
                let candidate = readyQueue.removeFirst()
                if candidate.isAcceptableForListener() {
                    next = candidate
                    break
                }
                dead.append(candidate)
            }
            let failed = listenerFailed != nil
            acceptLock.unlock()
            for engine in dead { engine.close() }
            if let next { return QUICTransport(engine: next) }
            if failed { return nil }
            // 每条死引擎入队时各 signal 过一次，只回收 dead.count 个陈旧信号。
            // 不能无条件抽干：从释放 acceptLock 到这里之间到达的新有效连接
            // 也会 signal 一次，抽干会把它的唤醒一起吞掉，让 readyQueue 里
            // 明明已有可交付连接却阻塞到超时。
            if !dead.isEmpty {
                for _ in 0..<dead.count { _ = acceptSignal.wait(timeout: .now()) }
                // 回到循环头重查 readyQueue：新连接可能就在上述窗口内入队。
                continue
            }
            let now = DispatchTime.now().uptimeNanoseconds
            if now >= deadline { return nil }
            _ = acceptSignal.wait(timeout: .now() + Double(deadline - now) / 1e9)
        }
    }

    /// 幂等关闭监听：结束监听任务、关闭尚未交付的接入中/排队中会话引擎。
    /// 已交付出去的会话引擎归各自 QUICTransport 所有，不受影响。
    func close() {
        acceptLock.lock()
        let runner = listenerRunner
        listenerRunner = nil
        let unadopted = adopting
        let queued = readyQueue
        adopting = []
        readyQueue = []
        acceptLock.unlock()
        runner?.cancel()
        for engine in unadopted { engine.close() }
        for engine in queued { engine.close() }
    }
}
