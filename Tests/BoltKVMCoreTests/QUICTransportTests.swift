import XCTest
@testable import BoltKVMCore
import CryptoKit
import Darwin
import Network
import Security

/// T10 QUIC 多流传输与本机回环验证。
///
/// 安全红线：全部测试只跑本机 loopback（bindSpec "127.0.0.1"），零显示操作、
/// 零虚拟屏操作（2026-12-07 panic 事故的对应约束）；单测不真实注册 Bonjour
/// 服务——发现层的解析/排序/过滤只测纯逻辑。
///
/// 对照口径：docs/reports/2026-12-07-m3-spikes.md（T8 探针：Bulk 打满下
/// Control P95 1.34–1.46 ms）与任务书门禁（Bulk 打满时 Control P95 < 5 ms）。

/// 测试线程间的停止旗标（flood/读者循环用）。
final class AtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool {
        lock.lock(); defer { lock.unlock() }
        return value
    }
    func set() {
        lock.lock(); value = true; lock.unlock()
    }
}

/// 测试载荷：8 字节 LE 序号（+ 可选填充）。
private func sequencedPayload(_ seq: Int64, extra: Int = 0) -> Data {
    var body = Data()
    body.appendInt64BE(seq)
    if extra > 0 { body.append(Data(repeating: 0xA5, count: extra)) }
    return body
}

/// 测试等待预算。GitHub 共享 `macos-26` runner 的回环 QUIC 冷启动实测可慢到
/// 十几秒（2026-12-19 nightly run 50544504738：11 条里 5 条在 5–15 s 预算上
/// 超时；本机同批 13 s 全过，日志里每次 connect 都先 waiting(ENETDOWN) 数秒）。
/// 等待预算按环境变量 `BOLTKVM_TEST_TIMEOUT_SCALE` 放大；本地默认 1（口径
/// 不变），nightly 工作流设 4。只放大「等多久」，不改变任何行为断言。
enum QUICTestBudget {
    static let scale: Double = {
        guard let raw = ProcessInfo.processInfo.environment["BOLTKVM_TEST_TIMEOUT_SCALE"],
              let value = Double(raw), value.isFinite, value > 0 else { return 1 }
        return min(value, 16)
    }()
    static func seconds(_ base: Double) -> Double { base * scale }
    static func intSeconds(_ base: Double) -> Int { Int((base * scale).rounded(.up)) }
    static func deadline(_ base: Double) -> DispatchTime { .now() + base * scale }
}

final class QUICTransportTests: XCTestCase {
    private let testSecret = "t10-quic-loopback-key"

    /// 服务端半边的握手（生产 authenticateServer）。抽成方法而不是让
    /// Dispatch 闭包内联整段：6.2 工具链的类型检查器对捕获一堆本地变量
    /// 的 @Sendable 闭包会吐「failed to produce diagnostic」；走 self 方法
    /// 的捕获口径与本文件既有测试一致。
    private func handshakeServerSide(conn: SessionTransport) -> (config: SessionConfig?, error: Error?) {
        do {
            return (try authenticateServer(conn: conn, secret: testSecret, timeoutSeconds: QUICTestBudget.intSeconds(5)), nil)
        } catch {
            return (nil, error)
        }
    }

    /// 测试用 connect：建连超时与接收超时都按 QUICTestBudget 放大（服务端
    /// adopt 在慢 runner 上可超过默认 10 s recvTimeout）。
    private func connectForTest(port: UInt16) throws -> QUICTransport {
        let client = try QUICTransport.connect(host: "127.0.0.1", port: port,
                                               timeoutSeconds: QUICTestBudget.seconds(6))
        client.setRecvTimeout(QUICTestBudget.intSeconds(10))
        return client
    }

    /// 客户端半边：pump 跑到断线/到点为止；返回抛出的错误（对端收场关闭
    /// 的 ECONNRESET 属正常结束）。
    private func runClientPump(_ pump: SessionPump, deadlineSeconds: UInt64) -> Error? {
        do {
            try pump.run(deadline: DispatchTime(uptimeNanoseconds:
                DispatchTime.now().uptimeNanoseconds + deadlineSeconds * 1_000_000_000))
            return nil
        } catch {
            return error
        }
    }

    // MARK: - StreamClass 路由（纯函数）

    /// 路由表是两端的线序契约：format/frame/tileFrame 必须同路（T9 tiles
    /// 线序在 QUIC 上的前提），认证全在 control，剪贴板/文件在 bulk。
    func testStreamClassRoutingPinned() {
        XCTAssertEqual(StreamClass.streamClass(for: .heartbeat), .control)
        XCTAssertEqual(StreamClass.streamClass(for: .timeSync), .control)
        XCTAssertEqual(StreamClass.streamClass(for: .input), .control)
        XCTAssertEqual(StreamClass.streamClass(for: .command), .control)
        XCTAssertEqual(StreamClass.streamClass(for: .authChallenge), .control)
        XCTAssertEqual(StreamClass.streamClass(for: .authOk), .control)
        XCTAssertEqual(StreamClass.streamClass(for: .config), .control)
        XCTAssertEqual(StreamClass.streamClass(for: .notice), .control)
        XCTAssertEqual(StreamClass.streamClass(for: .cursor), .control)
        XCTAssertEqual(StreamClass.streamClass(for: .audio), .audio)
        XCTAssertEqual(StreamClass.streamClass(for: .format), .video)
        XCTAssertEqual(StreamClass.streamClass(for: .frame), .video)
        XCTAssertEqual(StreamClass.streamClass(for: .tileFrame), .video)
        XCTAssertEqual(StreamClass.streamClass(for: .clipboard), .bulk)
        XCTAssertEqual(StreamClass.streamClass(for: .fileTransfer), .bulk)
        XCTAssertEqual(StreamClass.streamClass(for: .unknown), .control)
        // 标签字节与 T8 探针同族（'C'/'A'/'V'/'B'），四条流各占一个。
        XCTAssertEqual(StreamClass.allCases.map(\.tag).count, 4)
        XCTAssertEqual(StreamClass.fromTag(StreamClass.bulk.tag), .bulk)
        XCTAssertNil(StreamClass.fromTag(0x00))
    }

    /// 每流子密钥：同输入同输出、不同流/方向互不相同——nonce 空间隔离的
    /// 根基（同密钥同 nonce 复用对 ChaCha20-Poly1305 是致命的）。
    func testStreamKeyDerivationDeterministicAndSeparated() {
        let key = SymmetricKey(size: .bits256)
        let a = deriveStreamKeys(sessionKey: key, streamClass: .control, infoSuffix: "c2s")
        let b = deriveStreamKeys(sessionKey: key, streamClass: .control, infoSuffix: "c2s")
        XCTAssertEqual(a.withUnsafeBytes { Data($0) }, b.withUnsafeBytes { Data($0) })
        var seen = Set<Data>()
        for cls in StreamClass.allCases {
            for suffix in ["c2s", "s2c"] {
                let k = deriveStreamKeys(sessionKey: key, streamClass: cls, infoSuffix: suffix)
                let raw = k.withUnsafeBytes { Data($0) }
                XCTAssertEqual(raw.count, 32)
                XCTAssertFalse(seen.contains(raw), "\(cls) \(suffix) key collides with another lane")
                seen.insert(raw)
            }
        }
    }

    // MARK: - QUIC 回环

    /// 客户端半边完整握手（challenge → 应答 → authOk → 装会话密钥 → 钉住
    /// TLS 1.3）。makeAuthenticatedQUICPair 与重连测试（T2 测试 A）共用。
    private func completeClientHandshake(_ client: QUICTransport) throws {
        let (_, challengePayload) = try client.recvFrame()
        let derived = try respondToAuthChallenge(conn: client, payload: challengePayload, secret: testSecret)
        let (okHeader, okPayload) = try client.recvFrame()
        XCTAssertEqual(okHeader.type, .authOk, "client handshake must reach authOk")
        try enableClientEncryption(conn: client, nonce: derived.transportSalt, key: derived.key,
                                   forwardSecrecy: authOkFlags(okPayload) & FLAG_SUPPORTS_KEY_EXCHANGE != 0)
        XCTAssertTrue(client.hasSessionCipher)
        // QUIC 路径必须真的跑 TLS 1.3（0x0304）。
        XCTAssertEqual(client.negotiatedTLSVersion, 0x0304, "QUIC transport must negotiate TLS 1.3")
    }

    /// 在 loopback 上拉起一对完成应用层认证的 QUIC 传输。server 在队列线程
    /// 跑 authenticateServer（与生产同一份握手代码），客户端用
    /// respondToAuthChallenge + enableClientEncryption（同一份客户端握手）。
    @discardableResult
    private func makeAuthenticatedQUICPair() throws -> (server: QUICTransport, client: QUICTransport, handle: QUICTransport.Handle) {
        guard quicTransportAvailable else {
            throw XCTSkip("QUIC transport needs macOS 26+ (this host reports otherwise)")
        }
        let handle = try QUICTransport.prepareListener(port: 0, bindSpec: "127.0.0.1", txtRecord: nil)
        let port = try XCTUnwrap(handle.boundPort, "listener did not report a bound port")

        let serverSem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var serverTransport: QUICTransport?
        nonisolated(unsafe) var serverError: Error?
        DispatchQueue.global().async {
            do {
                guard let t = try handle.waitConnection(timeoutSeconds: QUICTestBudget.seconds(10)) else {
                    serverError = POSIXError(.ETIMEDOUT)
                    serverSem.signal()
                    return
                }
                serverTransport = t
                // 服务端走生产握手代码（与 TCP 路径同一份 authenticateServer）。
                _ = try authenticateServer(conn: t, secret: self.testSecret, timeoutSeconds: QUICTestBudget.intSeconds(5))
            } catch {
                serverError = error
            }
            serverSem.signal()
        }

        let client = try connectForTest(port: port)
        var succeeded = false
        defer {
            if !succeeded {
                client.close()
                serverTransport?.close()
                handle.close()
            }
        }
        try completeClientHandshake(client)
        XCTAssertEqual(serverSem.wait(timeout: QUICTestBudget.deadline(10)), .success)
        XCTAssertNil(serverError, "server handshake failed: \(String(describing: serverError))")
        guard let server = serverTransport else {
            throw POSIXError(.ECONNRESET)
        }
        XCTAssertTrue(server.hasSessionCipher)
        succeeded = true
        return (server, client, handle)
    }


    /// 回环 4 流并发收发：四条流同时各跑一路，内容逐字节对上、每条流内部
    /// 顺序保持、control 双向都能走（服务端回显）。服务端按等级读取的骨架
    /// 就是 SessionPump 多流模式的等价物。
    func testQUICLoopbackFourStreamsConcurrent() throws {
        let (server, client, handle) = try makeAuthenticatedQUICPair()

        let framesPerStream = 40
        let lock = NSLock()
        nonisolated(unsafe) var serverFailures: [String] = []
        nonisolated(unsafe) var echoes = 0
        let serverGroup = DispatchGroup()

        // 服务端：四路各一个读取线程。control 回显（双向校验），其余收集。
        for cls in StreamClass.allCases {
            serverGroup.enter()
            DispatchQueue.global().async { [weak server] in
                defer { serverGroup.leave() }
                guard let server else { return }
                var lastSeq: Int64 = -1
                var seen = Set<Int64>()
                var laneCount = 0
                do {
                    while true {
                        let (header, payload) = try server.recvFrame(from: cls)
                        laneCount += 1
                        if payload.count >= 8 {
                            let seq = payload.readInt64BE(payload.startIndex)
                            if seen.contains(seq) {
                                lock.lock()
                                serverFailures.append("\(cls) duplicate seq \(seq) (frame #\(laneCount), payload \(payload.count)B)")
                                lock.unlock()
                            }
                            seen.insert(seq)
                            if seq <= lastSeq {
                                lock.lock()
                                serverFailures.append("\(cls) out of order: \(seq) after \(lastSeq)")
                                lock.unlock()
                            }
                            lastSeq = seq
                        }
                        if cls == .control {
                            try server.send(packet(type: .heartbeat, ptsMicros: header.ptsMicros,
                                                   payload: payload))
                        }
                    }
                } catch {
                    // 传输关闭后读者以 ECONNRESET 收场。
                }
            }
        }

        // 客户端：四路并发发送。
        let clientSendGroup = DispatchGroup()
        for cls in StreamClass.allCases {
            clientSendGroup.enter()
            DispatchQueue.global().async { [weak client] in
                defer { clientSendGroup.leave() }
                guard let client else { return }
                for i in 0..<framesPerStream {
                    let type: PacketType
                    switch cls {
                    case .control: type = .command
                    case .audio: type = .audio
                    case .video: type = .frame
                    case .bulk: type = .clipboard
                    }
                    let extra = cls == .bulk ? 64 * 1024 : 0
                    try? client.send(packet(type: type, ptsMicros: Int64(i),
                                            payload: sequencedPayload(Int64(i), extra: extra)))
                }
            }
        }
        // 客户端 control 回显收集。
        clientSendGroup.enter()
        DispatchQueue.global().async { [weak client] in
            defer { clientSendGroup.leave() }
            guard let client else { return }
            do {
                for _ in 0..<framesPerStream {
                    let (_, payload) = try client.recvFrame(from: .control)
                    if payload.count >= 8 {
                        lock.lock()
                        echoes += 1
                        lock.unlock()
                    }
                }
            } catch {
                lock.lock()
                serverFailures.append("control echo reader failed: \(error)")
                lock.unlock()
            }
        }

        XCTAssertEqual(clientSendGroup.wait(timeout: QUICTestBudget.deadline(20)), .success,
                       "client four-stream send must finish promptly")
        lock.lock()
        let echoCount = echoes
        lock.unlock()
        XCTAssertEqual(echoCount, framesPerStream, "control 双向回显必须全部到达")
        lock.lock()
        let failures = serverFailures
        lock.unlock()
        XCTAssertTrue(failures.isEmpty, "server lane failures: \(failures.prefix(5))")
        // 收场：close 让服务端读者退出，再等它们归组。
        client.close()
        server.close()
        handle.close()
        _ = serverGroup.wait(timeout: QUICTestBudget.deadline(5))
    }

    /// T8 口径的队头阻塞检查：Bulk 流打满（连续 64 KiB 帧 flood）时，
    /// Control 流的 ping/pong P95 必须保持在门禁线内（< 5 ms；T8 实测
    /// 回环 P95 1.34–1.46 ms，这里留出 CI 噪声余量）。多流隔离是 QUIC
    /// 路径的核心价值，也是 auto 模式存在的意义。
    func testBulkFloodDoesNotHeadOfLineBlockControl() throws {
        let (server, client, handle) = try makeAuthenticatedQUICPair()

        let stop = AtomicFlag()
        // 服务端：control 回显 + bulk 计数，两个独立读者。
        let serverGroup = DispatchGroup()
        serverGroup.enter()
        DispatchQueue.global().async { [weak server] in
            defer { serverGroup.leave() }
            guard let server else { return }
            do {
                while !stop.isSet {
                    let (header, payload) = try server.recvFrame(from: .control)
                    try server.send(packet(type: .heartbeat, ptsMicros: header.ptsMicros,
                                           payload: payload))
                }
            } catch {}
        }
        serverGroup.enter()
        DispatchQueue.global(qos: .utility).async { [weak server] in
            defer { serverGroup.leave() }
            guard let server else { return }
            do {
                while !stop.isSet {
                    _ = try server.recvFrame(from: .bulk)
                }
            } catch {}
        }

        let pings = 200
        let rttsLock = NSLock()
        nonisolated(unsafe) var rtts: [Double] = []
        let floodStarted = DispatchSemaphore(value: 0)

        // Bulk flood 线程：跑满整个测量窗口。
        let flood = DispatchQueue.global(qos: .userInitiated)
        flood.async { [weak client] in
            guard let client else { return }
            floodStarted.signal()
            var seq: Int64 = 0
            while !stop.isSet {
                var payload = Data(count: 8)
                payload.appendInt64BE(seq)
                payload.append(Data(repeating: 0x5A, count: 64 * 1024 - 8))
                try? client.send(packet(type: .clipboard, ptsMicros: Int64(seq), payload: payload))
                seq += 1
            }
        }

        // Control pings：4 ms 一发，等回显测 RTT。
        DispatchQueue.global(qos: .userInitiated).async { [weak client] in
            guard let client else { return }
            _ = floodStarted.wait(timeout: QUICTestBudget.deadline(5))
            for _ in 0..<pings {
                if stop.isSet { break }
                let body = sequencedPayload(0)
                let sent = DispatchTime.now().uptimeNanoseconds
                try? client.send(packet(type: .command, ptsMicros: 0, payload: body))
                if let (_, echo) = try? client.recvFrame(from: .control), echo.count >= 8 {
                    let rtt = Double(DispatchTime.now().uptimeNanoseconds - sent) / 1e6
                    rttsLock.lock()
                    rtts.append(rtt)
                    rttsLock.unlock()
                }
                usleep(4_000)
            }
            stop.set()
        }

        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(30_000_000_000 * QUICTestBudget.scale)
        while rtts.count < pings, DispatchTime.now().uptimeNanoseconds < deadline {
            usleep(50_000)
        }
        stop.set()
        rttsLock.lock()
        let samples = rtts
        rttsLock.unlock()
        XCTAssertGreaterThanOrEqual(samples.count, pings * 9 / 10,
                                    "control pings must survive a bulk flood (got \(samples.count)/\(pings))")
        let sorted = samples.sorted()
        let p50 = sorted[max(0, sorted.count / 2 - 1)]
        let p95 = sorted[Int(Double(sorted.count - 1) * 0.95)]
        let maxRTT = sorted.last ?? 0
        // 门禁：Bulk 打满下 Control P95 < 5 ms（T8 探针回环 1.34–1.46 ms）。
        XCTAssertLessThan(p95, 5.0,
                          "bulk flood must not head-of-line block control (p95=\(p95)ms max=\(maxRTT)ms n=\(samples.count))")
        XCTAssertLessThan(maxRTT, 250.0, "sanity: no multi-hundred-ms control stall (max=\(maxRTT)ms)")
        XCTAssertLessThan(p50, 2.5)
        client.close()
        server.close()
        handle.close()
        _ = serverGroup.wait(timeout: QUICTestBudget.deadline(5))
    }

    /// 测试 A（T2 任务单）：同一 QUICListenerHandle 上连续完成 2 次完整循环
    /// （连接 → 认证 → 收发帧 → 双端 close → 再连接 → 认证 → 收发帧）。
    /// T2 之前首个客户端断开把单引擎 closedFlag 永久置位、取消监听任务，
    /// 第二次连接永远等不到；拆分后监听必须原样活着，第二次连接完整成功。
    func testQUICListenerSurvivesSessionCloseAndAcceptsReconnect() throws {
        guard quicTransportAvailable else {
            throw XCTSkip("QUIC transport needs macOS 26+ (this host reports otherwise)")
        }
        let handle = try QUICTransport.prepareListener(port: 0, bindSpec: "127.0.0.1", txtRecord: nil)
        defer { handle.close() }
        let port = try XCTUnwrap(handle.boundPort, "listener did not report a bound port")

        for round in 1...2 {
            // 服务端 accept + 生产握手（与 makeAuthenticatedQUICPair 同一份代码）。
            let serverSem = DispatchSemaphore(value: 0)
            nonisolated(unsafe) var serverTransport: QUICTransport?
            nonisolated(unsafe) var serverError: Error?
            DispatchQueue.global().async {
                do {
                    guard let t = try handle.waitConnection(timeoutSeconds: QUICTestBudget.seconds(10)) else {
                        serverError = POSIXError(.ETIMEDOUT)
                        serverSem.signal()
                        return
                    }
                    serverTransport = t
                    _ = try authenticateServer(conn: t, secret: self.testSecret, timeoutSeconds: QUICTestBudget.intSeconds(5))
                } catch {
                    serverError = error
                }
                serverSem.signal()
            }

            let client = try connectForTest(port: port)
            try completeClientHandshake(client)
            XCTAssertEqual(serverSem.wait(timeout: QUICTestBudget.deadline(10)), .success)
            XCTAssertNil(serverError, "round \(round) server handshake failed: \(String(describing: serverError))")
            let server = try XCTUnwrap(serverTransport, "round \(round) must produce a server transport")
            XCTAssertTrue(server.hasSessionCipher, "round \(round): server must have session ciphers")

            // 收发一帧（bulk 双向）：会话真的可用，而不只是握手过了。
            let mark = sequencedPayload(Int64(round), extra: 32)
            try client.send(packet(type: .clipboard, payload: mark))
            let (hdr, body) = try server.recvFrame(from: .bulk)
            XCTAssertEqual(hdr.type, .clipboard, "round \(round): bulk frame must arrive")
            XCTAssertEqual(body, mark)
            try server.send(packet(type: .clipboard, payload: mark))
            let (echoHdr, echoBody) = try client.recvFrame(from: .bulk)
            XCTAssertEqual(echoHdr.type, .clipboard, "round \(round): bulk echo must arrive")
            XCTAssertEqual(echoBody, mark)

            // 断开：两个会话对象各自关闭。T2 之前这一步会把监听永久杀死。
            client.close()
            server.close()
        }
    }

    /// 监听队列清理：一条已就位但尚未被 waitConnection 取走的会话，在对端
    /// 断开（入站流 EOF）后必须被跳过并回收，waitConnection 不得把死会话当
    /// 新连接交付；队列与信号量计数回到干净状态。
    func testQUICListenerSkipsClosedEngineInReadyQueue() throws {
        guard quicTransportAvailable else {
            throw XCTSkip("QUIC transport needs macOS 26+ (this host reports otherwise)")
        }
        let handle = try QUICTransport.prepareListener(port: 0, bindSpec: "127.0.0.1", txtRecord: nil)
        defer { handle.close() }
        let port = try XCTUnwrap(handle.boundPort)

        let client = try connectForTest(port: port)
        // 客户端完成握手前先让服务端引擎就位（四流标签登记完即可见，认证
        // 不是出队前提）。客户端连上后四条流已打开，服务端 adopt 会登记它们。
        let deadline = Date().addingTimeInterval(QUICTestBudget.seconds(5))
        if #available(macOS 26.0, *) {
            while Date() < deadline, (handle as? QUICListener)?.pendingReadyCount == 0 {
                Thread.sleep(forTimeInterval: 0.02)
            }
            if let listener = handle as? QUICListener {
                XCTAssertGreaterThan(listener.pendingReadyCount, 0, "引擎应已进入 readyQueue")
            }
        }
        // 对端关闭：引擎入站流 EOF → mergedEOF → 不再可交付。
        client.close()
        Thread.sleep(forTimeInterval: 0.3)

        let got = try handle.waitConnection(timeoutSeconds: QUICTestBudget.seconds(0.5))
        XCTAssertNil(got, "已关闭/EOF 的排队引擎不得作为新连接交付")
        if #available(macOS 26.0, *), let listener = handle as? QUICListener {
            XCTAssertEqual(listener.pendingReadyCount, 0, "死引擎必须从 readyQueue 清理")
        }

        // 后续新连接仍可正常接入（信号量残留不会破坏等待/交付）。
        let serverSem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var serverTransport: QUICTransport?
        DispatchQueue.global().async {
            serverTransport = try? handle.waitConnection(timeoutSeconds: QUICTestBudget.seconds(10))
            serverSem.signal()
        }
        let client2 = try connectForTest(port: port)
        defer { client2.close() }
        XCTAssertEqual(serverSem.wait(timeout: QUICTestBudget.deadline(10)), .success)
        XCTAssertNotNil(serverTransport, "清理后新连接必须能正常被接受")
        serverTransport?.close()
    }

    /// P1-1 回归：死引擎清理与新连接到达并发时，waitConnection 必须立即交付
    /// 新连接，不得阻塞到超时。旧实现在锁外无条件抽干 acceptSignal，会连同
    /// 「释放 acceptLock → 抽干」窗口内新连接的 signal 一起吞掉。多轮 + 短超时
    /// 放大该窗口，任何一轮等满超时即判失败。
    func testQUICListenerDoesNotStarveConnectionArrivingDuringStaleCleanup() throws {
        guard quicTransportAvailable else {
            throw XCTSkip("QUIC transport needs macOS 26+ (this host reports otherwise)")
        }
        let handle = try QUICTransport.prepareListener(port: 0, bindSpec: "127.0.0.1", txtRecord: nil)
        defer { handle.close() }
        let port = try XCTUnwrap(handle.boundPort)
        // 等待预算只决定「等多久」，不改变要证明的不变量：信号被吞的旧实现
        // 会在 readyQueue 已有新连接时仍然睡满整个 timeout 并返回 nil。CI
        // runner 上单次 QUIC 握手本身可能超过 2 s（曾实测 2.13 s），旧断言
        // elapsed < 2 实际测的是 runner 速度，而不是被吞信号。
        let waitTimeout: Double = QUICTestBudget.seconds(8)

        for round in 1...5 {
            // 制造一条已入队但对端已断开的死引擎（陈旧 signal 计数 = 1）。
            let stale = try connectForTest(port: port)
            if #available(macOS 26.0, *) {
                let deadline = Date().addingTimeInterval(QUICTestBudget.seconds(5))
                while Date() < deadline, (handle as? QUICListener)?.pendingReadyCount == 0 {
                    Thread.sleep(forTimeInterval: 0.01)
                }
            }
            stale.close()
            Thread.sleep(forTimeInterval: 0.1)

            let started = DispatchTime.now()
            let sem = DispatchSemaphore(value: 0)
            nonisolated(unsafe) var accepted: QUICTransport?
            nonisolated(unsafe) var acceptError: Error?
            DispatchQueue.global().async {
                do { accepted = try handle.waitConnection(timeoutSeconds: waitTimeout) }
                catch { acceptError = error }
                sem.signal()
            }
            // 与 waitConnection 的清理窗口并发到达的新有效连接。
            let fresh = try connectForTest(port: port)
            defer { fresh.close() }
            XCTAssertEqual(sem.wait(timeout: .now() + waitTimeout + QUICTestBudget.seconds(4)), .success,
                           "round \(round): waitConnection 未返回")
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e9
            XCTAssertNil(acceptError, "round \(round): \(String(describing: acceptError))")
            // 被吞信号的失败形态是等满 timeout 后返回 nil；只要交付了真连接，
            // 耗时里还包含慢 runner 的握手时间，不再另设固定墙钟上限。
            XCTAssertNotNil(accepted,
                            "round \(round): 新连接必须被交付，而不是等满 \(waitTimeout)s 超时（耗时 \(elapsed)s）")
            accepted?.close()
        }
    }

    /// 测试 B（T2 任务单）：多并发线程同时向已加密 QUIC 传输的 .control 流
    /// 发帧——「取 nonce → seal → 发出」必须原子串行（T2 后 seal 在本流
    /// queue.sync 内），对端全部解密成功、零 EPROTO、零重复载荷。对标
    /// testLegacyTCPTransportConcurrentSendersKeepNonceOrder。反向验证口径：
    /// 把 seal 移回 queue.sync 外（T2 之前形态）本用例能复现解密失败断连。
    func testQUICConcurrentControlSendersKeepNonceOrder() throws {
        let (server, client, handle) = try makeAuthenticatedQUICPair()

        let threads = 6
        let perThread = 40
        let total = threads * perThread
        let finished = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var payloads = Set<Data>()
        nonisolated(unsafe) var readError: Error?

        // 服务端读者：.control 上逐帧解密。任何一帧解不开（nonce 错位）都
        // 在这里以解密错误/EPROTO 显形。
        DispatchQueue.global().async { [weak server] in
            guard let server else { finished.signal(); return }
            for _ in 0..<total {
                do {
                    let (head, body) = try server.recvFrame(from: .control)
                    guard head.type == .input, body.count == 4 + 2048 else {
                        readError = POSIXError(.EBADMSG)
                        break
                    }
                    payloads.insert(body)
                } catch {
                    readError = error
                    break
                }
            }
            finished.signal()
        }
        DispatchQueue.concurrentPerform(iterations: threads) { t in
            for i in 0..<perThread {
                let n = t * perThread + i
                var body = Data([UInt8((n >> 24) & 0xff), UInt8((n >> 16) & 0xff),
                                 UInt8((n >> 8) & 0xff), UInt8(n & 0xff)])
                // 2 KiB 填充：拉长 seal 耗时、扩大可观测的乱序窗口，也是真实
                // 剪贴板/文件帧的量级。
                body.append(Data(repeating: 0x5A, count: 2048))
                try? client.send(packet(type: .input, flags: 0, ptsMicros: 0, payload: body))
            }
        }
        XCTAssertEqual(finished.wait(timeout: QUICTestBudget.deadline(30)), .success)
        XCTAssertNil(readError, "reader failed: \(String(describing: readError))")
        XCTAssertEqual(payloads.count, total,
                       "duplicate payloads: a nonce was reused through the QUIC transport")
        client.close()
        server.close()
        handle.close()
    }

    /// 测试 C（T2 任务单）：多流模式下 recvTimeout = 1 s，只在 .control 上
    /// 持续心跳，.bulk/.audio 静默超过 2.5 s——会话必须存活，之后往 .bulk
    /// 发一帧仍能投递到 onClipboard；随后对端关闭连接，pump.run() 必须在
    /// 1 秒内以错误退出而不挂死。
    func testMultiStreamIdleLanesSurviveAndFatalCloseExitsFast() throws {
        guard quicTransportAvailable else {
            throw XCTSkip("QUIC transport needs macOS 26+ (this host reports otherwise)")
        }
        let (server, client, handle) = try makeAuthenticatedQUICPair()
        client.setRecvTimeout(1)

        let clipboardSem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var clipboardPayload: Data?
        let pump = SessionPump(transport: client, decoder: VideoDecoder())
        pump.requireAuthenticatedTransport = false   // 裸 pump：认证已由 pair 助手完成
        pump.onClipboard = { payload in
            clipboardPayload = payload
            clipboardSem.signal()
        }

        let pumpDone = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var pumpError: Error?
        nonisolated(unsafe) var pumpExitedAt: UInt64 = 0
        DispatchQueue.global().async {
            do { try pump.run() } catch { pumpError = error }
            pumpExitedAt = DispatchTime.now().uptimeNanoseconds
            pumpDone.signal()
        }

        // 10 × 300 ms 心跳只走 .control（共 3 s > 2.5 s 静默窗口）。
        for i in 0..<10 {
            try server.send(packet(type: .heartbeat, ptsMicros: Int64(i),
                                   payload: sequencedPayload(Int64(i))))
            usleep(300_000)
        }

        // 静默 3 s 后会话必须仍存活：往 .bulk 发一帧，onClipboard 必须收到。
        let bulkMark = Data("bulk-after-3s-idle".utf8)
        try server.send(packet(type: .clipboard, payload: bulkMark))
        XCTAssertEqual(clipboardSem.wait(timeout: QUICTestBudget.deadline(5)), .success,
                       "audio/bulk 空闲 3 s 后会话必须仍存活（bulk 帧可投递）")
        XCTAssertEqual(clipboardPayload, bulkMark)
        XCTAssertEqual(pumpDone.wait(timeout: .now()), .timedOut,
                       "audio/bulk 空闲超时不得结束 pump.run()")

        // 致命断开：对端关连接，pump.run() 必须在 1 秒内以错误退出。
        let closedAt = DispatchTime.now().uptimeNanoseconds
        server.close()
        XCTAssertEqual(pumpDone.wait(timeout: QUICTestBudget.deadline(5)), .success,
                       "对端断开后 pump.run() 必须退出（不挂死）")
        let elapsed = Double(pumpExitedAt - closedAt) / 1e9
        XCTAssertLessThan(elapsed, QUICTestBudget.seconds(1.0),
                          "fatal close must tear the pump down within 1 s (took \(String(format: "%.3f", elapsed))s)")
        XCTAssertNotNil(pumpError, "pump must exit with error (ECONNRESET), not success")
        client.close()
        handle.close()
    }

    /// 错密钥必须在应用层握手被拒（加密层换 QUIC ≠ 免认证）。服务端用
    /// authenticateServer（生产代码），客户端拿错密钥应答；钉住两端都看到拒绝。
    func testWrongKeyHandshakeRejectedOverQUIC() throws {
        guard quicTransportAvailable else {
            throw XCTSkip("QUIC transport needs macOS 26+")
        }
        let handle = try QUICTransport.prepareListener(port: 0, bindSpec: "127.0.0.1", txtRecord: nil)
        defer { handle.close() }
        let port = try XCTUnwrap(handle.boundPort)

        let serverSem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var serverRejected = false
        nonisolated(unsafe) var serverOtherError: Error?
        DispatchQueue.global().async {
            do {
                guard let t = try handle.waitConnection(timeoutSeconds: QUICTestBudget.seconds(10)) else { return }
                do {
                    _ = try authenticateServer(conn: t, secret: self.testSecret, timeoutSeconds: QUICTestBudget.intSeconds(3))
                } catch let e as POSIXError where e.code == .EACCES {
                    serverRejected = true
                    t.close()
                } catch {
                    serverOtherError = error
                }
            } catch {
                serverOtherError = error
            }
            serverSem.signal()
        }

        let client = try connectForTest(port: port)
        defer { client.close() }
        let (header, payload) = try client.recvFrame()
        XCTAssertEqual(header.type, .authChallenge)
        // 错密钥应答（与 TCP 路径同一套握手助手）。
        _ = try respondToAuthChallenge(conn: client, payload: payload, secret: "wrong-key-entirely")
        XCTAssertEqual(serverSem.wait(timeout: QUICTestBudget.deadline(10)), .success)
        XCTAssertTrue(serverRejected, "server must reject the wrong key with EACCES")
        XCTAssertNil(serverOtherError, "unexpected server error: \(String(describing: serverOtherError))")
        // 客户端后续任何读取都以断线收场：连接已被服务端关掉。
        XCTAssertThrowsError(try client.recvFrame()) { error in
            let code = (error as? POSIXError)?.code
            XCTAssertEqual(code, .ECONNRESET, "rejected client must see the connection torn, got \(String(describing: error))")
        }
    }

    /// macOS 15 部署目标下的门控语义：可用性谓词与运行时检查一致。
    /// （本机 macOS 27.2 实跑 QUIC 用例；这条只是把谓词本身钉住。）
    func testQuicAvailabilityPredicateMatchesRuntime() {
        if #available(macOS 26.0, *) {
            XCTAssertTrue(quicTransportAvailable)
        } else {
            XCTAssertFalse(quicTransportAvailable)
        }
    }

    // MARK: - LegacyTCPTransport 行为等价回归

    /// 抽象层没有改变 TCP 行为：socketpair 两端都包 LegacyTCPTransport，
    /// 走完整握手（Support.swift 的助手签名已是 SessionTransport），
    /// 帧往返、发送快速路径、幂等 close 全部与直接用 TCPConnection 一致。
    func testLegacyTCPTransportHandshakeAndFrameRoundTrip() throws {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        let serverTransport = LegacyTCPTransport(TCPConnection(fd: fds[0]))
        let clientTransport = LegacyTCPTransport(TCPConnection(fd: fds[1]))
        defer { serverTransport.close(); clientTransport.close() }

        // 服务端握手（队列线程）+ 客户端握手：与生产完全相同的两条路径。
        let sem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var serverConfig: SessionConfig?
        nonisolated(unsafe) var serverError: Error?
        DispatchQueue.global().async {
            do {
                serverConfig = try authenticateServer(conn: serverTransport, secret: self.testSecret, timeoutSeconds: 3)
            } catch { serverError = error }
            sem.signal()
        }
        let (_, challenge) = try clientTransport.recvFrame()
        let derived = try respondToAuthChallenge(conn: clientTransport, payload: challenge, secret: testSecret)
        let (okHeader, okPayload) = try clientTransport.recvFrame()
        XCTAssertEqual(okHeader.type, .authOk)
        try enableClientEncryption(conn: clientTransport, nonce: derived.transportSalt,
                                   key: derived.key,
                                   forwardSecrecy: authOkFlags(okPayload) & FLAG_SUPPORTS_KEY_EXCHANGE != 0)
        XCTAssertEqual(sem.wait(timeout: .now() + 10), .success)
        XCTAssertNil(serverError, "server handshake failed: \(String(describing: serverError))")
        XCTAssertTrue(serverTransport.hasSessionCipher)
        XCTAssertTrue(clientTransport.hasSessionCipher)

        // 帧快速路径往返（T4 语义经传输层原样可用）。
        let payload = Data((0..<1000).map { UInt8($0 & 0xff) })
        try clientTransport.send(header: PacketHeader(type: .frame, flags: 1, ptsMicros: 77,
                                                      payloadLength: UInt32(payload.count)),
                                 payload: payload)
        let (frameHeader, frameBody) = try serverTransport.recvFrame()
        XCTAssertEqual(frameHeader.type, .frame)
        XCTAssertEqual(frameHeader.flags, 1 | FLAG_ENCRYPTED)
        XCTAssertEqual(frameHeader.ptsMicros, 77)
        XCTAssertEqual(frameBody, payload)

        // 整帧路径往返 + recvFrame(from:) 在单流传输上等价于 recvFrame。
        try clientTransport.send(packet(type: .command, payload: Data([RemoteAction.requestKeyframe.rawValue])))
        let (fromLaneHeader, fromLaneBody) = try serverTransport.recvFrame(from: .bulk)
        XCTAssertEqual(fromLaneHeader.type, .command)
        XCTAssertEqual(fromLaneBody, Data([RemoteAction.requestKeyframe.rawValue]))
    }

    /// 并发发送经 LegacyTCPTransport 仍保持 nonce 顺序 == 线序（抽象层
    /// 不能引入重排——这是 TransportSafetyTests 同款保证的传输层版本）。
    func testLegacyTCPTransportConcurrentSendersKeepNonceOrder() throws {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        let sender = LegacyTCPTransport(TCPConnection(fd: fds[0]))
        let receiver = LegacyTCPTransport(TCPConnection(fd: fds[1]))
        defer { sender.close(); receiver.close() }
        let key = SymmetricKey(size: .bits256)
        sender.setSessionCiphers(send: SessionCipher(key: key), recv: nil)
        receiver.setSessionCiphers(send: nil, recv: SessionCipher(key: key))

        let threads = 6
        let perThread = 30
        let total = threads * perThread
        let finished = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var payloads = Set<Data>()
        nonisolated(unsafe) var readError: Error?

        DispatchQueue.global().async {
            for _ in 0..<total {
                do {
                    let (head, body) = try receiver.recvFrame()
                    if head.type != .input || body.count != 4 {
                        readError = POSIXError(.EBADMSG)
                        break
                    }
                    payloads.insert(body)
                } catch {
                    readError = error
                    break
                }
            }
            finished.signal()
        }
        DispatchQueue.concurrentPerform(iterations: threads) { t in
            for i in 0..<perThread {
                let n = t * perThread + i
                let body = Data([UInt8((n >> 24) & 0xff), UInt8((n >> 16) & 0xff),
                                 UInt8((n >> 8) & 0xff), UInt8(n & 0xff)])
                try? sender.send(packet(type: .input, flags: 0, ptsMicros: 0, payload: body))
            }
        }
        XCTAssertEqual(finished.wait(timeout: QUICTestBudget.deadline(30)), .success)
        XCTAssertNil(readError, "reader failed: \(String(describing: readError))")
        XCTAssertEqual(payloads.count, total, "duplicate payloads: a nonce was reused through the transport")
    }

    /// TCPConnection 本体满足 SessionTransport（witness 全部落在既有实现
    /// 上，这是「解耦而非重写」的钉子）。
    func testTCPConnectionISATransport() throws {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        let conn = TCPConnection(fd: fds[0])
        defer { conn.close() }
        let transport: SessionTransport = conn
        XCTAssertTrue(transport.tcpConnection === conn)
        XCTAssertTrue(transport is LegacyTCPTransport == false)
        XCTAssertFalse(transport.hasSessionCipher)
    }

    // MARK: - 发现层（纯逻辑；不真实注册服务）

    private func addr(_ s: String) -> in_addr {
        var a = in_addr()
        XCTAssertEqual(inet_pton(AF_INET, s, &a), 1, "bad test address \(s)")
        return a
    }

    private func iface(_ name: String, media: UInt32?, ifi: UInt64? = 0x06,
                       up: Bool = true, running: Bool = true,
                       baud: UInt64? = nil, addrs: [String]) -> InterfaceSnapshot {
        InterfaceSnapshot(name: name, ifType: ifi, mediaType: media, up: up,
                          running: running, baudBps: baud, addresses: addrs.map(addr))
    }

    func testDiscoveryTXTRoundTripAndTolerantDecode() {
        let txt = DiscoveryTXT.encode(name: "mini", port: 7474, quic: true,
                                      fingerprintPrefix: "AB12CD34", link: .thunderboltBridge)
        XCTAssertEqual(txt[DiscoveryConstants.txtLink], "thunderboltBridge")
        let parsed = DiscoveryTXT.decode(txt)
        XCTAssertEqual(parsed.name, "mini")
        XCTAssertTrue(parsed.quic)
        XCTAssertEqual(parsed.fingerprintPrefix, "AB12CD34")
        XCTAssertEqual(parsed.link, .thunderboltBridge)
        // 容忍解码：空记录/坏值落默认，不丢主机。
        let empty = DiscoveryTXT.decode([:])
        XCTAssertFalse(empty.quic)
        XCTAssertEqual(empty.link, .unknown)
        XCTAssertNil(empty.name)
        let bad = DiscoveryTXT.decode(["link": "carrier-pigeon", "quic": "yes"])
        XCTAssertEqual(bad.link, .unknown)
        XCTAssertFalse(bad.quic)
    }

    func testLinkClassificationMatchesBindKindsAndWiFi() {
        let wired = iface("en0", media: 0x20, addrs: ["192.0.2.10"])
        let bridge = iface("bridge0", media: nil, ifi: 0xd1, addrs: ["10.0.0.2"])
        let wifi = iface("en1", media: 0x80, ifi: 0x06, addrs: ["198.51.100.40"])

        func addr(_ s: String) -> in_addr {
            var a = in_addr()
            inet_pton(AF_INET, s, &a)
            return a
        }
        XCTAssertEqual(classifyLink(bindKind: .bridge, address: addr("10.0.0.2"),
                                    interfaces: [bridge]), .thunderboltBridge)
        XCTAssertEqual(classifyLink(bindKind: .wiredLAN, address: addr("192.0.2.10"),
                                    interfaces: [wired]), .wiredEthernet)
        XCTAssertEqual(classifyLink(bindKind: .explicit, address: addr("198.51.100.40"),
                                    interfaces: [wifi]), .wifi)
        XCTAssertEqual(classifyLink(bindKind: .explicit, address: addr("127.0.0.1"),
                                    interfaces: []), .loopback)
        // 未知 media 的显式 bind → unknown（最保守）。
        let mystery = iface("en9", media: nil, addrs: ["192.0.2.99"])
        XCTAssertEqual(classifyLink(bindKind: .explicit, address: addr("192.0.2.99"),
                                    interfaces: [mystery]), .unknown)
    }

    /// 永不广播 Wi-Fi / 未知链路；桥与有线可以广播。
    func testAdvertisementDecisionRefusesWiFi() {
        XCTAssertFalse(advertisementDecision(link: .wifi).allowed)
        XCTAssertFalse(advertisementDecision(link: .unknown).allowed)
        XCTAssertTrue(advertisementDecision(link: .thunderboltBridge).allowed)
        XCTAssertTrue(advertisementDecision(link: .wiredEthernet).allowed)
        XCTAssertTrue(advertisementDecision(link: .loopback).allowed)
    }

    /// 排序与过滤：桥 > 有线 > loopback；Wi-Fi/未知不进自动连接候选，
    /// 但仍在展示序里（沉底）。
    func testDiscoveredHostSortingAndWiFiFiltering() {
        func host(_ name: String, ip: String, link: LinkKind, quic: Bool = true) -> DiscoveredHost {
            DiscoveredHost(name: name, host: ip, port: 7474,
                           fingerprintPrefix: "DEADBEEF", link: link, quic: quic)
        }
        let wifi = host("wifi-mac", ip: "198.51.100.40", link: .wifi)
        let bridge = host("bridge-mac", ip: "10.0.0.2", link: .thunderboltBridge)
        let wired = host("wired-mac", ip: "192.0.2.10", link: .wiredEthernet)
        let unknown = host("mystery", ip: "192.0.2.99", link: .unknown)
        let loopback = host("self", ip: "127.0.0.1", link: .loopback)

        let candidates = DiscoveredHost.autoConnectCandidates([wifi, bridge, unknown, wired, loopback])
        XCTAssertEqual(candidates.map(\.name), ["bridge-mac", "wired-mac", "self"],
                       "Wi-Fi and unknown links must never be auto-selected")
        XCTAssertFalse(candidates.contains(where: { $0.link == .wifi }))

        let display = DiscoveredHost.displayOrder([wifi, bridge, unknown, wired, loopback])
        XCTAssertEqual(display.count, 5, "display keeps every discovered host")
        XCTAssertEqual(display.first?.name, "bridge-mac")
        // Wi-Fi 与未知链路同为沉底档（rank 99），按名字稳定排序。
        XCTAssertEqual([display[3].link, display[4].link].sorted { $0.rawValue < $1.rawValue },
                       [.unknown, .wifi], "Wi-Fi/unknown sink to the bottom, ordered by name")
        XCTAssertEqual(Set([display[3].name, display[4].name]), Set(["mystery", "wifi-mac"]))
        XCTAssertTrue(display.contains(wifi), "Wi-Fi stays visible (marked, not auto)")
    }

    /// makeAdvertisedTXT 的装配：指纹前缀来自 PSK 指纹前 8 hex；Wi-Fi
    /// 返回 nil（不广播）。
    func testMakeAdvertisedTXTUsesFingerprintPrefixAndRefusesWiFi() throws {
        let key = Data(repeating: 7, count: 32)
        let wired = iface("en0", media: 0x20, addrs: ["192.0.2.10"])
        var a = in_addr()
        inet_pton(AF_INET, "192.0.2.10", &a)
        let made = try XCTUnwrap(makeAdvertisedTXT(bindKind: .wiredLAN, address: a, port: 7474,
                                                   quic: true, authKey: key,
                                                   interfaces: [wired], hostName: "mini"))
        let parsed = DiscoveryTXT.decode(made.txt)
        XCTAssertEqual(parsed.name, "mini")
        XCTAssertTrue(parsed.quic)
        XCTAssertEqual(parsed.link, .wiredEthernet)
        XCTAssertEqual(parsed.fingerprintPrefix, String(PSK.fingerprint(key).prefix(8)))
        XCTAssertEqual(made.link, .wiredEthernet)

        let wifiIP = iface("en1", media: 0x80, ifi: 0x06, addrs: ["198.51.100.40"])
        var w = in_addr()
        inet_pton(AF_INET, "198.51.100.40", &w)
        XCTAssertNil(makeAdvertisedTXT(bindKind: .explicit, address: w, port: 7474,
                                       quic: true, authKey: key,
                                       interfaces: [wifiIP], hostName: "mini"),
                     "Wi-Fi 链路必须拒绝广播")
    }

    // MARK: - T3 GUI Bonjour 接线 + ClientConnector 握手闭环

    /// GUI 启动的被控端 helper argv：必须带 --advertise（Bonjour 广播）与
    /// --transport auto（广播挂在 QUIC 共存监听上，TCP-only 起不了 QUIC
    /// 端点，只加 --advertise 是空话）；hybrid codec 透传；默认 prores 不带
    /// codec 旗标（与 T3 前的 argv 兼容）。
    func testServerArgumentsAdvertiseAndAutoTransport() {
        let base = ServerAppController.helperArguments(
            streamWidth: 3840, streamHeight: 2160, port: 7474,
            codec: "prores", audio: false, clipboard: true,
            clipboardMaxMB: 512, clipboardMaxGB: 0, displaySize: "3008x1692")
        XCTAssertTrue(base.contains("--advertise"), "GUI 启动的被控端必须广播 _boltkvm._udp")
        guard let transportIndex = base.firstIndex(of: "--transport") else {
            return XCTFail("serverArguments 必须带 --transport auto（Bonjour 需要 QUIC 共存监听作挂点）")
        }
        XCTAssertEqual(Array(base.dropFirst(transportIndex)), ["--transport", "auto"],
                       "--transport 只能与 auto 成对收尾")
        guard let proresCodecIndex = base.firstIndex(of: "--codec") else {
            return XCTFail("prores 偏好也必须显式透传 --codec（helper 默认已是 auto-hybrid-prores，省略会静默跑错编码器）")
        }
        XCTAssertEqual(base[proresCodecIndex + 1], "prores")
        XCTAssertFalse(base.contains("--audio"))
        XCTAssertFalse(base.contains("--no-clipboard"))

        for codec in ["hevc", "hybrid", "hybrid-prores", "gpu-raw", "auto-hybrid-prores"] {
            let args = ServerAppController.helperArguments(
                streamWidth: 3840, streamHeight: 2160, port: 7474,
                codec: codec, audio: true, clipboard: false,
                clipboardMaxMB: 64, clipboardMaxGB: 2, displaySize: "3840x2160")
            guard let codecIndex = args.firstIndex(of: "--codec") else {
                return XCTFail("\(codec) 偏好必须透传 --codec")
            }
            XCTAssertEqual(args[codecIndex + 1], codec)
            XCTAssertTrue(args.contains("--audio"))
            XCTAssertTrue(args.contains("--no-clipboard"))
            XCTAssertTrue(args.contains("--advertise"))
            XCTAssertTrue(args.contains("--transport"))
        }
    }

    /// GUI 客户端传输选择解码：默认 tcp（现网零回归），未知值静默回 tcp。
    func testClientTransportChoiceFromEnvironment() {
        XCTAssertEqual(ClientConnector.choice(fromEnvironment: nil), .tcp)
        XCTAssertEqual(ClientConnector.choice(fromEnvironment: ""), .tcp)
        XCTAssertEqual(ClientConnector.choice(fromEnvironment: "tcp"), .tcp)
        XCTAssertEqual(ClientConnector.choice(fromEnvironment: "auto"), .auto)
        XCTAssertEqual(ClientConnector.choice(fromEnvironment: "quic"), .quic)
        XCTAssertEqual(ClientConnector.choice(fromEnvironment: "carrier-pigeon"), .tcp)
    }

    /// ClientConnector 在 TCP 上完成完整握手闭环（任务书第 4 点）：challenge
    /// → 加密（X25519 前向保密）→ 24-bit 协商 → config（服务端解密成功并
    /// 回读）→ ClipboardSync 挂接 → 时钟偏移 → keep-alive 放行。服务端走
    /// 生产 authenticateServer，客户端走与 GUI/CLI 同一份 connector.install
    /// + SessionPump——三处重复握手代码合一后的行为钉子。
    func testClientConnectorCompletesTCPHandshake() throws {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        let serverTransport = TCPConnection(fd: fds[0])
        let clientTransport = LegacyTCPTransport(TCPConnection(fd: fds[1]))
        defer { serverTransport.close(); clientTransport.close() }

        let requested = SessionConfig(width: 1280, height: 720, quality: 0, color: .standard)
        let connector = ClientConnector(transport: clientTransport, options: ClientConnectOptions(
            secret: testSecret, requestedConfig: requested,
            wantsAudio: true, audioRequest: .selected,
            shareClipboard: true,
            clipboardMaxItemBytes: 1 << 20, clipboardMaxTransferBytes: 0))
        let pump = SessionPump(transport: clientTransport, decoder: VideoDecoder())
        connector.install(on: pump)
        nonisolated(unsafe) var negotiated: AudioWireFormat?
        nonisolated(unsafe) var clipboardSync: ClipboardSync?
        connector.onAudioWireFormat = { negotiated = $0 }
        connector.onClipboardCreated = { clipboardSync = $0 }

        // 预握手 timeSync：三方调用方的同款第一步（服务端 authenticateServer
        // 跳过它等 authResponse）。
        try clientTransport.send(timeSyncRequest())

        let serverSem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var serverConfig: SessionConfig?
        nonisolated(unsafe) var serverError: Error?
        let pumpSem = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            _ = self.runClientPump(pump, deadlineSeconds: 20)
            pumpSem.signal()
        }
        DispatchQueue.global().async {
            let result = self.handshakeServerSide(conn: serverTransport)
            serverConfig = result.config
            serverError = result.error
            serverSem.signal()
            // config 到手即收场：客户端 pump 随连接关闭结束。
            serverTransport.close()
        }

        XCTAssertEqual(serverSem.wait(timeout: .now() + 20), .success)
        XCTAssertNil(serverError, "server handshake failed: \(String(describing: serverError))")
        XCTAssertEqual(serverConfig?.width, 1280, "config 必须经加密会话到达服务端")
        XCTAssertEqual(serverConfig?.height, 720)
        XCTAssertEqual(serverConfig?.audio, .int24, "wantsAudio + 服务端 24-bit 能力位必须协商出 int24")
        XCTAssertEqual(serverConfig?.audioRequest, .selected)
        XCTAssertEqual(pumpSem.wait(timeout: .now() + 25), .success)

        XCTAssertTrue(connector.receivedChallenge)
        XCTAssertTrue(connector.authenticated)
        XCTAssertTrue(clientTransport.hasSessionCipher)
        XCTAssertEqual(negotiated, .int24)
        XCTAssertNotNil(clipboardSync, "shareClipboard 必须在 authOk 后建 ClipboardSync")
        XCTAssertNotNil(connector.clipboard)
    }

    /// ClientConnector 在 QUIC 上完成完整握手闭环（macOS 26+ 实跑；旧运行
    /// 时跳过——闭环代码只有一份，TCP 版本已覆盖其行为）。多流 pump 的
    /// 握手阶段走归并读，与生产 GUI/CLI 的 QUIC 会话同路径。
    func testClientConnectorCompletesQUICHandshake() throws {
        guard quicTransportAvailable else {
            throw XCTSkip("QUIC transport needs macOS 26+ (this host reports otherwise)")
        }
        let handle = try QUICTransport.prepareListener(port: 0, bindSpec: "127.0.0.1", txtRecord: nil)
        defer { handle.close() }
        let port = try XCTUnwrap(handle.boundPort)

        let serverSem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var serverConfig: SessionConfig?
        nonisolated(unsafe) var serverError: Error?
        DispatchQueue.global().async {
            do {
                guard let server = try handle.waitConnection(timeoutSeconds: QUICTestBudget.seconds(15)) else {
                    serverError = POSIXError(.ETIMEDOUT)
                    serverSem.signal()
                    return
                }
                defer { server.close() }
                let result = self.handshakeServerSide(conn: server)
                serverConfig = result.config
                serverError = result.error
                serverSem.signal()
            } catch {
                serverError = error
                serverSem.signal()
            }
        }

        let client = try connectForTest(port: port)
        let requested = SessionConfig(width: 1280, height: 720, quality: 0, color: .standard)
        let connector = ClientConnector(transport: client, options: ClientConnectOptions(
            secret: testSecret, requestedConfig: requested,
            wantsAudio: true, audioRequest: .selected,
            shareClipboard: true,
            clipboardMaxItemBytes: 1 << 20, clipboardMaxTransferBytes: 0))
        let pump = SessionPump(transport: client, decoder: VideoDecoder())
        connector.install(on: pump)
        nonisolated(unsafe) var negotiated: AudioWireFormat?
        nonisolated(unsafe) var clipboardSync: ClipboardSync?
        connector.onAudioWireFormat = { negotiated = $0 }
        connector.onClipboardCreated = { clipboardSync = $0 }
        try client.send(timeSyncRequest())

        let pumpSem = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            _ = self.runClientPump(pump, deadlineSeconds: UInt64(QUICTestBudget.seconds(25)))
            pumpSem.signal()
        }

        XCTAssertEqual(serverSem.wait(timeout: QUICTestBudget.deadline(30)), .success)
        XCTAssertNil(serverError, "server handshake failed: \(String(describing: serverError))")
        XCTAssertEqual(serverConfig?.width, 1280)
        XCTAssertEqual(serverConfig?.audio, .int24)
        XCTAssertEqual(pumpSem.wait(timeout: QUICTestBudget.deadline(30)), .success)
        XCTAssertTrue(connector.receivedChallenge)
        XCTAssertTrue(connector.authenticated)
        XCTAssertTrue(client.hasSessionCipher)
        XCTAssertEqual(negotiated, .int24)
        XCTAssertNotNil(clipboardSync)
        client.close()
    }

    /// auto 的回退路径闭环（任务书第 4 点的「测试环境回退验证」）：对端只有
    /// TCP 监听，QUIC 探测必然失败（macOS 26+ 实际试一次 QUIC 再回退；旧
    /// 系统直接 TCP），dial 落到 TCP 后完整握手必须成功——这正是 GUI
    /// 被控端 --transport auto 下旧系统客户端的必经路径。
    func testClientConnectorDialAutoFallsBackToTCPAndCompletesHandshake() throws {
        let listener = try TCPListener(port: 0, bind: "127.0.0.1")
        defer { listener.close() }
        var sin = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let gsn = withUnsafeMutablePointer(to: &sin) { raw in
            raw.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(listener.fd, sa, &len)
            }
        }
        XCTAssertEqual(gsn, 0)
        let port = UInt16(bigEndian: sin.sin_port)
        XCTAssertGreaterThan(port, 0, "listener must report a kernel-assigned port")

        let serverSem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var serverConfig: SessionConfig?
        nonisolated(unsafe) var serverError: Error?
        DispatchQueue.global().async {
            do {
                guard let server = try listener.acceptOrTimeout(30) else {
                    serverError = POSIXError(.ETIMEDOUT)
                    serverSem.signal()
                    return
                }
                defer { server.close() }
                let result = self.handshakeServerSide(conn: server)
                serverConfig = result.config
                serverError = result.error
                serverSem.signal()
            } catch {
                serverError = error
                serverSem.signal()
            }
        }

        let transport = try ClientConnector.dial(host: "127.0.0.1", port: port, choice: .auto)
        defer { transport.close() }
        XCTAssertNotNil(transport.tcpConnection, "auto 回退后必须落在 TCP 底座")

        let requested = SessionConfig(width: 640, height: 480, quality: 0, color: .standard)
        let connector = ClientConnector(transport: transport, options: ClientConnectOptions(
            secret: testSecret, requestedConfig: requested,
            wantsAudio: false, audioRequest: .unselected,
            shareClipboard: false))
        let pump = SessionPump(transport: transport, decoder: VideoDecoder())
        connector.install(on: pump)
        nonisolated(unsafe) var negotiated: AudioWireFormat?
        connector.onAudioWireFormat = { negotiated = $0 }
        try transport.send(timeSyncRequest())
        let pumpSem = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            _ = self.runClientPump(pump, deadlineSeconds: UInt64(QUICTestBudget.seconds(25)))
            pumpSem.signal()
        }

        XCTAssertEqual(serverSem.wait(timeout: QUICTestBudget.deadline(30)), .success)
        XCTAssertNil(serverError, "server handshake failed: \(String(describing: serverError))")
        XCTAssertEqual(serverConfig?.width, 640)
        XCTAssertEqual(serverConfig?.audio, .int16, "wantsAudio == false 不得升 24-bit")
        XCTAssertNil(negotiated, "wantsAudio == false 不得建音频接收端")
        XCTAssertEqual(pumpSem.wait(timeout: QUICTestBudget.deadline(30)), .success)
        XCTAssertTrue(connector.receivedChallenge)
        XCTAssertTrue(connector.authenticated)
        XCTAssertTrue(transport.hasSessionCipher)
        XCTAssertNil(connector.clipboard, "shareClipboard == false 不得建 ClipboardSync")
    }

    // MARK: - T3 TLS 1.3 single-layer crypto gate & popFrame cursor buffer

    func testQUICEngineAuthGateAndPopFrameCursorBuffer() throws {
        guard #available(macOS 26.0, *) else {
            throw XCTSkip("QUICEngine requires macOS 26+")
        }

        // 1. Auth gate must be false before setSessionCiphers and true after.
        let engine = QUICEngine(isClient: true)
        XCTAssertFalse(engine.hasSessionCipher)
        let key = SymmetricKey(size: .bits256)
        engine.setSessionCiphers(send: SessionCipher(key: key), recv: SessionCipher(key: key))
        XCTAssertTrue(engine.hasSessionCipher)
        engine.setSessionCiphers(send: nil, recv: nil)
        XCTAssertFalse(engine.hasSessionCipher)

        // 2. popFrame cursor buffer: sticky frames, split frames, compaction (>64KiB), 100 mixed frames.
        var wire = Data()
        var expected: [(pts: Int64, body: Data)] = []
        for i in 0..<100 {
            let size = (i % 5 == 0) ? 4096 : (i * 19 % 512)
            let body = Data((0..<size).map { UInt8(($0 &+ i) & 0xFF) })
            expected.append((Int64(i), body))
            wire.append(packet(type: .frame, flags: 0, ptsMicros: Int64(i), payload: body))
        }

        // Feed in irregular chunks (7 bytes, 13 bytes, 1024 bytes...) to exercise half-frames & sticky frames.
        var carry = Data()
        var readOffset = 0
        var decoded: [(pts: Int64, body: Data)] = []
        var cursor = 0
        let stepPattern = [7, 13, 3, 19, 1024, 333, 65537, 11]
        var stepIdx = 0
        while cursor < wire.count {
            let step = min(stepPattern[stepIdx % stepPattern.count], wire.count - cursor)
            stepIdx += 1
            carry.append(wire[cursor..<(cursor + step)])
            cursor += step
            while let popped = try QUICEngine.popFrame(&carry, readOffset: &readOffset) {
                decoded.append((popped.header.ptsMicros, popped.body))
            }
        }
        XCTAssertEqual(decoded.count, expected.count)
        for (a, b) in zip(decoded, expected) {
            XCTAssertEqual(a.pts, b.pts)
            XCTAssertEqual(a.body, b.body)
        }
        XCTAssertTrue(carry.isEmpty)
        XCTAssertEqual(readOffset, 0)

        // 3. Oversized payload (> maxPayload) must throw EBADMSG.
        var badCarry = PacketHeader(type: .frame, flags: 0, ptsMicros: 0,
                                    payloadLength: UInt32(TCPConnection.maxPayload + 1)).encode()
        var badOffset = 0
        XCTAssertThrowsError(try QUICEngine.popFrame(&badCarry, readOffset: &badOffset)) { err in
            XCTAssertEqual((err as? POSIXError)?.code, .EBADMSG)
        }
    }

    // MARK: - T1 可观测性 / connectAsClient 超时与 waiting / mergedQueue 背压

    /// 1. 流错误必须保留原始错误与结构化上下文日志，禁止静默替换成无上下文 ECONNRESET。
    func testQUICStreamErrorPreservesOriginalErrorAndLogsStructuredContext() throws {
        guard #available(macOS 26.0, *) else {
            throw XCTSkip("QUICEngine requires macOS 26+")
        }
        let logLock = NSLock()
        nonisolated(unsafe) var captured: [String] = []
        QUICEngine.diagnosticLogObserver = { line in
            logLock.lock()
            captured.append(line)
            logLock.unlock()
        }
        defer { QUICEngine.diagnosticLogObserver = nil }

        // 1a. pumpStream 阶段 NWError.tls 必须原样保留并记录 stream/tag/phase/status。
        let engineA = QUICEngine(isClient: true)
        engineA.recordStreamError(NWError.tls(-9806), phase: "pumpStream", cls: .video)
        XCTAssertThrowsError(try engineA.recvFrame()) { err in
            guard case let NWError.tls(status) = err else {
                return XCTFail("TLS error must not be swallowed into ECONNRESET, got \(err)")
            }
            XCTAssertEqual(status, -9806)
        }

        // 1b. adopt 阶段 POSIXError(.EPROTO) 必须原样保留并记录 phase=adopt。
        let engineB = QUICEngine(isClient: false)
        engineB.recordStreamError(POSIXError(.EPROTO), phase: "adopt", cls: nil)
        XCTAssertThrowsError(try engineB.recvFrame()) { err in
            XCTAssertEqual((err as? POSIXError)?.code, .EPROTO,
                           "adopt EPROTO must not be swallowed into ECONNRESET, got \(err)")
        }

        let logs = logLock.withLock { captured }
        XCTAssertTrue(logs.contains { $0.contains("phase=pumpStream") && $0.contains("stream=video") && $0.contains("tag=0x56") && $0.contains("-9806") },
                      "missing structured pumpStream log, got: \(logs)")
        XCTAssertTrue(logs.contains { $0.contains("phase=adopt") && $0.contains("code=\(POSIXErrorCode.EPROTO.rawValue)") },
                      "missing structured adopt log, got: \(logs)")

        // 1c. 真实回环注入带 FLAG_ENCRYPTED 的跨版本非法帧：对端 pumpStream 必须抛 EPROTO 并留日志。
        let (server, client, handle) = try makeAuthenticatedQUICPair()
        defer { client.close(); server.close(); handle.close() }
        try client.send(header: PacketHeader(type: .command, flags: FLAG_ENCRYPTED, ptsMicros: 0, payloadLength: 4),
                        payload: Data([1, 2, 3, 4]))
        XCTAssertThrowsError(try server.recvFrame(from: .control)) { err in
            XCTAssertEqual((err as? POSIXError)?.code, .EPROTO,
                           "real pumpStream EPROTO must propagate without being masked as ECONNRESET, got \(err)")
        }
        logLock.lock()
        let allLogs = captured
        logLock.unlock()
        XCTAssertTrue(allLogs.contains { $0.contains("phase=pumpStream") && $0.contains("stream=control") && $0.contains("tag=0x43") },
                      "missing real loopback pumpStream structured log, got: \(allLogs)")
    }

    /// 2. connectAsClient 的 `.waiting(err)` 状态处理与超时清理。
    func testQUICConnectWaitingStatesAndTimeoutCleanup() async throws {
        guard #available(macOS 26.0, *) else {
            throw XCTSkip("QUICEngine requires macOS 26+")
        }
        let logLock = NSLock()
        nonisolated(unsafe) var captured: [String] = []
        QUICEngine.diagnosticLogObserver = { line in
            logLock.lock()
            captured.append(line)
            logLock.unlock()
        }
        defer { QUICEngine.diagnosticLogObserver = nil }

        // 2a. 不可达端口 (.waiting(.posix(.ECONNREFUSED))) 立刻失败，不再干等超时。
        let refusedAwaiter = QUICEngine.ConnectAwaiter(endpointLabel: "127.0.0.1:9999")
        do {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                refusedAwaiter.install(cont)
                refusedAwaiter.handleState(.waiting(.posix(.ECONNREFUSED)))
            }
            XCTFail("ECONNREFUSED waiting state must fail immediately")
        } catch {
            XCTAssertEqual((error as? POSIXError)?.code, .ECONNREFUSED)
        }

        // 2b. 瞬态 waiting (.ENETDOWN) 超时时必须保留 waiting 诊断信息。
        let transientAwaiter = QUICEngine.ConnectAwaiter(endpointLabel: "192.0.2.20:7474")
        do {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                transientAwaiter.install(cont)
                transientAwaiter.handleState(.waiting(.posix(.ENETDOWN)))
                transientAwaiter.handleTimeout()
            }
            XCTFail("timeout after transient waiting must throw")
        } catch let qErr as QUICTransportError {
            guard case .handshakeTimeout(let detail) = qErr else {
                return XCTFail("expected handshakeTimeout, got \(qErr)")
            }
            XCTAssertTrue(detail?.contains("NWError.posix(\(POSIXErrorCode.ENETDOWN.rawValue)") == true,
                          "timeout detail should carry waiting error, got \(String(describing: detail))")
        }

        // 2c. 瞬态 waiting 后转为 .ready 必须正常成功。
        let recoverAwaiter = QUICEngine.ConnectAwaiter(endpointLabel: "192.0.2.20:7474")
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            recoverAwaiter.install(cont)
            recoverAwaiter.handleState(.waiting(.posix(.ENETDOWN)))
            recoverAwaiter.handleState(.ready)
        }

        // 2d. 真实 UDP 黑洞端口：connectAsClient 超时后必须在限定时间内返回并记录超时日志。
        let udpFD = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        XCTAssertGreaterThanOrEqual(udpFD, 0)
        defer { Darwin.close(udpFD) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(udpFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bound, 0)
        var outAddr = sockaddr_in()
        var outLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let gsn = withUnsafeMutablePointer(to: &outAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(udpFD, $0, &outLen)
            }
        }
        XCTAssertEqual(gsn, 0)
        let blackholePort = UInt16(bigEndian: outAddr.sin_port)

        let t0 = DispatchTime.now().uptimeNanoseconds
        do {
            let engine = try await QUICEngine.connectAsClient(host: "127.0.0.1", port: blackholePort, timeoutSeconds: 0.25)
            engine.close()
            XCTFail("blackhole UDP port must time out")
        } catch let qErr as QUICTransportError {
            guard case .handshakeTimeout = qErr else {
                return XCTFail("expected handshakeTimeout, got \(qErr)")
            }
        }
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e9
        XCTAssertLessThan(elapsed, 2.0, "connect timeout cleanup must finish promptly, took \(elapsed)s")

        let logs = logLock.withLock { captured }
        XCTAssertTrue(logs.contains { $0.contains("quic: connect waiting") && $0.contains("NWError.posix(\(POSIXErrorCode.ECONNREFUSED.rawValue)") })
        XCTAssertTrue(logs.contains { $0.contains("quic: connect timeout") && $0.contains("127.0.0.1:\(blackholePort)") })
    }

    /// 4. P2 回归：ConnectFinishBox 收口盒的严格一次裁决——先成功则迟到的
    /// 失败被丢弃；先失败则迟到的成功被丢弃且返回 false（调用方据此就地
    /// close 迟到的引擎，不向已收场的调用方泄漏半死会话）。
    func testQUICConnectFinishBoxResolvesExactlyOnce() async throws {
        guard #available(macOS 26.0, *) else {
            throw XCTSkip("QUICEngine requires macOS 26+")
        }
        // 成功先行：迟到的失败/再成功都不得改写结果。
        let successFirst = QUICEngine.ConnectFinishBox()
        let engineA = QUICEngine(isClient: true)
        XCTAssertTrue(successFirst.succeed(engineA))
        XCTAssertFalse(successFirst.fail(POSIXError(.ECANCELED)), "late failure must be dropped")
        let resultA = await withCheckedContinuation { (cont: CheckedContinuation<Result<QUICEngine, Error>, Never>) in
            successFirst.awaitResult(cont)
        }
        guard case .success(let delivered) = resultA, delivered === engineA else {
            return XCTFail("first success must win, got \(resultA)")
        }
        engineA.close()

        // 失败先行：迟到的成功返回 false，由调用方负责关闭引擎。
        let failureFirst = QUICEngine.ConnectFinishBox()
        XCTAssertTrue(failureFirst.fail(POSIXError(.ECANCELED)))
        let engineB = QUICEngine(isClient: true)
        XCTAssertFalse(failureFirst.succeed(engineB), "late success must report lost race")
        engineB.close()
        let resultB = await withCheckedContinuation { (cont: CheckedContinuation<Result<QUICEngine, Error>, Never>) in
            failureFirst.awaitResult(cont)
        }
        guard case .failure(let err) = resultB, (err as? POSIXError)?.code == .ECANCELED else {
            return XCTFail("first failure must win, got \(resultB)")
        }
    }

    /// 5. P2 回归：对端完成 QUIC 握手（客户端 .ready）但从不授予流额度——
    /// 旧代码在 .ready 即取消超时任务，openStream 永久挂起（同步包装层连同
    /// 信号量一起挂死）。现在超时覆盖到四流建流完成：超时触发时强制拆连接，
    /// 建连协程以 handshakeTimeout 返回。
    func testQUICConnectTimesOutWhenServerNeverGrantsStreams() async throws {
        guard #available(macOS 26.0, *) else {
            throw XCTSkip("QUICEngine requires macOS 26+")
        }
        let logLock = NSLock()
        nonisolated(unsafe) var captured: [String] = []
        QUICEngine.diagnosticLogObserver = { line in
            logLock.lock()
            captured.append(line)
            logLock.unlock()
        }
        defer { QUICEngine.diagnosticLogObserver = nil }

        // 服务端：常规自签身份的 QUIC 监听，但传输参数把双向流额度压到 0——
        // 客户端 TLS 1.3 照常完成（.ready），openStream 却等不到 MAX_STREAMS。
        let identity = try XCTUnwrap(makeQUICIdentity(), "QUIC self-signed identity unavailable")
        let params = NWParameters()
        params.requiredLocalEndpoint = try QUICEngine.endpoint(for: try resolveBindAddress("127.0.0.1"), port: 0)
        var starved = QUIC(alpn: ["boltkvm-quic"])
            .idleTimeout(30_000)
            .initialMaxData(1 << 30)
            .initialMaxStreamDataBidirectionalLocal(16 << 20)
            .initialMaxStreamDataBidirectionalRemote(16 << 20)
            .initialMaxBidirectionalStreams(0)
            .initialMaxUnidirectionalStreams(0)
        // 与生产 makeOptions 相同的分步赋值：一行链式 .tls.*.tls.* 会覆盖
        // 掉 TLS 子配置，服务端装不上身份，握手直接失败。
        starved = starved.tls.peerAuthentication(.none)
        starved = starved.tls.localIdentity(identity)
        let listener = try NetworkListener<QUIC>(
            for: nil,
            using: .parameters(initialParameters: params) { starved })
        let listenerReady = DispatchSemaphore(value: 0)
        listener.onStateUpdate { _, state in
            if case .ready = state { listenerReady.signal() }
        }
        // 连接处理器贴近生产 adopt 的形状：挂 inboundStreams 消费者保活
        // 连接（QUICListener 的先例：处理器提前返回会被框架拆连接），但
        // 额度 0 + 收到流也不读标签，客户端 openStream 永远等不到授权。
        nonisolated(unsafe) var listenerTask: Task<Void, Never>?
        listenerTask = Task { try? await listener.run { conn in
            try await conn.inboundStreams { _ in }
        } }
        defer { listenerTask?.cancel() }
        XCTAssertEqual(listenerReady.wait(timeout: .now() + 5), .success,
                       "starved listener must become ready on loopback")
        let port = try XCTUnwrap(listener.port?.rawValue, "listener must report its bound port")

        // 挂起护栏：信号量限时等待。若超时兜底退化为只在 .ready 前生效（回归），
        // connectAsClient 会永久悬挂，护栏超时即测试失败，不拖死整个测试进程。
        nonisolated(unsafe) var connectError: Error?
        let done = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            do {
                let engine = try await QUICEngine.connectAsClient(host: "127.0.0.1", port: port, timeoutSeconds: 3.0)
                engine.close()
            } catch {
                connectError = error
            }
            done.signal()
        }
        let t0 = DispatchTime.now().uptimeNanoseconds
        XCTAssertEqual(done.wait(timeout: .now() + 8), .success,
                       "connectAsClient 必须限时返回（建流阶段永久挂起即回归）")
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e9
        XCTAssertLessThan(elapsed, 6.0, "超时返回必须及时，实际 \(elapsed)s")
        guard let thrown = connectError, case QUICTransportError.handshakeTimeout = thrown else {
            return XCTFail("stream-starved server must surface handshakeTimeout, got \(String(describing: connectError))")
        }
        let logs = logLock.withLock { captured }
        XCTAssertTrue(logs.contains { $0.contains("quic: connect timeout") && $0.contains("127.0.0.1:\(port)") },
                      "timeout must be logged with endpoint, got: \(logs)")
    }

    /// P2 回归（dial 接缝）：auto 模式 QUIC 重试间隔注入可唤醒 sleep 后，注入
    /// 实现抛 ECANCELED 时 dial 必须立即中止——旧实现硬编码 Thread.sleep，
    /// GUI 关窗换代后仍要睡满整段才在下一轮 shouldContinue 退出。
    func testDialQuicRetrySleepIsInterruptible() throws {
        guard quicTransportAvailable else {
            throw XCTSkip("QUIC transport needs macOS 26+ (this host reports otherwise)")
        }
        let port = try grabFreeTCPPortThenRelease()
        nonisolated(unsafe) var sleepCalls = 0
        let t0 = DispatchTime.now().uptimeNanoseconds
        // quicRetryDelayMs 故意放大到 10s：注入 sleep 抛错后若仍走满延迟，
        /// 用例必然超时失败——这正是「可中断」要钉住的行为。
        XCTAssertThrowsError(try ClientConnector.dial(
            host: "127.0.0.1", port: port, choice: .auto,
            quicRetries: 3, quicRetryDelayMs: 10_000,
            quicTimeoutSeconds: 0.1,
            quicRetrySleep: { _ in
                sleepCalls += 1
                throw POSIXError(.ECANCELED)
            })) { err in
            XCTAssertEqual((err as? POSIXError)?.code, .ECANCELED,
                           "注入 sleep 抛错必须原样上抛中止 dial，got \(err)")
        }
        XCTAssertEqual(sleepCalls, 1, "首个重试间隔即中止，不得继续重试链")
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e9
        XCTAssertLessThan(elapsed, 5.0, "dial 必须在首个 QUIC 尝试后立刻返回，实际 \(elapsed)s")
    }

    /// P2 回归（dial 接缝）：注入的 sleep 不抛错时 auto 语义不变——QUIC 重试
    /// 完整走完后仍降级 TCP（端口对 TCP 已关闭，落 ECONNREFUSED）。
    func testDialQuicRetrySleepCountsRetriesThenFallsBackToTCP() throws {
        guard quicTransportAvailable else {
            throw XCTSkip("QUIC transport needs macOS 26+ (this host reports otherwise)")
        }
        let port = try grabFreeTCPPortThenRelease()
        nonisolated(unsafe) var sleepCalls = 0
        XCTAssertThrowsError(try ClientConnector.dial(
            host: "127.0.0.1", port: port, choice: .auto,
            quicRetries: 3, quicRetryDelayMs: 1,
            quicTimeoutSeconds: 0.1,
            quicRetrySleep: { _ in sleepCalls += 1 })) { err in
            XCTAssertEqual((err as? POSIXError)?.code, .ECONNREFUSED,
                           "QUIC 全部失败后必须仍尝试 TCP 回退（关闭端口即 ECONNREFUSED），got \(err)")
        }
        XCTAssertEqual(sleepCalls, 2, "3 次尝试之间应恰好 2 段重试间隔")
    }

    /// 取一个内核分配的空闲 TCP 端口号后立即释放（dial 重试用例：QUIC 探测
    /// 与 TCP 连接对此端口都只会失败）。
    private func grabFreeTCPPortThenRelease() throws -> UInt16 {
        let probe = try TCPListener(port: 0, bind: "127.0.0.1")
        defer { probe.close() }
        var sin = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        XCTAssertEqual(withUnsafeMutablePointer(to: &sin) { raw in
            raw.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(probe.fd, $0, &len)
            }
        }, 0)
        let port = UInt16(bigEndian: sin.sin_port)
        XCTAssertGreaterThan(port, 0, "listener must report a kernel-assigned port")
        return port
    }

    /// 3. mergedQueue 有界背压：单流满载时挂起对应生产者、绝不跨流阻塞 control、
    /// 消费者取帧或 close() 后立刻恢复。
    func testQUICMergedQueueBoundedBackpressureAndLaneIsolation() async throws {
        guard #available(macOS 26.0, *) else {
            throw XCTSkip("QUICEngine requires macOS 26+")
        }
        let tiny = QUICEngine.LaneLimits(maxFrames: 2, maxBytes: 4096)
        let engine = QUICEngine(isClient: true, laneLimits: [
            .control: tiny, .audio: tiny, .video: tiny, .bulk: tiny,
        ])
        defer { engine.close() }

        let hdr1 = PacketHeader(type: .frame, flags: 0, ptsMicros: 1, payloadLength: 64)
        let hdr2 = PacketHeader(type: .frame, flags: 0, ptsMicros: 2, payloadLength: 64)
        let hdr3 = PacketHeader(type: .frame, flags: 0, ptsMicros: 3, payloadLength: 64)
        let body = Data(repeating: 0xAA, count: 64)

        await engine.pushMergedAsync(cls: .video, header: hdr1, payload: body)
        await engine.pushMergedAsync(cls: .video, header: hdr2, payload: body)
        XCTAssertEqual(engine.queuedCount(for: .video), 2)

        // 第 3 帧触发 video 流背压挂起。
        let thirdDone = AtomicFlag()
        let producer = Task {
            await engine.pushMergedAsync(cls: .video, header: hdr3, payload: body)
            thirdDone.set()
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(thirdDone.isSet, "3rd video frame must suspend while video lane is at capacity")
        XCTAssertEqual(engine.queuedCount(for: .video), 2, "video queue must stay bounded at maxFrames=2")

        // control 流不受 video 背压影响，立刻入队并可读。
        let ctrlHdr = PacketHeader(type: .heartbeat, flags: 0, ptsMicros: 99, payloadLength: 4)
        await engine.pushMergedAsync(cls: .control, header: ctrlHdr, payload: Data([1, 2, 3, 4]))
        XCTAssertEqual(engine.queuedCount(for: .control), 1)
        let (gotCtrl, _) = try engine.recvFrame(from: .control)
        XCTAssertEqual(gotCtrl.ptsMicros, 99)

        // 消费 1 帧 video 后，挂起的第 3 帧生产者立刻恢复入队。
        let (gotV1, _) = try engine.recvFrame(from: .video)
        XCTAssertEqual(gotV1.ptsMicros, 1)
        await producer.value
        XCTAssertTrue(thirdDone.isSet, "consuming one video frame must wake backpressured producer")
        let (gotV2, _) = try engine.recvFrame(from: .video)
        let (gotV3, _) = try engine.recvFrame(from: .video)
        XCTAssertEqual(gotV2.ptsMicros, 2)
        XCTAssertEqual(gotV3.ptsMicros, 3)

        // close() 必须唤醒挂起中的生产者不泄漏。
        await engine.pushMergedAsync(cls: .bulk, header: hdr1, payload: body)
        await engine.pushMergedAsync(cls: .bulk, header: hdr2, payload: body)
        let blockedBulk = Task {
            await engine.pushMergedAsync(cls: .bulk, header: hdr3, payload: body)
        }
        try await Task.sleep(nanoseconds: 30_000_000)
        engine.close()
        await blockedBulk.value
    }

    /// P0 回归：QUIC 自签身份必须在**进程内**生成（非永久 RSA 密钥 + 自签
    /// X.509 + SecIdentityCreate），不 fork openssl、不写临时文件，更不能把
    /// 证书/私钥写进登录钥匙串。2026-12-18 发现 SecPKCS12Import 默认会写登录
    /// 钥匙串（725 张 boltkvm-quic 证书污染链评估候选池）。
    func testQUICIdentityIsCreatedInProcessWithoutKeychainWrite() throws {
        let before = keychainQUICCertificateCount()
        let identity = try XCTUnwrap(makeInProcessSecIdentity(), "in-process identity must be created")
        let after = keychainQUICCertificateCount()
        XCTAssertEqual(before, after, "creating the QUIC identity must not add certificates to the keychain")
        var cert: SecCertificate?
        XCTAssertEqual(SecIdentityCopyCertificate(identity, &cert), errSecSuccess)
        XCTAssertEqual(SecCertificateCopySubjectSummary(try XCTUnwrap(cert)) as String?,
                       "boltkvm-quic")
        // 公开的 sec_identity_t 也必须能由它创建（TLS 层实际消费的类型）。
        XCTAssertNotNil(sec_identity_create(identity))
    }

    /// 默认钥匙串搜索列表里 label=boltkvm-quic 的证书数（旧实现每次导入 +1）。
    private func keychainQUICCertificateCount() -> Int? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassCertificate,
            kSecAttrLabel as String: "boltkvm-quic",
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return 0 }
        guard status == errSecSuccess else { return nil }
        return (result as? [Any])?.count ?? 0
    }
}
