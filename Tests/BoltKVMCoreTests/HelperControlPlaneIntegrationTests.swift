import XCTest
@testable import BoltKVMCore
import Darwin

/// T6b: the helper half of the T6 control plane — a real `HelperControlServer`
/// + `HelperControlClient` pair over throwaway UDS paths, plus the pure
/// command → intent mappings the CLI's server mode installs. Everything here
/// runs under a dedicated /tmp subdirectory (short paths: `sun_path` holds
/// only 104 bytes, and `HelperSocketPath.ensureDirectory` tightens the parent
/// to 0700, which must never be /tmp itself).
///
/// Safety red line (docs/reports/2026-12-07-vd-modeswitch-panic.md): no test
/// below creates, destroys or mode-switches a display. Display-touching code
/// paths are only exercised through their pure decision pieces
/// (`HelperDisplayRequest` queueing with no display in the context at all),
/// so any accidental display operation would fail loudly instead of wedging
/// WindowServer.
final class HelperControlPlaneIntegrationTests: XCTestCase {
    // MARK: - Fixtures

    private var socketPath: String!

    override func setUpWithError() throws {
        try super.setUpWithError()
        // Dedicated parent dir so ensureDirectory's 0700 chmod lands on
        // something we own, never on /tmp.
        let dir = "/tmp/bkv-t6b-tests"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        socketPath = "\(dir)/\(UUID().uuidString.prefix(8)).sock"
    }

    override func tearDownWithError() throws {
        if let socketPath { unlink(socketPath) }
        try super.tearDownWithError()
    }

    /// Polls until `condition` holds or the timeout elapses (test-thread
    /// blocking is fine: the IPC workers deliver on their own threads).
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

    /// Tracks the maximum number of simultaneously in-flight sections.
    private final class MaxInFlight {
        private let lock = NSLock()
        private var current = 0
        private var maxSeen = 0
        func enter() {
            lock.lock()
            current += 1
            if current > maxSeen { maxSeen = current }
            lock.unlock()
        }
        func exit() {
            lock.lock()
            current -= 1
            lock.unlock()
        }
        var peak: Int {
            lock.lock(); defer { lock.unlock() }
            return maxSeen
        }
    }

    /// A bare UDS peer that reads and writes raw NDJSON bytes. The typed
    /// `HelperControlClient` deliberately filters unknown methods (acks) out
    /// of `onEvent`, so ack frames are verified byte-level through this peer
    /// instead — which is also exactly what an app older than T6b would see.
    private final class RawPeer {
        let fd: Int32
        private let lock = NSLock()
        private var buffer = Data()

        init?(path: String) {
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { return nil }
            guard let address = HelperIPCPosix.UNIXAddress(path: path) else {
                close(fd)
                return nil
            }
            var connected = false
            address.withSockAddr { sa, len in
                connected = Darwin.connect(fd, sa, len) == 0
            }
            guard connected else {
                close(fd)
                return nil
            }
            HelperIPCPosix.applySendTimeout(fd: fd)
            self.fd = fd
        }

        @discardableResult
        func send(_ data: Data) -> Bool {
            HelperIPCPosix.writeAll(fd: fd, data: data)
        }

        /// Drains whatever the helper has sent within a short poll window.
        func pump() {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&pfd, 1, 100) > 0, HelperIPCPosix.readable(pfd) else { return }
            var buf = [UInt8](repeating: 0, count: 65536)
            let n = read(fd, &buf, buf.count)
            guard n > 0 else { return }
            lock.lock()
            buffer.append(Data(buf[0..<n]))
            lock.unlock()
        }

        var received: Data {
            lock.lock(); defer { lock.unlock() }
            return buffer
        }

        func closeAll() { close(fd) }
    }

    private func waitUntilText(_ peer: RawPeer, contains needle: String,
                               timeout seconds: TimeInterval = 5) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            peer.pump()
            if String(data: peer.received, encoding: .utf8)?.contains(needle) == true { return true }
            Thread.sleep(forTimeInterval: 0.01)
        }
        peer.pump()
        return String(data: peer.received, encoding: .utf8)?.contains(needle) == true
    }

    /// A connected Server/Client pair over the fixture socket. The server side
    /// is never given command handlers that touch displays.
    private func makeConnectedPair() throws -> (HelperControlServer, HelperControlClient) {
        let server = HelperControlServer(path: socketPath)
        try server.start()
        let client = HelperControlClient(path: socketPath, reconnectDelay: 0.2)
        client.start()
        XCTAssertTrue(waitUntil { client.isConnected }, "client did not connect")
        return (server, client)
    }

    // MARK: - Pure mappings (command → intent, no I/O)

    func testCommandMappingsArePure() {
        // The App's quality strings (Prefs.serverQuality) onto the T1
        // captureSize quality; unknown strings decode as the default "pixel".
        XCTAssertEqual(CLI.displayQuality(from: "standard"), 0)
        XCTAssertEqual(CLI.displayQuality(from: "pixel"), 1)
        XCTAssertEqual(CLI.displayQuality(from: ""), 1, "tolerant decode: missing quality = pixel")
        XCTAssertEqual(CLI.displayQuality(from: "whatever"), 1)
        // The mapped qualities keep their T1 captureSize meanings.
        XCTAssertEqual(CLI.captureSize(logicalWidth: 3008, logicalHeight: 1692, quality: 0).width, 3008)
        XCTAssertEqual(CLI.captureSize(logicalWidth: 3008, logicalHeight: 1692, quality: 1).width, 6016)
        // BindTarget.Kind → the wire strings T6's decoder documents.
        XCTAssertEqual(CLI.bindKindName(.bridge), "bridge")
        XCTAssertEqual(CLI.bindKindName(.wiredLAN), "wiredLAN")
        XCTAssertEqual(CLI.bindKindName(.explicit), "explicit")
    }

    // MARK: - Ack frame (backward compatibility)

    func testAckFrameEncodesAndIsInvisibleToOldApps() throws {
        let data = HelperMessage.encodeAck(command: "updateAudio", applied: false,
                                           detail: "not supported at runtime")
        XCTAssertNotNil(data)
        XCTAssertEqual(data!.last, 0x0A, "NDJSON lines end with a newline")
        let line = String(data: data!.dropLast(), encoding: .utf8)!
        let obj = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
        XCTAssertEqual(obj?["jsonrpc"] as? String, "2.0")
        XCTAssertEqual(obj?["method"] as? String, "commandAck")
        let params = obj?["params"] as? [String: Any]
        XCTAssertEqual(params?["command"] as? String, "updateAudio")
        XCTAssertEqual(params?["applied"] as? Bool, false)
        XCTAssertEqual(params?["detail"] as? String, "not supported at runtime")
        // An app older than the ack frame must drop the line silently: an ack
        // is neither a known event nor a command.
        XCTAssertNil(HelperMessage.decodeEvent(line))
        XCTAssertNil(HelperMessage.decodeCommand(line))
    }

    // MARK: - End to end: events out, commands in (typed pair)

    func testHelperEventsAndAppCommandsRoundTripOverRealSocket() throws {
        let (server, client) = try makeConnectedPair()
        defer {
            client.stop()
            server.stop()
        }
        let commands = Sink<HelperCommand>()
        server.onCommand = { commands.append($0) }
        let events = Sink<HelperEvent>()
        client.onEvent = { events.append($0) }

        // The exact event set runServer emits, in emission order: bind, the
        // virtual display, connection lifecycle, the periodic stats beat, the
        // display-only/waiting state, and the permission warning.
        let outgoing: [HelperEvent] = [
            .listening(label: "bridge0 10.0.0.2", port: 7474, bindKind: "bridge"),
            .virtualDisplay(id: 2, logicalWidth: 3008, logicalHeight: 1692,
                            backingWidth: 6016, backingHeight: 3384, hiDPI: true),
            .clientConnected,
            .stats(fps: 59.9, mbps: 290.4, encLatMs: 8.5),
            .sessionEnded,
            .displayOnly,
            .permissionWarning(message: "input injection permission lost at runtime"),
        ]
        for event in outgoing {
            XCTAssertTrue(server.send(event), "send with a connected app must succeed")
        }
        XCTAssertTrue(waitUntil { events.all.count == outgoing.count })
        XCTAssertEqual(events.all, outgoing, "events must arrive in order, unmodified")

        // App → helper: every command line decodes to the same intent.
        let outgoingCommands: [HelperCommand] = [
            .updateDisplay(width: 2560, height: 1440, quality: "pixel"),
            .updateAudio(enabled: true),
            .updateClipboard(enabled: false),
            .shutdown,
        ]
        for command in outgoingCommands {
            XCTAssertTrue(client.send(command))
        }
        XCTAssertTrue(waitUntil { commands.all.count == outgoingCommands.count })
        XCTAssertEqual(commands.all, outgoingCommands)
        XCTAssertTrue(server.isClientConnected,
                      "commands must never take the control connection down by themselves")
    }

    // MARK: - Ack delivery and tolerant decode over a real socket (raw peer)

    func testAckFramesReachTheAppAndGarbageCommandsAreDropped() throws {
        // Server only: the control plane serves one app at a time, so this
        // test's peer must be the connected one (a second connection would
        // just sit in the backlog, which the typed-pair test above covers).
        let server = HelperControlServer(path: socketPath)
        try server.start()
        defer { server.stop() }
        // Record commands and answer exactly like CLI.handleControlCommand
        // does (that mapping is what T6b installs on the helper side): every
        // command gets an ack, "not supported" never closes the connection.
        let commands = Sink<HelperCommand>()
        server.onCommand = { command in
            commands.append(command)
            switch command {
            case .updateDisplay(let width, let height, _):
                server.sendAck(command: "updateDisplay", applied: true, detail: "\(width)x\(height)")
            case .updateAudio:
                server.sendAck(command: "updateAudio", applied: false,
                               detail: "not supported at runtime; applies on helper restart")
            case .updateClipboard:
                server.sendAck(command: "updateClipboard", applied: false,
                               detail: "not supported at runtime; applies on next session")
            case .shutdown:
                server.sendAck(command: "shutdown", applied: true, detail: "exiting")
            }
        }

        guard let peer = RawPeer(path: socketPath) else {
            return XCTFail("raw peer could not connect")
        }
        defer { peer.closeAll() }

        // A display request is answered (applied=true here: the helper stub
        // handler acks it) — proving request → response over one connection.
        XCTAssertTrue(peer.send(HelperMessage.encode(.updateDisplay(width: 1920, height: 1080, quality: "pixel"))!))
        XCTAssertTrue(waitUntilText(peer, contains: "\"commandAck\""), "no ack for updateDisplay")
        XCTAssertTrue(waitUntilText(peer, contains: "\"command\":\"updateDisplay\""))

        // Unknown methods and non-JSON lines are dropped without breaking the
        // stream: the next known commands are still answered on the same link.
        XCTAssertTrue(peer.send(Data("{\"jsonrpc\":\"2.0\",\"method\":\"whoKnows\",\"params\":{}}\n".utf8)))
        XCTAssertTrue(peer.send(HelperMessage.encode(.updateClipboard(enabled: true))!))
        XCTAssertTrue(waitUntilText(peer, contains: "\"command\":\"updateClipboard\""))
        XCTAssertTrue(peer.send(Data("not json at all\n".utf8)))
        XCTAssertTrue(peer.send(HelperMessage.encode(.updateAudio(enabled: true))!))
        XCTAssertTrue(waitUntilText(peer, contains: "\"command\":\"updateAudio\""))
        // The audio/clipboard acks carry the not-supported semantics.
        XCTAssertTrue(waitUntilText(peer, contains: "\"applied\":false"))

        // And the helper decoded exactly the three real commands — the
        // garbage never reached the intent mapping.
        XCTAssertEqual(commands.all, [.updateDisplay(width: 1920, height: 1080, quality: "pixel"),
                                      .updateClipboard(enabled: true),
                                      .updateAudio(enabled: true)])
    }

    // MARK: - Display request decisions without touching a display

    /// Red-line test (2026-12-07 panic): with hot switching off and a session
    /// alive, a display request is parked for the idle path. The context has
    /// NO virtual display at all, so any create/destroy/switch attempt would
    /// crash or fail loudly instead of silently passing.
    func testMidSessionDisplayRequestQueuesInsteadOfTouchingTheDisplay() async throws {
        let (server, client) = try makeConnectedPair()
        defer {
            client.stop()
            server.stop()
        }

        let pair = UnsafeMutablePointer<Int32>.allocate(capacity: 2)
        defer { pair.deallocate() }
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, pair), 0, "socketpair fixture failed")
        // TCPConnection closes its fd on deinit; only the far end is ours.
        defer { close(pair[1]) }
        let conn = TCPConnection(fd: pair[0])
        let session = Server(width: 64, height: 64, codec: .prores422, connection: conn,
                             dumpPath: nil, allowFallbackDisplay: false)
        defer { conn.close() }

        let ctx = HelperServerControlContext(hotSwitchEnabled: false)
        ctx.server = session  // and deliberately no ctx.virtualDisplay

        let request = HelperDisplayRequest(width: 2560, height: 1440, quality: 1)
        await CLI.applyDisplayRequest(request, ctx: ctx, control: server)
        XCTAssertEqual(ctx.pendingDisplay, request,
                       "a mid-session request without hot switching must be queued, not applied")
        XCTAssertNil(ctx.virtualDisplay, "no display may be created by the control plane")
    }

    /// Same red line on the idle path: without a builtin virtual display the
    /// request is refused with an ack — none may be conjured (external mode).
    func testIdleDisplayRequestWithoutVirtualDisplayIsRefusedGracefully() async throws {
        let ctx = HelperServerControlContext(hotSwitchEnabled: true)
        await CLI.applyDisplayRequest(HelperDisplayRequest(width: 1920, height: 1080, quality: 1),
                                      ctx: ctx, control: nil)
        XCTAssertNil(ctx.pendingDisplay)
        XCTAssertNil(ctx.virtualDisplay, "no display may be created by the control plane")
    }

    /// The serializer's gate with a stub apply: requests that land while one
    /// is running fold into a single slot and the newest wins, and an
    /// applyNow caller waits for the gate instead of racing it. This is the
    /// invariant that keeps two rebuilds of one display from interleaving.
    /// Exactly WHICH superseded request (if any) still runs is timing
    /// dependent, so only the invariants are asserted.
    func testDisplayRequestGateFoldsToNewestAndSerializes() async throws {
        let applied = Sink<HelperDisplayRequest>()
        let inFlight = MaxInFlight()
        let gate = HelperDisplayRequestSerializer { request in
            inFlight.enter()
            applied.append(request)
            try? await Task.sleep(nanoseconds: 50_000_000)  // hold the gate briefly
            inFlight.exit()
        }
        gate.submit(HelperDisplayRequest(width: 1, height: 1, quality: 0))
        gate.submit(HelperDisplayRequest(width: 2, height: 2, quality: 0))
        gate.submit(HelperDisplayRequest(width: 3, height: 3, quality: 0))
        gate.submit(HelperDisplayRequest(width: 4, height: 4, quality: 0))
        // Suspends until the folded slot has been applied — never concurrent
        // with the in-flight job.
        await gate.applyNow(HelperDisplayRequest(width: 5, height: 5, quality: 0))
        // Invariants, not exact order: applies never overlap (the gate is the
        // thing that keeps two rebuilds of one display from racing), the
        // applyNow request is what the gate settles on last, and everything
        // before it is one of the superseded submissions.
        XCTAssertLessThanOrEqual(inFlight.peak, 1, "applies must never overlap")
        XCTAssertEqual(applied.all.last, HelperDisplayRequest(width: 5, height: 5, quality: 0),
                       "applyNow must return only after its request settled")
        XCTAssertFalse(applied.all.isEmpty)
        for request in applied.all.dropLast() {
            XCTAssertLessThanOrEqual(request.width, 4, "only pre-fold submissions may run before applyNow's")
        }
    }

    // MARK: - Server stats hook (same point as the stats log line)

    func testStatsHookFiresAtTheReportLinePoint() {
        let pair = UnsafeMutablePointer<Int32>.allocate(capacity: 2)
        defer { pair.deallocate() }
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, pair), 0, "socketpair fixture failed")
        defer { close(pair[1]) }
        let conn = TCPConnection(fd: pair[0])
        let server = Server(width: 64, height: 64, codec: .prores422, connection: conn,
                            dumpPath: nil, allowFallbackDisplay: false)
        defer { conn.close() }

        let sink = Sink<(fps: Double, mbps: Double, encLatMs: Double)>()
        server.onStats = { sink.append(($0, $1, $2)) }
        server.reportLine()
        XCTAssertEqual(sink.all.count, 1, "reportLine must fire the stats hook exactly once")
        XCTAssertEqual(sink.all.first?.fps ?? -1, 0, accuracy: 0.001,
                       "a fresh instance reports zero fps, like its log line")
        XCTAssertEqual(sink.all.first?.encLatMs ?? -1, 0, accuracy: 0.001)
    }
}
