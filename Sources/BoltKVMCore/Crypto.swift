import Foundation
import CryptoKit
import Security

// MARK: - Auth
//
// The server listens on the Thunderbolt bridge only by default, and unless it is
// started with --insecure it also requires a pre-shared key: it sends a 32-byte
// nonce and expects HMAC-SHA256(key, nonce) back.
//
// Key resolution order: --key, $BOLTKVM_KEY, ~/.boltkvm-key (first non-empty
// line). A 64-char hex string is decoded as raw bytes, anything else is hashed
// as UTF-8 so a passphrase works too.

/// The raw stored secret (first line of the key file / `--key` / `$BOLTKVM_KEY`)
/// before any stretching. R-4: the auth key is derived **at challenge time**
/// from this secret plus the salt the challenge carries, so the client needs
/// the raw bytes, not a pre-stretched key.
func resolveAuthSecret(_ args: [String]) -> String? {
    var candidates: [String] = []
    let flag = argValue(args, "--key", "")
    if !flag.isEmpty { candidates.append(flag) }
    if let env = ProcessInfo.processInfo.environment["BOLTKVM_KEY"], !env.isEmpty { candidates.append(env) }
    let path = (ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()) + "/.boltkvm-key"
    if let text = try? String(contentsOfFile: path, encoding: .utf8) {
        let line = (text.split(separator: "\n").first.map(String.init) ?? "").trimmingCharacters(in: .whitespaces)
        if !line.isEmpty { candidates.append(line) }
    }
    return candidates.first
}

/// Final auth key for display and legacy call paths. Salt-aware when the key
/// file carries a per-deployment salt (line 2, written since 0.17): generated
/// passwords are stretched with it, so the server panel and logs show the
/// fingerprint a 0.17+ client will actually derive.
func resolveAuthKey(_ args: [String]) -> Data? {
    // A salt only belongs to the key file (the deployment that generated it);
    // --key and $BOLTKVM_KEY have no salt context and use the legacy salt.
    let path = (ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()) + "/.boltkvm-key"
    let usesFile = argValue(args, "--key", "").isEmpty
        && (ProcessInfo.processInfo.environment["BOLTKVM_KEY"] ?? "").isEmpty
    let fileSalt: Data? = usesFile ? PSK.storedSalt() : nil
    guard let secret = resolveAuthSecret(args) else { return nil }
    return PSK.authKey(forSecret: secret, salt: fileSalt)
}

// MARK: - Auth challenge format (R-4)
//
// Legacy challenge payload: the 32-byte nonce, nothing else — every version
// ever shipped reads it that way. New-format payload (0.17+): nonce(32) +
// per-deployment PBKDF2 salt(16) = 48 bytes. Length disambiguates, so an old
// client seeing 48 bytes just HMACs the whole thing (wrong per the new server,
// which accepts it through the legacy path), and a new client seeing 32 bytes
// knows the peer has no salt and falls back to the legacy derivation.

func authChallengePayload(nonce: Data, salt: Data?) -> Data {
    var d = nonce
    if let salt { d.append(salt) }
    return d
}

func parseAuthChallenge(_ payload: Data) -> (nonce: Data, salt: Data?)? {
    switch payload.count {
    case 32:
        return (payload, nil)
    case 48:
        return (payload.prefix(32), payload.suffix(16))
    default:
        return nil
    }
}

func authMAC(key: Data, nonce: Data) -> Data {
    Data(HMAC<SHA256>.authenticationCode(for: nonce, using: SymmetricKey(data: key)))
}

func authMACMatches(_ a: Data, _ b: Data) -> Bool {
    guard a.count == b.count else { return false }
    var diff: UInt8 = 0
    for (x, y) in zip(a, b) { diff |= x ^ y }
    return diff == 0
}

/// Auth challenge nonce and HKDF salt. Fail closed: a zero nonce would freeze
/// the session-key HKDF salt (and with it every session key for that PSK)
/// across connections, so a SecRandomCopyBytes failure aborts the handshake
/// instead of silently degrading to predictable keys.
func secureRandomNonce(_ count: Int = 32) throws -> Data {
    var d = Data(count: count)
    let status = d.withUnsafeMutableBytes { raw -> Int32 in
        guard let base = raw.baseAddress else { return errSecParam }
        return SecRandomCopyBytes(kSecRandomDefault, count, base)
    }
    guard status == errSecSuccess else {
        throw NSError(domain: "boltkvm", code: 2100,
                      userInfo: [NSLocalizedDescriptionKey: "SecRandomCopyBytes failed (\(status))"])
    }
    return d
}

// MARK: - Session encryption

/// Set in PacketHeader.flags when the payload is AEAD-sealed.
let FLAG_ENCRYPTED: UInt8 = 0x2
/// Set in PacketHeader.flags (with FLAG_ENCRYPTED) when the payload is
/// chunked-AEAD (T12): `[ciphertext][tag]` pairs, one per ≤256 KiB plaintext
/// slice — see `SessionCipher.sealChunked`. Only ever produced after both
/// ends negotiated FLAG_SUPPORTS_CHUNKED_AEAD; a peer that did not negotiate
/// it never emits this bit, and a receiver that did not must reject the frame
/// (it cannot derive the per-chunk counter layout).
let FLAG_CHUNKED: UInt8 = 0x4

/// Session keys derived from the same PSK the HMAC handshake used, salted with
/// the server's challenge nonce — no extra round trip, and a fresh key per
/// connection because the nonce is random.
/// `extra` is the X25519 shared secret when the session upgraded to forward
/// secrecy; empty for a plain PSK session (old servers, --insecure).
func deriveSessionKeys(psk: Data, nonce: Data,
                       extra: Data = Data()) -> (c2s: SymmetricKey, s2c: SymmetricKey) {
    var ikmBytes = psk
    ikmBytes.append(extra)
    let ikm = SymmetricKey(data: ikmBytes)
    let c2s = HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: nonce,
                                     info: Data("boltkvm c2s".utf8), outputByteCount: 32)
    let s2c = HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: nonce,
                                     info: Data("boltkvm s2c".utf8), outputByteCount: 32)
    return (c2s, s2c)
}

/// One direction of the encrypted stream. The header stays clear (it carries the
/// framing) but is authenticated as AAD, so type/length tampering is rejected.
/// Nonce is a 64-bit counter in the last 8 bytes; TCP is ordered, so both ends
/// stay in step without a replay window.
final class SessionCipher {
    enum Algorithm: Equatable {
        case chachaPoly
        case aesGCM
    }

    let algorithm: Algorithm
    /// Negotiated via FLAG_SUPPORTS_CHUNKED_AEAD (T12): this cipher may seal
    /// large frames with `sealChunked` and must accept FLAG_CHUNKED frames on
    /// open. Off by default so pre-T12 call sites and QUIC per-stream
    /// sub-ciphers keep the monolithic format byte for byte.
    let chunkedAEAD: Bool
    private let key: SymmetricKey
    private var counter: UInt64 = 0
    /// The counter must advance exactly once per sealed frame (and per chunk,
    /// in wire order, for chunked frames) and in the same order the bytes hit
    /// the wire; two senders on one connection would otherwise reuse a nonce
    /// (fatal for AEAD) or hand the peer counters in the wrong order.
    private let lock = NSLock()

    init(key: SymmetricKey, algorithm: Algorithm = .chachaPoly, chunkedAEAD: Bool = false) {
        self.key = key
        self.algorithm = algorithm
        self.chunkedAEAD = chunkedAEAD
    }

    private func nextNonceBytes() -> Data {
        var bytes = Data(count: 12)
        var c = counter.bigEndian
        bytes.withUnsafeMutableBytes { dst in
            withUnsafeBytes(of: &c) { src in
                dst.baseAddress!.advanced(by: 4).copyMemory(from: src.baseAddress!, byteCount: 8)
            }
        }
        counter &+= 1
        return bytes
    }

    func seal(_ frame: Data) -> Data {
        lock.lock()
        defer { lock.unlock() }
        guard frame.count >= HEADER_SIZE else { return frame }
        var header = Data(frame.prefix(HEADER_SIZE))
        let body = frame.dropFirst(HEADER_SIZE)
        header[6] |= FLAG_ENCRYPTED
        let newLength = UInt32(body.count + 16)
        header.replaceSubrange(8..<12, with: withUnsafeBytes(of: newLength.bigEndian) { Data($0) })
        let nonceBytes = nextNonceBytes()
        let ciphertext: Data
        let tag: Data
        switch algorithm {
        case .chachaPoly:
            let sealed = try! ChaChaPoly.seal(body, using: key,
                                              nonce: try! ChaChaPoly.Nonce(data: nonceBytes),
                                              authenticating: header)
            ciphertext = sealed.ciphertext
            tag = sealed.tag
        case .aesGCM:
            let sealed = try! AES.GCM.seal(body, using: key,
                                           nonce: try! AES.GCM.Nonce(data: nonceBytes),
                                           authenticating: header)
            ciphertext = sealed.ciphertext
            tag = sealed.tag
        }
        var out = Data(capacity: HEADER_SIZE + ciphertext.count + 16)
        out.append(header)
        out.append(ciphertext)
        out.append(tag)
        return out
    }

    /// Split-input variant of `seal(_:)` for the frame fast path (T4): encrypts
    /// `body` directly and returns the three wire pieces separately, so a large
    /// frame never has to exist as `header + payload` or
    /// `header + ciphertext + tag` on the way out. Written back-to-back, the
    /// pieces are byte-identical to what `seal(packet(...))` produced: the
    /// header carries FLAG_ENCRYPTED and the sealed length (body + 16) exactly
    /// as before, the nonce is the same per-frame counter, and the tag is last.
    /// Peers as old as v0.18.0 therefore cannot tell the paths apart.
    /// Callers must hold `TCPConnection.sendLock` across this call and the
    /// write, so the counter advances in wire order exactly like `seal(_:)`.
    func seal(header plainHeader: Data, body: Data) -> (header: Data, ciphertext: Data, tag: Data) {
        lock.lock()
        defer { lock.unlock() }
        guard plainHeader.count >= HEADER_SIZE else {
            // Mirrors `seal(_:)`'s short-frame passthrough: undecorable input
            // goes out unchanged rather than crashing the send path.
            return (plainHeader, body, Data())
        }
        var hdr = plainHeader
        hdr[6] |= FLAG_ENCRYPTED
        let newLength = UInt32(body.count + 16)
        hdr.replaceSubrange(8..<12, with: withUnsafeBytes(of: newLength.bigEndian) { Data($0) })
        let nonceBytes = nextNonceBytes()
        switch algorithm {
        case .chachaPoly:
            let sealed = try! ChaChaPoly.seal(body, using: key,
                                              nonce: try! ChaChaPoly.Nonce(data: nonceBytes),
                                              authenticating: hdr)
            return (hdr, sealed.ciphertext, sealed.tag)
        case .aesGCM:
            let sealed = try! AES.GCM.seal(body, using: key,
                                           nonce: try! AES.GCM.Nonce(data: nonceBytes),
                                           authenticating: hdr)
            return (hdr, sealed.ciphertext, sealed.tag)
        }
    }

    static let nonceSize = 12

    // MARK: Chunked AEAD (T12)

    /// Plaintext slice size for chunked sealing. 256 KiB bounds every
    /// CryptoKit input/output allocation to a size the allocator recycles
    /// cheaply, so 60 fps of multi-MB video frames no longer fault in a fresh
    /// multi-MB buffer per frame on either end.
    static let aeadChunkSize = 262_144

    static func chunkCount(plaintextLength: Int) -> Int {
        max(1, (plaintextLength + aeadChunkSize - 1) / aeadChunkSize)
    }

    /// Inverse of the chunked wire layout: a chunked payload of
    /// `sealedLength` bytes holds n = ceil(pt / chunkSize) chunks and
    /// `sealedLength - 16*n` plaintext bytes. The equation has at most one
    /// solution (16 ≪ chunkSize), so both ends derive identical chunk
    /// boundaries from `payloadLength` alone — no per-chunk length prefixes
    /// on the wire. Returns nil when no consistent layout exists.
    static func chunkedPlaintextLength(sealedLength: Int) -> Int? {
        guard sealedLength > 16 else { return nil }
        let n = max(1, (sealedLength + aeadChunkSize + 15) / (aeadChunkSize + 16))
        let pt = sealedLength - 16 * n
        guard pt > 0, (pt + aeadChunkSize - 1) / aeadChunkSize == n else { return nil }
        return pt
    }

    /// Per-chunk AAD: the frame header (which already commits to the total
    /// sealed length and the FLAG_CHUNKED bit) plus the chunk's position. A
    /// chunk replayed at a different index, in a different frame, or in a
    /// truncated stream therefore fails authentication.
    private static func chunkAAD(header: Data, index: Int, count: Int) -> Data {
        var aad = header
        var idx = UInt32(index).bigEndian
        var cnt = UInt32(count).bigEndian
        withUnsafeBytes(of: &idx) { aad.append(contentsOf: $0) }
        withUnsafeBytes(of: &cnt) { aad.append(contentsOf: $0) }
        return aad
    }

    /// Chunked counterpart of `seal(header:body:)` (T12). Seals `body` in
    /// `aeadChunkSize` slices — one counter nonce and one 16-byte tag per
    /// slice — and returns the rewritten header plus the flat
    /// `[ct₀, tag₀, ct₁, tag₁, …]` part list for scatter-gather writes. The
    /// nonce counter advances once per chunk in wire order, exactly the order
    /// `openChunked` re-derives it. Callers hold `TCPConnection.sendLock`
    /// across this call and the write, as with `seal(header:body:)`.
    func sealChunked(header plainHeader: Data, body: Data) -> (header: Data, parts: [Data]) {
        lock.lock()
        defer { lock.unlock() }
        var hdr = plainHeader
        hdr[6] |= FLAG_ENCRYPTED | FLAG_CHUNKED
        let count = Self.chunkCount(plaintextLength: body.count)
        let sealedLength = UInt32(body.count + 16 * count)
        hdr.replaceSubrange(8..<12, with: withUnsafeBytes(of: sealedLength.bigEndian) { Data($0) })
        var parts: [Data] = []
        parts.reserveCapacity(count * 2)
        for i in 0..<count {
            let aad = Self.chunkAAD(header: hdr, index: i, count: count)
            let slice = body.dropFirst(i * Self.aeadChunkSize).prefix(Self.aeadChunkSize)
            let nonceBytes = nextNonceBytes()
            switch algorithm {
            case .chachaPoly:
                let sealed = try! ChaChaPoly.seal(slice, using: key,
                                                  nonce: try! ChaChaPoly.Nonce(data: nonceBytes),
                                                  authenticating: aad)
                parts.append(sealed.ciphertext)
                parts.append(sealed.tag)
            case .aesGCM:
                let sealed = try! AES.GCM.seal(slice, using: key,
                                               nonce: try! AES.GCM.Nonce(data: nonceBytes),
                                               authenticating: aad)
                parts.append(sealed.ciphertext)
                parts.append(sealed.tag)
            }
        }
        return (hdr, parts)
    }

    /// Opens a FLAG_CHUNKED payload produced by `sealChunked`, returning the
    /// plaintext as a fresh Data. Geometry is verified against the sealed
    /// length before any chunk is touched; every chunk then authenticates
    /// under the nonce and AAD its wire position implies, so reordering,
    /// truncation and splicing all fail before the corresponding plaintext
    /// byte is produced.
    func openChunked(header: Data, body: Data) throws -> Data {
        guard let ptLen = Self.chunkedPlaintextLength(sealedLength: body.count) else {
            throw POSIXError(.EBADMSG)
        }
        var out = Data(count: ptLen)
        lock.lock()
        defer { lock.unlock() }
        try out.withUnsafeMutableBytes { dst in
            try openChunkedLocked(header: header, body: body, destination: dst)
        }
        return out
    }

    /// Pool variant of `openChunked`: plaintext lands in caller-owned storage
    /// (at least `chunkedPlaintextLength(sealedLength: body.count)` bytes)
    /// instead of a fresh Data, and the plaintext length is returned. Used by
    /// the video receive path, whose frames are large, arrive at 60 Hz, and
    /// benefit from buffer reuse across frames.
    func openChunked(header: Data, body: Data,
                     destination: UnsafeMutableRawBufferPointer) throws -> Int {
        guard let ptLen = Self.chunkedPlaintextLength(sealedLength: body.count) else {
            throw POSIXError(.EBADMSG)
        }
        lock.lock()
        defer { lock.unlock() }
        try openChunkedLocked(header: header, body: body, destination: destination)
        return ptLen
    }

    /// Shared chunk walk for both chunked opens. The nonce counter advances
    /// once per chunk attempted — including a chunk whose tag then fails, at
    /// which point the session is torn down anyway, matching how `open`
    /// consumes a nonce before its authentication can fail.
    private func openChunkedLocked(header: Data, body: Data,
                                   destination: UnsafeMutableRawBufferPointer) throws {
        guard let ptLen = Self.chunkedPlaintextLength(sealedLength: body.count),
              destination.count >= ptLen, let dstBase = destination.baseAddress else {
            throw POSIXError(.EBADMSG)
        }
        let count = Self.chunkCount(plaintextLength: ptLen)
        var srcOffset = body.startIndex
        var dstOffset = 0
        for i in 0..<count {
            let ctLen = min(Self.aeadChunkSize, ptLen - dstOffset)
            let ct = body[srcOffset..<(srcOffset + ctLen)]
            let tag = body[(srcOffset + ctLen)..<(srcOffset + ctLen + 16)]
            let aad = Self.chunkAAD(header: header, index: i, count: count)
            let nonceBytes = nextNonceBytes()
            let plain: Data
            switch algorithm {
            case .chachaPoly:
                let box = try ChaChaPoly.SealedBox(nonce: try ChaChaPoly.Nonce(data: nonceBytes),
                                                   ciphertext: ct, tag: tag)
                plain = try ChaChaPoly.open(box, using: key, authenticating: aad)
            case .aesGCM:
                let box = try AES.GCM.SealedBox(nonce: try AES.GCM.Nonce(data: nonceBytes),
                                                ciphertext: ct, tag: tag)
                plain = try AES.GCM.open(box, using: key, authenticating: aad)
            }
            plain.withUnsafeBytes { src in
                if let srcBase = src.baseAddress, src.count > 0 {
                    memcpy(dstBase.advanced(by: dstOffset), srcBase, src.count)
                }
            }
            srcOffset += ctLen + 16
            dstOffset += ctLen
        }
    }

    func open(header: Data, body: Data) throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        guard body.count >= 16 else { throw POSIXError(.EBADMSG) }
        // T1/T2 zero-copy: pass Data slices directly as DataProtocol rather than
        // copying the entire ciphertext via `Data(body.dropLast(16))`. Safe
        // for slices with arbitrary `startIndex != 0`.
        let ct = body.dropLast(16)
        let tag = body.suffix(16)
        let nonceBytes = nextNonceBytes()
        switch algorithm {
        case .chachaPoly:
            let box = try ChaChaPoly.SealedBox(nonce: try ChaChaPoly.Nonce(data: nonceBytes),
                                               ciphertext: ct, tag: tag)
            return try ChaChaPoly.open(box, using: key, authenticating: header)
        case .aesGCM:
            let box = try AES.GCM.SealedBox(nonce: try AES.GCM.Nonce(data: nonceBytes),
                                            ciphertext: ct, tag: tag)
            return try AES.GCM.open(box, using: key, authenticating: header)
        }
    }

    /// Zero-protocol-change combined-buffer decrypt path (T2): `buffer` holds
    /// `[12B reserved nonce][ciphertext][16B tag]` contiguously (payloadLength =
    /// ciphertext + 16). Writing the 12-byte counter nonce in place lets CryptoKit
    /// construct `SealedBox(combined:)` directly without the full-frame
    /// `Data.append -> memmove` copy that `SealedBox(nonce:ciphertext:tag:)` pays.
    /// Wire format is byte-identical with v0.18.0–v0.20.0 peers.
    func openCombined(header: Data, buffer: inout Data, payloadLength: Int) throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        guard payloadLength >= 16, buffer.count >= Self.nonceSize + payloadLength else {
            throw POSIXError(.EBADMSG)
        }
        let nonceBytes = nextNonceBytes()
        buffer.withUnsafeMutableBytes { raw in
            guard let dst = raw.baseAddress else { return }
            nonceBytes.withUnsafeBytes { src in
                guard let srcBase = src.baseAddress else { return }
                memcpy(dst, srcBase, Self.nonceSize)
            }
        }
        let combined = buffer.prefix(Self.nonceSize + payloadLength)
        switch algorithm {
        case .chachaPoly:
            let box = try ChaChaPoly.SealedBox(combined: combined)
            return try ChaChaPoly.open(box, using: key, authenticating: header)
        case .aesGCM:
            let box = try AES.GCM.SealedBox(combined: combined)
            return try AES.GCM.open(box, using: key, authenticating: header)
        }
    }

    /// 原始方向密钥，供 QUIC 的每流子密钥派生（deriveStreamKeys）读取。
    /// 只在本模块内可见；除了 T10 的子密钥派生没有任何调用方。
    var rawKey: SymmetricKey? {
        key.withUnsafeBytes { raw in
            guard raw.count == 32 else { return nil }
            return SymmetricKey(data: Data(raw))
        }
    }
}
