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

    // MARK: - T2 openCombined zero-copy decrypt boundaries & buffer reuse

    /// 验证 `SessionCipher.openCombined` 与既有 `seal` 100% 线协议兼容：
    /// 空明文、1 字节最小帧、过短帧拒绝、篡改密文/tag/header/错序号验签失败，
    /// 以及 4–6 MiB 大帧与小帧交替复用同一缓冲时不串帧。
    func testOpenCombinedBoundaryCasesAndLargeFrameBufferReuse() throws {
        let keys = deriveSessionKeys(psk: psk, nonce: nonce)
        for algo in [SessionCipher.Algorithm.aesGCM, .chachaPoly] {
            let sender = SessionCipher(key: keys.s2c, algorithm: algo)
            let receiver = SessionCipher(key: keys.s2c, algorithm: algo)

            // 共享复用缓冲（模拟 TCPConnection.recvCipherBuf，前置 12 字节 nonce 预留区）
            var reusableBuf = Data()
            func placeInReusableBuf(_ wireBody: Data) -> Int {
                let needed = SessionCipher.nonceSize + wireBody.count
                if reusableBuf.count < needed { reusableBuf.count = needed }
                reusableBuf.replaceSubrange(SessionCipher.nonceSize..<needed, with: wireBody)
                return wireBody.count
            }

            // 1. 过短帧（<16B）必须抛 EBADMSG 且不得推进 nonce 计数器。
            for shortLen in [0, 1, 15] {
                var tinyBuf = Data(count: SessionCipher.nonceSize + shortLen)
                XCTAssertThrowsError(try receiver.openCombined(
                    header: Data(repeating: 0, count: HEADER_SIZE),
                    buffer: &tinyBuf,
                    payloadLength: shortLen
                )) { err in
                    XCTAssertEqual((err as? POSIXError)?.code, .EBADMSG)
                }
            }

            // 2. 空明文、1 字节、4 MiB、6 MiB、64 字节（小帧紧跟 6 MiB 大帧检验尾部脏字节不串帧）
            let sizes = [0, 1, 17, 4 << 20, 6 << 20, 64, 5 << 20]
            for (idx, size) in sizes.enumerated() {
                var plain = Data(count: size)
                plain.withUnsafeMutableBytes { raw in
                    let seed = UInt8(truncatingIfNeeded: idx &* 37 &+ 11)
                    for i in stride(from: 0, to: raw.count, by: 4096) {
                        raw[i] = seed ^ UInt8(truncatingIfNeeded: i >> 12)
                    }
                    if raw.count > 0 {
                        raw[0] = seed
                        raw[raw.count - 1] = ~seed
                    }
                }
                let sealed = sender.seal(packet(type: .frame, flags: 1, ptsMicros: Int64(idx), payload: plain))
                let header = Data(sealed.prefix(HEADER_SIZE))
                let wireBody = sealed.dropFirst(HEADER_SIZE)
                let payloadLen = placeInReusableBuf(Data(wireBody))
                let opened = try receiver.openCombined(header: header, buffer: &reusableBuf, payloadLength: payloadLen)
                XCTAssertEqual(opened, plain, "algo=\(algo) idx=\(idx) size=\(size) mismatch")
            }

            // 3. 篡改密文 1 bit、篡改 tag 1 bit、篡改 AAD 1 bit、错 nonce 必须全部拒收。
            let sample = SessionCipher(key: keys.c2s, algorithm: algo)
                .seal(packet(type: .frame, flags: 0, ptsMicros: 9, payload: Data(repeating: 0x55, count: 1024)))
            let sampleHeader = Data(sample.prefix(HEADER_SIZE))
            let sampleBody = Data(sample.dropFirst(HEADER_SIZE))

            // 3a. 篡改密文 1 bit
            var badCtBuf = Data(count: SessionCipher.nonceSize) + sampleBody
            badCtBuf[SessionCipher.nonceSize + 10] ^= 0x01
            XCTAssertThrowsError(try SessionCipher(key: keys.c2s, algorithm: algo)
                .openCombined(header: sampleHeader, buffer: &badCtBuf, payloadLength: sampleBody.count))

            // 3b. 篡改 tag 1 bit（末字节）
            var badTagBuf = Data(count: SessionCipher.nonceSize) + sampleBody
            badTagBuf[badTagBuf.count - 1] ^= 0x80
            XCTAssertThrowsError(try SessionCipher(key: keys.c2s, algorithm: algo)
                .openCombined(header: sampleHeader, buffer: &badTagBuf, payloadLength: sampleBody.count))

            // 3c. 篡改 header (AAD)
            var badHeader = sampleHeader
            badHeader[5] = PacketType.input.rawValue
            var goodBufForBadHeader = Data(count: SessionCipher.nonceSize) + sampleBody
            XCTAssertThrowsError(try SessionCipher(key: keys.c2s, algorithm: algo)
                .openCombined(header: badHeader, buffer: &goodBufForBadHeader, payloadLength: sampleBody.count))

            // 3d. nonce 错位（先推进 1 帧再解第 0 帧）
            let desyncReceiver = SessionCipher(key: keys.c2s, algorithm: algo)
            _ = try? desyncReceiver.open(header: sampleHeader, body: Data(repeating: 0, count: 32))
            var validBuf = Data(count: SessionCipher.nonceSize) + sampleBody
            XCTAssertThrowsError(try desyncReceiver
                .openCombined(header: sampleHeader, buffer: &validBuf, payloadLength: sampleBody.count))
        }
    }

    /// T12 分片 AEAD：跨块边界与非对齐尾块往返、计数器与整帧交错不串、
    /// 篡改/换块/截断/几何伪装的拒收、以及 destination 复写路径等价。
    /// WHY：视频大帧的解密分配从「每帧一个多 MB Data」改为「每块 256 KiB
    /// + 池化复写」，任何一块的 nonce/AAD 错位都会让页错误风暴换来的内存
    /// 收益变成认证漏洞，所以位置绑定必须钉死。
    func testChunkedAEADRoundTripAndTamperRejection() throws {
        let keys = deriveSessionKeys(psk: psk, nonce: nonce)
        for algo in [SessionCipher.Algorithm.aesGCM, .chachaPoly] {
            let plainHead = PacketHeader(type: .frame, flags: 1, ptsMicros: 7,
                                         payloadLength: 0).encode()

            // 1. 往返：精确多块、单块 + 1 字节尾、单块减 1（块边界几何）
            for size in [3 * SessionCipher.aeadChunkSize,
                         SessionCipher.aeadChunkSize + 1,
                         SessionCipher.aeadChunkSize - 1] {
                let enc = SessionCipher(key: keys.s2c, algorithm: algo, chunkedAEAD: true)
                let dec = SessionCipher(key: keys.s2c, algorithm: algo, chunkedAEAD: true)
                var body = Data(count: size)
                body.withUnsafeMutableBytes { raw in
                    for i in stride(from: 0, to: raw.count, by: 4096) {
                        raw[i] = UInt8(truncatingIfNeeded: i >> 12) ^ 0xA5
                    }
                    raw[0] = 0x5A
                    raw[raw.count - 1] = 0xC3
                }
                let sealed = enc.sealChunked(header: plainHead, body: body)
                var wire = Data()
                for p in sealed.parts { wire.append(p) }
                let head = try XCTUnwrap(PacketHeader.decode(sealed.header))
                XCTAssertTrue(head.flags & FLAG_CHUNKED != 0, "algo=\(algo) size=\(size)")
                XCTAssertEqual(Int(head.payloadLength), wire.count, "algo=\(algo) size=\(size)")
                let opened = try dec.openChunked(header: sealed.header, body: wire)
                XCTAssertEqual(opened, body, "algo=\(algo) size=\(size) roundtrip")

                // destination 复写路径与 fresh-Data 路径结果一致（独立计数器
                // 的新解密端：同一 cipher 的计数器已被上面的往返消耗）
                let ptLen = try XCTUnwrap(SessionCipher.chunkedPlaintextLength(sealedLength: wire.count))
                var dst = Data(count: ptLen)
                let dstDec = SessionCipher(key: keys.s2c, algorithm: algo, chunkedAEAD: true)
                let written = try dst.withUnsafeMutableBytes { raw in
                    try dstDec.openChunked(header: sealed.header, body: wire, destination: raw)
                }
                XCTAssertEqual(written, size, "algo=\(algo) size=\(size) destination length")
                XCTAssertEqual(dst, body, "algo=\(algo) size=\(size) destination bytes")

                // 2. 整帧 seal 紧跟其后：分片帧必须恰好消耗 chunkCount 个计数器
                let small = Data(repeating: 0x77, count: 513)
                let smallSealed = enc.seal(header: plainHead, body: small)
                var smallWire = smallSealed.ciphertext
                smallWire.append(smallSealed.tag)
                XCTAssertEqual(try dec.open(header: smallSealed.header, body: smallWire), small,
                               "algo=\(algo) size=\(size) counter desync after chunked frame")

                // 3. 篡改与伪装全部拒收（每个用例独立计数器的新解密端）
                let chunkLen = SessionCipher.aeadChunkSize + 16
                func freshDec() -> SessionCipher { SessionCipher(key: keys.s2c, algorithm: algo, chunkedAEAD: true) }
                // 3a. 第二块密文翻转 1 bit
                if wire.count > chunkLen + 16 {
                    var bad = wire
                    bad[bad.index(bad.startIndex, offsetBy: chunkLen + 3)] ^= 0x02
                    XCTAssertThrowsError(try freshDec().openChunked(header: sealed.header, body: bad),
                                         "algo=\(algo) size=\(size) tampered chunk accepted")
                }
                // 3b. 前两块整体互换：位置由 nonce 顺序与 AAD 索引双重钉死
                if wire.count >= 2 * chunkLen {
                    let c1 = wire.index(wire.startIndex, offsetBy: chunkLen)
                    let c2 = wire.index(wire.startIndex, offsetBy: 2 * chunkLen)
                    var swapped = Data()
                    swapped.append(wire[c1..<c2])
                    swapped.append(wire[wire.startIndex..<c1])
                    swapped.append(wire[c2...])
                    XCTAssertThrowsError(try freshDec().openChunked(header: sealed.header, body: swapped),
                                         "algo=\(algo) size=\(size) swapped chunks accepted")
                }
                // 3c. 截断破坏头部承诺的几何
                XCTAssertThrowsError(try freshDec().openChunked(header: sealed.header,
                                                                body: Data(wire.dropLast(1))),
                                     "algo=\(algo) size=\(size) truncated payload accepted")
            }

            // 4. 几何函数自身：非分片长度（0、16、17 - 16*n 不一致）拒绝
            XCTAssertNil(SessionCipher.chunkedPlaintextLength(sealedLength: 0))
            XCTAssertNil(SessionCipher.chunkedPlaintextLength(sealedLength: 16))
            XCTAssertEqual(SessionCipher.chunkedPlaintextLength(
                sealedLength: 3 * SessionCipher.aeadChunkSize + 3 * 16),
                           3 * SessionCipher.aeadChunkSize)
        }
    }

    /// T12 场景 A（新客户端 ↔ 新服务端）：完整握手协商出分片 AEAD 后，
    /// 一帧非对齐 4.5 MiB（18 分片 → 37 个 writev 部件，超过 16 个 iovec
    /// 上限，必然跨多轮批次）走池化解密路径，紧跟的小控制帧证明分片
    /// 计数器与整帧计数器交错不错位。
    func testChunkedAEADLargeFrameAndInterleavedControlOverSocketpair() throws {
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        let (clientConn, serverConn) = (TCPConnection(fd: fds[0]), TCPConnection(fd: fds[1]))
        defer { clientConn.close(); serverConn.close() }

        let secretStr = String(repeating: "a", count: 64)
        let bigPayload = Data((0..<(4 * 1024 * 1024 + 524_288 + 123))
            .map { UInt8(truncatingIfNeeded: $0) })
        let smallPayload = Data("heartbeat-after-big-frame".utf8)

        let done = expectation(description: "server auth + frame sends")
        var serverErr: Error?
        DispatchQueue.global().async {
            do {
                _ = try authenticateServer(conn: serverConn, secret: secretStr)
                try serverConn.send(header: PacketHeader(type: .frame, flags: 0, ptsMicros: 1,
                                                         payloadLength: UInt32(bigPayload.count)),
                                    payload: bigPayload)
                try serverConn.send(header: PacketHeader(type: .heartbeat, flags: 0, ptsMicros: 2,
                                                         payloadLength: UInt32(smallPayload.count)),
                                    payload: smallPayload)
            } catch { serverErr = error }
            done.fulfill()
        }
        let (chHead, chBody) = try clientConn.recvFrame()
        XCTAssertEqual(chHead.type, .authChallenge)
        let derived = try respondToAuthChallenge(conn: clientConn, payload: chBody, secret: secretStr)
        let (okHead, okBody) = try clientConn.recvFrame()
        XCTAssertEqual(okHead.type, .authOk)
        let flags = authOkFlags(okBody)
        XCTAssertNotEqual(flags & FLAG_SUPPORTS_CHUNKED_AEAD, 0)
        try enableClientEncryption(conn: clientConn, nonce: derived.transportSalt,
                                   key: derived.key,
                                   forwardSecrecy: flags & FLAG_SUPPORTS_KEY_EXCHANGE != 0,
                                   preferAESGCM: flags & FLAG_SUPPORTS_AES_GCM != 0,
                                   preferChunkedAEAD: flags & FLAG_SUPPORTS_CHUNKED_AEAD != 0)
        try clientConn.send(packet(type: .config,
                                   payload: SessionConfig(width: 1920, height: 1080, quality: 0).encode()))
        XCTAssertEqual(clientConn.outCipher?.chunkedAEAD, true)

        // 大帧：FLAG_CHUNKED 置位、逐字节一致（AEAD 认证之外再钉内容）。
        let (bigHead, bigBody) = try clientConn.recvFrame()
        XCTAssertEqual(bigHead.type, .frame)
        XCTAssertEqual(bigHead.flags & FLAG_CHUNKED, FLAG_CHUNKED)
        XCTAssertEqual(bigBody, bigPayload)

        // 紧跟的小控制帧：整帧路径（无 FLAG_CHUNKED），计数器衔接正确。
        let (smallHead, smallBody) = try clientConn.recvFrame()
        XCTAssertEqual(smallHead.type, .heartbeat)
        XCTAssertEqual(smallHead.flags & FLAG_CHUNKED, 0)
        XCTAssertEqual(smallBody, smallPayload)

        wait(for: [done], timeout: 10)
        XCTAssertNil(serverErr)
        // 服务端方向同样协商成功（wait 之后读，避免与握手线程竞争）。
        XCTAssertEqual(serverConn.outCipher?.chunkedAEAD, true)
    }

    /// T12 场景 B（旧客户端 0.20.1 口径 ↔ 新服务端）：客户端不认 bit 8，
    /// 双方 chunkedAEAD 均为 false，>512 KiB 帧仍走整帧路径且线上无
    /// FLAG_CHUNKED，载荷逐字节一致。
    func testLegacyClientFallsBackToWholeFrameOverSocketpair() throws {
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        let (clientConn, serverConn) = (TCPConnection(fd: fds[0]), TCPConnection(fd: fds[1]))
        defer { clientConn.close(); serverConn.close() }

        let secretStr = String(repeating: "a", count: 64)
        let midPayload = Data((0..<(600 * 1024)).map { UInt8(truncatingIfNeeded: $0 &+ 7) })

        let done = expectation(description: "server auth legacy chunked fallback")
        var serverErr: Error?
        DispatchQueue.global().async {
            do {
                _ = try authenticateServer(conn: serverConn, secret: secretStr)
                try serverConn.send(header: PacketHeader(type: .frame, flags: 0, ptsMicros: 1,
                                                         payloadLength: UInt32(midPayload.count)),
                                    payload: midPayload)
            } catch { serverErr = error }
            done.fulfill()
        }
        let (_, chBody) = try clientConn.recvFrame()
        let derived = try respondToAuthChallenge(conn: clientConn, payload: chBody, secret: secretStr)
        let (_, okBody) = try clientConn.recvFrame()
        let flags = authOkFlags(okBody)
        // 旧客户端口径：对 authOk 广告的 bit 8视而不见，不 offer。
        try enableClientEncryption(conn: clientConn, nonce: derived.transportSalt,
                                   key: derived.key,
                                   forwardSecrecy: flags & FLAG_SUPPORTS_KEY_EXCHANGE != 0,
                                   preferAESGCM: flags & FLAG_SUPPORTS_AES_GCM != 0,
                                   preferChunkedAEAD: false)
        try clientConn.send(packet(type: .config,
                                   payload: SessionConfig(width: 1920, height: 1080, quality: 0).encode()))
        XCTAssertEqual(clientConn.outCipher?.chunkedAEAD, false)

        let (head, body) = try clientConn.recvFrame()
        XCTAssertEqual(head.type, .frame)
        XCTAssertEqual(head.flags & FLAG_CHUNKED, 0)
        XCTAssertEqual(body, midPayload)

        wait(for: [done], timeout: 10)
        XCTAssertNil(serverErr)
        XCTAssertEqual(serverConn.outCipher?.chunkedAEAD, false)
    }

    /// T12 场景 C（负向安全护栏）：未协商分片的已加密连接上，对端在线缆
    /// 上写入带 FLAG_ENCRYPTED|FLAG_CHUNKED 的帧，recvFrame 必须以
    /// EBADMSG 拒收（分片守卫在解密之前，密钥是否匹配无关紧要）。
    func testUnnegotiatedChunkedFrameRejectedOverSocketpair() throws {
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        let (clientConn, serverConn) = (TCPConnection(fd: fds[0]), TCPConnection(fd: fds[1]))
        defer { clientConn.close(); serverConn.close() }

        let secretStr = String(repeating: "a", count: 64)
        let done = expectation(description: "server auth for negative case")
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
                                   preferAESGCM: flags & FLAG_SUPPORTS_AES_GCM != 0,
                                   preferChunkedAEAD: false)
        try clientConn.send(packet(type: .config,
                                   payload: SessionConfig(width: 1920, height: 1080, quality: 0).encode()))
        wait(for: [done], timeout: 10)
        XCTAssertNil(serverErr)

        // 用一把与真实会话无关的密钥构造分片帧，经 sendParts 原样写入
        // 线缆（绕过会话密封），模拟混淆或恶意的对端。
        let rogue = SessionCipher(key: SymmetricKey(size: .bits256),
                                  algorithm: .aesGCM, chunkedAEAD: true)
        let payload = Data(repeating: 0x33, count: 1024)
        let plain = PacketHeader(type: .frame, flags: 0, ptsMicros: 0,
                                 payloadLength: UInt32(payload.count)).encode()
        let sealed = rogue.sealChunked(header: plain, body: payload)
        try serverConn.sendParts([sealed.header] + sealed.parts)

        XCTAssertThrowsError(try clientConn.recvFrame()) { error in
            guard let e = error as? POSIXError else {
                return XCTFail("expected POSIXError(.EBADMSG), got \(error)")
            }
            XCTAssertEqual(e.code, .EBADMSG)
        }
    }
}
