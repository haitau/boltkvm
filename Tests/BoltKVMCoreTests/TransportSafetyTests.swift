import XCTest
@testable import BoltKVMCore
import CryptoKit
import Darwin

/// Wire-level guarantees that are easy to break and expensive to notice in the
/// field: nonce order under concurrent senders, "encrypted means encrypted",
/// the payload cap, and idempotent close.
final class TransportSafetyTests: XCTestCase {
    private func makePair() -> (TCPConnection, TCPConnection) {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        return (TCPConnection(fd: fds[0]), TCPConnection(fd: fds[1]))
    }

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

    /// R-4 dual acceptance: one server instance must accept a 0.17+ client
    /// (MAC over the 32-byte nonce with the challenge-salt key), a pre-0.17
    /// client (MAC over the whole 48-byte payload with the legacy key), and
    /// still reject a wrong password. Each case runs a full
    /// `authenticateServer` handshake over a socketpair. The key file is
    /// isolated to a temp HOME: `ensureSalt` reads the deployment's key file.
    func testAuthenticateServerAcceptsSaltedLegacyAndRejectsWrong() throws {
        let savedHome = ProcessInfo.processInfo.environment["HOME"]
        let tempHome = NSTemporaryDirectory() + "boltkvm-auth-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: tempHome, withIntermediateDirectories: true)
        setenv("HOME", tempHome, 1)
        unsetenv("BOLTKVM_KEY")
        defer {
            if let savedHome { setenv("HOME", savedHome, 1) }
            try? FileManager.default.removeItem(atPath: tempHome)
        }
        let password = "k7m3p9qx"
        let deploymentSalt = Data(1...16)
        try (password + "\n" + PSK.hex(deploymentSalt) + "\n")
            .write(toFile: PSK.defaultPath, atomically: true, encoding: .utf8)
        // T2 Change 2 made the legacy fixed-salt path opt-in: by default a
        // deployment with a per-deployment salt refuses the pre-0.17 MAC. This
        // case still pins the compatibility matrix, so it runs under the same
        // opt-in an operator would use ($BOLTKVM_ALLOW_LEGACY_SALT=1); the
        // default-deny behaviour itself is pinned wire-level in KeygenTests.
        setenv("BOLTKVM_ALLOW_LEGACY_SALT", "1", 1)
        defer { unsetenv("BOLTKVM_ALLOW_LEGACY_SALT") }
        let legacySalt = Data("boltkvm-psk-v1".utf8)
        let saltedKey = try XCTUnwrap(PSK.stretch(password, salt: Data(1...16)))
        let legacyKey = try XCTUnwrap(PSK.stretch(password))

        func runHandshake(macFor: (Data, Data?) -> Data) throws -> Bool {
            let (serverConn, peer) = makePair()
            var thrown: Error?
            var ok = false
            let sem = DispatchSemaphore(value: 0)
            // authenticateServer blocks until it sees the MAC, so it must run
            // on its own thread while the test thread plays the client.
            DispatchQueue.global().async {
                do {
                    _ = try authenticateServer(conn: serverConn, secret: password, timeoutSeconds: 3)
                    ok = true
                } catch { thrown = error }
                sem.signal()
            }
            // Read the challenge frame from the server side.
            let (_, challengePayload) = try peer.recvFrame()
            let parsed = try XCTUnwrap(parseAuthChallenge(challengePayload))
            // A 0.17+ client MACs the 32-byte nonce with the salted key; a
            // pre-0.17 client MACs the entire payload with the legacy key.
            let macInput = parsed.salt != nil ? parsed.nonce : challengePayload
            let mac = macFor(macInput, parsed.salt)
            try peer.send(packet(type: .authResponse, ptsMicros: 0, payload: mac))
            _ = sem.wait(timeout: .now() + 10)
            peer.close()
            serverConn.close()
            if let thrown {
                if let e = thrown as? POSIXError, e.code == .EACCES { return false }
                throw thrown
            }
            return ok
        }

        // 0.17+ client: key derived from the challenge salt, MAC over the nonce.
        XCTAssertTrue(try runHandshake { macInput, salt in
            authMAC(key: salt != nil ? saltedKey : legacyKey, nonce: macInput)
        })
        // Pre-0.17 client: legacy key, MAC over the entire payload.
        XCTAssertTrue(try runHandshake { macInput, salt in
            authMAC(key: salt != nil ? legacyKey : legacyKey, nonce: macInput)
        })
        // Wrong password: neither candidate matches.
        let wrongSalted = try XCTUnwrap(PSK.stretch("k7m3p9qy", salt: Data(1...16)))
        let wrongLegacy = try XCTUnwrap(PSK.stretch("k7m3p9qy"))
        XCTAssertFalse(try runHandshake { macInput, salt in
            authMAC(key: salt != nil ? wrongSalted : wrongLegacy, nonce: macInput)
        })
    }

    /// Frames are sealed and written under one lock, so the peer must be able to
    /// decrypt every frame in the order it was numbered — no matter how many
    /// threads call `send`.
    func testConcurrentSendersKeepNonceOrder() throws {
        let (sender, receiver) = makePair()
        let key = SymmetricKey(size: .bits256)
        sender.setSessionCiphers(send: SessionCipher(key: key), recv: nil)
        receiver.setSessionCiphers(send: nil, recv: SessionCipher(key: key))

        let threads = 6
        let perThread = 50
        let total = threads * perThread
        let bodySize = 4

        let finished = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var payloads = Set<Data>()
        nonisolated(unsafe) var readError: Error?

        DispatchQueue.global().async {
            for _ in 0..<total {
                do {
                    let (head, body) = try receiver.recvFrame()
                    if head.type != .input || body.count != bodySize {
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
                var body = Data(count: bodySize)
                body[0] = UInt8(n >> 24)
                body[1] = UInt8((n >> 16) & 0xff)
                body[2] = UInt8((n >> 8) & 0xff)
                body[3] = UInt8(n & 0xff)
                try? sender.send(packet(type: .input, flags: 0, ptsMicros: 0, payload: body))
            }
        }

        XCTAssertEqual(finished.wait(timeout: .now() + 30), .success,
                       "reader timed out; concurrent sends deadlocked or reordered")
        XCTAssertNil(readError, "reader failed: \(String(describing: readError))")
        XCTAssertEqual(payloads.count, total, "duplicate payloads: a nonce was reused")
        sender.close()
        receiver.close()
    }

    /// After the ciphers are installed, a plaintext frame is a protocol error:
    /// otherwise the flag byte (which is not MACed) decides whether a frame is
    /// authenticated, and anyone on the link can inject input or video.
    func testPlaintextFrameIsRejectedOnceEncrypted() throws {
        let (sender, receiver) = makePair()
        let key = SymmetricKey(size: .bits256)
        receiver.setSessionCiphers(send: nil, recv: SessionCipher(key: key))

        writeAll(sender.fd, packet(type: .input, flags: 0, ptsMicros: 0,
                                   payload: Data([5, 1, 0, 0])))
        XCTAssertThrowsError(try receiver.recvFrame()) { error in
            XCTAssertEqual((error as? POSIXError)?.code, .EPROTO)
        }
        sender.close()
        receiver.close()
    }

    /// A 20-byte header claiming a huge body must fail before the allocation.
    func testOversizedPayloadIsRejected() throws {
        let (sender, receiver) = makePair()
        let header = PacketHeader(type: .frame, flags: 0, ptsMicros: 0,
                                  payloadLength: 0xFFFF_FFFF).encode()
        XCTAssertEqual(header.count, HEADER_SIZE)
        writeAll(sender.fd, header)
        XCTAssertThrowsError(try receiver.recvFrame()) { error in
            XCTAssertEqual((error as? POSIXError)?.code, .EBADMSG)
        }
        sender.close()
        receiver.close()
    }

    /// A packet type this build does not know must be skipped, not treated as a
    /// protocol error: that is what lets a new peer add packet types without
    /// killing an older session.
    func testUnknownPacketTypeIsSkipped() throws {
        let (conn, peer) = makePair()
        let pump = SessionPump(transport: LegacyTCPTransport(conn), decoder: VideoDecoder())
        var raw = Data()
        raw.appendUInt32BE(BKVM_MAGIC)
        raw.append(BKVM_VERSION)
        raw.append(200)          // unknown type
        raw.append(0)            // flags
        raw.append(0)
        raw.appendUInt32BE(3)    // payload length
        raw.appendInt64BE(0)
        raw.append(contentsOf: [1, 2, 3])
        writeAll(peer.fd, raw)
        peer.close()

        XCTAssertThrowsError(try pump.run())  // EOF ends the loop
        XCTAssertEqual(pump.packets, 1)
        XCTAssertEqual(pump.lastType, .unknown)
        conn.close()
    }

    /// The input payload layout is a wire format: offsets, endianness and the
    /// 48-byte size are shared with the server's injector. Round-trip plus a
    /// byte-level check so a field reorder cannot slip through.
    func testInputEventLayoutRoundTrips() throws {
        let ev = InputEvent(type: .rightMouseDown, keyCode: 0x1234, flags: 0x100000,
                            x: 0.25, y: 0.75, button: 1,
                            scrollX: 2.5, scrollY: -3.5, phase: 2, momentum: 1, isRepeat: true,
                            clickCount: 2)
        let d = ev.encode()
        XCTAssertEqual(d.count, 48)
        XCTAssertEqual(d[0], InputEventType.rightMouseDown.rawValue)
        XCTAssertEqual(d[1], 0x12)  // big-endian UInt16 keyCode
        XCTAssertEqual(d[2], 0x34)
        // big-endian UInt64 flags: 0x100000 = 1 << 20 -> the 0x10 lands at byte 8
        XCTAssertEqual(Array(d[3..<8]), [0, 0, 0, 0, 0])
        XCTAssertEqual(d[8], 0x10)
        XCTAssertEqual(d[27], 1)    // button
        XCTAssertEqual(d[44], 2)    // phase
        XCTAssertEqual(d[45], 1)    // momentum
        XCTAssertEqual(d[46], 1)    // isRepeat
        XCTAssertEqual(d[47], 2)    // clickCount (was padding)
        let back = try XCTUnwrap(InputEvent.decode(d))
        XCTAssertEqual(back.type, ev.type)
        XCTAssertEqual(back.keyCode, ev.keyCode)
        XCTAssertEqual(back.flags, ev.flags)
        XCTAssertEqual(back.x, ev.x)
        XCTAssertEqual(back.y, ev.y)
        XCTAssertEqual(back.button, ev.button)
        XCTAssertEqual(back.scrollX, ev.scrollX)
        XCTAssertEqual(back.scrollY, ev.scrollY)
        XCTAssertEqual(back.phase, ev.phase)
        XCTAssertEqual(back.momentum, ev.momentum)
        XCTAssertEqual(back.isRepeat, ev.isRepeat)
        XCTAssertEqual(back.clickCount, 2)
        // A pre-click-count client sends 0 in the old pad byte; it must read as
        // a single click so old builds keep working.
        var legacy = d
        legacy[47] = 0
        XCTAssertEqual(InputEvent.decode(legacy)?.clickCount, 1)
        XCTAssertNil(InputEvent.decode(d.prefix(47)))
    }

    func testCloseIsIdempotent() {
        let (conn, peer) = makePair()
        conn.close()
        conn.close()
        peer.close()
    }

    // MARK: - T4: fd-reuse-safe close + split-input frame send

    /// T4: hammers close() against in-flight I/O. Every round builds a fresh
    /// socketpair whose frames are tagged with the round number; several
    /// senders write continuously (so at close time some are blocked or
    /// mid-syscall inside `send`, through both the legacy and the new split
    /// send path), a reader drains and validates every frame, and a poller
    /// sits in `waitReadable`. With the old close(), the descriptor was closed
    /// underneath them, and once the next round reused the same fd numbers a
    /// stray write landed on the new pair — visible here as a corrupted frame
    /// (EBADMSG) or a foreign round tag. With the T4 close(), every syscall
    /// runs on a descriptor that is still valid (EPIPE/ECONNRESET afterwards;
    /// EBADF only via the guarded entry check), and the reader only ever sees
    /// frames of its own round. Which of the two fd numbers is "hot" is
    /// alternated per round so both reuse directions are exercised (a stale
    /// write into the reading half's buffer is visible, one into the writing
    /// half's receive buffer is not).
    func testConcurrentCloseDoesNotMisrouteFDWrites() throws {
        let rounds = 200
        let sendersPerRound = 3
        let maxSendsPerSender: UInt32 = 2000
        nonisolated(unsafe) var corruptRounds = 0
        nonisolated(unsafe) var hungRounds = 0

        for round in 0..<rounds {
            let pair = makePair()
            let hot = round % 2 == 0 ? pair.0 : pair.1
            let cold = round % 2 == 0 ? pair.1 : pair.0
            nonisolated(unsafe) var corrupt = false
            let sendersDone = DispatchSemaphore(value: 0)
            let readerDone = DispatchSemaphore(value: 0)
            let pollerDone = DispatchSemaphore(value: 0)

            // Reader: validate every complete frame carries this round's tag;
            // the EOF (ECONNRESET) that the shutdown produces ends the loop.
            DispatchQueue.global().async {
                do {
                    while true {
                        let (head, body) = try cold.recvFrame()
                        let tag = (UInt32(body[0]) << 16) | (UInt32(body[1]) << 8) | UInt32(body[2])
                        if head.type != .input || body.count != 8 || tag != UInt32(round) {
                            corrupt = true
                            break
                        }
                    }
                } catch {
                    // ECONNRESET = the shutdown woke us (normal end). A bad
                    // magic/length means bytes from a foreign descriptor
                    // desynced the stream — that is the mis-route we hunt.
                    if (error as? POSIXError)?.code == .EBADMSG { corrupt = true }
                }
                readerDone.signal()
            }

            // Senders: write until an error (EPIPE/ECONNRESET/EBADF after
            // close) or the cap, so they are inside send() when close fires.
            for s in 0..<sendersPerRound {
                DispatchQueue.global().async {
                    var seq: UInt32 = 0
                    while seq < maxSendsPerSender {
                        var body = Data([UInt8((round >> 16) & 0xff), UInt8((round >> 8) & 0xff),
                                         UInt8(round & 0xff), UInt8(seq & 0xff)])
                        body.append(contentsOf: [UInt8(s), 0x55, 0xAA, 0x21])   // 8-byte payload
                        let head = PacketHeader(type: .input, flags: 0, ptsMicros: 0,
                                                payloadLength: UInt32(body.count))
                        do {
                            // Alternate the legacy and the T4 split-input path
                            // so both are exercised under the close race.
                            if seq % 2 == 0 {
                                try hot.send(packet(type: .input, flags: 0, ptsMicros: 0, payload: body))
                            } else {
                                try hot.send(header: head, payload: body)
                            }
                        } catch {
                            break
                        }
                        seq += 1
                    }
                    sendersDone.signal()
                }
            }

            // Poller: must be woken by the shutdown, not wait out the timeout.
            DispatchQueue.global().async {
                _ = hot.waitReadable(seconds: 5)
                pollerDone.signal()
            }

            // Vary the lead time so close lands in different interleavings;
            // the pair's buffer fills fast, so blocked senders are the norm.
            usleep(useconds_t(100 + (round % 25) * 120))
            hot.close()

            // Every thread must finish promptly: a close() that fails to wake
            // blocked I/O shows up here as a timeout instead of a crash.
            let sOK = sendersDone.wait(timeout: .now() + 10) == .success
            let rOK = readerDone.wait(timeout: .now() + 10) == .success
            let pOK = pollerDone.wait(timeout: .now() + 10) == .success
            if !(sOK && rOK && pOK) { hungRounds += 1 }
            if corrupt { corruptRounds += 1 }
            // Odd rounds skip the explicit closes for one/both ends so the
            // deinit backstop runs instead; both paths must behave.
            cold.close()
            if round % 2 == 0 { hot.close() }
        }

        XCTAssertEqual(hungRounds, 0, "rounds where close() failed to wake blocked I/O")
        XCTAssertEqual(corruptRounds, 0, "rounds where a write landed on a reused descriptor")
    }

    /// T4: `seal(header:body:)` must be byte-identical on the wire to the
    /// pre-T4 `seal(packet(...))` — same sealed header (FLAG_ENCRYPTED, length
    /// = body + 16), same counter nonce, ciphertext then tag — so a v0.18.0
    /// peer cannot tell the paths apart. Two fresh ciphers on the same key both
    /// start at nonce 0, which makes the two encryptions directly comparable.
    func testSendHeaderPayloadMatchesLegacyWireBytes() throws {
        let key = SymmetricKey(size: .bits256)
        let payload = Data((0..<2000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
        let header = PacketHeader(type: .frame, flags: 1, ptsMicros: 1_234_567,
                                  payloadLength: UInt32(payload.count))
        let frame = packet(type: .frame, flags: 1, ptsMicros: 1_234_567, payload: payload)

        let legacy = SessionCipher(key: key).seal(frame)
        let split = SessionCipher(key: key).seal(header: header.encode(), body: payload)
        XCTAssertEqual(split.header.count, HEADER_SIZE)
        XCTAssertEqual(split.ciphertext.count, payload.count)
        XCTAssertEqual(split.tag.count, 16)
        XCTAssertEqual(split.header[6] & FLAG_ENCRYPTED, FLAG_ENCRYPTED)
        XCTAssertEqual(split.header.readUInt32BE(8), UInt32(payload.count + 16))
        // And the joined pieces are exactly what the legacy path put on the wire.
        XCTAssertEqual(split.header + split.ciphertext + split.tag, legacy)
    }

    /// T4: the split-input send path round-trips through `recvFrame` both
    /// encrypted (peer decrypts the exact payload, header fields intact) and
    /// plaintext (raw header+payload, no cipher installed).
    func testSendHeaderPayloadRoundTripsEncryptedAndPlaintext() throws {
        let key = SymmetricKey(size: .bits256)
        let payload = Data((0..<3000).map { UInt8(truncatingIfNeeded: $0 &+ 1) })

        let (sender, receiver) = makePair()
        sender.setSessionCiphers(send: SessionCipher(key: key), recv: nil)
        receiver.setSessionCiphers(send: nil, recv: SessionCipher(key: key))
        try sender.send(header: PacketHeader(type: .frame, flags: 1, ptsMicros: 42,
                                             payloadLength: UInt32(payload.count)),
                        payload: payload)
        let (head, body) = try receiver.recvFrame()
        XCTAssertEqual(head.type, .frame)
        // The wire header carries the application flags plus FLAG_ENCRYPTED —
        // exactly what the legacy path put there.
        XCTAssertEqual(head.flags, 1 | FLAG_ENCRYPTED)
        XCTAssertEqual(head.ptsMicros, 42)
        XCTAssertEqual(body, payload)
        sender.close()
        receiver.close()

        let (s2, r2) = makePair()
        try s2.send(header: PacketHeader(type: .input, flags: 0, ptsMicros: 7, payloadLength: 2),
                    payload: Data([9, 8]))
        let (h2, b2) = try r2.recvFrame()
        XCTAssertEqual(h2.type, .input)
        XCTAssertEqual(h2.ptsMicros, 7)
        XCTAssertEqual(b2, Data([9, 8]))
        s2.close()
        r2.close()
    }

    /// Same guarantee as `testConcurrentSendersKeepNonceOrder`, exercised
    /// through the T4 split-input path: sealing happens under `sendLock` there
    /// too, so nonce order must still equal wire order under concurrent
    /// senders, and the peer must decrypt every frame.
    func testConcurrentFrameSendersKeepNonceOrder() throws {
        let (sender, receiver) = makePair()
        let key = SymmetricKey(size: .bits256)
        sender.setSessionCiphers(send: SessionCipher(key: key), recv: nil)
        receiver.setSessionCiphers(send: nil, recv: SessionCipher(key: key))

        let threads = 6
        let perThread = 50
        let total = threads * perThread
        let bodySize = 4

        let finished = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var payloads = Set<Data>()
        nonisolated(unsafe) var readError: Error?

        DispatchQueue.global().async {
            for _ in 0..<total {
                do {
                    let (head, body) = try receiver.recvFrame()
                    if head.type != .frame || body.count != bodySize {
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
                var body = Data(count: bodySize)
                body[0] = UInt8(n >> 24)
                body[1] = UInt8((n >> 16) & 0xff)
                body[2] = UInt8((n >> 8) & 0xff)
                body[3] = UInt8(n & 0xff)
                try? sender.send(header: PacketHeader(type: .frame, flags: 1, ptsMicros: 0,
                                                      payloadLength: UInt32(bodySize)),
                                 payload: body)
            }
        }

        XCTAssertEqual(finished.wait(timeout: .now() + 30), .success,
                       "reader timed out; split-path concurrent sends deadlocked or reordered")
        XCTAssertNil(readError, "reader failed: \(String(describing: readError))")
        XCTAssertEqual(payloads.count, total, "duplicate payloads: a nonce was reused")
        sender.close()
        receiver.close()
    }

    /// T1 writev regression: multi-part scatter-gather writes with empty parts
    /// and a large encrypted payload (> socket buffer, forcing partial writev
    /// iterations across iovec boundaries) must round-trip byte-for-byte.
    func testWritevLargeEncryptedPayloadAndEmptyPartsRoundTrip() throws {
        let (sender, receiver) = makePair()
        let key = SymmetricKey(size: .bits256)
        sender.setSessionCiphers(send: SessionCipher(key: key), recv: nil)
        receiver.setSessionCiphers(send: nil, recv: SessionCipher(key: key))

        // 2 MB payload exceeds AF_UNIX socket buffer so writev must handle
        // multiple partial writes across header/ciphertext/tag iovecs.
        let large = Data((0..<(2 << 20)).map { UInt8(truncatingIfNeeded: ($0 &* 37) ^ ($0 >> 7)) })
        let empty = Data()

        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var received: [Data] = []
        nonisolated(unsafe) var readErr: Error?
        DispatchQueue.global().async {
            do {
                let (_, b1) = try receiver.recvFrame()
                let (_, b2) = try receiver.recvFrame()
                received = [b1, b2]
            } catch {
                readErr = error
            }
            done.signal()
        }

        try sender.send(header: PacketHeader(type: .frame, flags: 1, ptsMicros: 100,
                                             payloadLength: UInt32(large.count)),
                        payload: large)
        try sender.send(header: PacketHeader(type: .heartbeat, flags: 0, ptsMicros: 101,
                                             payloadLength: 0),
                        payload: empty)

        XCTAssertEqual(done.wait(timeout: .now() + 15), .success, "reader timed out on large writev")
        XCTAssertNil(readErr, "reader failed: \(String(describing: readErr))")
        XCTAssertEqual(received.count, 2)
        XCTAssertEqual(received[0], large)
        XCTAssertEqual(received[1], empty)
        sender.close()
        receiver.close()
    }
}
