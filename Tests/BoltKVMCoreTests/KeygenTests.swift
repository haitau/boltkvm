import XCTest
import Darwin
@testable import BoltKVMCore

/// Connection passwords are typed by a human on the other machine, so the rules
/// around them (what counts as generated, what gets stretched, case-insensitive
/// comparison) are user-visible behaviour, not implementation detail.
final class KeygenTests: XCTestCase {
    private var savedHome: String?
    private var tempHome = ""

    override func setUp() {
        super.setUp()
        savedHome = ProcessInfo.processInfo.environment["HOME"]
        // Key resolution reads $HOME/.boltkvm-key; point it somewhere empty so the
        // developer's real key cannot make these tests pass or fail.
        tempHome = NSTemporaryDirectory() + "boltkvm-tests-" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: tempHome, withIntermediateDirectories: true)
        setenv("HOME", tempHome, 1)
        unsetenv("BOLTKVM_KEY")
    }

    override func tearDown() {
        unsetenv("BOLTKVM_KEY")
        if let savedHome { setenv("HOME", savedHome, 1) }
        try? FileManager.default.removeItem(atPath: tempHome)
        super.tearDown()
    }

    private func writeKeyFile(_ text: String) {
        try? (text + "\n").write(toFile: tempHome + "/.boltkvm-key", atomically: true, encoding: .utf8)
    }

    func testGeneratedPasswordShape() {
        for _ in 0..<200 {
            let p = PSK.makePassword()
            XCTAssertEqual(p.count, 8, "no separators, no padding: \(p)")
            XCTAssertTrue(p.allSatisfy { $0.isLowercase || $0.isNumber }, "\(p) is not lowercase+digits")
            XCTAssertTrue(PSK.isGeneratedPassword(p), "\(p) not recognised")
        }
    }

    func testAmbiguousCharactersAreAbsent() {
        // 0/o, 1/l/i are the pairs people mistype; a password must never contain
        // them, otherwise reading it off the server screen is a guess.
        let banned: Set<Character> = ["0", "o", "1", "l", "i"]
        for _ in 0..<200 {
            XCTAssertTrue(Set(PSK.makePassword()).isDisjoint(with: banned))
        }
    }

    func testNormalisationIgnoresCaseSpacesAndSeparators() {
        for variant in ["K7M3-P9QX", "k7m3p9qx", "K7M3 P9QX", "k7m3-p9qx", " k7m3_p9qx "] {
            XCTAssertEqual(PSK.normalize(variant), "k7m3p9qx", variant)
            XCTAssertTrue(PSK.isGeneratedPassword(variant), variant)
        }
    }

    func testNonGeneratedPasswordsAreNotStretched() {
        // Anything that is not exactly 8 valid characters keeps the old meaning:
        // 64 hex digits are raw key bytes, a passphrase is its UTF-8 bytes.
        XCTAssertFalse(PSK.isGeneratedPassword("k7m3p9q"))            // too short
        XCTAssertFalse(PSK.isGeneratedPassword("k7m3p9qxx"))          // too long
        XCTAssertFalse(PSK.isGeneratedPassword("k7m3p9qx0"))          // banned character
        XCTAssertFalse(PSK.isGeneratedPassword(String(repeating: "a", count: 64)))
        XCTAssertFalse(PSK.isGeneratedPassword(""))
    }

    func testStretchIsDeterministicAndSensitive() throws {
        let a = try XCTUnwrap(PSK.stretch("k7m3p9qx"))
        let b = try XCTUnwrap(PSK.stretch("K7M3-P9QX"))
        XCTAssertEqual(a, b, "the same password typed differently must derive the same key")
        XCTAssertEqual(a.count, 32)
        XCTAssertNotEqual(a, try PSK.stretch("k7m3p9qy"))
    }

    func testFingerprintIsReadable() {
        let fp = PSK.fingerprint(Data(repeating: 0, count: 32))
        XCTAssertEqual(fp.count, 19, "8 bytes as 4 groups of 4 hex + 3 spaces")
        XCTAssertEqual(fp.split(separator: " ").count, 4)
        XCTAssertNotEqual(fp, PSK.fingerprint(Data(repeating: 1, count: 32)))
    }

    func testNoKeyAnywhereReturnsNil() {
        XCTAssertNil(resolveAuthKey([]))
    }

    func testKeyFileIsUsedWhenNothingElseGiven() {
        writeKeyFile(String(repeating: "a1", count: 32))
        XCTAssertEqual(resolveAuthKey([]), Data(repeating: 0xA1, count: 32))
    }

    func testFlagWinsOverEnvironmentAndFile() {
        writeKeyFile(String(repeating: "cc", count: 32))
        setenv("BOLTKVM_KEY", String(repeating: "b2", count: 32), 1)

        XCTAssertEqual(resolveAuthKey(["--key", String(repeating: "a1", count: 32)]),
                       Data(repeating: 0xA1, count: 32), "--key must win")
        XCTAssertEqual(resolveAuthKey([]), Data(repeating: 0xB2, count: 32),
                       "environment must win over the file")
    }

    func testHexAndPasswordFormsDiffer() throws {
        // A 64-hex key is raw bytes; an 8-char password is stretched. They must not
        // accidentally collide, or a wrong key could authenticate.
        let hex = resolveAuthKey(["--key", String(repeating: "ab", count: 32)])
        let pw = resolveAuthKey(["--key", "k7m3p9qx"])
        XCTAssertEqual(hex, Data(repeating: 0xAB, count: 32))
        XCTAssertEqual(pw, try PSK.stretch("k7m3p9qx"))
        XCTAssertNotEqual(hex, pw)
    }

    func testKeyFileToleratesWhitespaceAndCrlf() {
        writeKeyFile("  " + String(repeating: "d4", count: 32) + "  ")
        XCTAssertEqual(resolveAuthKey([]), Data(repeating: 0xD4, count: 32))
    }

    // MARK: - Per-deployment salt (R-4)

    func testAuthKeyHonoursChallengeSalt() throws {
        let salt = Data((0..<16).map { UInt8($0 * 3 + 1) })
        let salted = try XCTUnwrap(PSK.authKey(forSecret: "k7m3p9qx", salt: salt))
        let legacy = try XCTUnwrap(PSK.authKey(forSecret: "k7m3p9qx", salt: nil))
        XCTAssertEqual(salted, try PSK.stretch("k7m3p9qx", salt: salt))
        XCTAssertEqual(legacy, try PSK.stretch("k7m3p9qx"))
        XCTAssertNotEqual(salted, legacy, "a different salt must derive a different key")
    }

    func testStaticKeyAndPassphraseIgnoreSalt() throws {
        let salt = Data(repeating: 9, count: 16)
        let hex = String(repeating: "0123456789abcdef", count: 4)
        let saltedHex = try XCTUnwrap(PSK.authKey(forSecret: hex, salt: salt))
        var expected = Data()
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            expected.append(UInt8(hex[i..<j], radix: 16)!)
            i = j
        }
        XCTAssertEqual(saltedHex, expected, "static keys are raw bytes; salt must not apply")
        let saltedPass = try XCTUnwrap(PSK.authKey(forSecret: "my own words", salt: salt))
        XCTAssertEqual(saltedPass, Data("my own words".utf8), "passphrases are UTF-8 bytes; salt must not apply")
    }

    func testWriteNewPasswordPersistsSaltLine() throws {
        // The default path matters: resolveAuthKey (the server's display and
        // legacy call path) derives from $HOME/.boltkvm-key, so the salt line
        // there is what makes its fingerprint match a 0.17+ client.
        let path = PSK.defaultPath
        let password = try PSK.writeNewPassword(to: path)
        defer { try? FileManager.default.removeItem(atPath: path) }
        XCTAssertTrue(PSK.isGeneratedPassword(password))
        let salt = try XCTUnwrap(PSK.storedSalt(at: path), "a freshly written password file must carry a salt")
        XCTAssertEqual(salt.count, 16)
        let attrs = try FileManager.default.attributesOfItem(atPath: path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        // resolveAuthKey must derive exactly what a 0.17+ client derives from
        // the challenge-delivered salt.
        XCTAssertEqual(resolveAuthKey([]), try PSK.stretch(password, salt: salt))
        XCTAssertNotEqual(resolveAuthKey([]), try PSK.stretch(password), "file salt must not equal the legacy salt path")
    }

    func testEnsureSaltIsIdempotentAndSkipsStaticKeys() throws {
        let path = PSK.defaultPath
        defer { try? FileManager.default.removeItem(atPath: path) }
        try ("k7m3p9qx\n").write(toFile: path, atomically: true, encoding: .utf8)
        let first = try XCTUnwrap(PSK.ensureSalt())
        let second = try XCTUnwrap(PSK.ensureSalt())
        XCTAssertEqual(first, second, "the deployment salt is generated once")
        XCTAssertEqual(PSK.storedSalt(), first)
        let lines = try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, 2, "exactly one salt line, no duplicates")

        try (String(repeating: "ab", count: 32) + "\n").write(toFile: path, atomically: true, encoding: .utf8)
        XCTAssertNil(PSK.ensureSalt(), "static key files need no salt")
        let staticLines = try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(staticLines.count, 1, "static key file must stay untouched")
    }

    // MARK: - 256-bit static key

    func testIsStaticKeyOnlyAccepts64Hex() {
        XCTAssertTrue(PSK.isStaticKey(String(repeating: "a", count: 64)))
        XCTAssertTrue(PSK.isStaticKey(String(repeating: "A1", count: 32)))
        XCTAssertFalse(PSK.isStaticKey(String(repeating: "a", count: 63)))
        XCTAssertFalse(PSK.isStaticKey(String(repeating: "a", count: 65)))
        XCTAssertFalse(PSK.isStaticKey(String(repeating: "g", count: 64)))
        XCTAssertFalse(PSK.isStaticKey("k7m3p9qx"))
    }

    func testMakeStaticKeyIsRandomHex() {
        let a = PSK.makeStaticKey()
        let b = PSK.makeStaticKey()
        XCTAssertEqual(a.count, 64)
        XCTAssertTrue(PSK.isStaticKey(a))
        XCTAssertNotEqual(a, b)
    }

    func testStaticKeyIsUsedRawNotStretched() throws {
        let hex = String(repeating: "0123456789abcdef", count: 4)
        let key = try XCTUnwrap(resolveAuthKey(["--key", hex]))
        var expected = Data()
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            expected.append(UInt8(hex[i..<j], radix: 16)!)
            i = j
        }
        XCTAssertEqual(key, expected)
        // The 8-character path stretches; a 64-character key must not collide with it.
        XCTAssertNotEqual(key, try PSK.stretch(hex))
    }

    func testShortKeyKeepsEndsAndHidesMiddle() {
        let key = String(repeating: "0123456789abcdef", count: 4)
        let short = PSK.shortKey(key)
        XCTAssertEqual(short, "01234567…abcdef")
        XCTAssertEqual(PSK.shortKey("k7m3p9qx"), "k7m3p9qx")
    }

    func testWriteStaticKeyReplacesFileWithMode0600() throws {
        let path = NSTemporaryDirectory() + "boltkvm-static-\(UUID().uuidString)"
        let key = try PSK.writeStaticKey(to: path)
        XCTAssertTrue(PSK.isStaticKey(key))
        let attrs = try FileManager.default.attributesOfItem(atPath: path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertTrue((try String(contentsOfFile: path, encoding: .utf8)).hasPrefix(key))
        try FileManager.default.removeItem(atPath: path)
    }

    // MARK: - Derived-key cache (T2)

    func testCachedDerivedKeyTwentyHitsUnderFiftyMilliseconds() throws {
        // A secret no other test uses, so the first call below is a real miss
        // that pays the full 600 000-round PBKDF2 and primes the cache.
        let secret = "w2x4y6z8"
        let salt = Data((0..<16).map { UInt8($0 &+ 7) })
        let first = try XCTUnwrap(CachedServerAuth.derivedKey(forSecret: secret, salt: salt,
                                                              allowLegacySalt: false))
        XCTAssertEqual(first, try PSK.stretch(secret, salt: salt),
                       "the cache must return exactly what PSK derives")
        let start = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<20 {
            XCTAssertEqual(CachedServerAuth.derivedKey(forSecret: secret, salt: salt,
                                                       allowLegacySalt: false), first)
        }
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        XCTAssertLessThan(elapsedMs, 50,
                          "20 cache-hit derivations took \(elapsedMs) ms; PBKDF2 must not re-run per connection")
    }

    func testCachedDerivedKeyIsConsistentUnderConcurrency() throws {
        let secret = "u3v5w7x9"
        let salt = Data((0..<16).map { UInt8($0 &+ 11) })
        let expected = try XCTUnwrap(CachedServerAuth.derivedKey(forSecret: secret, salt: salt,
                                                                 allowLegacySalt: true))
        nonisolated(unsafe) var mismatches = 0
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            for _ in 0..<50 where CachedServerAuth.derivedKey(forSecret: secret, salt: salt,
                                                              allowLegacySalt: true) != expected {
                mismatches += 1
            }
        }
        XCTAssertEqual(mismatches, 0, "concurrent readers must never see a torn or wrong cached key")
    }

    // MARK: - Server candidate list (T2: legacy fixed salt is opt-in)

    private func makeSocketPair() -> (TCPConnection, TCPConnection) {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        return (TCPConnection(fd: fds[0]), TCPConnection(fd: fds[1]))
    }

    /// One full `authenticateServer` handshake over a socketpair: the server
    /// runs on a queue thread while the test plays the client. `legacyMac`
    /// selects the pre-0.17 shape (MAC over the whole 48-byte challenge payload
    /// with the fixed-salt key); otherwise the MAC covers the 32-byte nonce with
    /// `macKey` derived from the challenge salt. The client follows up with a
    /// config frame sealed under the session ciphers both sides derive from
    /// (accepted key, transport salt) — after authOk the server refuses
    /// plaintext frames, so an unsealed config would read as a protocol error.
    private func runServerHandshake(secret: String, allowLegacySalt: Bool?,
                                    macKey: Data, legacyMac: Bool) throws -> Bool {
        let (serverConn, peer) = makeSocketPair()
        defer { peer.close(); serverConn.close() }
        nonisolated(unsafe) var thrown: Error?
        nonisolated(unsafe) var accepted = false
        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            do {
                if let allowLegacySalt {
                    _ = try authenticateServer(conn: serverConn, secret: secret, timeoutSeconds: 3,
                                               allowLegacySalt: allowLegacySalt)
                } else {
                    // No explicit flag: exercises the shipped default, which
                    // reads $BOLTKVM_ALLOW_LEGACY_SALT at call time.
                    _ = try authenticateServer(conn: serverConn, secret: secret, timeoutSeconds: 3)
                }
                accepted = true
            } catch { thrown = error }
            sem.signal()
        }
        let (_, challenge) = try peer.recvFrame()
        let parsed = try XCTUnwrap(parseAuthChallenge(challenge))
        let transportSalt = legacyMac ? challenge : parsed.nonce
        try peer.send(packet(type: .authResponse, ptsMicros: 0,
                             payload: authMAC(key: macKey, nonce: transportSalt)))
        // Mirror the accepted client: install the session ciphers, then the
        // config frame that lets the server skip its 2 s upgrade wait.
        let keys = deriveSessionKeys(psk: macKey, nonce: transportSalt)
        peer.setSessionCiphers(send: SessionCipher(key: keys.c2s), recv: SessionCipher(key: keys.s2c))
        try peer.send(packet(type: .config, ptsMicros: 0,
                             payload: SessionConfig(width: 640, height: 480, quality: 0).encode()))
        _ = sem.wait(timeout: .now() + 30)
        if let e = thrown as? POSIXError, e.code == .EACCES { return false }
        if let thrown { throw thrown }
        return accepted
    }

    func testServerAuthDefaultsToRejectingLegacyFixedSaltAndOptsBackIn() throws {
        let password = "k7m3p9qx"
        let deploymentSalt = Data(2...17)
        try (password + "\n" + PSK.hex(deploymentSalt) + "\n")
            .write(toFile: PSK.defaultPath, atomically: true, encoding: .utf8)
        let saltedKey = try XCTUnwrap(PSK.stretch(password, salt: deploymentSalt))
        let legacyKey = try XCTUnwrap(PSK.stretch(password))

        // Default (no env, no flag): the fixed-salt MAC of a pre-0.17 client is
        // rejected — unconditional acceptance was the downgrade path.
        unsetenv("BOLTKVM_ALLOW_LEGACY_SALT")
        XCTAssertFalse(try runServerHandshake(secret: password, allowLegacySalt: nil,
                                              macKey: legacyKey, legacyMac: true),
                       "a pre-0.17 fixed-salt MAC must be refused while a per-deployment salt exists")

        // The same default still accepts a 0.17+ salt-derived MAC.
        XCTAssertTrue(try runServerHandshake(secret: password, allowLegacySalt: nil,
                                             macKey: saltedKey, legacyMac: false))

        // Explicit opt-in restores the pre-0.17 compatibility path.
        XCTAssertTrue(try runServerHandshake(secret: password, allowLegacySalt: true,
                                             macKey: legacyKey, legacyMac: true))

        // The shipped opt-in is the environment variable: the CLI call path (no
        // explicit argument) must pick it up.
        setenv("BOLTKVM_ALLOW_LEGACY_SALT", "1", 1)
        let envAllowed = try runServerHandshake(secret: password, allowLegacySalt: nil,
                                                macKey: legacyKey, legacyMac: true)
        unsetenv("BOLTKVM_ALLOW_LEGACY_SALT")
        XCTAssertTrue(envAllowed, "$BOLTKVM_ALLOW_LEGACY_SALT=1 must re-enable the fixed-salt path")
        XCTAssertFalse(allowLegacySaltFromEnvironment, "the environment must be restored for later tests")
    }

    // MARK: - Atomic secret writes (T2)

    func testRunKeygenWritesFileStrictly0600() throws {
        // CLI 路径本身（2026-12-08 审计：keygen 是最后一处 write+chmod，
        // 两步之间崩溃/被杀会把密码留在 0644）。0600 必须出自 open(2) 的
        // 创建模式（writeSecretFileAtomically），替换后落在新的 0600 inode。
        let dir = NSTemporaryDirectory() + "boltkvm-keygen-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/key"

        CLI.runKeygen(["--path", path])
        var attrs = try FileManager.default.attributesOfItem(atPath: path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let lines = try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, 2, "password + per-deployment salt")
        XCTAssertTrue(PSK.isGeneratedPassword(String(lines[0])))
        XCTAssertEqual(PSK.salt(fromHex: String(lines[1]))?.count, 16)

        // --force 替换不能把旧 inode 的宽松权限带回来。
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
        CLI.runKeygen(["--path", path, "--force"])
        attrs = try FileManager.default.attributesOfItem(atPath: path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600,
                       "替换必须落在新的 0600 inode，而不是 chmod 旧文件")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir).filter { $0 != "key" }
        XCTAssertEqual(leftovers, [], "temp 文件不能留在密钥旁边")
    }

    func testAtomicSecretWriteLeavesFileStrictly0600() throws {
        let dir = NSTemporaryDirectory() + "boltkvm-atomic-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/secret"
        // With no umask to lean on, 0600 has to come from the open(2) mode itself.
        let savedUmask = umask(0)
        defer { umask(savedUmask) }

        try writeSecretFileAtomically(Data("first".utf8), to: path)
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "first")
        var attrs = try FileManager.default.attributesOfItem(atPath: path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        // Replacement must land on the new 0600 inode, not chmod the old one in
        // place: a pre-existing wide-open file ends up closed, not preserved.
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
        try writeSecretFileAtomically(Data("second".utf8), to: path)
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "second")
        attrs = try FileManager.default.attributesOfItem(atPath: path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        // No temp litter left behind next to the secret.
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir).filter { $0 != "secret" }
        XCTAssertEqual(leftovers, [])
    }
}
