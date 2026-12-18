import XCTest
@testable import BoltKVMCore
import Darwin

/// T6: the helper control plane over a Unix domain socket. Everything here
/// runs against throwaway sockets under /tmp (short paths: sun_path holds only
/// 104 bytes), so no test can touch the real
/// `~/Library/Application Support/BoltKVM/helper.sock` or a running helper.
final class HelperIPCTests: XCTestCase {
    // MARK: - Fixtures

    private var socketPath: String!

    override func setUpWithError() throws {
        try super.setUpWithError()
        // 8 hex chars keep the path far below sun_path's 104-byte limit.
        socketPath = "/tmp/bkv-t6-\(UUID().uuidString.prefix(8)).sock"
    }

    override func tearDownWithError() throws {
        unlink(socketPath)
        try super.tearDownWithError()
    }

    private func makeServer() -> HelperControlServer {
        HelperControlServer(path: socketPath)
    }

    private func makeClient(reconnectDelay: TimeInterval = 0.2) -> HelperControlClient {
        HelperControlClient(path: socketPath, reconnectDelay: reconnectDelay)
    }

    /// Polls until `condition` holds or the timeout elapses (test-thread
    /// blocking is fine: the workers deliver on their own threads).
    @discardableResult
    private func waitUntil(_ seconds: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return condition()
    }

    /// Thread-safe sink for worker-thread callbacks.
    private final class Sink<T> {
        private let lock = NSLock()
        private var items: [T] = []
        func append(_ item: T) {
            lock.lock()
            items.append(item)
            lock.unlock()
        }
        var all: [T] {
            lock.lock(); defer { lock.unlock() }
            return items
        }
    }

    // MARK: - NDJSON framing (pure)

    func testSplitterHoldsHalfPacketUntilNewlineArrives() {
        var splitter = NDJSONSplitter()
        let full = "{\"method\":\"clientConnected\"}\n"
        // Byte-by-byte feeding must not emit anything before the newline.
        var emitted: [String] = []
        for byte in full.utf8.dropLast(1) {
            emitted += splitter.feed(Data([byte]))
        }
        XCTAssertTrue(emitted.isEmpty, "half packet must stay buffered")
        emitted += splitter.feed(Data([0x0A]))
        XCTAssertEqual(emitted, [String(full.dropLast())])
    }

    func testSplitterCoalescesBurstAndCarriesTrailingPartial() {
        var splitter = NDJSONSplitter()
        let first = "{\"method\":\"sessionEnded\"}\n"
        let second = "{\"method\":\"displayOnly\"}\n"
        let partial = "{\"method\":\"stat"
        // One write carrying two whole lines plus the start of a third.
        let emitted = splitter.feed(Data((first + second + partial).utf8))
        XCTAssertEqual(emitted, [String(first.dropLast()), String(second.dropLast())])
        // The remainder completes on the next chunk.
        let rest = splitter.feed(Data("s\":{}}\n".utf8))
        XCTAssertEqual(rest, [partial + "s\":{}}"])
    }

    func testSplitterStripsCRAndSkipsEmptyAndNonUTF8Lines() {
        var splitter = NDJSONSplitter()
        // "a\r\n" + "\n" + "\r\n" + one invalid-UTF-8 line (raw 0xFF 0xFE) + "b\n".
        let bytes: [UInt8] = [0x61, 0x0D, 0x0A, 0x0A, 0x0D, 0x0A, 0xFF, 0xFE, 0x0A, 0x62, 0x0A]
        let emitted = splitter.feed(Data(bytes))
        XCTAssertEqual(emitted, ["a", "b"])
    }

    func testSplitterDropsRunawayBufferWithoutNewline() {
        var splitter = NDJSONSplitter()
        let junk = Data(repeating: 0x41, count: NDJSONSplitter.maxBufferBytes + 1)
        XCTAssertTrue(splitter.feed(junk).isEmpty)
        // After the drop, normal lines still parse.
        let emitted = splitter.feed(Data("{\"method\":\"displayOnly\"}\n".utf8))
        XCTAssertEqual(emitted, ["{\"method\":\"displayOnly\"}"])
    }

    // MARK: - Codec

    func testEveryEventRoundTripsThroughNDJSON() {
        let events: [HelperEvent] = [
            .listening(label: "bridge0 10.0.0.2", port: 7474, bindKind: "bridge"),
            .displayOnly,
            .clientConnected,
            .sessionEnded,
            .stats(fps: 59.94, mbps: 312.5, encLatMs: 9.2),
            .virtualDisplay(id: 2, logicalWidth: 3008, logicalHeight: 1692,
                            backingWidth: 6016, backingHeight: 3384, hiDPI: true),
            .permissionWarning(message: "screen recording lost"),
        ]
        for event in events {
            let data = HelperMessage.encode(event)
            XCTAssertNotNil(data, "\(event)")
            XCTAssertTrue(data!.last == 0x0A, "NDJSON lines end with a newline")
            let line = String(data: data!.dropLast(), encoding: .utf8)!
            XCTAssertEqual(HelperMessage.decodeEvent(line), event, "\(line)")
            // JSON-RPC notification shape, checked once on the first case.
            if event == events.first {
                let obj = try? JSONSerialization.jsonObject(with: data!.dropLast()) as? [String: Any]
                XCTAssertEqual(obj?["jsonrpc"] as? String, "2.0")
                XCTAssertEqual(obj?["method"] as? String, "listening")
            }
        }
    }

    func testEveryCommandRoundTripsThroughNDJSON() {
        let commands: [HelperCommand] = [
            .updateDisplay(width: 2560, height: 1440, quality: "pixel"),
            .updateAudio(enabled: true),
            .updateClipboard(enabled: false),
            .shutdown,
        ]
        for command in commands {
            let data = HelperMessage.encode(command)
            XCTAssertNotNil(data, "\(command)")
            let line = String(data: data!.dropLast(), encoding: .utf8)!
            XCTAssertEqual(HelperMessage.decodeCommand(line), command, "\(line)")
        }
    }

    func testDecoderRejectsGarbageAndUnknownMethodsButToleratesMissingParams() {
        XCTAssertNil(HelperMessage.decodeEvent("listening on bridge0:7474"))
        XCTAssertNil(HelperMessage.decodeEvent(""))
        XCTAssertNil(HelperMessage.decodeEvent("{\"jsonrpc\":\"2.0\",\"method\":\"whoKnows\"}"))
        XCTAssertNil(HelperMessage.decodeCommand("{\"method\":\"listening\",\"params\":{}}"))
        // Missing params must not break no-payload and defaultable methods.
        XCTAssertEqual(HelperMessage.decodeEvent("{\"method\":\"displayOnly\"}"), .displayOnly)
        XCTAssertNil(HelperMessage.decodeEvent("{\"method\":\"shutdown\"}"),
                     "a command method is not an event")
        XCTAssertEqual(HelperMessage.decodeCommand("{\"method\":\"shutdown\"}"), .shutdown)
    }

    // MARK: - Socket path

    func testStaleSocketFileIsClearedBeforeListen() throws {
        // A helper killed before cleanup leaves the socket file behind; bind(2)
        // would refuse to reuse the path forever. Fixture binds through a
        // local sockaddr builder since the T4 slim-down made the production
        // sockaddr helper private.
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) {
            strncpy($0.baseAddress!.assumingMemoryBound(to: CChar.self), socketPath, 103)
        }
        withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                XCTAssertEqual(Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size)), 0,
                               "fixture bind failed: errno \(errno)")
            }
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: socketPath))

        let server = makeServer()
        try server.start()
        defer { server.stop() }
        XCTAssertTrue(FileManager.default.fileExists(atPath: socketPath), "fresh socket bound on the same path")
    }

    func testSocketFilePermissionIs0600() throws {
        let server = makeServer()
        try server.start()
        defer { server.stop() }
        // lstat, not FileManager: attributesOfItem folds the S_IFSOCK type bits
        // into posixPermissions on some Foundation builds.
        var st = stat()
        XCTAssertEqual(lstat(socketPath, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600,
                       "the control socket must be private to the user")
    }

    // MARK: - End to end over a real socket

    func testServerPushesEventsAndReceivesCommands() throws {
        let server = makeServer()
        try server.start()
        defer { server.stop() }
        let commands = Sink<HelperCommand>()
        server.onCommand = { commands.append($0) }

        let client = makeClient()
        let events = Sink<HelperEvent>()
        client.onEvent = { events.append($0) }
        client.start()
        defer { client.stop() }

        XCTAssertTrue(waitUntil { client.isConnected }, "client did not connect")

        let outgoing: [HelperEvent] = [
            .listening(label: "bridge0 10.0.0.2", port: 7474, bindKind: "bridge"),
            .stats(fps: 60, mbps: 280, encLatMs: 8),
            .virtualDisplay(id: 2, logicalWidth: 3008, logicalHeight: 1692,
                            backingWidth: 6016, backingHeight: 3384, hiDPI: true),
        ]
        for event in outgoing {
            XCTAssertTrue(server.send(event), "send with a connected client must succeed")
        }
        XCTAssertTrue(waitUntil { events.all.count == outgoing.count })
        XCTAssertEqual(events.all, outgoing, "events must arrive in order, unmodified")

        XCTAssertTrue(client.send(.updateDisplay(width: 3008, height: 1692, quality: "pixel")))
        XCTAssertTrue(client.send(.updateAudio(enabled: false)))
        XCTAssertTrue(client.send(.updateClipboard(enabled: true)))
        XCTAssertTrue(client.send(.shutdown))
        XCTAssertTrue(waitUntil { commands.all.count == 4 })
        XCTAssertEqual(commands.all, [.updateDisplay(width: 3008, height: 1692, quality: "pixel"),
                                      .updateAudio(enabled: false),
                                      .updateClipboard(enabled: true),
                                      .shutdown])
        XCTAssertTrue(server.isClientConnected)
    }

    func testHalfPacketAndBurstOverRealSocketStayFramed() throws {
        let server = makeServer()
        try server.start()
        defer { server.stop() }
        let client = makeClient()
        let events = Sink<HelperEvent>()
        client.onEvent = { events.append($0) }
        client.start()
        defer { client.stop() }
        XCTAssertTrue(waitUntil { client.isConnected })

        // Half packet: one event split mid-line across two writes.
        let listening = HelperMessage.encode(.listening(label: "en7 192.0.2.20 (wired LAN)", port: 7474, bindKind: "wiredLAN"))!
        let mid = listening.index(listening.startIndex, offsetBy: listening.count / 2)
        XCTAssertTrue(server.sendRaw(listening[..<mid]))
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertTrue(events.all.isEmpty, "split line must not decode before its newline lands")

        // Burst: the rest of the split line plus two complete lines in one write.
        let stats = HelperMessage.encode(.stats(fps: 45, mbps: 190, encLatMs: 11))!
        let ended = HelperMessage.encode(.sessionEnded)!
        XCTAssertTrue(server.sendRaw(listening[mid...] + stats + ended))
        XCTAssertTrue(waitUntil { events.all.count == 3 })
        XCTAssertEqual(events.all, [.listening(label: "en7 192.0.2.20 (wired LAN)", port: 7474, bindKind: "wiredLAN"),
                                    .stats(fps: 45, mbps: 190, encLatMs: 11),
                                    .sessionEnded])
    }

    func testServerSeesCoalescedAndSplitCommandLines() throws {
        let server = makeServer()
        try server.start()
        defer { server.stop() }
        let commands = Sink<HelperCommand>()
        server.onCommand = { commands.append($0) }
        let client = makeClient()
        client.start()
        defer { client.stop() }
        XCTAssertTrue(waitUntil { client.isConnected })

        // Burst: two command lines in a single write (coalesced packets).
        let audio = HelperMessage.encode(.updateAudio(enabled: true))!
        let clipboard = HelperMessage.encode(.updateClipboard(enabled: false))!
        XCTAssertTrue(client.sendRaw(audio + clipboard))
        XCTAssertTrue(waitUntil { commands.all.count == 2 })
        XCTAssertEqual(commands.all, [.updateAudio(enabled: true), .updateClipboard(enabled: false)])

        // Half packet on the command direction: one shutdown line in two writes.
        let shutdown = HelperMessage.encode(.shutdown)!
        let mid = shutdown.index(shutdown.startIndex, offsetBy: 5)
        XCTAssertTrue(client.sendRaw(shutdown[..<mid]))
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertEqual(commands.all.count, 2, "incomplete line must not decode")
        XCTAssertTrue(client.sendRaw(shutdown[mid...]))
        XCTAssertTrue(waitUntil { commands.all.count == 3 })
        XCTAssertEqual(commands.all.last, .shutdown)
    }

    func testClientReconnectsAfterHelperRestart() throws {
        let server1 = makeServer()
        try server1.start()
        let client = makeClient(reconnectDelay: 0.2)
        let events = Sink<HelperEvent>()
        let transitions = Sink<Bool>()
        client.onEvent = { events.append($0) }
        client.onConnectionChange = { transitions.append($0) }
        client.start()
        defer { client.stop() }
        XCTAssertTrue(waitUntil { client.isConnected })

        // Helper goes away the way restartHelper does: process exit, socket gone.
        server1.stop()
        XCTAssertTrue(waitUntil { !client.isConnected }, "client must notice the disconnect")
        XCTAssertFalse(client.send(.shutdown), "commands fail while disconnected")

        // A replacement helper binds the same path; the client must find it on
        // its own, with no app-side restart.
        let server2 = makeServer()
        try server2.start()
        defer { server2.stop() }
        XCTAssertTrue(waitUntil(10) { client.isConnected }, "client did not reconnect")
        // 客户端在 connect() 返回时就置 isConnected，而服务端 acceptLoop 还要
        // 稍后才把新 fd 登记进 clientFD；这中间的 send 会合法地返回 false
        // （服务端事件不缓冲早到者）。等 helper 侧确实接住了新连接再发事件，
        // 否则 CI 慢调度下会偶发漏掉这一拍。
        XCTAssertTrue(waitUntil { server2.isClientConnected },
                      "helper must accept the reconnected client before events flow")
        XCTAssertTrue(server2.send(.clientConnected))
        XCTAssertTrue(waitUntil { events.all == [.clientConnected] },
                      "events must flow again after reconnect")
        XCTAssertEqual(transitions.all, [true, false, true],
                       "exactly one disconnect/reconnect transition pair")
    }

    func testSendWithoutConnectionFailsGracefully() {
        let client = makeClient()
        XCTAssertFalse(client.isConnected)
        XCTAssertFalse(client.send(.shutdown), "send before start() must report failure")
        XCTAssertFalse(client.send(.updateAudio(enabled: true)))
        client.start()
        defer { client.stop() }
        // No server on the path: still not connected, sends keep failing.
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertFalse(client.isConnected)
        XCTAssertFalse(client.send(.shutdown))
    }

    func testServerSendBeforeAnyClientIsGraceful() throws {
        let server = makeServer()
        try server.start()
        defer { server.stop() }
        XCTAssertFalse(server.isClientConnected)
        XCTAssertFalse(server.send(.listening(label: "x", port: 1, bindKind: "bridge")),
                       "no client yet: dropped, not crashed")
        XCTAssertFalse(server.sendRaw(Data("x\n".utf8)),
                       "raw writes fail the same way while no client is connected")
    }
}
