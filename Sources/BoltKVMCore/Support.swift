import Foundation
import CryptoKit
import IOKit.pwr_mgt
import CoreMedia
import CoreVideo
import Darwin
import AppKit
import ApplicationServices

/// A headless KVM must not let its virtual display fall asleep: once the system
/// marks the display ASLEEP, ScreenCaptureKit stops delivering frames and the
/// remote picture freezes (measured 2026-10-22: fps fell 45 -> 0 after the last
/// stimulus, display state `inactive ... ASLEEP`). The assertion is held for the
/// whole server lifetime and released when the process exits.
final class DisplaySleepAssertion {
    private var id: IOPMAssertionID = 0

    init(reason: String) {
        let created = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason as CFString,
            &id
        )
        if created == kIOReturnSuccess {
            log("power: display sleep prevented (assertion \(id))")
        } else {
            log("power: could not create display assertion (0x\(String(created, radix: 16)))")
        }
    }

    func release() {
        guard id != 0 else { return }
        IOPMAssertionRelease(id)
        id = 0
    }

    deinit { release() }
}

/// VideoToolbox encoders want even dimensions for 4:2:0/4:2:2. A logical display
/// size may be odd — the MacBook Pro panel's looks-like size is 1728×1117 — so
/// the 1x capture size rounds down by one row. The 2x backing is already even
/// (3456×2234), which is why the preset itself is fine.
func evenVideoSize(width: Int, height: Int) -> (width: Int, height: Int) {
    (max(2, width & ~1), max(2, height & ~1))
}

/// When the app spawns us it hands over a stdin pipe and never writes to it, so
/// EOF means the app is gone (quit, crash, SIGKILL). Without this the helper
/// outlives the app, keeps the port bound and leaves the virtual display behind —
/// which then blocks the next launch from creating one with the same identity.
func exitWhenParentGoesAway() {
    guard ProcessInfo.processInfo.environment["BOLTKVM_EXIT_ON_STDIN_EOF"] == "1" else { return }
    // The parent may be gone by the time we write our last line.
    signal(SIGPIPE, SIG_IGN)
    Thread.detachNewThread {
        var byte: UInt8 = 0
        while true {
            let n = read(STDIN_FILENO, &byte, 1)
            if n == 0 {
                log("parent closed stdin; exiting so the virtual display goes with us")
                exit(0)
            }
            if n < 0 {
                if errno == EINTR { continue }
                Thread.sleep(forTimeInterval: 0.5)
            }
        }
    }
}

func usage() -> Never {
    print("""
    boltkvm — low-latency macOS KVM over Thunderbolt

    server:
      boltkvm server [--width 3840] [--height 2160] [--port 7474] [--seconds 0]
                     [--virtual-display builtin|external] [--virtual-display-size WxH]
                     [--bind auto|<ipv4>] [--codec prores|hevc|hybrid|hybrid-prores|gpu-raw|auto-hybrid-prores] [--key <psk>|--insecure]
                     [--transport tcp|quic|auto] [--advertise]
                     #   --bind auto：bridge* 雷雳优先，无桥回退有线以太网 en*（非 Wi-Fi）
                     #   --transport 默认 tcp（与既有部署逐字节一致）；quic 仅 macOS 26+，
                     #   auto = QUIC 可用且对端广播支持才用，否则回 TCP（双端实测前默认不变）
                     #   --advertise：显式开启才经 Bonjour 广播（_boltkvm._udp，带链路类型；
                     #   Wi-Fi/未知链路不广播；需要 QUIC 监听）
                     [--audio]   # 默认不传音频；加 --audio 才采集并转发
                     [--local-mute]  # 显式静音被控端输出（默认只暂停媒体）

    client:
      boltkvm client [--host <mini>] [--port 7474] [--seconds 20] [--render] [--switch-mode]
                     [--input] [--reconnect] [--key <psk>] [--request-size WxH] [--request-quality 0|1]
                     [--transport tcp|quic|auto]   # 默认 tcp；auto 先试 QUIC 再回 TCP
                     [--audio] [--audio-record <path>]   # 播放 / 落盘被控端音频
                     [--lock-on-exit]   # 退出时让被控端锁屏（默认不发锁屏命令）
                     [--remote-action N]   # 握手后发一条 command（验证：4=切左空间 5=切右空间）

    utilities:
      boltkvm keygen [--path <file>] [--force]   # 生成 ~/.boltkvm-key 并打印指纹
      boltkvm doctor [--role server|client]
      boltkvm inputprobe [--seconds 60] [--interval-ms 60000]
      boltkvm cryptotest      # 会话加密往返与篡改拒绝自测
      boltkvm displays        # 列出显示器状态（active/asleep/refresh）
                     [--display-id N]   # 强制采集指定显示器（调试用）
      boltkvm watchdog [--once] [--install] [--uninstall] [--interval 5]
      boltkvm selftest
      boltkvm gputest         # GPU 脏块差分器实测（4K IOSurface BGRA，真实 Metal）
      boltkvm pattern <png> [seconds]
    """)
    exit(2)
}

func argValue(_ args: [String], _ name: String, _ def: String) -> String {
    if let i = args.firstIndex(of: name), i + 1 < args.count { return args[i + 1] }
    return def
}

func argInt(_ args: [String], _ name: String, _ def: Int) -> Int {
    Int(argValue(args, name, String(def))) ?? def
}

/// Whether the server offers the pre-0.17 fixed-salt (`boltkvm-psk-v1`) auth
/// path. Default off since T2: with a per-deployment salt in play, a MAC made
/// from the fixed-salt key is a downgrade signal, and the fixed salt is what
/// lets one precomputed table replay against every deployment. `BOLTKVM_ALLOW_LEGACY_SALT=1`
/// (exactly "1"; any other value stays off) restores it for rolling upgrades of
/// old dual-end deployments that have no salt line in their key file yet.
var allowLegacySaltFromEnvironment: Bool {
    ProcessInfo.processInfo.environment["BOLTKVM_ALLOW_LEGACY_SALT"] == "1"
}

/// Process-level cache of PBKDF2-derived auth keys. `PSK.stretch` runs 600 000
/// HMAC-SHA256 rounds — hundreds of milliseconds — and `authenticateServer` used
/// to recompute it for every TCP connection, so any process able to open sockets
/// could pin the server's CPU with handshakes that never authenticate. Entries
/// are keyed by (secret, salt, allowLegacySalt): rotating the password or the
/// deployment salt changes the cache key and re-derives, nothing to invalidate.
/// Deriving happens outside the lock; concurrent first connections may duplicate
/// the work once but never block each other. Failed derivations are not cached
/// (fail closed, retried next connection).
enum CachedServerAuth {
    private struct CacheKey: Hashable {
        let secret: String
        /// Empty means the legacy fixed salt, matching `PSK.stretch`'s convention.
        let salt: Data
        let allowLegacySalt: Bool
    }

    private static let lock = NSLock()
    private static var cache: [CacheKey: Data] = [:]

    /// `salt == nil` means the legacy fixed salt, mirroring `PSK.authKey`.
    /// Returns exactly what `PSK.authKey(forSecret:salt:)` returns.
    static func derivedKey(forSecret secret: String, salt: Data?, allowLegacySalt: Bool) -> Data? {
        let key = CacheKey(secret: secret, salt: salt ?? Data(), allowLegacySalt: allowLegacySalt)
        lock.lock()
        if let hit = cache[key] { lock.unlock(); return hit }
        lock.unlock()
        guard let derived = PSK.authKey(forSecret: secret, salt: salt) else { return nil }
        lock.lock()
        cache[key] = derived
        lock.unlock()
        return derived
    }
}

/// Server side of the handshake: send a nonce (+ per-deployment salt for
/// generated passwords, R-4), then wait for the matching MAC. Packets that are
/// not the response are skipped, because the client may have queued a time-sync
/// request before it saw the challenge.
///
/// Dual acceptance keeps rolling upgrades possible: a 0.17+ client derives its
/// key from the challenge salt (MAC over the 32-byte nonce), while an older
/// client treats the whole payload as the nonce with the legacy fixed-salt key
/// — the same value that is also its HKDF salt, so the session ciphers still
/// agree. Each accepted candidate carries that transport salt and it is what
/// the session keys are derived from.
///
/// Since T2 the legacy fixed-salt candidates are opt-in (`allowLegacySalt`, or
/// `$BOLTKVM_ALLOW_LEGACY_SALT=1`): by default a deployment that has a
/// per-deployment salt only accepts the salt-derived MAC. Deployments without a
/// salt at all (static keys, passphrases, or a generated password whose salt
/// cannot be persisted) keep the legacy shape — it is the only derivation both
/// ends can agree on there, and no per-deployment salt exists to downgrade from.
@discardableResult
func authenticateServer(conn: SessionTransport, secret: String,
                        timeoutSeconds: Int = 5,
                        allowLegacySalt: Bool = allowLegacySaltFromEnvironment) throws -> SessionConfig? {
    let nonce = try secureRandomNonce()
    var payload: Data
    var candidates: [(key: Data, label: String, transportSalt: Data)] = []
    if PSK.isGeneratedPassword(secret), let salt = PSK.ensureSalt() {
        payload = authChallengePayload(nonce: nonce, salt: salt)
        if let salted = CachedServerAuth.derivedKey(forSecret: secret, salt: salt,
                                                    allowLegacySalt: allowLegacySalt) {
            candidates.append((salted, "per-deployment salt", nonce))
        }
        if allowLegacySalt, let legacy = CachedServerAuth.derivedKey(forSecret: secret, salt: nil,
                                                                     allowLegacySalt: allowLegacySalt) {
            candidates.append((legacy, "legacy fixed salt", nonce))
            candidates.append((legacy, "legacy fixed salt (pre-0.17 client)", payload))
        }
    } else {
        // Static keys and raw passphrases never stretch: no salt, legacy shape.
        payload = nonce
        if let key = CachedServerAuth.derivedKey(forSecret: secret, salt: nil,
                                                 allowLegacySalt: allowLegacySalt) {
            candidates.append((key, "raw key", nonce))
        }
    }
    let expected = candidates.map { ($0.key, $0.label, $0.transportSalt, authMAC(key: $0.key, nonce: $0.transportSalt)) }
    try conn.send(packet(type: .authChallenge, ptsMicros: 0, payload: payload))
    conn.setRecvTimeout(timeoutSeconds)
    defer { conn.setRecvTimeout(TCPConnection.sessionRecvTimeout) }
    let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(timeoutSeconds) * 1_000_000_000
    while DispatchTime.now().uptimeNanoseconds < deadline {
        // 握手帧都是明文帧，recvFrame 即等价的「读头 + 读体」；坏魔数与
        // 超长 payload 在每个传输实现里都以 EBADMSG 拒绝（T10 前这两条
        // 检查在这里手写，现在由 recvFrame 的共同语义覆盖）。
        let (h, payload) = try conn.recvFrame()
        if h.type == .authResponse {
            var matched: (key: Data, label: String, transportSalt: Data)?
            for candidate in expected where authMACMatches(candidate.3, payload) {
                matched = (candidate.0, candidate.1, candidate.2)
                break
            }
            guard let accepted = matched else { throw POSIXError(.EACCES) }
            if PSK.isGeneratedPassword(secret) {
                log("auth: key accepted via \(accepted.label)")
            }
            // Capability byte: 1 = this server understands the `config` packet.
            // Old clients ignore the payload; old servers send an empty one, so a
            // new client talking to them simply does not ask for a size.
            //
            // The server's clock rides along for the same reason: the first
            // timeSync round trip happens before any video is queued, so the
            // client gets a clean offset instead of measuring a full socket.
            // [1][clock 8][flags 1]: version-1 clients read the clock at offset 1
            // and ignore the trailing flag byte, so the layout stays compatible.
            var ok = Data([1])
            ok.appendInt64BE(Int64(Date().timeIntervalSince1970 * 1_000_000))
            ok.append(FLAG_SUPPORTS_KEY_EXCHANGE | FLAG_SUPPORTS_AUDIO_24 | FLAG_SUPPORTS_AES_GCM | FLAG_SUPPORTS_CHUNKED_AEAD)
            try conn.send(packet(type: .authOk, ptsMicros: 0, payload: ok))
            // Auth ok is the last plaintext packet: everything after it is sealed.
            let keys = deriveSessionKeys(psk: accepted.key, nonce: accepted.transportSalt)
            conn.setSessionCiphers(send: SessionCipher(key: keys.s2c),
                                   recv: SessionCipher(key: keys.c2s))
            return try awaitClientUpgrade(conn: conn, key: accepted.key,
                                          nonce: accepted.transportSalt)
        }
    }
    throw POSIXError(.ETIMEDOUT)
}

/// After `authOk` the client may immediately start an X25519 exchange (new
/// clients do, old ones go straight to `config` or stay silent). Both paths are
/// handled here so the caller only sees the resulting session.
private func awaitClientUpgrade(conn: SessionTransport, key: Data, nonce: Data) throws -> SessionConfig? {
    // Same 2 s budget as the client's wait for the reply: if we gave up earlier
    // we would start the session while the client still expects an authExchange
    // reply, and that packet would arrive as garbage mid-stream.
    // Wait for the first byte before giving the frame a full session read
    // budget. The old code used a 2 s timeout for the whole frame; a slow or
    // fragmented config left half a frame consumed and desynchronised the
    // stream. If no upgrade/config arrives, this is an old client: start the
    // session normally.
    guard conn.waitReadable(seconds: 2) else { return nil }
    conn.setRecvTimeout(TCPConnection.sessionRecvTimeout)
    defer { conn.setRecvTimeout(TCPConnection.sessionRecvTimeout) }
    let (head, body) = try conn.recvFrame()

    if head.type == .authExchange, body.count == 32 || body.count == 33 {
        // The exchange consumed the first frame; the size request (if any)
        // is the next one. A 33-byte payload carries trailing capability flags
        // (FLAG_SUPPORTS_AES_GCM from a T2+ client, FLAG_SUPPORTS_CHUNKED_AEAD
        // from a T12+ client); the server answers with the intersection it
        // enabled, the same pattern AES-GCM already used.
        let peerPublic = Data(body.prefix(32))
        let clientCaps: UInt8 = body.count == 33 ? body[body.startIndex + 32] : 0
        let useAESGCM = clientCaps & FLAG_SUPPORTS_AES_GCM != 0
        let useChunked = clientCaps & FLAG_SUPPORTS_CHUNKED_AEAD != 0
        guard try finishKeyExchange(conn: conn, key: key, nonce: nonce,
                                    peerPublic: peerPublic,
                                    algorithm: useAESGCM ? .aesGCM : .chachaPoly,
                                    chunkedAEAD: useChunked) else {
            return nil
        }
        return try conn.nextConfig()
    }
    return head.type == .config ? SessionConfig.decode(body) : nil
}

private extension SessionTransport {
    /// Reads at most one config frame, then restores the timeout.
    func nextConfig() throws -> SessionConfig? {
        guard waitReadable(seconds: 1) else { return nil }
        setRecvTimeout(TCPConnection.sessionRecvTimeout)
        defer { setRecvTimeout(TCPConnection.sessionRecvTimeout) }
        let (head, body) = try recvFrame()
        guard head.type == .config else { return nil }
        return SessionConfig.decode(body)
    }
}

/// Server half of the X25519 exchange: reply with our public key using the
/// PSK-derived cipher, then switch both directions to keys that also depend on
/// the shared secret (and AES-GCM when both ends confirmed support).
private func finishKeyExchange(conn: SessionTransport, key: Data, nonce: Data,
                               peerPublic: Data,
                               algorithm: SessionCipher.Algorithm = .chachaPoly,
                               chunkedAEAD: Bool = false) throws -> Bool {
    let pair = Curve25519.KeyAgreement.PrivateKey()
    let peer = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerPublic)
    let shared = try pair.sharedSecretFromKeyAgreement(with: peer)
    var reply = Data(pair.publicKey.rawRepresentation)
    // The negotiated mask answers the client's capability byte bit for bit;
    // a client that sent one understands a trailing byte in either shape.
    var negotiated: UInt8 = 0
    if algorithm == .aesGCM { negotiated |= FLAG_SUPPORTS_AES_GCM }
    if chunkedAEAD { negotiated |= FLAG_SUPPORTS_CHUNKED_AEAD }
    if negotiated != 0 { reply.append(negotiated) }
    try conn.send(packet(type: .authExchange, ptsMicros: 0, payload: reply))
    installSessionKeys(conn: conn, psk: key, nonce: nonce,
                       extra: shared.withUnsafeBytes { Data($0) },
                       client: false, algorithm: algorithm, chunkedAEAD: chunkedAEAD)
    log("auth: forward secrecy on (X25519, cipher=\(algorithm == .aesGCM ? "aes-gcm" : "chacha20-poly1305")\(chunkedAEAD ? ", chunked-aead" : ""))")
    return true
}

private func installSessionKeys(conn: SessionTransport, psk: Data, nonce: Data, extra: Data,
                                client: Bool, algorithm: SessionCipher.Algorithm = .chachaPoly,
                                chunkedAEAD: Bool = false) {
    let keys = deriveSessionKeys(psk: psk, nonce: nonce, extra: extra)
    // Both roles install at the same protocol point, but each direction has its
    // own key: the client sends with c2s and reads with s2c, the server the other
    // way round. Swapping them makes the first re-keyed packet fail to decrypt.
    conn.setSessionCiphers(send: SessionCipher(key: client ? keys.c2s : keys.s2c, algorithm: algorithm, chunkedAEAD: chunkedAEAD),
                           recv: SessionCipher(key: client ? keys.s2c : keys.c2s, algorithm: algorithm, chunkedAEAD: chunkedAEAD))
}

/// Installs the session ciphers once the server confirms auth. Both sides set
/// them at the same point (right after authOk), which keeps the nonce counters
/// aligned in each direction. `nonce` is the same transport salt the MAC used.
func enableClientEncryption(conn: SessionTransport, nonce: Data, key: Data,
                            forwardSecrecy: Bool = false,
                            preferAESGCM: Bool = false,
                            preferChunkedAEAD: Bool = false) throws {
    let keys = deriveSessionKeys(psk: key, nonce: nonce)
    conn.setSessionCiphers(send: SessionCipher(key: keys.c2s),
                           recv: SessionCipher(key: keys.s2c))
    guard forwardSecrecy else { return }

    let pair = Curve25519.KeyAgreement.PrivateKey()
    var exchangePayload = Data(pair.publicKey.rawRepresentation)
    // Offer every capability the server advertised in authOk; it answers
    // with the negotiated mask in the same trailing-byte position.
    var offered: UInt8 = 0
    if preferAESGCM { offered |= FLAG_SUPPORTS_AES_GCM }
    if preferChunkedAEAD { offered |= FLAG_SUPPORTS_CHUNKED_AEAD }
    if offered != 0 { exchangePayload.append(offered) }
    try conn.send(packet(type: .authExchange, ptsMicros: 0, payload: exchangePayload))
    conn.setRecvTimeout(2)
    // After the handshake the client expects a heartbeat every second and pings
    // every three; a ten second silence means the peer is gone. Without this the
    // reader can sit in `recv` forever after an unplug or sleep and the window
    // keeps claiming it is streaming.
    defer { conn.setRecvTimeout(TCPConnection.sessionRecvTimeout) }
    let (head, body) = try conn.recvFrame()
    guard head.type == .authExchange, body.count == 32 || body.count == 33 else {
        throw POSIXError(.EPROTO)
    }
    let peer = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: body.prefix(32))
    let shared = try pair.sharedSecretFromKeyAgreement(with: peer)
    let serverCaps: UInt8 = body.count == 33 ? body[body.startIndex + 32] : 0
    let algorithm: SessionCipher.Algorithm =
        (preferAESGCM && serverCaps & FLAG_SUPPORTS_AES_GCM != 0) ? .aesGCM : .chachaPoly
    let chunked = preferChunkedAEAD && serverCaps & FLAG_SUPPORTS_CHUNKED_AEAD != 0
    installSessionKeys(conn: conn, psk: key, nonce: nonce,
                       extra: shared.withUnsafeBytes { Data($0) },
                       client: true, algorithm: algorithm, chunkedAEAD: chunked)
    log("auth: forward secrecy on (X25519, cipher=\(algorithm == .aesGCM ? "aes-gcm" : "chacha20-poly1305")\(chunked ? ", chunked-aead" : ""))")
}

/// Client side of the handshake: parse the challenge (nonce plus an optional
/// per-deployment salt, R-4), derive the key, answer with the MAC, and return
/// what the session ciphers must be derived from — the key and the transport
/// salt. For a 0.17+ peer the transport salt is the 32-byte nonce; against a
/// legacy server (32-byte challenge) or when this client must mimic an old
/// peer, the whole payload is what pre-0.17 code used, so both sides still
/// agree. `secret == nil` resolves from the usual CLI sources.
func respondToAuthChallenge(conn: SessionTransport, payload: Data,
                            secret: String?) throws -> (key: Data, transportSalt: Data) {
    guard let parsed = parseAuthChallenge(payload) else {
        throw POSIXError(.EPROTO)
    }
    let resolved: String
    if let secret {
        resolved = secret
    } else {
        guard let fromArgs = resolveAuthSecret(CommandLine.arguments) else {
            // Fatal on purpose: retrying cannot help and --reconnect would spin.
            log("server requires a pre-shared key: pass --key, set $BOLTKVM_KEY, or create ~/.boltkvm-key")
            exit(2)
        }
        resolved = fromArgs
    }
    guard let key = PSK.authKey(forSecret: resolved, salt: parsed.salt) else {
        throw POSIXError(.EACCES)
    }
    log("auth: key fingerprint \(PSK.fingerprint(key))")
    let mac = authMAC(key: key, nonce: parsed.nonce)
    try conn.send(packet(type: .authResponse, ptsMicros: 0, payload: mac))
    return (key, parsed.nonce)
}

/// Capability flags from an `authOk` payload. Empty/9-byte payloads come from
/// servers that predate the flag byte and mean "no extras".
func authOkFlags(_ payload: Data) -> UInt8 {
    guard payload.count >= 10 else { return 0 }
    return payload[payload.startIndex + 9]
}

func timeSyncRequest() -> Data {
    packet(type: .timeSync, ptsMicros: Int64(Date().timeIntervalSince1970 * 1_000_000), payload: Data())
}

func handleTimeSync(_ header: PacketHeader, _ payload: Data, decoder: VideoDecoder) {
    guard payload.count >= 8 else { return }
    let t1 = payload.readInt64BE(payload.startIndex)
    let t2 = header.ptsMicros
    let t3 = Int64(Date().timeIntervalSince1970 * 1_000_000)
    let offset = ((t2 - t1) + (t2 - t3)) / 2
    let rttMs = Double(t3 - t1) / 1000.0
    decoder.setClockOffset(offset, rttMs: rttMs)
    log("time sync rtt=\(rttMs)ms server-local offset=\(Double(offset) / 1000.0)ms")
}

/// Unbounded accept on a queue thread — used only by callers that have no
/// deadline (a `--seconds 0` server runs forever by design).
func acceptAsync(_ listener: TCPListener) async throws -> TCPConnection {
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<TCPConnection, Error>) in
        DispatchQueue.global(qos: .userInitiated).async {
            do { cont.resume(returning: try listener.accept()) }
            catch { cont.resume(throwing: error) }
        }
    }
}

/// Accept that resumes within `timeoutSeconds` even when nobody connects
/// (nil on timeout). The poll(2) wait happens on a queue thread, so the
/// continuation is guaranteed to resume and the caller's deadline loop can
/// actually break — see TCPListener.acceptOrTimeout.
func acceptAsync(_ listener: TCPListener, timeoutSeconds: Double) async throws -> TCPConnection? {
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<TCPConnection?, Error>) in
        DispatchQueue.global(qos: .userInitiated).async {
            do { cont.resume(returning: try listener.acceptOrTimeout(timeoutSeconds)) }
            catch { cont.resume(throwing: error) }
        }
    }
}

func log(_ s: String) {
    // Plain write(2), not FileHandle: Foundation raises an Objective-C exception
    // (and the process aborts, leaving a "quit unexpectedly" crash report) when
    // the descriptor is closed. The helper logs one line exactly when its parent
    // dies and stderr may already be a broken pipe.
    let bytes = Array((s + "\n").utf8)
    bytes.withUnsafeBufferPointer { buf in
        guard let base = buf.baseAddress else { return }
        var offset = 0
        while offset < buf.count {
            let n = write(STDERR_FILENO, base.advanced(by: offset), buf.count - offset)
            if n > 0 {
                offset += n
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                return
            }
        }
    }
}
