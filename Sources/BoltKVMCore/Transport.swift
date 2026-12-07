import Foundation
import Network
import Security
import CryptoKit

// MARK: - T10 transport abstraction
//
// T8 的探针（tools/quic-bench.swift，docs/reports/2026-12-07-m3-spikes.md）证明：
// 同一条 QUIC 连接上 Bulk 打满时 Control 流 P95 只有 1.34–1.46 ms，多流隔离成立。
// T10 把「一条连接」抽象为 SessionTransport。TCP 路径（v0.18.0 线序、心跳、
// 认证、T4 fd 安全、T9 tiles 顺序）逐字节保持不变；QUIC 是显式选项：
//   - `--transport tcp`（默认）：TCPConnection / LegacyTCPTransport，行为与
//     T10 之前完全一致；
//   - `--transport quic`：QUICTransport，仅 macOS 26+ 可用——经典
//     NWProtocolQUIC API 没有客户端发起多流的入口，多路复用只有 macOS 26+
//     的 Swift 绑定（NetworkConnection<QUIC>.openStream / inboundStreams）；
//   - `--transport auto`：QUIC 可用且对端广播支持 QUIC 才用，否则回 TCP。
// 双端（雷雳桥 / 1GbE）实测完成之前，QUIC 不得成为默认。

/// 一条会话连接里的逻辑流等级。四路各自独立排队：QUIC 上是四条独立的
/// 双向流（T8 探针的 bulk/video/control 隔离再加 audio）；TCP 上全部复用
/// 单条流，靠现有 20 字节帧头的 type 字段区分（与 T10 之前的线序一致）。
enum StreamClass: UInt8, CaseIterable, Equatable {
    /// 最高优：输入、命令、光标、心跳、时钟、认证、config、notice。
    case control = 0
    /// 高优：音频流。
    case audio = 1
    /// 中优：视频与脏矩形帧。format / frame / tileFrame 必须同流同序，
    /// 这是 T9 hybrid 会话 tiles 线序保护在 QUIC 上的对应约束。
    case video = 2
    /// 低优：剪贴板与文件。
    case bulk = 3

    /// 流上第一个字节（T8 探针 'C'/'V'/'B' 约定的四路版本）。接收端按这
    /// 个字节把入站流挂到对应等级上。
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

    /// 包类型 → 流等级。纯函数，测试钉住：format/frame/tileFrame 必须同路
    /// 同序；认证全在 control 上（会话密钥派生与时序不能被音频/剪贴板插队）。
    /// T11：能力通告与 clipboardRequest 是会话级小帧，走 control——请求不能
    /// 排在它触发的 bulk 传输后面；offer/promise 数据仍在 bulk（与既有
    /// clipboard/fileTransfer 同路，保持同族 FIFO）。
    static func streamClass(for type: PacketType) -> StreamClass {
        switch type {
        case .format, .frame, .tileFrame:
            return .video
        case .audio:
            return .audio
        case .clipboard, .fileTransfer:
            return .bulk
        case .heartbeat, .timeSync, .input, .command, .authChallenge, .authResponse,
             .authOk, .authExchange, .config, .notice, .cursor, .unknown,
             .capability, .clipboardRequest:
            return .control
        }
    }
}

/// 一条已认证（或待认证）会话的传输抽象。这是 Server / SessionPump /
/// 握手助手看到的一切：TCP 与 QUIC 在这一层之后不可区分。
/// TCP 语义基线（TCPConnection / LegacyTCPTransport 逐条满足）：
///   - 同一连接上的 send 顺序 == 线序，nonce 顺序 == 线序；
///   - recvFrame 返回完整一帧（20 字节头 + payload，按 FLAG_ENCRYPTED 解密）；
///   - setSessionCiphers 一次性原子安装，不会观察到半 re-key 状态。
protocol SessionTransport: AnyObject {
    /// 底层 TCP 连接（如果有）。仍以 TCPConnection 为参数的组件
    /// （ClipboardSync / ServerCursorTracker）只在非 nil 时挂接；QUIC 会话
    /// 上它们显式降级并打日志，而不是静默丢弃。
    var tcpConnection: TCPConnection? { get }

    /// 发送一整帧（packet(...) 的结果）。与 TCPConnection.send 同语义。
    func send(_ data: Data) throws

    /// T4 的帧快速路径：header/payload 分量直发，不拼整帧。
    func send(header pkt: PacketHeader, payload: Data) throws

    /// 读一帧。合并所有入站流（QUIC 上是四路归并队列），每条流内部的
    /// 顺序保持不变。
    func recvFrame() throws -> (PacketHeader, Data)

    /// 按流等级读一帧（QUIC 多流并发收包用；TCP 上等价于 recvFrame）。
    func recvFrame(from streamClass: StreamClass) throws -> (PacketHeader, Data)

    /// 最多等 `seconds` 秒看有没有数据可读（不消费）。握手里的可选帧等待。
    func waitReadable(seconds: Int) -> Bool

    /// 会话读超时（秒）。静默 10 秒 = 对端消失。
    func setRecvTimeout(_ seconds: Int)

    /// 一次性安装会话密钥（认证握手完成点）。QUIC 上会按流等级派生
    /// 子密钥（deriveStreamKeys），各流 nonce 空间互不重叠。
    func setSessionCiphers(send: SessionCipher?, recv: SessionCipher?)

    /// 双向都装了会话密钥才算 true；跳过握手的对端不能发明文帧。
    var hasSessionCipher: Bool { get }

    /// 幂等关闭；进行中的 I/O 以错误收场而不是永远挂着。
    func close()
}

extension SessionTransport {
    /// 单流传输（TCP）的默认实现：所有等级都从同一条流读。
    func recvFrame(from streamClass: StreamClass) throws -> (PacketHeader, Data) {
        try recvFrame()
    }
}

// MARK: - LegacyTCPTransport

/// 现有 TCPConnection 的透传包装。`--transport tcp` 显式回退、连接 v0.18.0
/// 旧对端、以及测试里钉住「抽象层没有改变 TCP 行为」时都用它。
/// 它不添加任何缓冲或重排：每个调用原样转发，线序与直接使用 TCPConnection
/// 完全一致（QUICTransportTests 里有逐项等价回归）。
final class LegacyTCPTransport: SessionTransport, @unchecked Sendable {
    let connection: TCPConnection

    init(_ connection: TCPConnection) {
        self.connection = connection
    }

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

// MARK: - QUIC per-stream session keys

/// QUIC 四路的会话子密钥。输入与 TCP 路径完全相同（握手导出的方向密钥），
/// 只是再用 HKDF 展开一次，info 带流等级与方向——四条流各有一对独立的
/// ChaCha20-Poly1305 密钥，所以各流独立维护 nonce 计数器永远不会撞车
/// （同密钥同 nonce 复用对 Poly1305 是致命的）。两端按同一规则派生，
/// 不占额外往返；握手本身（挑战/响应/X25519）一个字节都没变。
func deriveStreamKeys(sessionKey: SymmetricKey, streamClass: StreamClass,
                       infoSuffix: String) -> SymmetricKey {
    let ikm = sessionKey.withUnsafeBytes { Data($0) }
    return HKDF<SHA256>.deriveKey(
        inputKeyMaterial: SymmetricKey(data: ikm),
        salt: Data("boltkvm quic stream".utf8),
        info: Data("boltkvm quic \(streamClass.rawValue) \(infoSuffix)".utf8),
        outputByteCount: 32)
}

// MARK: - QUIC self-signed identity (runtime only)

/// 运行时生成一张自签名证书（系统 /usr/bin/openssl → 临时 PKCS#12 →
/// SecPKCS12Import），用完即删临时目录，不落盘、不入库。QUIC 的 TLS 1.3
/// 只负责链路加密；机器身份仍由其上的应用层 PSK 握手（挑战/响应不变）
/// 仲裁——错密钥照样在应用层被拒（QUICTransportTests 钉住）。失败返回 nil，
/// 调用方降级（auto 回 TCP，quic 报错退出）。
func makeQUICIdentity() -> sec_identity_t? {
    func findOpenSSL() -> String? {
        for path in ["/usr/bin/openssl", "/opt/homebrew/bin/openssl", "/usr/local/bin/openssl"] {
            if FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        return nil
    }
    guard let openssl = findOpenSSL() else {
        log("quic: openssl CLI not found; QUIC transport unavailable")
        return nil
    }
    let dir = NSTemporaryDirectory() + "boltkvm-quic-cert-\(Int.random(in: 100_000...999_999))"
    let key = dir + "/key.pem"
    let crt = dir + "/cert.pem"
    let p12 = dir + "/bundle.p12"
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
    guard created else { return nil }
    let okKey = run(["req", "-x509", "-newkey", "rsa:2048", "-nodes",
                     "-keyout", key, "-out", crt, "-days", "2",
                     "-subj", "/CN=boltkvm-quic", "-sha256"], step: "req")
    let okP12 = run(["pkcs12", "-export", "-inkey", key, "-in", crt,
                     "-out", p12, "-passout", "pass:\(pass)", "-name", "boltkvm-quic"],
                    step: "pkcs12")
    let data = okKey && okP12 ? (try? Data(contentsOf: URL(fileURLWithPath: p12))) ?? Data() : Data()
    guard !data.isEmpty else { return nil }
    var items: CFArray?
    let opts = [kSecImportExportPassphrase as String: pass] as CFDictionary
    let status = SecPKCS12Import(data as CFData, opts, &items)
    guard status == errSecSuccess,
          let arr = items as? [[String: Any]],
          let identity = arr.first?[kSecImportItemIdentity as String] as! SecIdentity? else {
        log("quic: SecPKCS12Import failed (\(status))")
        return nil
    }
    return sec_identity_create(identity)
}

// MARK: - QUICTransport

/// QUIC 路径是否可用（macOS 26+ 的 Swift QUIC 绑定）。所有门控的唯一入口。
var quicTransportAvailable: Bool {
    if #available(macOS 26.0, *) { return true }
    return false
}

/// QUIC 传输的失败语义与 TCP 路径的 POSIXError 对齐，调用方（认证失败判
/// EACCES、断线判 ECONNRESET 等）不用写两套。本类型自身的错误用这个域。
enum QUICTransportError: Error, CustomStringConvertible {
    case unavailable           // macOS < 26 或引擎未装配
    case handshakeTimeout
    case streamSetupFailed(String)
    case identityUnavailable

    var description: String {
        switch self {
        case .unavailable:
            return "QUIC transport requires macOS 26+ (classic NWProtocolQUIC has no client-stream API)"
        case .handshakeTimeout:
            return "QUIC handshake timed out"
        case .streamSetupFailed(let why):
            return "QUIC stream setup failed: \(why)"
        case .identityUnavailable:
            return "QUIC self-signed identity could not be created"
        }
    }
}

/// 同一条 QUIC 连接上的四条客户端发起双向流。本类型是 macOS 15 部署目标
/// 下的无门控外壳：真正的引擎（持有 Network.framework 的 QUIC 类型）只在
/// `#available(macOS 26.0, *)` 时装配（Swift 的 stored property 不能带可用性
/// 标注，AnyObject 装箱是标准解法）。所有 SessionTransport 入口先做运行时
/// 门控再转发；不满足时抛 `.unavailable`。
///
/// 线序与加密：
///   - 每条流一个串行发送管道（等价 TCP 的 sendLock）：format/frame/
///     tileFrame 同在 video 流上，T9 tiles 线序保持；
///   - 每流一对 SessionCipher（HKDF 子密钥，见 deriveStreamKeys），wire 帧
///     形状与 TCP 逐字节一致（20 字节头 + seal(body) + tag）；
///   - 认证握手（挑战/响应/authOk/X25519）原样跑在 control 流上，错密钥
///     在应用层被拒。
final class QUICTransport: SessionTransport, @unchecked Sendable {
    private let engine: AnyObject?
    private let stateLock = NSLock()
    private var recvTimeoutSeconds: Int = TCPConnection.sessionRecvTimeout

    init(engine: AnyObject?) {
        self.engine = engine
    }

    /// 读超时跨外壳与引擎共享（握手助手会调 setRecvTimeout）。
    var currentRecvTimeout: Int {
        stateLock.lock(); defer { stateLock.unlock() }
        return recvTimeoutSeconds
    }

    /// 本机已装配的引擎（测试诊断用；macOS 15 上为 nil）。
    var engineForDiagnostics: AnyObject? { engine }

    /// 传输失败统一成 POSIXError 语义（NWError 经 NSError 桥接后域名不同，
    /// 调用方/测试按 ECONNRESET/EPIPE 判型会漏）。TCP 路径天然全是
    /// POSIXError；这里把 QUIC 路径对齐到同一套。
    static func normalizeTransportError(_ error: Error) -> Error {
        if let p = error as? POSIXError { return p }
        if let nw = error as? NWError {
            switch nw {
            case .posix(let code): return POSIXError(code)
            default: return error    // DNS/TLS 错误不是 POSIX 语义，原样上抛
            }
        }
        if let posixCode = (error as NSError?)?.code, error._domain == NSPOSIXErrorDomain,
           let code = POSIXErrorCode(rawValue: Int32(truncatingIfNeeded: posixCode)) {
            return POSIXError(code)
        }
        return error
    }

    /// TLS 协商版本（tls_protocol_version_t rawValue；0x0304 = TLS 1.3）。
    /// 回环测试用它钉住「QUIC 路径真的跑在 TLS 1.3 上」。
    var negotiatedTLSVersion: UInt16 {
        guard #available(macOS 26.0, *), let e = engine as? QUICEngine else { return 0 }
        return e.negotiatedTLSVersion
    }

    func setRecvTimeout(_ seconds: Int) {
        stateLock.lock()
        recvTimeoutSeconds = seconds
        stateLock.unlock()
        if #available(macOS 26.0, *), let e = engine as? QUICEngine { e.setRecvTimeout(seconds) }
    }

    var tcpConnection: TCPConnection? { nil }
    var hasSessionCipher: Bool {
        guard #available(macOS 26.0, *), let e = engine as? QUICEngine else { return false }
        return e.hasSessionCipher
    }
    func setSessionCiphers(send: SessionCipher?, recv: SessionCipher?) {
        guard #available(macOS 26.0, *), let e = engine as? QUICEngine else { return }
        e.setSessionCiphers(send: send, recv: recv)
    }

    func send(_ data: Data) throws {
        guard #available(macOS 26.0, *), let e = engine as? QUICEngine else {
            throw QUICTransportError.unavailable
        }
        do { try e.sendRawFrame(data) }
        catch { throw Self.normalizeTransportError(error) }
    }

    func send(header pkt: PacketHeader, payload: Data) throws {
        guard #available(macOS 26.0, *), let e = engine as? QUICEngine else {
            throw QUICTransportError.unavailable
        }
        do { try e.sendFrame(header: pkt, payload: payload) }
        catch { throw Self.normalizeTransportError(error) }
    }

    func recvFrame() throws -> (PacketHeader, Data) {
        guard #available(macOS 26.0, *), let e = engine as? QUICEngine else {
            throw QUICTransportError.unavailable
        }
        do { return try e.recvMergedFrame(timeoutSeconds: currentRecvTimeout) }
        catch { throw Self.normalizeTransportError(error) }
    }

    func recvFrame(from streamClass: StreamClass) throws -> (PacketHeader, Data) {
        guard #available(macOS 26.0, *), let e = engine as? QUICEngine else {
            throw QUICTransportError.unavailable
        }
        do { return try e.recvFrame(from: streamClass, timeoutSeconds: currentRecvTimeout) }
        catch { throw Self.normalizeTransportError(error) }
    }

    func waitReadable(seconds: Int) -> Bool {
        guard #available(macOS 26.0, *), let e = engine as? QUICEngine else { return false }
        return e.waitReadable(seconds: seconds)
    }

    func close() {
        guard #available(macOS 26.0, *), let e = engine as? QUICEngine else { return }
        e.close()
    }

    // MARK: construction（sync 门面 → async 引擎的桥接都在这里）

    /// 客户端发起：连一条 QUIC 连接，开满四条流并打上等级标签。失败
    /// （对端不是 QUIC / 端口不通 / 握手超时）直接抛错；auto 语义由调用方
    /// 降级到 TCP。
    static func connect(host: String, port: UInt16, timeoutSeconds: Double = 6) throws -> QUICTransport {
        guard #available(macOS 26.0, *) else { throw QUICTransportError.unavailable }

        let sem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var made: QUICEngine?
        nonisolated(unsafe) var thrown: Error?
        Task {
            do { made = try await QUICEngine.connectAsClient(host: host, port: port, timeoutSeconds: timeoutSeconds) }
            catch { thrown = Self.normalizeTransportError(error) }
            sem.signal()
        }
        sem.wait()
        if let thrown { throw thrown }
        guard let made else { throw QUICTransportError.streamSetupFailed("engine missing") }
        return QUICTransport(engine: made)
    }

    /// 服务端：在 `bindSpec`（与 --bind 同语法）上起 QUIC 监听（可带
    /// Bonjour TXT 广播），等第一条连接 + 四条流就位。nil = 超时无人连
    /// （与 TCPListener.acceptOrTimeout 同语义）。一次性场景用（测试、
    /// 单发工具）；长驻服务用 prepareListener + waitConnection，证书只
    /// 生成一次。
    static func serve(port: UInt16, bindSpec: String, timeoutSeconds: Double,
                      txtRecord: [String: String]?) throws -> QUICTransport? {
        let handle = try prepareListener(port: port, bindSpec: bindSpec, txtRecord: txtRecord)
        defer { handle.close() }
        return try handle.waitConnection(timeoutSeconds: timeoutSeconds)
    }

    /// 长驻监听句柄：证书与监听只装配一次，`waitConnection` 可按小超时
    /// 反复调用（auto 模式的轮询切片），`close` 释放端口。
    typealias Handle = QUICListenerHandle
    static func prepareListener(port: UInt16, bindSpec: String,
                                txtRecord: [String: String]?) throws -> Handle {
        guard #available(macOS 26.0, *) else { throw QUICTransportError.unavailable }
        return try QUICListenerHandle(port: port, bindSpec: bindSpec, txtRecord: txtRecord)
    }

    /// auto 判定：QUIC 监听能否在本机该地址上起来（绑定即弃）。
    static func listenerAvailable(bindSpec: String, port: UInt16) -> Bool {
        guard #available(macOS 26.0, *) else { return false }
        return QUICEngine.probeListener(bindSpec: bindSpec, port: port)
    }
}

/// 见 QUICTransport.prepareListener。与 QUICTransport 同样的门控外壳模式：
/// 引擎本体只在 macOS 26+ 装配（AnyObject 装箱，绕开 stored property 的
/// 可用性限制）。
final class QUICListenerHandle: @unchecked Sendable {
    private let box: AnyObject?

    fileprivate init(port: UInt16, bindSpec: String, txtRecord: [String: String]?) throws {
        if #available(macOS 26.0, *) {
            guard let identity = makeQUICIdentity() else { throw QUICTransportError.identityUnavailable }
            box = try QUICEngineBox.startListener(port: port, bindSpec: bindSpec,
                                                  identity: identity, txtRecord: txtRecord)
        } else {
            box = nil
        }
    }

    /// 等一条连接 + 四条流就位；nil = 超时（监听继续活着，可再等）。
    func waitConnection(timeoutSeconds: Double) throws -> QUICTransport? {
        guard #available(macOS 26.0, *), let engineBox = box as? QUICEngineBox else {
            throw QUICTransportError.unavailable
        }
        return try engineBox.waitConnection(timeoutSeconds: timeoutSeconds)
            .map { QUICTransport(engine: $0) }
    }

    /// 实际绑定的 UDP 端口（port 0 = 内核分配；回环测试用它拿端口）。
    var boundPort: UInt16? {
        guard #available(macOS 26.0, *), let engineBox = box as? QUICEngineBox else { return nil }
        return engineBox.boundPort
    }

    func close() {
        if #available(macOS 26.0, *), let engineBox = box as? QUICEngineBox {
            engineBox.closeListener()
        }
    }
}

@available(macOS 26.0, *)
final class QUICEngineBox: @unchecked Sendable {
    private let listener: NetworkListener<QUIC>
    private let engine: QUICEngine
    private let ready = DispatchSemaphore(value: 0)
    private nonisolated(unsafe) var listenerFailed: Error?
    private let boxLock = NSLock()
    private var currentBox: QUICEngine.AcceptBox
    private var runner: Task<Void, Never>?

    private init(listener: NetworkListener<QUIC>, engine: QUICEngine) {
        self.listener = listener
        self.engine = engine
        self.currentBox = QUICEngine.AcceptBox()
    }

    static func startListener(port: UInt16, bindSpec: String, identity: sec_identity_t,
                              txtRecord: [String: String]?) throws -> QUICEngineBox {
        let target = try resolveBindAddress(bindSpec)
        let engine = QUICEngine(isClient: false)
        let params = NWParameters()
        params.requiredLocalEndpoint = try QUICEngine.endpoint(for: target, port: port)
        // 不设 allowLocalEndpointReuse：实测它与 QUIC 连接的路径选择冲突
        // （accept 出来的连接 waiting(ENETDOWN)，握手 ETIMEDOUT，2026-12-07
        // 回环）；T8 探针的可用口径没带这个 flag。端口占用时让监听直接
        // 失败（auto 模式按瞬时错误重试）。

        let listener: NetworkListener<QUIC>
        if let txtRecord {
            var serviceTXT = NWTXTRecord()
            for (k, v) in txtRecord { serviceTXT.setEntry(.string(v), for: k) }
            listener = try NetworkListener<QUIC>(
                for: .bonjour(name: nil, type: DiscoveryConstants.serviceType, txtRecord: serviceTXT),
                using: .parameters(initialParameters: params) { QUICEngine.makeOptions(identity: identity, trustPeer: false) })
        } else {
            listener = try NetworkListener<QUIC>(
                for: nil,
                using: .parameters(initialParameters: params) { QUICEngine.makeOptions(identity: identity, trustPeer: false) })
        }
        let box = QUICEngineBox(listener: listener, engine: engine)
        listener.onStateUpdate { [weak box] _, state in
            switch state {
            case .ready: box?.ready.signal()
            case .failed(let e): box?.listenerFailed = e; box?.ready.signal()
            default: break
            }
        }
        let runner = Task { [weak box] in
            guard let box else { return }
            do {
                try await listener.run { conn in
                    let acceptEngine = box.engine
                    acceptEngine.onLanesReady = { box.deliver(acceptEngine) }
                    // 处理器必须活到会话结束：连接的生命期由这个闭包持有
                    //（实测 2026-12-07：闭包提前返回，框架随即拆连接——
                    // 握手能过、数据能发，~100ms 后两端 ETIMEDOUT）。
                    await acceptEngine.adopt(connection: conn)
                }
            } catch {
                box.listenerFailed = error
                box.deliver(nil)
            }
        }
        box.runner = runner
        engine.setListenerRunner(runner)

        guard box.ready.wait(timeout: .now() + 5) == .success, box.listenerFailed == nil else {
            runner.cancel()
            throw box.listenerFailed ?? QUICTransportError.streamSetupFailed("listener not ready")
        }
        return box
    }

    private func deliver(_ engine: QUICEngine?) {
        boxLock.lock()
        let box = currentBox
        currentBox = QUICEngine.AcceptBox()
        boxLock.unlock()
        box.finish(engine)
    }

    fileprivate func waitConnection(timeoutSeconds: Double) throws -> QUICEngine? {
        boxLock.lock()
        let box = currentBox
        boxLock.unlock()
        if box.gotEngine(withinSeconds: timeoutSeconds) {
            return engine
        }
        return nil
    }

    fileprivate var boundPort: UInt16? {
        listener.port?.rawValue
    }

    fileprivate func closeListener() {
        runner?.cancel()
    }
}

// MARK: - QUIC engine (macOS 26+)

@available(macOS 26.0, *)
final class QUICEngine: @unchecked Sendable {
    static let alpnName = "boltkvm-quic"

    /// 单次 stream.send 的分片上限。T8 实测（m3-spikes 偏差记录 5）：单次
    /// send ≥1 MiB 出现过一次 ETIMEDOUT，256 KiB 全程稳定。
    static let sendChunkBytes = 256 * 1024

    /// 一个流等级的全部状态。发送走串行管道（调用顺序 == 线上字节顺序），
    /// 接收由引擎的 reader 任务解帧后送入共享归并队列。
    final class Lane: @unchecked Sendable {
        let streamClass: StreamClass
        private let queue: DispatchQueue                 // 串行发送管道
        private let cipherLock = NSLock()
        private var sendCipher: SessionCipher?
        private var recvCipher: SessionCipher?
        private nonisolated(unsafe) var stream: QUIC.Stream<QUICStream>?
        private let streamLock = NSLock()

        init(streamClass: StreamClass) {
            self.streamClass = streamClass
            self.queue = DispatchQueue(label: "boltkvm.quic.send.\(streamClass)")
        }

        func setSendCipher(_ c: SessionCipher?) { cipherLock.lock(); sendCipher = c; cipherLock.unlock() }
        func setRecvCipher(_ c: SessionCipher?) { cipherLock.lock(); recvCipher = c; cipherLock.unlock() }
        func currentSendCipher() -> SessionCipher? { cipherLock.lock(); defer { cipherLock.unlock() }; return sendCipher }
        func currentRecvCipher() -> SessionCipher? { cipherLock.lock(); defer { cipherLock.unlock() }; return recvCipher }

        func attach(stream s: QUIC.Stream<QUICStream>) {
            streamLock.lock(); stream = s; streamLock.unlock()
        }

        /// 优雅收尾的 FIN：空帧 + endOfStream。新的 Swift 绑定没有显式
        /// cancel——连接级关闭就是「四条流都 endOfStream」，对端读者随之
        /// EOF。fire-and-forget：close() 永不阻塞等它。
        func sendEndOfStreamInBackground() {
            queue.async { [weak self] in
                guard let self else { return }
                self.streamLock.lock()
                let s = self.stream
                self.streamLock.unlock()
                guard let s else { return }
                Task { try? await s.send(Data(), endOfStream: true) }
            }
        }

        func detach() {
            streamLock.lock(); stream = nil; streamLock.unlock()
        }

        /// 发送一个已 seal 的帧（header + ciphertext + tag 分片提交）。
        /// queue.sync 保证：同一 Lane 上调用顺序 == 提交顺序 == 线上字节顺序，
        /// 与 TCPConnection 的「seal 与写同锁」语义一致；bulk 打满时这里
        /// 自然形成背压（等价 TCP 的 SO_SNDTIMEO 阻塞，超时由 QUIC
        /// idleTimeout 30 s 兜底）。
        func submit(headerData: Data, body: Data) throws {
            let cipher = currentSendCipher()
            let (sealedHeader, sealedBody, sealedTag) =
                cipher.map { $0.seal(header: headerData, body: body) }
                ?? (headerData, body, Data())
            // ChaChaPoly.SealedBox.ciphertext 是 combined（nonce+ct+tag）的
            // 切片（startIndex=12）！TCP 路径用 withUnsafeBytes 写它所以从不
            // 碰索引；这里的分片 subdata 用绝对索引，必须先 Data(...) 拷贝
            // 重定基，否则 slice 上 0..<count 直接越界崩溃（2026-12-07 实测）。
            let headData = Data(sealedHeader)
            let bodyData = Data(sealedBody)
            let tagData = Data(sealedTag)
            nonisolated(unsafe) var thrown: Error?
            let sem = DispatchSemaphore(value: 0)
            queue.sync {
                streamLock.lock()
                let s = stream
                streamLock.unlock()
                let task = Task {
                    do {
                        guard let s else { throw POSIXError(.EBADF) }
                        try await s.send(headData)
                        var offset = 0
                        while offset < bodyData.count {
                            let end = min(offset + QUICEngine.sendChunkBytes, bodyData.count)
                            try await s.send(bodyData.subdata(in: offset..<end))
                            offset = end
                        }
                        if !tagData.isEmpty { try await s.send(tagData) }
                    } catch { thrown = QUICTransport.normalizeTransportError(error) }
                    sem.signal()
                }
                sem.wait()
                _ = task
            }
            if let thrown { throw thrown }
        }

        /// 整帧（packet(...) 结果）：按头拆分量走同一条管道。
        func submitRaw(_ frame: Data) throws {
            guard frame.count >= HEADER_SIZE else {
                // 与 SessionCipher 的短帧直通一致：不可解的输入原样出门。
                try submit(headerData: frame, body: Data())
                return
            }
            guard let head = PacketHeader.decode(frame.prefix(HEADER_SIZE)) else {
                try submit(headerData: frame, body: Data())
                return
            }
            let body = frame.subdata(in: HEADER_SIZE..<frame.count)
            try submit(headerData: PacketHeader(type: head.type, flags: head.flags,
                                                ptsMicros: head.ptsMicros,
                                                payloadLength: UInt32(body.count)).encode(),
                       body: body)
        }
    }

    private let lanes: [StreamClass: Lane]
    /// 归并入站帧。服务端读循环按到达顺序消费（recvMergedFrame）；客户端
    /// 多流模式按等级过滤消费（recvFrame(from:)）。两个消费者从不并存：
    /// 服务端只用归并，客户端 SessionPump 只用按等级。
    private let mergedLock = NSLock()
    private var mergedQueue: [(streamClass: StreamClass, header: PacketHeader, payload: Data)] = []
    private var mergedEOF = false
    private var mergedError: Error?
    private let mergedSignal = DispatchSemaphore(value: 0)
    private var recvTimeout: Int = TCPConnection.sessionRecvTimeout
    private let stateLock = NSLock()
    private nonisolated(unsafe) var connection: NetworkConnection<QUIC>?
    private nonisolated(unsafe) var listenerRunner: Task<Void, Never>?
    private var closedFlag = false
    private let isClient: Bool
    private let readerLock = NSLock()
    private var readerTasks: [Task<Void, Never>] = []
    /// TLS 协商结果（tls_protocol_version_t rawValue；0x0304 = TLS 1.3）。
    private(set) var negotiatedTLSVersion: UInt16 = 0

    init(isClient: Bool) {
        self.isClient = isClient
        var built: [StreamClass: Lane] = [:]
        for cls in StreamClass.allCases {
            built[cls] = Lane(streamClass: cls)
        }
        self.lanes = built
    }

    func setRecvTimeout(_ seconds: Int) {
        stateLock.lock()
        recvTimeout = max(0, seconds)
        stateLock.unlock()
    }

    /// acceptOne 在起监听任务后登记它，close() 借此结束 listener.run。
    func setListenerRunner(_ task: Task<Void, Never>) {
        stateLock.lock()
        listenerRunner = task
        stateLock.unlock()
    }

    var hasSessionCipher: Bool {
        // 四路的 recv 子密钥都装好了才算（与 TCPConnection 的双向判定对应）。
        for cls in StreamClass.allCases {
            guard lanes[cls]?.currentRecvCipher() != nil,
                  lanes[cls]?.currentSendCipher() != nil else { return false }
        }
        return true
    }

    /// 一次性安装（与 TCPConnection.setSessionCiphers 同协议点：authOk 之后）。
    /// 每个流等级从方向密钥派生子密钥；客户端发送用 c2s、服务端用 s2c，
    /// 两端派生规则对称，各流密钥一致。
    func setSessionCiphers(send: SessionCipher?, recv: SessionCipher?) {
        guard let send, let recv,
              let sendRaw = send.rawKey, let recvRaw = recv.rawKey else { return }
        for (cls, lane) in lanes {
            lane.setSendCipher(SessionCipher(key: deriveStreamKeys(
                sessionKey: sendRaw, streamClass: cls, infoSuffix: isClient ? "c2s" : "s2c")))
            lane.setRecvCipher(SessionCipher(key: deriveStreamKeys(
                sessionKey: recvRaw, streamClass: cls, infoSuffix: isClient ? "s2c" : "c2s")))
        }
    }

    // MARK: send

    func sendFrame(header pkt: PacketHeader, payload: Data) throws {
        let cls = StreamClass.streamClass(for: pkt.type)
        guard let lane = lanes[cls] else { throw POSIXError(.EBADF) }

        let head = PacketHeader(type: pkt.type, flags: pkt.flags, ptsMicros: pkt.ptsMicros,
                                payloadLength: UInt32(payload.count))
        do { try lane.submit(headerData: head.encode(), body: payload) }
        catch { throw QUICTransport.normalizeTransportError(error) }
    }

    func sendRawFrame(_ frame: Data) throws {
        guard frame.count >= HEADER_SIZE,
              let head = PacketHeader.decode(frame.prefix(HEADER_SIZE)) else {
            // 不可解的头没有流等级可路由：按 control 直通（普通会话不会走到）。
            try lanes[.control]?.submitRaw(frame)
            return
        }
        let cls = StreamClass.streamClass(for: head.type)
        guard let lane = lanes[cls] else { throw POSIXError(.EBADF) }
        let body = frame.subdata(in: HEADER_SIZE..<frame.count)
        do {
            try lane.submit(headerData: PacketHeader(type: head.type, flags: head.flags,
                                                     ptsMicros: head.ptsMicros,
                                                     payloadLength: UInt32(body.count)).encode(),
                            body: body)
        } catch {
            throw QUICTransport.normalizeTransportError(error)
        }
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

    /// 归并读：所有流的帧按到达顺序出队（服务端读循环 + 客户端握手阶段）。
    func recvMergedFrame(timeoutSeconds: Int) throws -> (PacketHeader, Data) {
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(0, timeoutSeconds)) * 1_000_000_000
        while true {
            mergedLock.lock()
            if !mergedQueue.isEmpty {
                let next = mergedQueue.removeFirst()
                mergedLock.unlock()
                return (next.header, next.payload)
            }
            let dead = mergedEOF
            let err = mergedError
            mergedLock.unlock()
            if let err { throw err }
            if dead { throw POSIXError(.ECONNRESET) }
            let now = DispatchTime.now().uptimeNanoseconds
            if now >= deadline { throw POSIXError(.ETIMEDOUT) }
            let remainingMs = Int((deadline - now) / 1_000_000)
            _ = mergedSignal.wait(timeout: .now() + Double(min(1000, max(1, remainingMs))) / 1000.0)
        }
    }

    /// 按流等级读：只出队该等级的帧（SessionPump 的多流并发收包——一条大
    /// 视频帧不会拖住 audio/bulk 的消费，这正是 QUIC 多流的意义）。
    func recvFrame(from cls: StreamClass, timeoutSeconds: Int) throws -> (PacketHeader, Data) {
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(0, timeoutSeconds)) * 1_000_000_000
        while true {
            mergedLock.lock()
            if let idx = mergedQueue.firstIndex(where: { $0.streamClass == cls }) {
                let next = mergedQueue.remove(at: idx)
                mergedLock.unlock()
                return (next.header, next.payload)
            }
            let dead = mergedEOF
            let err = mergedError
            mergedLock.unlock()
            if let err { throw err }
            if dead { throw POSIXError(.ECONNRESET) }
            let now = DispatchTime.now().uptimeNanoseconds
            if now >= deadline { throw POSIXError(.ETIMEDOUT) }
            let remainingMs = Int((deadline - now) / 1_000_000)
            _ = mergedSignal.wait(timeout: .now() + Double(min(1000, max(1, remainingMs))) / 1000.0)
        }
    }

    /// 把归并队列里已到的帧按等级交还（客户端从握手模式切到多流模式时，
    /// 切换窗口内已入队的帧不丢）。返回 false 表示队列已到 EOF。
    func drainMergedFrames(_ handler: (StreamClass, PacketHeader, Data) -> Void) -> Bool {
        mergedLock.lock()
        let pending = mergedQueue
        mergedQueue = []
        let dead = mergedEOF
        mergedLock.unlock()
        for item in pending { handler(item.streamClass, item.header, item.payload) }
        return !dead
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

    func mergedQueueCount() -> Int {
        mergedLock.lock(); defer { mergedLock.unlock() }
        return mergedQueue.count
    }

    func close() {
        stateLock.lock()
        let first = !closedFlag
        closedFlag = true
        let conn = connection
        connection = nil
        stateLock.unlock()
        guard first else { return }
        // 优雅 FIN（尽力而为），随后摘流、取消监听任务与读者任务。新的
        // Swift 绑定没有显式 cancel：连接级关闭 = 四条流 endOfStream +
        // 结束 listener.run 的任务。
        for lane in lanes.values { lane.sendEndOfStreamInBackground() }
        for lane in lanes.values { lane.detach() }
        stateLock.lock()
        let runner = listenerRunner
        listenerRunner = nil
        stateLock.unlock()
        runner?.cancel()
        noteSessionEOF(POSIXError(.ECONNRESET))
        readerLock.lock()
        let tasks = readerTasks
        readerTasks = []
        readerLock.unlock()
        for t in tasks { t.cancel() }
    }

    // MARK: reader pump

    /// 一条入站流的读取循环：按帧长重组、解密、派发进归并队列。流内顺序
    /// 保持；跨流到达顺序即归并顺序。
    private func pumpStream(_ stream: QUIC.Stream<QUICStream>, lane: Lane) {
        let task = Task { [weak self] in
            var carry = Data()
            do {
                while true {
                    let (chunk, meta): (Data, QUICStream.Metadata)
                    do {
                        (chunk, meta) = try await stream.receive(atLeast: 1, atMost: 1 << 20)
                    } catch let e as POSIXError where e.code == .ETIMEDOUT {
                        // 空闲流的 receive 超时：继续等（连接真正断开时是
                        // CancellationError/close 或 ECONNRESET，不是这个）。
                        continue
                    } catch let e as NWError {
                        if case .posix(.ETIMEDOUT) = e { continue }
                        throw e
                    }
                    carry.append(chunk)
                    while carry.count >= HEADER_SIZE,
                          let head = PacketHeader.decode(carry.prefix(HEADER_SIZE)) {
                        if head.payloadLength > UInt32(TCPConnection.maxPayload) {
                            throw POSIXError(.EBADMSG)
                        }
                        // 与 TCP 线序严格一致：payloadLength 已含 16B 认证 tag
                        // （TCPConnection.send 的 sealed newLength = body+16，
                        // recvFrame 按 payloadLength 原长读回）。多加 16 会让
                        // 读端永远等不到帧尾（2026-12-07 回环踩过）。
                        let encrypted = head.flags & FLAG_ENCRYPTED != 0
                        let bodyLen = Int(head.payloadLength)
                        guard carry.count >= HEADER_SIZE + bodyLen else { break }
                        // dropFirst/prefix + Data(...) 重定基：carry 会一直
                        // removeSubrange，绝对索引迟早踩 slice 陷阱。
                        let hd = Data(carry.prefix(HEADER_SIZE))
                        let body = Data(carry.dropFirst(HEADER_SIZE).prefix(bodyLen))
                        carry = Data(carry.dropFirst(HEADER_SIZE + bodyLen))
                        let plain: Data
                        if encrypted {
                            guard let cipher = lane.currentRecvCipher() else { throw POSIXError(.EPROTO) }
                            plain = try cipher.open(header: hd, body: body)
                        } else {
                            // 装了密钥之后来的明文帧是协议错误——与
                            // TCPConnection.recvFrame 的判定一致。
                            guard lane.currentRecvCipher() == nil else { throw POSIXError(.EPROTO) }
                            plain = body
                        }
                        self?.pushMerged(cls: lane.streamClass, header: head, payload: plain)
                    }
                    if meta.endOfStream { break }
                }
                self?.drainTail(carry, lane: lane)
            } catch {
                // 连接被关（close/对端断开）是普通事件；EBADMSG/EPROTO 也只
                // 结束这条流并把断线带给读方。
                self?.noteSessionEOF(POSIXError(.ECONNRESET))
            }
        }
        readerLock.lock()
        readerTasks.append(task)
        readerLock.unlock()
    }

    /// endOfStream 之后缓冲里若还压着整帧，照常派发（TCP FIN 前的数据同样
    /// 必须交付）。
    private func drainTail(_ carry: Data, lane: Lane) {
        var c = carry
        while c.count >= HEADER_SIZE, let head = PacketHeader.decode(c.prefix(HEADER_SIZE)) {
            let encrypted = head.flags & FLAG_ENCRYPTED != 0
            // payloadLength 已含 16B tag（与 TCPConnection.recvFrame 一致）。
            let bodyLen = Int(head.payloadLength)
            guard head.payloadLength <= UInt32(TCPConnection.maxPayload),
                  c.count >= HEADER_SIZE + bodyLen else { return }
            let hd = Data(c.prefix(HEADER_SIZE))
            let body = Data(c.dropFirst(HEADER_SIZE).prefix(bodyLen))
            c = Data(c.dropFirst(HEADER_SIZE + bodyLen))
            do {
                let plain: Data
                if encrypted {
                    guard let cipher = lane.currentRecvCipher() else { throw POSIXError(.EPROTO) }
                    plain = try cipher.open(header: hd, body: body)
                } else {
                    guard lane.currentRecvCipher() == nil else { throw POSIXError(.EPROTO) }
                    plain = body
                }
                pushMerged(cls: lane.streamClass, header: head, payload: plain)
            } catch { return }
        }
        noteSessionEOF(nil)
    }

    // MARK: shared QUIC options（T8 探针口径）

    static func makeOptions(identity: sec_identity_t?, trustPeer: Bool) -> QUIC {
        var q = QUIC(alpn: [alpnName])
        // NWProtocolQUIC 的 idleTimeout 单位是毫秒。T8 探针写 30 恰好靠
        // 10ms 间隔的持续流量活着没暴露；会话里认证（PBKDF2）/键入停顿
        // 远超 30ms，30 会把连接直接掐死（2026-12-07 回环实测：握手完成后
        // ~30-70ms 两端 ETIMEDOUT）。这里给 30 秒。
        q = q.idleTimeout(30_000)
            .initialMaxData(1 << 30)
            .initialMaxStreamDataBidirectionalLocal(16 << 20)
            .initialMaxStreamDataBidirectionalRemote(16 << 20)
            .initialMaxBidirectionalStreams(8)
            .initialMaxUnidirectionalStreams(8)
        q = q.tls.peerAuthentication(.none)
        if let id = identity { q = q.tls.localIdentity(id) }
        if trustPeer {
            // 机器身份由其上的应用层 PSK 握手仲裁（错密钥照样被拒）；TLS 层
            // 只需信任这张运行时自签证书。
            q = q.tls.certificateValidator { _, _ in true }
        }
        return q
    }

    static func endpoint(for target: BindTarget, port: UInt16) throws -> NWEndpoint {
        guard let quicPort = NWEndpoint.Port(rawValue: port) else {
            throw QUICTransportError.streamSetupFailed("bad port \(port)")
        }
        let addr = ipv4String(target.addr)
        // 回环地址必须绑 .any：Network.framework 的 QUIC 对字面 127.0.0.1
        // 走不出可用路径（实测 waiting(ENETDOWN) → 连接 ETIMEDOUT，2026-12-07
        // 回环）。T8 探针的可用口径就是 .any。真实网卡地址仍按地址绑定
        // （与 --bind 语义一致；雷雳桥/有线上的具体地址绑定待双端验证）。
        if addr.hasPrefix("127.") {
            return NWEndpoint.hostPort(host: .ipv4(.any), port: quicPort)
        }
        return NWEndpoint.hostPort(host: NWEndpoint.Host(addr), port: quicPort)
    }

    // MARK: server accept

    /// 四条入站流的标签都登记完（连接可用于握手/会话）时的回调。
    /// 由 QUICEngineBox 的 accept 流程装配。
    var onLanesReady: (() -> Void)?

    /// accept 侧把就绪的 QUIC 连接接入引擎。注意：`conn.inboundStreams`
    /// 是「流序列结束才返回」的阻塞调用（实测 2026-12-07，回环：连接存活
    /// 期间它从不返回），所以整个注册过程挂到后台任务；四条流的 1 字节
    /// 标签都登记完即刻触发 `onLanesReady`——调用方在此之前不能发帧
    /// （流引用还没挂上 Lane）。
    func adopt(connection conn: NetworkConnection<QUIC>) {
        connection = conn
        let registered = RegisteredCounter()
        let target = StreamClass.allCases.count
        let task = Task { [weak self] in
            do {
                try await conn.inboundStreams { [weak self] stream in
                    guard let self else { return }
                    let (tagData, _) = try await stream.receive(exactly: 1)
                    guard let tag = tagData.first, let cls = StreamClass.fromTag(tag),
                          let lane = self.lanes[cls] else { return }
                    lane.attach(stream: stream)
                    self.pumpStream(stream, lane: lane)
                    if registered.noteOne() == target {
                        self.notifyLanesReady()
                    }
                }
            } catch {
                // 连接被关/坏流：结束会话（读方以 ECONNRESET 收场）。
                self?.noteSessionEOF(POSIXError(.ECONNRESET))
            }
        }
        track(task)
    }

    private func notifyLanesReady() {
        stateLock.lock()
        let cb = onLanesReady
        stateLock.unlock()
        cb?()
    }

    final class RegisteredCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        /// 登记一条流，返回当前计数（达到 target 的那次调用负责通知）。
        func noteOne() -> Int {
            lock.lock(); count += 1; let c = count; lock.unlock()
            return c
        }
    }

    final class AcceptBox: @unchecked Sendable {
        private let lock = NSLock()
        private var engine: QUICEngine?
        func finish(_ e: QUICEngine?) {
            lock.lock()
            if engine == nil { engine = e }
            lock.unlock()
        }
        /// true = 四条流就位的会话已到手。
        func gotEngine(withinSeconds seconds: Double) -> Bool {
            let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(0.05, seconds) * 1e9)
            while DispatchTime.now().uptimeNanoseconds < deadline {
                lock.lock(); let e = engine; lock.unlock()
                if e != nil { return true }
                usleep(20_000)
            }
            lock.lock(); let e = engine; lock.unlock()
            return e != nil
        }
    }

    private func track(_ task: Task<Void, Never>) {
        readerLock.lock()
        readerTasks.append(task)
        if readerTasks.count > 64 {
            readerTasks.removeFirst(readerTasks.count - 32)
        }
        readerLock.unlock()
    }

    // MARK: client connect

    static func connectAsClient(host: String, port: UInt16, timeoutSeconds: Double) async throws -> QUICEngine {
        let engine = QUICEngine(isClient: true)
        let conn = NetworkConnection<QUIC>(
            to: NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!),
            using: { makeOptions(identity: nil, trustPeer: true) })
        engine.connection = conn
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
            engine.lanes[cls]!.attach(stream: stream)
            engine.pumpStream(stream, lane: engine.lanes[cls]!)
        }
        return engine
    }

    /// auto 判定：监听能否在该地址起（绑定即弃）。失败 = 该链路只报 TCP。
    /// listener 必须在 run() 任务里启动；用完即取消任务释放端口。
    static func probeListener(bindSpec: String, port: UInt16) -> Bool {
        guard let target = try? resolveBindAddress(bindSpec),
              let ep = try? endpoint(for: target, port: port) else { return false }
        let params = NWParameters()
        params.requiredLocalEndpoint = ep
        guard let listener = try? NetworkListener<QUIC>(
            for: nil,
            using: .parameters(initialParameters: params) { makeOptions(identity: nil, trustPeer: false) }) else {
            return false
        }
        let box = ProbeBox()
        listener.onStateUpdate { _, state in
            switch state {
            case .ready: box.finish(true)
            case .failed, .cancelled: box.finish(false)
            default: break
            }
        }
        let runner = Task { try? await listener.run { _ in } }
        let ok = box.wait(seconds: 1.5)
        runner.cancel()
        return ok
    }

    final class ProbeBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Bool?
        func finish(_ v: Bool) {
            lock.lock()
            if value == nil { value = v }
            lock.unlock()
        }
        func wait(seconds: Double) -> Bool {
            let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(seconds * 1e9)
            while DispatchTime.now().uptimeNanoseconds < deadline {
                lock.lock(); let v = value; lock.unlock()
                if let v { return v }
                usleep(20_000)
            }
            lock.lock(); let v = value; lock.unlock()
            return v ?? false
        }
    }
}
