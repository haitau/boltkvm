import XCTest
import CryptoKit
@testable import BoltKVMCore

/// The transport is authenticated encryption with a per-direction key; these
/// tests pin the properties the protocol actually relies on (both ends stay in
/// step, tampering anywhere is rejected) rather than implementation details.
final class CryptoTests: XCTestCase {
    private let psk = Data((0..<32).map { UInt8($0) })
    private let nonce = Data(repeating: 0x5A, count: 32)

    func testDerivedKeysAreDeterministicAndDistinct() {
        let a = deriveSessionKeys(psk: psk, nonce: nonce)
        let b = deriveSessionKeys(psk: psk, nonce: nonce)
        let aBytes = a.c2s.withUnsafeBytes { Data($0) }
        let bBytes = b.c2s.withUnsafeBytes { Data($0) }
        let s2cBytes = a.s2c.withUnsafeBytes { Data($0) }

        XCTAssertEqual(aBytes, bBytes, "same inputs must derive the same key")
        XCTAssertNotEqual(aBytes, s2cBytes, "directions must not share a key")
        XCTAssertEqual(aBytes.count, 32)
    }

    func testDerivedKeysDependOnNonceAndKey() {
        let base = deriveSessionKeys(psk: psk, nonce: nonce)
        let otherNonce = deriveSessionKeys(psk: psk, nonce: Data(repeating: 0x01, count: 32))
        let otherKey = deriveSessionKeys(psk: Data(repeating: 0x11, count: 32), nonce: nonce)

        let a = base.c2s.withUnsafeBytes { Data($0) }
        XCTAssertNotEqual(a, otherNonce.c2s.withUnsafeBytes { Data($0) })
        XCTAssertNotEqual(a, otherKey.c2s.withUnsafeBytes { Data($0) })
    }

    func testSealOpenRoundTrip() throws {
        let keys = deriveSessionKeys(psk: psk, nonce: nonce)
        let sender = SessionCipher(key: keys.c2s)
        let receiver = SessionCipher(key: keys.c2s)

        for i in 0..<50 {
            let body = Data((0..<(i * 7 % 300)).map { UInt8($0 % 251) })
            let frame = packet(type: .frame, flags: 0, ptsMicros: Int64(i), payload: body)
            let sealed = sender.seal(frame)

            // The header stays readable (framing needs length/type), but the
            // encrypted flag must be set and the length must cover tag+ciphertext.
            let header = Data(sealed.prefix(HEADER_SIZE))
            XCTAssertNotEqual(header[6] & FLAG_ENCRYPTED, 0)
            XCTAssertEqual(Int(header.readUInt32BE(8)), body.count + 16)
            XCTAssertEqual(sealed.count, HEADER_SIZE + body.count + 16)

            let opened = try receiver.open(header: header, body: Data(sealed.dropFirst(HEADER_SIZE)))
            XCTAssertEqual(opened, body, "frame \(i) did not survive the round trip")
        }
    }

    func testTamperedCiphertextIsRejected() throws {
        let keys = deriveSessionKeys(psk: psk, nonce: nonce)
        let sender = SessionCipher(key: keys.c2s)
        let receiver = SessionCipher(key: keys.c2s)

        let sealed = sender.seal(packet(type: .frame, flags: 0, ptsMicros: 0, payload: Data(repeating: 7, count: 64)))
        var body = Data(sealed.dropFirst(HEADER_SIZE))
        body[0] ^= 0x01
        XCTAssertThrowsError(try receiver.open(header: Data(sealed.prefix(HEADER_SIZE)), body: body))
    }

    func testTamperedHeaderIsRejected() throws {
        let keys = deriveSessionKeys(psk: psk, nonce: nonce)
        let sender = SessionCipher(key: keys.c2s)
        let receiver = SessionCipher(key: keys.c2s)

        let sealed = sender.seal(packet(type: .frame, flags: 0, ptsMicros: 0, payload: Data(repeating: 7, count: 16)))
        var header = Data(sealed.prefix(HEADER_SIZE))
        header[5] = PacketType.input.rawValue          // header is AAD: changing type must fail
        let body = Data(sealed.dropFirst(HEADER_SIZE))
        XCTAssertThrowsError(try receiver.open(header: header, body: body))
    }

    func testWrongKeyIsRejected() throws {
        let keys = deriveSessionKeys(psk: psk, nonce: nonce)
        let stranger = deriveSessionKeys(psk: Data(repeating: 0x99, count: 32), nonce: nonce)
        let sealed = SessionCipher(key: keys.c2s)
            .seal(packet(type: .frame, flags: 0, ptsMicros: 0, payload: Data([1, 2, 3])))

        let receiver = SessionCipher(key: stranger.c2s)
        XCTAssertThrowsError(try receiver.open(header: Data(sealed.prefix(HEADER_SIZE)),
                                               body: Data(sealed.dropFirst(HEADER_SIZE))))
    }

    func testShortBodyIsRejected() {
        let cipher = SessionCipher(key: deriveSessionKeys(psk: psk, nonce: nonce).c2s)
        XCTAssertThrowsError(try cipher.open(header: Data(repeating: 0, count: HEADER_SIZE),
                                             body: Data([0, 1, 2])))
    }

    func testAuthMacRoundTrip() {
        let mac = authMAC(key: psk, nonce: nonce)
        XCTAssertEqual(mac.count, 32)
        XCTAssertTrue(authMACMatches(mac, authMAC(key: psk, nonce: nonce)))
        XCTAssertFalse(authMACMatches(mac, authMAC(key: psk, nonce: Data(repeating: 1, count: 32))))
        XCTAssertFalse(authMACMatches(mac, Data()), "different lengths must not compare equal")
        var flipped = mac
        flipped[0] ^= 0x01
        XCTAssertFalse(authMACMatches(mac, flipped))
    }

    // MARK: - Forward secrecy (X25519)

    private func secret(_ a: Curve25519.KeyAgreement.PrivateKey,
                        _ b: Curve25519.KeyAgreement.PublicKey) -> Data {
        let s = try! a.sharedSecretFromKeyAgreement(with: b)
        return s.withUnsafeBytes { Data($0) }
    }

    func testX25519AgreementIsSymmetric() {
        let a = Curve25519.KeyAgreement.PrivateKey()
        let b = Curve25519.KeyAgreement.PrivateKey()
        XCTAssertEqual(secret(a, b.publicKey), secret(b, a.publicKey))
        XCTAssertNotEqual(secret(a, b.publicKey), secret(a, Curve25519.KeyAgreement.PrivateKey().publicKey))
    }

    func testSessionKeysDependOnEphemeralSecret() {
        let a = Curve25519.KeyAgreement.PrivateKey()
        let b = Curve25519.KeyAgreement.PrivateKey()
        let shared = secret(a, b.publicKey)

        let plain = deriveSessionKeys(psk: psk, nonce: nonce)
        let upgraded = deriveSessionKeys(psk: psk, nonce: nonce, extra: shared)
        XCTAssertNotEqual(plain.c2s.withUnsafeBytes { Data($0) },
                          upgraded.c2s.withUnsafeBytes { Data($0) },
                          "the PSK alone must not yield the session key any more")

        // A different session (fresh ephemeral pair) gives different keys even
        // with the same PSK and nonce.
        let c = Curve25519.KeyAgreement.PrivateKey()
        let other = deriveSessionKeys(psk: psk, nonce: nonce, extra: secret(a, c.publicKey))
        XCTAssertNotEqual(upgraded.c2s.withUnsafeBytes { Data($0) },
                          other.c2s.withUnsafeBytes { Data($0) })
    }

    func testRekeyedStreamsStayAlignedInBothDirections() throws {
        // Mirrors the wire roles: the client sends with c2s and reads with s2c,
        // the server the other way round (this is the bug that made the first
        // re-keyed packet fail to decrypt once).
        let clientPair = Curve25519.KeyAgreement.PrivateKey()
        let serverPair = Curve25519.KeyAgreement.PrivateKey()
        let shared = secret(clientPair, serverPair.publicKey)

        let keys = deriveSessionKeys(psk: psk, nonce: nonce, extra: shared)
        let clientOut = SessionCipher(key: keys.c2s)
        let clientIn = SessionCipher(key: keys.s2c)
        let serverIn = SessionCipher(key: keys.c2s)
        let serverOut = SessionCipher(key: keys.s2c)

        for i in 0..<20 {
            let c2s = packet(type: .input, flags: 0, ptsMicros: Int64(i), payload: Data([UInt8(i)]))
            let sealedC2S = clientOut.seal(c2s)
            let openedC2S = try serverIn.open(header: Data(sealedC2S.prefix(HEADER_SIZE)),
                                              body: Data(sealedC2S.dropFirst(HEADER_SIZE)))
            XCTAssertEqual(openedC2S, Data([UInt8(i)]))

            let s2c = packet(type: .frame, flags: 0, ptsMicros: Int64(i), payload: Data([UInt8(i), 1]))
            let sealedS2C = serverOut.seal(s2c)
            let openedS2C = try clientIn.open(header: Data(sealedS2C.prefix(HEADER_SIZE)),
                                              body: Data(sealedS2C.dropFirst(HEADER_SIZE)))
            XCTAssertEqual(openedS2C, Data([UInt8(i), 1]))
        }
    }

    /// T1 zero-copy slice regression: `SessionCipher.open` must accept `Data`
    /// slices with `startIndex != 0` directly without out-of-bounds traps, and
    /// still reject tampered ciphertext or AAD headers.
    func testOpenAcceptsNonZeroStartIndexSliceAndRejectsTampering() throws {
        let keys = deriveSessionKeys(psk: psk, nonce: nonce)
        let sender = SessionCipher(key: keys.c2s)
        let receiver = SessionCipher(key: keys.c2s)

        let payload = Data((0..<4096).map { UInt8(truncatingIfNeeded: $0 &* 13 &+ 5) })
        let sealed = sender.seal(packet(type: .frame, flags: 1, ptsMicros: 99, payload: payload))
        // `sealed.dropFirst(HEADER_SIZE)` is a Data slice with startIndex == 20.
        let bodySlice = sealed.dropFirst(HEADER_SIZE)
        XCTAssertEqual(bodySlice.startIndex, HEADER_SIZE)
        let opened = try receiver.open(header: Data(sealed.prefix(HEADER_SIZE)), body: bodySlice)
        XCTAssertEqual(opened, payload)

        // Tamper 1 byte in ciphertext slice -> must reject.
        var badCipher = sealed
        badCipher[HEADER_SIZE + 10] ^= 0x80
        let receiver2 = SessionCipher(key: keys.c2s)
        XCTAssertThrowsError(try receiver2.open(header: Data(badCipher.prefix(HEADER_SIZE)),
                                                body: badCipher.dropFirst(HEADER_SIZE)))

        // Tamper 1 byte in AAD header -> must reject.
        var badHeader = sealed
        badHeader[5] = PacketType.input.rawValue
        let receiver3 = SessionCipher(key: keys.c2s)
        XCTAssertThrowsError(try receiver3.open(header: Data(badHeader.prefix(HEADER_SIZE)),
                                                body: badHeader.dropFirst(HEADER_SIZE)))
    }

    // MARK: - T2 AES-GCM negotiation & round-trip

    func testAESGCMRoundTripSliceAndTamperRejection() throws {
        let keys = deriveSessionKeys(psk: psk, nonce: nonce)
        let sender = SessionCipher(key: keys.c2s, algorithm: .aesGCM)
        let receiver = SessionCipher(key: keys.c2s, algorithm: .aesGCM)

        for i in 0..<25 {
            let body = Data((0..<(i * 97 + 13)).map { UInt8($0 & 0xFF) })
            let sealed = sender.seal(packet(type: .frame, flags: 1, ptsMicros: Int64(i), payload: body))
            let header = Data(sealed.prefix(HEADER_SIZE))
            XCTAssertNotEqual(header[6] & FLAG_ENCRYPTED, 0)
            XCTAssertEqual(Int(header.readUInt32BE(8)), body.count + 16)
            // Non-zero startIndex slice zero-copy open
            let opened = try receiver.open(header: header, body: sealed.dropFirst(HEADER_SIZE))
            XCTAssertEqual(opened, body)
        }

        // Tampered ciphertext and tampered AAD header must reject.
        let one = SessionCipher(key: keys.s2c, algorithm: .aesGCM)
            .seal(packet(type: .frame, flags: 0, ptsMicros: 7, payload: Data(repeating: 0x33, count: 256)))
        var badBody = one
        badBody[HEADER_SIZE + 5] ^= 0x01
        XCTAssertThrowsError(try SessionCipher(key: keys.s2c, algorithm: .aesGCM)
            .open(header: Data(badBody.prefix(HEADER_SIZE)), body: badBody.dropFirst(HEADER_SIZE)))

        var badHeader = one
        badHeader[5] = PacketType.input.rawValue
        XCTAssertThrowsError(try SessionCipher(key: keys.s2c, algorithm: .aesGCM)
            .open(header: Data(badHeader.prefix(HEADER_SIZE)), body: badHeader.dropFirst(HEADER_SIZE)))
    }

    func testAESGCMNegotiationAndLegacyFallbackOverSocketpair() throws {
        func makePair() throws -> (TCPConnection, TCPConnection) {
            var fds: [Int32] = [-1, -1]
            XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
            return (TCPConnection(fd: fds[0]), TCPConnection(fd: fds[1]))
        }

        let secretStr = String(repeating: "a", count: 64)

        // (a) New client + new server -> upgrades to AES-GCM
        do {
            let (clientConn, serverConn) = try makePair()
            defer { clientConn.close(); serverConn.close() }
            let done = expectation(description: "server auth aes-gcm")
            var serverErr: Error?
            DispatchQueue.global().async {
                do { _ = try authenticateServer(conn: serverConn, secret: secretStr) }
                catch { serverErr = error }
                done.fulfill()
            }
            let (chHead, chBody) = try clientConn.recvFrame()
            XCTAssertEqual(chHead.type, .authChallenge)
            let derived = try respondToAuthChallenge(conn: clientConn, payload: chBody, secret: secretStr)
            let (okHead, okBody) = try clientConn.recvFrame()
            XCTAssertEqual(okHead.type, .authOk)
            let flags = authOkFlags(okBody)
            XCTAssertNotEqual(flags & FLAG_SUPPORTS_AES_GCM, 0)
            try enableClientEncryption(conn: clientConn, nonce: derived.transportSalt,
                                       key: derived.key,
                                       forwardSecrecy: flags & FLAG_SUPPORTS_KEY_EXCHANGE != 0,
                                       preferAESGCM: flags & FLAG_SUPPORTS_AES_GCM != 0)
            try clientConn.send(packet(type: .config, payload: SessionConfig(width: 1920, height: 1080, quality: 0).encode()))
            wait(for: [done], timeout: 5)
            XCTAssertNil(serverErr)
            XCTAssertEqual(clientConn.outCipher?.algorithm, .aesGCM)
            XCTAssertEqual(serverConn.inCipher?.algorithm, .aesGCM)
        }

        // (b) Legacy client (preferAESGCM = false) + new server -> falls back to ChaChaPoly
        do {
            let (clientConn, serverConn) = try makePair()
            defer { clientConn.close(); serverConn.close() }
            let done = expectation(description: "server auth legacy fallback")
            var serverErr: Error?
            DispatchQueue.global().async {
                do { _ = try authenticateServer(conn: serverConn, secret: secretStr) }
                catch { serverErr = error }
                done.fulfill()
            }
            let (_, chBody) = try clientConn.recvFrame()
            let derived = try respondToAuthChallenge(conn: clientConn, payload: chBody, secret: secretStr)
            let (_, okBody) = try clientConn.recvFrame()
            let flags = authOkFlags(okBody)
            try enableClientEncryption(conn: clientConn, nonce: derived.transportSalt,
                                       key: derived.key,
                                       forwardSecrecy: flags & FLAG_SUPPORTS_KEY_EXCHANGE != 0,
                                       preferAESGCM: false)
            try clientConn.send(packet(type: .config, payload: SessionConfig(width: 1920, height: 1080, quality: 0).encode()))
            wait(for: [done], timeout: 5)
            XCTAssertNil(serverErr)
            XCTAssertEqual(clientConn.outCipher?.algorithm, .chachaPoly)
            XCTAssertEqual(serverConn.inCipher?.algorithm, .chachaPoly)
        }
    }
}
