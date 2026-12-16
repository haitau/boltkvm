import XCTest
@testable import BoltKVMCore
import Darwin

/// The shared client loop: packet dispatch, counters, and how it ends. These
/// tests run it over a socketpair so they need no network and no display.
final class SessionPumpTests: XCTestCase {
    private func writeAll(_ fd: Int32, _ data: Data) {
        data.withUnsafeBytes { raw in
            var off = 0
            guard let base = raw.baseAddress else { return }
            while off < raw.count {
                let n = Darwin.send(fd, base.advanced(by: off), raw.count - off, 0)
                if n <= 0 { return }
                off += n
            }
        }
    }

    private func makePair() -> (TCPConnection, Int32) {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        return (TCPConnection(fd: fds[0]), fds[1])
    }

    /// HEVC client drops ask the server for an IDR; ProRes drops must not.
    /// The decision is rate-limited so a congested stream cannot flood the link.
    func testKeyframeRequestPolicyGatesAndLimits() {
        var policy = KeyframeRequestPolicy()
        XCTAssertFalse(policy.shouldRequest(now: 1_000, needsKeyframes: false),
                       "ProRes frames are independent; a drop never requests a keyframe")
        XCTAssertTrue(policy.shouldRequest(now: 1_000, needsKeyframes: true))
        XCTAssertFalse(policy.shouldRequest(now: 1_000 + 299_999_999, needsKeyframes: true),
                       "within the interval the request is suppressed")
        XCTAssertTrue(policy.shouldRequest(now: 1_000 + 300_000_000, needsKeyframes: true),
                      "after the interval a fresh request goes out")
    }

    /// The hook must not transmit before the handshake: a plaintext command
    /// would be rejected by the peer and tear down the session.
    func testKeyframeRequestHookStaysSilentWithoutSessionCipher() throws {
        let (conn, peer) = makePair()
        let decoder = VideoDecoder()
        _ = SessionPump(transport: LegacyTCPTransport(conn), decoder: decoder)
        decoder.onRequestKeyframe?()
        var byte: UInt8 = 0
        XCTAssertEqual(recv(peer, &byte, 1, MSG_DONTWAIT), -1,
                       "nothing may be sent before the session ciphers exist")
        close(peer)
    }

    func testCountsFramesAndCallsAudioUntilPeerCloses() throws {
        let (conn, peer) = makePair()
        let pump = SessionPump(transport: LegacyTCPTransport(conn), decoder: VideoDecoder())
        var audioPackets = 0
        pump.onAudio = { _ in audioPackets += 1 }
        for i in 0..<3 {
            writeAll(peer, packet(type: .frame, flags: 0, ptsMicros: Int64(i),
                                  payload: Data([UInt8(i)])))
        }
        writeAll(peer, packet(type: .audio, ptsMicros: 0, payload: Data([1, 2, 3])))
        close(peer)

        XCTAssertThrowsError(try pump.run())
        XCTAssertEqual(pump.frames, 3)
        XCTAssertEqual(pump.packets, 4)
        XCTAssertEqual(audioPackets, 1)
        XCTAssertEqual(pump.lastType, .audio)
    }

    /// tileFrame/rawTileFrame 多分片共享同一 ptsMicros：有效展示更新按 pts
    /// 去重（Window.fps 反映实际画面更新而不是分片数），frames 仍只计 .frame。
    func testTileUpdatesCountOncePerFrameForWindowFPS() throws {
        let (conn, peer) = makePair()
        let dec = VideoDecoder()
        let pump = SessionPump(transport: LegacyTCPTransport(conn), decoder: dec)
        nonisolated(unsafe) var lastWindow: SessionPump.Window?
        pump.onWindow = { lastWindow = $0 }
        // 未 configure 时 tile/rawTile 会被 decoder 静默丢弃，但泵的窗计数
        // 仍应按 pts 去重（统计口径与 decoder 门禁无关）。
        // 两片同一 pts + 一片新 pts 的 tileFrame，再两片同 pts 的 rawTileFrame，
        // 最后 1 帧 frame（未 configure 的 decoder 忽略载荷但 frames 计数）。
        writeAll(peer, packet(type: .tileFrame, flags: 0, ptsMicros: 100, payload: Data([1])))
        writeAll(peer, packet(type: .tileFrame, flags: 0, ptsMicros: 100, payload: Data([2])))
        writeAll(peer, packet(type: .tileFrame, flags: 0, ptsMicros: 200, payload: Data([3])))
        writeAll(peer, packet(type: .rawTileFrame, flags: 0, ptsMicros: 300, payload: Data([4])))
        writeAll(peer, packet(type: .rawTileFrame, flags: 0, ptsMicros: 300, payload: Data([5])))
        writeAll(peer, packet(type: .frame, flags: 0, ptsMicros: 400, payload: Data()))
        // 生产循环只在收到包后检查 1 s 窗口边界：用后台心跳持续喂包直到
        // 窗口触发，再对端关闭让 run() 收场。
        DispatchQueue.global().async {
            let beat = packet(type: .heartbeat, flags: 0, ptsMicros: 0, payload: Data())
            for _ in 0..<15 {
                Thread.sleep(forTimeInterval: 0.1)
                beat.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    _ = Darwin.send(peer, base, raw.count, 0)
                }
            }
            close(peer)
        }
        XCTAssertThrowsError(try pump.run())

        XCTAssertEqual(pump.frames, 1, "frames 仍只计 .frame")
        XCTAssertGreaterThanOrEqual(pump.packets, 6)
        let window = try XCTUnwrap(lastWindow, "1 s 窗口必须触发 onWindow")
        XCTAssertEqual(window.frames, 1)
        XCTAssertEqual(window.updates, 4, "100/200/300 三次去重展示更新 + 1 帧 frame")
        XCTAssertGreaterThanOrEqual(window.packets, 6)
        XCTAssertGreaterThan(window.fps, 0, "tile 更新必须反映到 fps")
    }

    func testChallengeAndAuthOkCallbacksFire() throws {
        let (conn, peer) = makePair()
        let pump = SessionPump(transport: LegacyTCPTransport(conn), decoder: VideoDecoder())
        var nonce: Data?
        var clock: Int64?
        pump.onChallenge = { nonce = $0 }
        pump.onAuthOk = { _, payload in clock = payload.readInt64BE(payload.startIndex + 1) }
        writeAll(peer, packet(type: .authChallenge, flags: 0, ptsMicros: 0,
                              payload: Data(repeating: 7, count: 32)))
        var ok = Data([1])
        ok.appendInt64BE(123_456_789)
        ok.append(FLAG_SUPPORTS_KEY_EXCHANGE)
        writeAll(peer, packet(type: .authOk, flags: 0, ptsMicros: 0, payload: ok))
        close(peer)

        XCTAssertThrowsError(try pump.run())
        XCTAssertEqual(nonce?.count, 32)
        XCTAssertEqual(clock, 123_456_789)
    }

    /// Server → client operational notices (`.notice`, UTF-8) reach the client
    /// as text. The 2026-11-02 mini incident: the injection permission was
    /// lost at runtime and the only trace was a stderr line nobody reads.
    func testNoticePacketDeliversUTF8Text() throws {
        let (conn, peer) = makePair()
        let pump = SessionPump(transport: LegacyTCPTransport(conn), decoder: VideoDecoder())
        var notice: String?
        pump.onNotice = { notice = $0 }
        let text = "被控端输入注入权限失效 (input injection disabled)"
        writeAll(peer, packet(type: .notice, flags: 0, ptsMicros: 0, payload: Data(text.utf8)))
        close(peer)

        XCTAssertThrowsError(try pump.run())
        XCTAssertEqual(notice, text)
    }

    /// Production clients opt into the gate: a plaintext format/frame before
    /// authOk (a rogue server that skipped the PSK handshake) must be rejected
    /// rather than rendered or forwarded.
    func testProductionPumpRejectsFrameBeforeAuthentication() throws {
        let (conn, peer) = makePair()
        let pump = SessionPump(transport: LegacyTCPTransport(conn), decoder: VideoDecoder())
        pump.requireAuthenticatedTransport = true
        writeAll(peer, packet(type: .frame, flags: 0, ptsMicros: 0,
                              payload: Data([0, 1, 2])))
        close(peer)
        XCTAssertThrowsError(try pump.run()) { error in
            XCTAssertEqual((error as? POSIXError)?.code, .EPROTO)
        }
        XCTAssertEqual(pump.frames, 0)
    }

    func testDeadlineStopsBeforeReading() throws {
        let (conn, peer) = makePair()
        let pump = SessionPump(transport: LegacyTCPTransport(conn), decoder: VideoDecoder())
        writeAll(peer, packet(type: .heartbeat, flags: 0, ptsMicros: 0, payload: Data()))
        XCTAssertNoThrow(try pump.run(deadline: .now()))
        XCTAssertEqual(pump.packets, 0)
        close(peer)
    }

    /// A callback that throws (auth response send failure) must end the loop
    /// instead of being swallowed.
    func testThrowingCallbackPropagates() throws {
        let (conn, peer) = makePair()
        let pump = SessionPump(transport: LegacyTCPTransport(conn), decoder: VideoDecoder())
        pump.onChallenge = { _ in throw POSIXError(.EIO) }
        writeAll(peer, packet(type: .authChallenge, flags: 0, ptsMicros: 0,
                              payload: Data(repeating: 1, count: 32)))
        close(peer)
        XCTAssertThrowsError(try pump.run()) { error in
            XCTAssertEqual((error as? POSIXError)?.code, .EIO)
        }
        XCTAssertEqual(pump.lastType, .authChallenge)
    }
}
