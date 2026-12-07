import Foundation
import CryptoKit
import Security
import CommonCrypto

/// Writes secret bytes to `path` through a same-directory temp file that is
/// born 0600: `O_CREAT|O_EXCL` means the mode passed to open(2) is the only
/// permission the file ever had (a umask can only strip bits, never add them),
/// so there is no window in which the secret sits at 0644 waiting for a chmod —
/// the old write-then-chmod dance was exactly that window, and a crash between
/// the two steps left the key world-readable. fsync before rename so a power
/// cut cannot leave the target holding garbage, rename replaces the target
/// atomically (concurrent readers see the old file or the new one, never a half
/// file), and every failure path unlinks the temp file.
func writeSecretFileAtomically(_ data: Data, to path: String) throws {
    let ns = path as NSString
    let directory = ns.deletingLastPathComponent
    let tmp = (directory as NSString)
        .appendingPathComponent(".\(ns.lastPathComponent).tmp-\(UUID().uuidString)")
    let fd = Darwin.open(tmp, O_WRONLY | O_CREAT | O_EXCL, 0o600)
    guard fd >= 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    do {
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard var cursor = raw.baseAddress else { return }
            var written = 0
            while written < data.count {
                let n = Darwin.write(fd, cursor, data.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                // write(2) returning 0 on a regular file is a stuck I/O layer,
                // not progress; looping would spin forever.
                guard n > 0 else { throw POSIXError(.EIO) }
                written += n
                cursor = cursor.advanced(by: n)
            }
        }
        guard Darwin.fsync(fd) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    } catch {
        Darwin.close(fd)
        Darwin.unlink(tmp)
        throw error
    }
    guard Darwin.close(fd) == 0 else {
        Darwin.unlink(tmp)
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    guard Darwin.rename(tmp, path) == 0 else {
        Darwin.unlink(tmp)
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

/// Pre-shared key helpers.
///
/// There is no pairing handshake on the wire: both ends simply hold the same
/// bytes (see `resolveAuthKey` for the lookup order). So the first-run story is:
///
/// 1. the server generates a password on first start (`ensureKey`) and shows it in
///    the server panel together with a short fingerprint;
/// 2. the operator types that password into the client's host editor once; it is
///    saved per host (`keys/<host>_<port>`, 0600) and reused afterwards;
/// 3. both ends print the same fingerprint, which is how you confirm they agree.
///
/// The password is 8 characters from a 31-symbol alphabet (~40 bits). That is
/// fine for the Thunderbolt-bridge threat model (reaching the port already needs
/// physical access) and it is a *passphrase* to `resolveAuthKey`, so no protocol
/// change was needed. Rotating it means `keygen --force` on the server and
/// re-entering it on each client.
enum PSK {
    /// Lowercase + digits, with the lookalikes removed (0/o, 1/l/i): a password
    /// read off a screen or typed on another keyboard has no case to get wrong.
    static let alphabet = Array("23456789abcdefghjkmnpqrstuvwxyz")

    /// 16 hex chars of SHA-256, grouped for readability: `A1B2 C3D4 E5F6 0789`.
    static func fingerprint(_ key: Data) -> String {
        let digest = SHA256.hash(data: key)
        let hex = digest.prefix(8).map { String(format: "%02X", $0) }.joined()
        var out = ""
        for (index, ch) in hex.enumerated() {
            if index > 0 && index % 4 == 0 { out.append(" ") }
            out.append(ch)
        }
        return out
    }

    /// 8 lowercase characters from the 31-symbol alphabet (e.g. `k7m3p9qx`).
    static func makePassword() -> String {
        var bytes = [UInt8](repeating: 0, count: 8)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            // No practical failure mode on macOS; the fallback keeps a fresh
            // install usable instead of dead.
            bytes = (0..<8).map { _ in UInt8.random(in: 0...255) }
        }
        return String(bytes.map { alphabet[Int($0) % alphabet.count] })
    }

    static var defaultPath: String {
        (ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()) + "/.boltkvm-key"
    }

    /// First line of the key file, if any: the password the operator has to type.
    static func storedText() -> String? {
        guard let text = try? String(contentsOfFile: defaultPath, encoding: .utf8) else { return nil }
        let line = text.split(separator: "\n").first.map(String.init)?
            .trimmingCharacters(in: .whitespaces) ?? ""
        return line.isEmpty ? nil : line
    }

    /// Whatever the user typed: no separators, no case. `K7M3-P9QX`, `k7m3 p9qx`
    /// and `K7M3P9QX` all become the same password.
    static func normalize(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .filter { !$0.isWhitespace && $0 != "-" && $0 != "_" }
    }

    /// True when the string looks like a password this generator could produce.
    static func isGeneratedPassword(_ raw: String) -> Bool {
        let compact = normalize(raw)
        return compact.count == 8 && compact.allSatisfy { alphabet.contains($0) }
    }

    /// A 64-character hex string is a 256-bit static key: used as raw PSK bytes,
    /// not stretched (there is nothing to stretch). Both ends must paste the same
    /// 64 characters.
    static func isStaticKey(_ raw: String) -> Bool {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.count == 64 && t.allSatisfy { $0.isHexDigit }
    }

    /// 32 random bytes as lowercase hex, the "high-entropy" alternative to the
    /// 8-character password. 256 bits cannot be brute-forced offline at all, at
    /// the cost of being impossible to type by hand.
    static func makeStaticKey() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            bytes = (0..<32).map { _ in UInt8.random(in: 0...255) }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// Middle-truncated form for the settings panel: 64 characters do not fit
    /// next to the fingerprint, and the copy button carries the full value.
    static func shortKey(_ key: String) -> String {
        guard key.count > 20 else { return key }
        return String(key.prefix(8)) + "…" + String(key.suffix(6))
    }

    /// Replaces the key file with a fresh static key. Same 0600 file the rest of
    /// the code reads, so nothing else has to know which kind it is.
    @discardableResult
    static func writeStaticKey(to path: String = defaultPath) throws -> String {
        let key = makeStaticKey()
        try writeSecretFileAtomically(Data((key + "\n").utf8), to: path)
        return key
    }

    /// The 8-character alphabet is only ~40 bits, which is fine online (one guess
    /// per second) but weak offline if someone captures a handshake. Stretching it
    /// with PBKDF2 makes each offline guess expensive instead of ~1 µs. The
    /// iteration count follows the OWASP password-storage guidance for
    /// PBKDF2-SHA256 (600 000), which puts a single guess in the hundreds of
    /// milliseconds — slow enough that the 31^8 space is not worth tabulating
    /// offline either.
    ///
    /// Salt: an empty salt means the historical fixed salt (`boltkvm-psk-v1`).
    /// Since 0.17 the server hands the client a **per-deployment salt** in the
    /// auth challenge (R-4), so a precomputed table built against one
    /// deployment's handshake cannot be replayed against another. Both ends
    /// must derive the same key, so the salt has to travel before the response:
    /// new-format challenges carry it, old-format (32-byte) challenges mean the
    /// peer predates the change and the fixed salt is used.
    ///
    /// Changing salt or iteration count changes the derived key: both ends must
    /// run compatible versions, otherwise authentication fails with a "wrong
    /// password" error (the fingerprint panels show will not match).
    /// Fail closed on error: silently degrading to a single SHA-256 round would
    /// make every offline guess ~600 000 times cheaper while looking identical.
    static func stretch(_ password: String, salt: Data = Data()) -> Data? {
        let saltBytes = salt.isEmpty ? Array("boltkvm-psk-v1".utf8) : Array(salt)
        var out = [UInt8](repeating: 0, count: 32)
        let input = Array(normalize(password).utf8)
        let status = CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                                          input, input.count,
                                          saltBytes, saltBytes.count,
                                          CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                                          600_000,
                                          &out, out.count)
        guard status == kCCSuccess else { return nil }
        return Data(out)
    }

    /// Final auth key for whatever the user stores: a generated password is
    /// stretched (with the per-deployment salt when the handshake provided
    /// one), a 64-hex static key is used raw, anything else is UTF-8 bytes.
    /// `salt == nil` means "peer did not offer a salt" → legacy fixed salt.
    static func authKey(forSecret secret: String, salt: Data?) -> Data? {
        if isGeneratedPassword(secret) {
            return stretch(secret, salt: salt ?? Data())
        }
        let raw = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.count == 64, raw.allSatisfy({ $0.isHexDigit }) {
            var out = Data(capacity: 32)
            var i = raw.startIndex
            while i < raw.endIndex {
                let j = raw.index(i, offsetBy: 2)
                guard let b = UInt8(raw[i..<j], radix: 16) else { return Data(raw.utf8) }
                out.append(b)
                i = j
            }
            return out
        }
        return Data(secret.utf8)
    }

    static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    static func salt(fromHex hex: String) -> Data? {
        let t = hex.trimmingCharacters(in: .whitespaces)
        guard t.count == 32, t.allSatisfy({ $0.isHexDigit }) else { return nil }
        var out = Data(capacity: 16)
        var i = t.startIndex
        while i < t.endIndex {
            let j = t.index(i, offsetBy: 2)
            guard let b = UInt8(t[i..<j], radix: 16) else { return nil }
            out.append(b)
            i = j
        }
        return out
    }

    /// Second line of the key file: the per-deployment PBKDF2 salt, when one
    /// has been generated. Absent on files written before 0.17 and on static
    /// key files (raw keys do not stretch, so they need no salt).
    static func storedSalt(at path: String = defaultPath) -> Data? {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        let lines = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        guard lines.count >= 2 else { return nil }
        return salt(fromHex: lines[1])
    }

    /// Returns the deployment salt, generating and appending it to the key file
    /// on first use. Nil when there is no usable key file (nothing to protect)
    /// or the salt cannot be persisted — callers then fall back to the legacy
    /// fixed salt so authentication keeps working at the previous level.
    @discardableResult
    static func ensureSalt() -> Data? {
        if let existing = storedSalt() { return existing }
        guard let stored = storedText(), isGeneratedPassword(stored) else { return nil }
        var bytes = Data(count: 16)
        let status = bytes.withUnsafeMutableBytes { raw -> Int32 in
            guard let base = raw.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, 16, base)
        }
        guard status == errSecSuccess else { return nil }
        let path = defaultPath
        guard var text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        if !text.hasSuffix("\n") { text += "\n" }
        text += hex(bytes) + "\n"
        do {
            try writeSecretFileAtomically(Data(text.utf8), to: path)
            log("key: per-deployment PBKDF2 salt generated (R-4)")
            return bytes
        } catch {
            log("key: cannot persist PBKDF2 salt: \(error.localizedDescription); keeping legacy salt")
            return nil
        }
    }

    /// Writes a fresh password to `path` (0600) plus a fresh per-deployment
    /// salt line, and returns it. Used by the panel's "重新生成密码" button:
    /// rotating the key is exactly a new file plus a restart.
    static func writeNewPassword(to path: String = defaultPath) throws -> String {
        let password = makePassword()
        let salt = PSK.secureSalt()
        try writeSecretFileAtomically(Data((password + "\n" + PSK.hex(salt) + "\n").utf8), to: path)
        return password
    }

    /// 16 fresh random bytes for a new deployment salt.
    static func secureSalt() -> Data {
        var bytes = Data(count: 16)
        let status = bytes.withUnsafeMutableBytes { raw -> Int32 in
            guard let base = raw.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, 16, base)
        }
        if status != errSecSuccess {
            // Same fail-loud spirit as the nonce: an all-zero salt would defeat
            // the point, but a missing salt file must not take the panel down.
            log("key: SecRandomCopyBytes failed for salt (\(status)); refusing to persist a salt")
            return Data()
        }
        return bytes
    }

    /// Creates `~/.boltkvm-key` when neither `--key`, `$BOLTKVM_KEY` nor the file
    /// provide one. Returns the password it wrote, or nil if a key already exists
    /// or writing failed. Never called with `--insecure`: that mode stays explicit.
    @discardableResult
    static func ensureKey(args: [String]) -> String? {
        if resolveAuthKey(args) != nil { return nil }
        let password = makePassword()
        let salt = PSK.secureSalt()
        let path = defaultPath
        do {
            try writeSecretFileAtomically(Data((password + "\n" + PSK.hex(salt) + "\n").utf8), to: path)
        } catch {
            log("key: cannot write \(path): \(error.localizedDescription)")
            return nil
        }
        return password
    }
}

extension CLI {
    /// `boltkvm keygen [--path <file>] [--force]`
    public static func runKeygen(_ args: [String]) {
        let custom = argValue(args, "--path", "")
        let path = custom.isEmpty ? PSK.defaultPath : custom
        let force = args.contains("--force")
        if FileManager.default.fileExists(atPath: path) && !force {
            log("\(path) already exists; pass --force to replace it (every client will have to re-enter the password)")
            exit(1)
        }
        let password = PSK.makePassword()
        let salt = PSK.secureSalt()
        do {
            try (password + "\n" + PSK.hex(salt) + "\n").write(toFile: path, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        } catch {
            log("keygen: cannot write \(path): \(error.localizedDescription)")
            exit(1)
        }
        // The handshake uses the stretched key, so the fingerprint shown here has
        // to be the stretched one too: otherwise "both ends must show the same
        // fingerprint" can never hold. The fingerprint uses the SAME salt that
        // was written to the file (line 2); a 0.17+ client receives it from the
        // auth challenge and derives the identical key.
        let key = salt.isEmpty
            ? (PSK.stretch(password) ?? Data())
            : (PSK.stretch(password, salt: salt) ?? Data())
        print("wrote \(path) (0600)")
        print("connection password \(password)")
        print("fingerprint \(PSK.fingerprint(key))")
        print("""
        type the password once in the controller's host editor; both ends must show the \
        same fingerprint
        """)
    }
}
