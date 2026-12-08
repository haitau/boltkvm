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
