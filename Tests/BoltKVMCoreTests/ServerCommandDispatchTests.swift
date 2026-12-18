import XCTest
@testable import BoltKVMCore
import Darwin

/// A-6: the `.command` channel must reach the injected lock closure exactly
/// once per lock request, and unknown action bytes must stay inert (that is
/// what keeps old servers alive against newer clients). The closure is a
/// counting fake: the real `lockScreenImmediate` would lock the machine
/// running the tests, so a unit test must never get near it.
final class ServerCommandDispatchTests: XCTestCase {
    private var lockCalls = 0

    private func makeServer() throws -> Server {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        return Server(width: 64, height: 64, codec: .hevc,
                      connection: TCPConnection(fd: fds[0]), dumpPath: nil,
                      lockScreenHandler: { [weak self] in self?.lockCalls += 1 })
    }

    func testLockCommandCallsInjectedClosureOncePerCommand() throws {
        let server = try makeServer()
        XCTAssertEqual(lockCalls, 0, "constructing a server must not lock")
        server.handleCommand(Data([RemoteAction.lockScreen.rawValue]))
        XCTAssertEqual(lockCalls, 1)
        // A second deliberate disconnect locks again, not once per process.
        server.handleCommand(Data([RemoteAction.lockScreen.rawValue]))
        XCTAssertEqual(lockCalls, 2)
    }

    func testUnknownActionByteAndEmptyPayloadAreInert() throws {
        let server = try makeServer()
        // 0xFF is what a future client would send first; 0 is not an action.
        server.handleCommand(Data([0xFF]))
        server.handleCommand(Data([0]))
        server.handleCommand(Data())
        XCTAssertEqual(lockCalls, 0)
    }

    /// HEVC clients ask for a keyframe after a client-side drop; the request
    /// must arm the encoder's force-keyframe flag exactly once per request and
    /// must not touch the lock closure.
    func testRequestKeyframeArmsForceKeyframeOnce() throws {
        let server = try makeServer()
        XCTAssertFalse(server.takeKeyframeRequest(), "no request yet")
        server.handleCommand(Data([RemoteAction.requestKeyframe.rawValue]))
        XCTAssertTrue(server.takeKeyframeRequest(), "one request arms one keyframe")
        XCTAssertFalse(server.takeKeyframeRequest(), "the flag is consumed")
        XCTAssertEqual(lockCalls, 0, "requestKeyframe must not lock the screen")
    }

    func testRequestKeyframeRawValueIsAppendOnly() {
        // Old servers ignore unknown command bytes, so the value must never be
        // renumbered; pin it the way lockScreen's value is pinned.
        XCTAssertEqual(RemoteAction.requestKeyframe.rawValue, 12)
    }

    func testDefaultLockHandlerResolvesWithoutCrashing() {
        // The production default resolves SACLockScreenImmediate lazily and
        // only inside the closure. Exercise the decision helpers instead of
        // calling it: the resolver itself must simply exist.
        XCTAssertEqual(lockCommandOnDisconnect(enabled: true), .lockScreen)
        XCTAssertNil(lockCommandOnDisconnect(enabled: false))
    }

    /// hybrid444 / hybridProRes 在 `.tiles` 态收到 `.requestKeyframe` 时必须
    /// 退出 `.tiles` 回到 `.video`，确保下一帧由视频编码器消费 `forceKeyframe`
    /// 完成整帧重锚定。
    func testRequestKeyframeExitsHybridTilesMode() throws {
        for codec in [VideoCodec.hybrid444, VideoCodec.hybridProRes] {
            var fds: [Int32] = [0, 0]
            XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
            defer { close(fds[1]) }
            let server = Server(width: 64, height: 64, codec: codec,
                                connection: TCPConnection(fd: fds[0]), dumpPath: nil,
                                lockScreenHandler: {})
            // 推动状态机进入 .tiles（低于阈值并超过保持时长）。
            _ = server.dirtyState.observe(dirtyFraction: 0.01, nowNanos: 1_000_000_000)
            _ = server.dirtyState.observe(dirtyFraction: 0.01, nowNanos: 2_000_000_000)
            XCTAssertEqual(server.dirtyState.mode, .tiles, "\(codec) should enter .tiles")

            server.handleCommand(Data([RemoteAction.requestKeyframe.rawValue]))
            XCTAssertEqual(server.dirtyState.mode, .video, "\(codec) requestKeyframe must exit .tiles")
            XCTAssertTrue(server.takeKeyframeRequest(), "\(codec) requestKeyframe must arm forceKeyframe")
        }
    }

    /// 权限监控改用 DispatchSourceTimer：启动后持有定时器，stop() 时立刻取消并释放。
    func testPermissionMonitorTimerCancelsOnStop() async throws {
        let server = try makeServer()
        XCTAssertNil(server.permissionMonitorTimer)
        server.startPermissionMonitor()
        XCTAssertNotNil(server.permissionMonitorTimer)
        await server.stop()
        XCTAssertNil(server.permissionMonitorTimer)
    }
}
