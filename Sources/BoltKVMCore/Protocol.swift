import Foundation
import Darwin
import CryptoKit
import Security

// MARK: - Wire format
//
// Every message is a 20-byte header followed by a payload:
//   magic(4) version(1) type(1) flags(1) reserved(1) payloadLength(4) ptsMicros(8)
// Multi-byte integers are big-endian.
//
// type=1 format: width(4) height(4) codec(4) paramCount(1) [paramLen(2) paramBytes]...
// type=2 frame:  frame data encoded per format.codec (HEVC is AVCC), no extra header
//
// flags bit0: keyframe (frame packets only)

let BKVM_MAGIC: UInt32 = 0x424B_564D // "BKVM"
let BKVM_VERSION: UInt8 = 1
let HEADER_SIZE = 20

/// `authOk` flags, carried in the byte after the 8-byte clock so clients built
/// before this existed still read the clock at the right offset.
/// 1 = the server can upgrade the session to X25519 forward secrecy.
let FLAG_SUPPORTS_KEY_EXCHANGE: UInt8 = 1
/// 2 = the server understands the packed 24-bit PCM audio wire format.
/// Clients that do not see this bit must ask for 16-bit (or send no config).
let FLAG_SUPPORTS_AUDIO_24: UInt8 = 2
/// 4 = the server supports hardware-accelerated AES-256-GCM session encryption
/// negotiated during the X25519 `authExchange` upgrade. Older peers ignore this
/// bit and stay on ChaCha20-Poly1305.
let FLAG_SUPPORTS_AES_GCM: UInt8 = 4
/// 8 = the peer supports chunked AEAD framing for large frames (T12): each
/// frame whose plaintext reaches 256 KiB is sealed/opened as independent
/// 256 KiB chunks (per-chunk counter nonce and tag, header+position as AAD),
/// bounding every CryptoKit allocation to one chunk so a 6K ProRes frame
/// never forces a single multi-MB output buffer (the page-fault storm behind
/// the 2026-12-10 "sent freeze" stall). Negotiated through the same
/// `authExchange` capability byte as FLAG_SUPPORTS_AES_GCM; either side
/// missing the bit keeps the monolithic seal format.
let FLAG_SUPPORTS_CHUNKED_AEAD: UInt8 = 8

enum PacketType: UInt8 {
    /// Not a real type: `decode` maps anything it does not know here so a newer
    /// peer can add packet types without breaking an older one. Receivers skip
    /// it after reading (and, if present, decrypting) the payload.
    case unknown = 0
    case format = 1
    case frame = 2
    case heartbeat = 3
    case timeSync = 4
    case input = 5
    case authChallenge = 6
    case authResponse = 7
    case authOk = 8
    /// Opt-in only (server `--audio`): raw PCM, 48 kHz, 2 ch, interleaved.
    /// The sample format is negotiated through `SessionConfig.audio`: signed
    /// 16-bit LE, or packed signed 24-bit LE (top 24 bits of an Int32).
    /// Without `--audio` no such packet is ever produced.
    case audio = 9
    /// Remote control of system UI that no keyboard event can trigger: the
    /// server performs the action natively (see `RemoteAction`).
    case command = 10
    /// First packet after `authOk`: what the client wants streamed. Sent by new
    /// clients only; a server that predates it sees `unknown` and skips it.
    case config = 11
    /// X25519 public key, one per direction, exchanged inside the already
    /// authenticated channel. Both sides re-key from the shared secret, so the
    /// PSK alone cannot decrypt a recorded session (forward secrecy).
    case authExchange = 12
    /// One chunk of a clipboard bundle (text/rich text/image). The payload is
    /// transferID(4) totalLength(4) offset(4) + chunk; a bundle is reassembled
    /// before it touches the pasteboard.
    case clipboard = 13
    /// One packet of a file/folder transfer: begin(manifest), chunk, end, abort.
    /// Files stream to disk instead of the in-memory clipboard path.
    case fileTransfer = 14
    /// Server → client operational notice (UTF-8 text): e.g. the input-injection
    /// permission was lost at runtime. Old clients decode this as `.unknown` and
    /// skip it, so the server may send it unconditionally.
    case notice = 15
    /// Hardware cursor shape sync (T7): the server's capture paints no cursor
    /// (`showsCursor = false`), so the client needs the real one separately.
    /// Payload is a `CursorPacket` (see CursorSync.swift): seed, bitmap size,
    /// hotspot, scale, visibility and a PNG of the shape — sent only when the
    /// hardware cursor seed changes, so it costs one 1–8 KB packet per shape
    /// change, nothing at 30 Hz. Appended, never renumbered: peers that predate
    /// it decode `.unknown`, skip the length-prefixed payload, and keep working.
    case cursor = 16
    /// Lossless dirty-rect tile update (T9 hybrid 4:4:4). Payload layout is
    /// pinned in `TileFrameLayout` (DirtyRectCodec.swift): rectCount(4 BE)
    /// then per rect x/y/w/h/rawLen/compLen (4 BE each) + LZ4 bytes.
    ///
    /// Compatibility contract: a server may emit tileFrame ONLY on a session
    /// negotiated as `VideoCodec.hybrid444` via the format packet's codec
    /// field. Old sessions (hevc/prores422) never see type 17 — they decode
    /// it as `.unknown` and would skip it, but the server side guards this
    /// anyway so the bytes on their wire stay exactly what they were before
    /// T9. Appended, never renumbered (number confirmed free).
    case tileFrame = 17
    /// Session capability announcement (T11). Sent by each end's ClipboardSync
    /// right after the session starts; payload is version(1) + flags(1)
    /// (`ClipboardSync.capabilityVersion` / `ClipboardSync.capabilityFlagPromise`).
    ///
    /// Compatibility contract (same as cursor/notice/config): appended, never
    /// renumbered. A peer that predates it decodes `.unknown`, skips the
    /// length-prefixed payload and keeps working, so the challenge/authOk
    /// handshake bytes stay exactly what v0.18.0 expects. A peer that DOES
    /// understand it answers with its own announcement, and both sides then
    /// enable the lazy-fetch clipboard (promise) semantics towards each other;
    /// without the announcement everything stays on the eager v0.18.0 path
    /// byte for byte.
    case capability = 18
    /// Lazy clipboard fetch request (T11 promise mode): payload is the promise
    /// request frame, `ClipboardSync.promiseMarker` + kind + transferID(4 BE).
    /// Sent only by a peer that has seen the other side's `capability`
    /// announcement — a v0.18.0 peer can never receive one. Rides the control
    /// stream class on QUIC: the request is a handful of bytes and must not
    /// queue behind the very bulk transfer the paste is asking for.
    case clipboardRequest = 19
}

/// Colour pipeline. `.standard` is what every session used before this existed:
/// 8-bit 4:2:0 BT.709, the cheapest thing ScreenCaptureKit and ProRes can do.
/// `.wide` captures Display P3 into 10-bit 4:2:2 so wide-gamut content and smooth
/// gradients survive; it costs roughly twice the bitrate.
enum ColorMode: UInt8, Codable {
    case standard = 0
    case wide = 1
}

/// PCM sample format on the `audio` packet. Values are append-only: 0 is the
/// original 16-bit format, 1 is the 24-bit format added in 0.13.
enum AudioWireFormat: UInt8, Codable {
    case int16 = 0
    case int24 = 1

    var bytesPerSample: Int { self == .int16 ? 2 : 3 }
    var bytesPerFrame: Int { bytesPerSample * 2 }
}

/// What a client asks the server to stream: a logical size plus how sharp.
///
/// The server may refuse (no virtual display to recreate, or the display is
/// external); it then keeps its current size and the client learns the truth
/// from the `format` packet.
/// Whether this controller actually selected audio for the host. Byte 7 used
/// to be reserved, so a client that predates this field sends 0 and keeps the
/// legacy "server decides" behaviour. A new client always says selected or
/// unselected explicitly, which lets the server avoid capturing/sending audio
/// for a session whose controller has audio unchecked.
enum AudioRequest: UInt8 {
    /// Old clients send 0; the server keeps its legacy "audio if --audio" rule.
    case unspecified = 0
    /// The controller explicitly wants the forwarded audio played locally.
    case selected = 1
    /// The controller explicitly does not want audio for this host.
    case unselected = 2
    /// Diagnostic recording only: capture and send audio, but do not play it
    /// locally and never ask the controlled Mac to mute its output.
    case recordOnly = 3
}

struct SessionConfig {
    var width: Int
    var height: Int
    /// 0 = standard (cap the stream at 3840 wide), 1 = pixel (2x logical).
    var quality: UInt8
    /// Rides in the byte that used to be reserved, so a server that predates it
    /// reads 0 (standard) and behaves exactly as before.
    var color: ColorMode = .standard
    /// 0 = int16 (the original format), 1 = packed int24. Older servers ignore
    /// this byte; a client only sets 1 after seeing `FLAG_SUPPORTS_AUDIO_24`.
    var audio: AudioWireFormat = .int16
    /// Explicit audio selection; 0 keeps compatibility with older clients.
    var audioRequest: AudioRequest = .unspecified

    static let payloadSize = 8

    func encode() -> Data {
        var data = Data(count: SessionConfig.payloadSize)
        data.withUnsafeMutableBytes { raw in
            let base = raw.baseAddress!
            base.storeBytes(of: UInt16(clamping: width).bigEndian, toByteOffset: 0, as: UInt16.self)
            base.storeBytes(of: UInt16(clamping: height).bigEndian, toByteOffset: 2, as: UInt16.self)
            base.storeBytes(of: quality, toByteOffset: 4, as: UInt8.self)
            base.storeBytes(of: color.rawValue, toByteOffset: 5, as: UInt8.self)
            base.storeBytes(of: audio.rawValue, toByteOffset: 6, as: UInt8.self)
            base.storeBytes(of: audioRequest.rawValue, toByteOffset: 7, as: UInt8.self)
        }
        return data
    }

    static func decode(_ data: Data) -> SessionConfig? {
        guard data.count >= SessionConfig.payloadSize else { return nil }
        return data.withUnsafeBytes { raw -> SessionConfig? in
            let base = raw.baseAddress!
            let width = Int(UInt16(bigEndian: base.load(fromByteOffset: 0, as: UInt16.self)))
            let height = Int(UInt16(bigEndian: base.load(fromByteOffset: 2, as: UInt16.self)))
            let quality = base.load(fromByteOffset: 4, as: UInt8.self)
            let color = ColorMode(rawValue: base.load(fromByteOffset: 5, as: UInt8.self)) ?? .standard
            let audio = AudioWireFormat(rawValue: base.load(fromByteOffset: 6, as: UInt8.self)) ?? .int16
            let audioRequest = AudioRequest(rawValue: base.load(fromByteOffset: 7, as: UInt8.self)) ?? .unspecified
            // (0,0) is an audio-only request: keep the current capture size.
            let sized = (320...7680).contains(width) && (240...4320).contains(height)
            let audioOnly = width == 0 && height == 0
            guard sized || audioOnly else { return nil }
            return SessionConfig(width: width, height: height, quality: quality,
                                 color: color, audio: audio, audioRequest: audioRequest)
        }
    }
}

/// Actions the client asks the *server* to perform. These are deliberately not
/// synthesised keystrokes: macOS ignores synthetic events for system hotkeys
/// (Mission Control, Show Desktop, App Exposé), which is why they need a path of
/// their own.
enum RemoteAction: UInt8 {
    case missionControl = 1
    case showDesktop = 2
    case appWindows = 3
    case spaceLeft = 4
    case spaceRight = 5
    /// Restore the windows that `.showDesktop` moved aside. The Dock exposes
    /// this as an explicit state (`showdesktop.set 0`), so the client never has
    /// to guess what the remote is currently showing.
    case hideDesktop = 6
    /// Audio output moved on the client (Bluetooth headset, wired headphones).
    /// The controlled Mac pauses its current Now Playing app so the music does
    /// not keep running on a speaker nobody is listening to (A-2).
    case pauseMedia = 7
    /// The controller has actually selected this host's audio. Mute the
    /// controlled Mac's local output while capture continues, so the sound is
    /// heard only on the controller and the source keeps playing.
    case muteLocalOutput = 8
    /// The controller deselected audio or is ending the session. Restore the
    /// controlled Mac's output to exactly the state saved by muteLocalOutput.
    case unmuteLocalOutput = 9
    /// The controller is deliberately ending the session (window close, app
    /// quit, `--lock-on-exit`): lock the controlled Mac's screen now (A-6).
    /// Appended, never renumbered — an old server ignores the unknown byte, an
    /// old client never sends it, so both ends stay compatible across versions.
    case lockScreen = 10
    /// The controller pressed ⇧⌘Space: summon Spotlight (聚焦搜索) on the
    /// controlled Mac. Plain ⌘Space is Spotlight's own hotkey and never reaches
    /// the windowed client (same blind spot as the Mission Control keys), so
    /// the remote entry needs a modifier shift of its own. Appended, never
    /// renumbered — see `lockScreen`.
    case spotlight = 11
    /// The client lost a HEVC frame on its side (decode queue full or decode
    /// failure): ask the encoder for a fresh IDR so the visible corruption
    /// window is one frame instead of the rest of the GOP (~1 s at a 60-frame
    /// keyframe interval). ProRes never sends this — its frames are
    /// independent — and an old server ignores the unknown byte.
    /// Appended, never renumbered — see `lockScreen`.
    case requestKeyframe = 12
}

/// Whether ending the remote session now must ask the controlled Mac to lock
/// (A-6). The GUI passes its panel switch, the CLI its `--lock-on-exit` flag;
/// both default to *not* locking so loopback/self-test runs can never lock the
/// machine they run on. Deliberate disconnects only: a dropped network or a
/// crash never reaches this decision, and `ClientSession.connect`'s internal
/// session-reuse disconnect must not consult it (that would lock right before
/// reconnecting).
func lockCommandOnDisconnect(enabled: Bool) -> RemoteAction? {
    enabled ? .lockScreen : nil
}

struct PacketHeader {
    var type: PacketType
    var flags: UInt8
    var ptsMicros: Int64
    var payloadLength: UInt32

    func encode() -> Data {
        var d = Data(capacity: HEADER_SIZE)
        d.appendUInt32BE(BKVM_MAGIC)
        d.append(BKVM_VERSION)
        d.append(type.rawValue)
        d.append(flags)
        d.append(0)
        d.appendUInt32BE(payloadLength)
        d.appendInt64BE(ptsMicros)
        return d
    }

    static func decode(_ d: Data) -> PacketHeader? {
        guard d.count >= HEADER_SIZE else { return nil }
        let base = d.startIndex
        let magic = d.readUInt32BE(base)
        guard magic == BKVM_MAGIC, d[base + 4] == BKVM_VERSION else { return nil }
        // Unknown types decode as `.unknown` rather than failing the whole
        // frame: the payload is still length-prefixed, so the reader can skip
        // it and keep the session alive across versions.
        let type = PacketType(rawValue: d[base + 5]) ?? .unknown
        let flags = d[base + 6]
        let len = d.readUInt32BE(base + 8)
        let pts = d.readInt64BE(base + 12)
        return PacketHeader(type: type, flags: flags, ptsMicros: pts, payloadLength: len)
    }
}

enum VideoCodec: UInt32 {
    case hevc = 1
    case prores422 = 2
    /// T9 hybrid 4:4:4: the session carries BOTH lossless dirty-rect tiles
    /// (`PacketType.tileFrame`, LZ4-compressed BGRA) and HEVC Low-Latency
    /// video frames, switched per frame by the server's dirty-area state
    /// machine. Negotiation is the format packet's codec field: a client that
    /// decodes `hybrid444` there must configure for mixed tile+frame traffic;
    /// a client that predates the value fails `VideoCodec(rawValue:)`, the
    /// whole format packet is rejected, and — because such a session is never
    /// negotiated unless the operator explicitly runs hybrid — the hevc/
    /// prores422 wire behaviour is unchanged byte for byte.
    case hybrid444 = 3
}

struct StreamFormat {
    var width: Int
    var height: Int
    var codec: VideoCodec
    var parameterSets: [Data]
    var color: ColorMode = .standard

    /// Marker for the colour mode, carried as an extra "parameter set" so the
    /// packet layout does not change. Clients that predate the field ignore
    /// parameter sets for ProRes (they are only read for HEVC), and a server
    /// that predates it never sends the tag, which decodes as `.standard`.
    static let colorTag = Data("BKVC".utf8)

    func encode() -> Data {
        var d = Data()
        d.appendUInt32BE(UInt32(width))
        d.appendUInt32BE(UInt32(height))
        d.appendUInt32BE(codec.rawValue)
        var sets = parameterSets
        if codec == .prores422 && color != .standard {
            sets.append(Self.colorTag + Data([color.rawValue]))
        }
        d.append(UInt8(sets.count))
        for ps in sets {
            d.appendUInt16BE(UInt16(ps.count))
            d.append(ps)
        }
        return d
    }

    static func decode(_ d: Data) -> StreamFormat? {
        guard d.count >= 13 else { return nil }
        let base = d.startIndex
        let width = Int(d.readUInt32BE(base))
        let height = Int(d.readUInt32BE(base + 4))
        guard let codec = VideoCodec(rawValue: d.readUInt32BE(base + 8)) else { return nil }
        let n = Int(d[base + 12])
        var off = base + 13
        var ps: [Data] = []
        var color = ColorMode.standard
        for _ in 0..<n {
            guard off + 2 <= d.endIndex else { return nil }
            let len = Int(d.readUInt16BE(off)); off += 2
            guard off + len <= d.endIndex else { return nil }
            let set = d.subdata(in: off..<(off + len))
            off += len
            // The colour tag is metadata, not decoder input: strip it so the
            // HEVC path never sees a set it cannot parse.
            if set.count == StreamFormat.colorTag.count + 1,
               set.prefix(StreamFormat.colorTag.count) == StreamFormat.colorTag {
                color = ColorMode(rawValue: set.last!) ?? .standard
            } else {
                ps.append(set)
            }
        }
        return StreamFormat(width: width, height: height, codec: codec, parameterSets: ps, color: color)
    }
}

enum InputEventType: UInt8 {
    case keyDown = 1
    case keyUp = 2
    case flagsChanged = 3
    case mouseMoved = 4
    case leftMouseDown = 5
    case leftMouseUp = 6
    case rightMouseDown = 7
    case rightMouseUp = 8
    case otherMouseDown = 9
    case otherMouseUp = 10
    case leftMouseDragged = 11
    case rightMouseDragged = 12
    case otherMouseDragged = 13
    case scroll = 14
}

struct InputEvent {
    var type: InputEventType
    var keyCode: UInt16 = 0
    var flags: UInt64 = 0
    var x: Double = 0        // normalized 0...1 in the client content
    var y: Double = 0
    var button: UInt8 = 0
    var scrollX: Double = 0
    var scrollY: Double = 0
    var phase: UInt8 = 0
    var momentum: UInt8 = 0
    var isRepeat: Bool = false
    /// 1 = single click, 2 = double click, 3 = triple click. Rides in the
    /// byte that used to be padding, so the payload stays 48 bytes.
    var clickCount: UInt8 = 1

    func encode() -> Data {
        var d = Data(capacity: 48)
        d.append(type.rawValue)
        d.appendUInt16BE(keyCode)
        d.appendUInt64BE(flags)
        d.appendDoubleBE(x)
        d.appendDoubleBE(y)
        d.append(button)
        d.appendDoubleBE(scrollX)
        d.appendDoubleBE(scrollY)
        d.append(phase)
        d.append(momentum)
        d.append(isRepeat ? 1 : 0)
        d.append(clickCount)
        return d
    }

    static func decode(_ d: Data) -> InputEvent? {
        guard d.count >= 48, let type = InputEventType(rawValue: d[d.startIndex]) else { return nil }
        let b = d.startIndex
        return InputEvent(
            type: type,
            keyCode: d.readUInt16BE(b + 1),
            flags: d.readUInt64BE(b + 3),
            x: d.readDoubleBE(b + 11),
            y: d.readDoubleBE(b + 19),
            button: d[b + 27],
            scrollX: d.readDoubleBE(b + 28),
            scrollY: d.readDoubleBE(b + 36),
            phase: d[b + 44],
            momentum: d[b + 45],
            isRepeat: d[b + 46] != 0,
            // 0 is what a pre-click-count client sends in the old pad byte.
            clickCount: max(1, d[b + 47])
        )
    }
}

extension Data {
    mutating func appendUInt16BE(_ v: UInt16) {
        var b = v.bigEndian
        Swift.withUnsafeBytes(of: &b) { append(contentsOf: $0) }
    }
    mutating func appendUInt32BE(_ v: UInt32) {
        var b = v.bigEndian
        Swift.withUnsafeBytes(of: &b) { append(contentsOf: $0) }
    }
    mutating func appendInt64BE(_ v: Int64) {
        var b = v.bigEndian
        Swift.withUnsafeBytes(of: &b) { append(contentsOf: $0) }
    }
    mutating func appendUInt64BE(_ v: UInt64) {
        var b = v.bigEndian
        Swift.withUnsafeBytes(of: &b) { append(contentsOf: $0) }
    }
    mutating func appendDoubleBE(_ v: Double) {
        appendUInt64BE(v.bitPattern)
    }
    func readUInt64BE(_ i: Int) -> UInt64 {
        var v: UInt64 = 0
        for j in 0..<8 { v = (v << 8) | UInt64(self[i + j]) }
        return v
    }
    func readDoubleBE(_ i: Int) -> Double {
        Double(bitPattern: readUInt64BE(i))
    }
    func readUInt32BE(_ i: Int) -> UInt32 {
        let b = self[i..<(i + 4)]
        return b.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }
    func readUInt16BE(_ i: Int) -> UInt16 {
        let b = self[i..<(i + 2)]
        return b.reduce(UInt16(0)) { ($0 << 8) | UInt16($1) }
    }
    func readInt64BE(_ i: Int) -> Int64 {
        var v: UInt64 = 0
        for j in 0..<8 { v = (v << 8) | UInt64(self[i + j]) }
        return Int64(bitPattern: v)
    }
}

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

// MARK: - TCP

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

// MARK: - SessionTransport conformance (T10)
//
// TCPConnection 就是 SessionTransport 的第一个（也是行为基线的那个）实现：
// 既有方法签名逐条满足协议要求，唯一的新增是 `tcpConnection`（返回自身）。
// 「解耦」的含义在调用方一侧——Server / SessionPump / 握手助手从 T10 起
// 面向协议编程，TCPConnection 不再是它们的参数类型；witness 全部落在
// 既有实现上，TCP 线序、T4 fd 安全、心跳行为零改动。
extension TCPConnection: SessionTransport {
    var tcpConnection: TCPConnection? { self }
}

final class TCPConnection: @unchecked Sendable {
    let fd: Int32
    private let sendLock = NSLock()
    init(fd: Int32) {
        self.fd = fd
        var one: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        // T4: sends that race close() now finish on the still-valid descriptor
        // and return EPIPE — which by default also raises SIGPIPE and kills
        // the process. The server helper ignores SIGPIPE globally, but the GUI
        // controller does not, so the socket itself says "no signal": callers
        // get the POSIX error instead, in every embedder. Darwin-specific
        // option (Linux would use send(2)'s MSG_NOSIGNAL).
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        // A client that stops reading must not pin a sender thread (and the
        // frames queued behind it) forever; 2 s is ~1000x the time a 200 KB
        // frame needs on the bridge.
        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    /// Session reads give up after this long without a packet. The client pings
    /// every 3 s and the server heartbeats every 1 s, so silence means the link
    /// is gone — without it a peer that vanishes (sleep, unplug, crash) leaves
    /// the reader blocked in `recv` forever.
    static let sessionRecvTimeout = 10

    /// Nil until the handshake completes; both ends install them at the same
    /// protocol point (right after authOk) so the nonce counters stay aligned.
    var outCipher: SessionCipher?
    var inCipher: SessionCipher?
    /// fd lifecycle (T4), all guarded by `closeLock`:
    /// - `closed`  set once by the first close(); no new I/O may start on `fd`
    ///   after it.
    /// - `activeIO` how many threads are currently inside send/recv/poll on
    ///   `fd`. The descriptor is closed only once this drains to zero, so a
    ///   concurrent `Darwin.close` can never invalidate a descriptor another
    ///   thread is about to use — the classic fd-reuse race in which the
    ///   kernel hands the same number to the next connection and a stray
    ///   write lands on the wrong socket.
    /// - `fdClosed` guards the single actual `Darwin.close(fd)`; `deinit`
    ///   closes as a backstop when the object is dropped without close().
    private var closed = false
    private var fdClosed = false
    private var activeIO = 0
    private let closeLock = NSLock()

    /// Enters an I/O section on `fd`: false when the connection is closed, in
    /// which case the caller must not touch the descriptor at all (it throws
    /// EBADF / returns false instead, matching what the old close-after-use
    /// produced, minus the race). `closeLock` is held only for this check —
    /// never across a blocking syscall.
    private func beginIO() -> Bool {
        closeLock.lock()
        defer { closeLock.unlock() }
        guard !closed, !fdClosed else { return false }
        activeIO += 1
        return true
    }

    /// Leaves an I/O section. The last thread out after close() performs the
    /// actual `Darwin.close(fd)`.
    private func endIO() {
        closeLock.lock()
        activeIO -= 1
        closeFDIfDrainedLocked()
        closeLock.unlock()
    }

    /// Performs the one and only close(2) once close() has been requested and
    /// no I/O is active. closeLock must be held.
    private func closeFDIfDrainedLocked() {
        guard closed, !fdClosed, activeIO == 0 else { return }
        fdClosed = true
        Darwin.close(fd)
    }

    func send(_ data: Data) throws {
        guard beginIO() else { throw POSIXError(.EBADF) }
        defer { endIO() }
        // Sealing must happen under the same lock as the write: encrypting
        // outside it lets two senders number the frames in one order and write
        // them in another, which the peer rejects as a bad MAC.
        sendLock.lock()
        defer { sendLock.unlock() }
        let wire = outCipher.map { $0.seal(data) } ?? data
        try sendParts([wire])
    }

    /// Frame fast path (T4): seals `payload` directly and writes
    /// [header, ciphertext, tag] back-to-back under one `sendLock` hold, so
    /// the frame leaves without ever materialising `header + payload` or the
    /// full sealed frame as one buffer. With a session cipher installed the
    /// bytes on the wire are identical to `send(packet(...))` — same AAD
    /// (header with FLAG_ENCRYPTED and the sealed length), same counter nonce,
    /// tag last. The length field is rebuilt from the payload so a caller bug
    /// cannot desync the peer's framing.
    func send(header pkt: PacketHeader, payload: Data) throws {
        guard beginIO() else { throw POSIXError(.EBADF) }
        defer { endIO() }
        sendLock.lock()
        defer { sendLock.unlock() }
        let head = PacketHeader(type: pkt.type, flags: pkt.flags, ptsMicros: pkt.ptsMicros,
                                payloadLength: UInt32(payload.count))
        let headData = head.encode()
        if let cipher = outCipher {
            // T12: large frames go out as independently sealed 256 KiB chunks
            // (negotiated via FLAG_SUPPORTS_CHUNKED_AEAD), bounding every
            // CryptoKit output allocation on this end as well. Smaller frames
            // keep the monolithic T4 fast path — the chunk count is derived
            // from the sealed length on the far end, so no other framing
            // changes.
            if cipher.chunkedAEAD, payload.count >= SessionCipher.aeadChunkSize {
                let sealed = cipher.sealChunked(header: headData, body: payload)
                try sendParts([sealed.header] + sealed.parts)
            } else {
                let sealed = cipher.seal(header: headData, body: payload)
                try sendParts([sealed.header, sealed.ciphertext, sealed.tag])
            }
        } else {
            try sendParts([headData, payload])
        }
    }

    /// Reusable ciphertext receive buffer for encrypted `recvFrame()` calls
    /// (single-reader TCP stream). Never handed directly to callers: decrypted
    /// plaintext is returned as a fresh `Data` owned by the caller.
    private var recvCipherBuf = Data()

    /// Pins up to 16 non-empty `Data` parts simultaneously as `iovec` entries
    /// and invokes `body` while all raw pointers remain valid.
    private func withPinnedIOVecs(_ parts: ArraySlice<Data>, accumulated: inout [iovec],
                                  _ body: ([iovec]) throws -> Void) throws {
        guard let first = parts.first else {
            try body(accumulated)
            return
        }
        let rest = parts.dropFirst()
        if first.isEmpty {
            try withPinnedIOVecs(rest, accumulated: &accumulated, body)
            return
        }
        try first.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            if let base = raw.baseAddress, raw.count > 0 {
                accumulated.append(iovec(iov_base: UnsafeMutableRawPointer(mutating: base),
                                         iov_len: raw.count))
            }
            try withPinnedIOVecs(rest, accumulated: &accumulated, body)
        }
    }

    /// Writes every part in order under one `sendLock` hold using `writev(2)`
    /// scatter-gather I/O so `[header, ciphertext, tag]` leaves in a single
    /// syscall without materialising a concatenated buffer.
    internal func sendParts(_ parts: [Data]) throws {
        let nonEmpty = parts.filter { !$0.isEmpty }
        guard !nonEmpty.isEmpty else { return }
        let batchLimit = 16
        var offset = 0
        while offset < nonEmpty.count {
            let end = min(offset + batchLimit, nonEmpty.count)
            var pinned: [iovec] = []
            pinned.reserveCapacity(end - offset)
            try withPinnedIOVecs(nonEmpty[offset..<end], accumulated: &pinned) { initial in
                var iovs = initial
                var idx = 0
                var stalls = 0
                while idx < iovs.count {
                    let count = Int32(iovs.count - idx)
                    let n = iovs.withUnsafeMutableBufferPointer { buf -> Int in
                        Darwin.writev(fd, buf.baseAddress!.advanced(by: idx), count)
                    }
                    if n > 0 {
                        stalls = 0
                        var left = n
                        while idx < iovs.count && left > 0 {
                            if left >= iovs[idx].iov_len {
                                left -= iovs[idx].iov_len
                                idx += 1
                            } else {
                                iovs[idx].iov_base = iovs[idx].iov_base.advanced(by: left)
                                iovs[idx].iov_len -= left
                                left = 0
                            }
                        }
                        continue
                    }
                    if n < 0 && errno == EINTR { continue }
                    if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                        // SO_SNDTIMEO fired: the peer is not draining. Give it one
                        // more window, then fail the session instead of blocking.
                        stalls += 1
                        if stalls > 1 { throw POSIXError(.ETIMEDOUT) }
                        continue
                    }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
            offset = end
        }
    }

    /// Wait until at least one byte is readable, without consuming it. This
    /// lets the handshake wait briefly for an optional config packet and then
    /// read that whole frame with the normal session timeout, instead of
    /// abandoning a partially read frame when the short wait expires.
    func waitReadable(seconds: Int) -> Bool {
        guard beginIO() else { return false }
        defer { endIO() }
        var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(0, seconds)) * 1_000_000_000
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            if now >= deadline { return false }
            let remaining = min(1_000, max(1, Int((deadline - now) / 1_000_000)))
            let result = poll(&descriptor, 1, Int32(remaining))
            if result > 0 { return descriptor.revents & Int16(POLLIN) != 0 }
            if result == 0 { continue }
            if errno != EINTR { return false }
        }
    }

    private func recvExactInto(_ out: inout Data, offset: Int = 0, count: Int) throws {
        guard beginIO() else { throw POSIXError(.EBADF) }
        defer { endIO() }
        let needed = offset + count
        if out.count < needed { out.count = needed }
        var got = 0
        while got < count {
            let n: Int = out.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.recv(fd, base.advanced(by: offset + got), count - got, 0)
            }
            if n == 0 { throw POSIXError(.ECONNRESET) }
            if n < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            got += n
        }
    }

    func recvExact(_ count: Int) throws -> Data {
        var out = Data(count: count)
        try recvExactInto(&out, count: count)
        return out
    }

    /// Reads one frame and decrypts it when the encrypted flag is set. Used by
    /// everything that runs after the handshake.
    /// No legitimate frame comes close: a 6016×3384 ProRes 422 frame is ~3 MB
    /// and HEVC is far smaller. The cap keeps a single 20-byte header from
    /// asking for a 4 GB allocation before authentication has even happened.
    static let maxPayload = 16 << 20

    func recvFrame() throws -> (PacketHeader, Data) {
        let hd = try recvExact(HEADER_SIZE)
        guard let head = PacketHeader.decode(hd) else { throw POSIXError(.EBADMSG) }
        guard head.payloadLength <= UInt32(Self.maxPayload) else {
            throw POSIXError(.EBADMSG)
        }
        let payloadLen = Int(head.payloadLength)
        if head.flags & FLAG_ENCRYPTED != 0 {
            guard let cipher = inCipher else { throw POSIXError(.EPROTO) }
            guard payloadLen >= 16 else { throw POSIXError(.EBADMSG) }
            if head.flags & FLAG_CHUNKED != 0 {
                // T12: FLAG_CHUNKED is only ever sent after both ends
                // negotiated FLAG_SUPPORTS_CHUNKED_AEAD. One arriving anyway
                // means a confused or hostile peer guessing at the per-chunk
                // counter layout — fail the session.
                guard cipher.chunkedAEAD else { throw POSIXError(.EBADMSG) }
                guard let ptLen = SessionCipher.chunkedPlaintextLength(sealedLength: payloadLen) else {
                    throw POSIXError(.EBADMSG)
                }
                // Chunks carry their nonces in the counter (like the
                // monolithic path), so the ciphertext goes to the reusable
                // buffer at offset 0 — no in-place nonce reservation needed.
                try recvExactInto(&recvCipherBuf, offset: 0, count: payloadLen)
                let wire = recvCipherBuf.prefix(payloadLen)
                // Video-sized frames decrypt into a pooled buffer whose Data
                // returns itself to the pool on release: steady-state 6K
                // traffic then touches the same warm pages frame after frame
                // instead of faulting in a fresh multi-MB allocation per
                // frame (the 2026-12-10 page-fault storm). Everything else is
                // low-rate and takes the plain fresh-Data path.
                if head.type == .frame || head.type == .tileFrame, ptLen >= SessionCipher.aeadChunkSize {
                    let rental = FrameBufferPool.shared.rent(minimumCapacity: ptLen)
                    let written = try cipher.openChunked(header: hd, body: wire,
                                                         destination: rental.writable)
                    return (head, rental.makeData(length: written))
                }
                return (head, try cipher.openChunked(header: hd, body: wire))
            }
            try recvExactInto(&recvCipherBuf, offset: SessionCipher.nonceSize, count: payloadLen)
            return (head, try cipher.openCombined(header: hd, buffer: &recvCipherBuf, payloadLength: payloadLen))
        }
        let body = try recvExact(payloadLen)
        // Once the session ciphers are in place every frame must be sealed: the
        // flag lives in the clear and is not covered by a MAC on plaintext
        // frames, so accepting one would let anyone on the link inject input or
        // forged video without knowing the password.
        guard inCipher == nil else { throw POSIXError(.EPROTO) }
        return (head, body)
    }

    func setRecvTimeout(_ seconds: Int) {
        // Not a read/write, but still a syscall on `fd`: run it under the same
        // begin/end discipline so a concurrent close can never reach a
        // descriptor number a later connection owns.
        guard beginIO() else { return }
        defer { endIO() }
        var tv = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    /// Idempotent close with fd-reuse safety (T4). The first call shuts both
    /// directions down — a quick syscall that wakes every thread blocked in
    /// send/recv/poll — but the descriptor itself is closed only once
    /// `activeIO` has drained: here when no I/O is in flight, otherwise by the
    /// last I/O thread to leave (or by `deinit` if close() was never called).
    /// In-flight reads/sends therefore finish on a still-valid descriptor and
    /// surface ECONNRESET/EPIPE, never a write through a number the kernel may
    /// already have handed to a new connection. `closeLock` is held only
    /// across the flag flip and the shutdown — never across a blocking
    /// operation, and never together with `sendLock` — so close() cannot
    /// deadlock against a stalled sender.
    func close() {
        closeLock.lock()
        defer { closeLock.unlock() }
        guard !closed else { return }
        closed = true
        Darwin.shutdown(fd, SHUT_RDWR)
        closeFDIfDrainedLocked()
    }

    /// Backstop for a connection dropped without close(). No I/O can be in
    /// flight here — every I/O path holds a strong reference for its whole
    /// call — so the flags are belt-and-braces for future APIs rather than a
    /// live race.
    deinit {
        closeLock.lock()
        let needShutdown = !closed
        closed = true
        let needClose = !fdClosed
        fdClosed = true
        closeLock.unlock()
        if needShutdown { Darwin.shutdown(fd, SHUT_RDWR) }
        if needClose { Darwin.close(fd) }
    }

    /// Installs the session ciphers as one step so a heartbeat or frame send
    /// can never observe a half re-keyed connection.
    func setSessionCiphers(send: SessionCipher?, recv: SessionCipher?) {
        sendLock.lock()
        outCipher = send
        inCipher = recv
        sendLock.unlock()
    }

    /// True only after both directions have a session cipher. A peer that
    /// skips the handshake must not be able to send plaintext frames.
    var hasSessionCipher: Bool {
        sendLock.lock()
        defer { sendLock.unlock() }
        return inCipher != nil && outCipher != nil
    }
}

struct BindTarget {
    /// Why this address was chosen. The GUI and the CLI warning hints branch on
    /// it: a wired-LAN fallback is functionally identical to a bridge bind, but
    /// it changes the threat model (the port is reachable from the whole
    /// subnet) and the bandwidth ceiling (1GbE vs ~60 Gbps Thunderbolt).
    enum Kind: Equatable {
        /// First address on a `bridge*` interface — the historical, supported path.
        case bridge
        /// No bridge address existed; this is a wired Ethernet port (`en*`,
        /// IFT_ETHER, up+running, not Wi-Fi). The "雷雳降级为有线" compatibility path.
        case wiredLAN
        /// The operator passed an explicit `--bind <ipv4>`; no advice attached.
        case explicit
    }

    let addr: in_addr
    let label: String
    let kind: Kind
    /// Nominal link rate reported by the interface (`if_data64.ifi_baudrate`),
    /// when known. Informational: ProRes sizing hints read it.
    let baudBps: UInt64?

    init(addr: in_addr, label: String, kind: Kind = .explicit, baudBps: UInt64? = nil) {
        self.addr = addr
        self.label = label
        self.kind = kind
        self.baudBps = baudBps
    }
}

/// Everything `pickAutoBind` needs about one interface. Built from getifaddrs
/// by `gatherInterfaceSnapshots`; the pure struct exists so the selection
/// matrix is unit-testable without monkey-patching the system interface list.
struct InterfaceSnapshot {
    let name: String
    /// `if_data64.ifi_type` from the interface's AF_LINK entry. Informational
    /// only: the kernel registers Wi-Fi with IFT_ETHER too, so this field alone
    /// cannot separate wired from wireless (measured 2026-12-06 — see mediaType).
    let ifType: UInt64?
    /// IFM_TYPE of the current media from SIOCGIFMEDIA: 0x20 (IFM_ETHER) wired,
    /// 0x80 (IFM_IEEE80211) Wi-Fi, nil when the ioctl fails (tunnels, loopback).
    let mediaType: UInt32?
    let up: Bool
    let running: Bool
    let baudBps: UInt64?
    let addresses: [in_addr]
}

// net/if_media.h values, spelled out because Darwin does not expose the macros
// to Swift and the numeric contract is stable across macOS releases.
private let kIFFUP: UInt32 = 0x1
private let kIFFRUNNING: UInt32 = 0x2
private let kIFMETHER: UInt32 = 0x20       // IFM_ETHER
private let kIFMIEEE80211: UInt32 = 0x80   // IFM_IEEE80211

/// SIOCGIFMEDIA as _IOWR('i', 56, struct ifmediareq) with
/// sizeof(struct ifmediareq) == 44 on arm64 macOS. Swift refuses to import the
/// macro ("structure not supported"), so the value is spelled out; verified
/// against the macOS 27.2 SDK with a clang probe on 2026-12-06.
private let kSIOCGIFMEDIA: UInt = 0xc0_2c_69_38

/// IFM_TYPE of the interface's current media, or nil when the ioctl fails
/// (tunnels and loopback return ENOTTY). The kernel registers Wi-Fi with
/// ifi_type == IFT_ETHER in getifaddrs (measured: en0 on Wi-Fi reports 0x06),
/// so SIOCGIFMEDIA is the only reliable wired-vs-Wi-Fi discriminator.
func queryMediaType(_ name: String) -> UInt32? {
    let fd = socket(AF_INET, SOCK_DGRAM, 0)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var ifmr = ifmediareq()
    memset(&ifmr, 0, MemoryLayout<ifmediareq>.size)
    let bytes = Array(name.utf8.prefix(Int(IFNAMSIZ) - 1))
    withUnsafeMutableBytes(of: &ifmr.ifm_name) { dst in
        for (i, b) in bytes.enumerated() { dst[i] = b }
    }
    guard ioctl(fd, kSIOCGIFMEDIA, &ifmr) == 0 else { return nil }
    return UInt32(bitPattern: Int32(ifmr.ifm_current)) & 0xff
}

func ipv4String(_ a: in_addr) -> String {
    var x = a
    var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
    inet_ntop(AF_INET, &x, &buf, socklen_t(INET_ADDRSTRLEN))
    return String(cString: buf)
}

func ipv4HostOrder(_ a: in_addr) -> UInt32 { UInt32(bigEndian: a.s_addr) }

/// 169.254.0.0/16 — self-assigned. On a direct Ethernet cable between two Macs
/// this is the *expected* configuration, so it is usable, only deprioritized.
func isIPv4LinkLocal(_ a: in_addr) -> Bool { (ipv4HostOrder(a) >> 16) == 0xA9FE }

/// Wired candidates must be real NIC ports: `en<N>`. This excludes `anpi*`
/// (Apple's internal network plugin interfaces, which also report IFT_ETHER
/// but never carry the peer), `bridge*` members, tunnels and loopback.
func isWiredEthernetName(_ name: String) -> Bool {
    guard name.hasPrefix("en") else { return false }
    let digits = name.dropFirst(2)
    return !digits.isEmpty && digits.allSatisfy(\.isNumber)
}

private func natSuffix(_ name: String) -> Int { Int(name.dropFirst(2)) ?? 0 }

/// Snapshot the real interface list. Type, flags and baudrate are read from
/// each interface's AF_LINK entry (AF_INET entries do not reliably carry
/// if_data64), addresses from the AF_INET entries.
func gatherInterfaceSnapshots() -> [InterfaceSnapshot] {
    var ifap: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifap) == 0, let head = ifap else { return [] }
    defer { freeifaddrs(ifap) }

    final class Row {
        let name: String
        var ifType: UInt64?
        var up = false
        var running = false
        var baudBps: UInt64?
        var addresses: [in_addr] = []
        init(name: String) { self.name = name }
    }
    var rows: [String: Row] = [:]
    func row(_ rawName: String) -> Row {
        // Aliases can arrive as "en0:1"; they are the same physical interface.
        let name = String(rawName.split(separator: ":").first ?? Substring(rawName))
        if let r = rows[name] { return r }
        let r = Row(name: name)
        rows[name] = r
        return r
    }

    var cur: UnsafeMutablePointer<ifaddrs>? = head
    while let c = cur {
        let r = row(String(cString: c.pointee.ifa_name))
        let flags = c.pointee.ifa_flags
        if flags & kIFFUP != 0 { r.up = true }
        if flags & kIFFRUNNING != 0 { r.running = true }
        if let data = c.pointee.ifa_data {
            let d = data.assumingMemoryBound(to: if_data64.self).pointee
            // ifi_type is u_char in recent SDKs (IFT_ETHER=0x06, IFT_IEEE80211=0xdd)
            r.ifType = UInt64(d.ifi_type)
            r.baudBps = d.ifi_baudrate
        }
        if let sa = c.pointee.ifa_addr, sa.pointee.sa_family == sa_family_t(AF_INET) {
            let a = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            r.addresses.append(a)
        }
        cur = c.pointee.ifa_next
    }
    return rows.values.map { r -> InterfaceSnapshot in
        // Media is queried per candidate NIC only — a plain UDP socket ioctl,
        // no privileged calls, and tunnels/loopback would fail anyway.
        let media = isWiredEthernetName(r.name) ? queryMediaType(r.name) : nil
        return InterfaceSnapshot(name: r.name, ifType: r.ifType, mediaType: media,
                                 up: r.up, running: r.running, baudBps: r.baudBps,
                                 addresses: r.addresses)
    }
}

/// Selection matrix behind `--bind auto`:
///
/// 1. `bridge*` with an IPv4 address — exactly the historical behavior, flags
///    unchecked so an existing deployment never changes its binding decision.
/// 2. Otherwise the first usable address on a wired Ethernet port: name
///    `en<N>`, media class IFM_ETHER from SIOCGIFMEDIA, up and running.
///    Wi-Fi is never selected by auto — its media type is IFM_IEEE80211 even
///    though the kernel reports ifi_type == IFT_ETHER, and it is out of the
///    supported bandwidth and threat envelope anyway (README「局域网/Wi-Fi」).
///    A globally-routable or private address beats a 169.254 link-local one;
///    when only link-local exists it is used, because a bare cable between two
///    Macs self-assigns exactly that.
/// 3. Nothing usable → 2002, which the supervisor treats as "keep the virtual
///    display and wait for a network".
func pickAutoBind(from interfaces: [InterfaceSnapshot]) throws -> BindTarget {
    for i in interfaces where i.name.hasPrefix("bridge") {
        if let addr = i.addresses.first {
            return BindTarget(addr: addr, label: "\(i.name) \(ipv4String(addr))",
                              kind: .bridge, baudBps: i.baudBps)
        }
    }

    struct WiredCandidate {
        let name: String
        let addr: in_addr
        let linkLocal: Bool
        let baudBps: UInt64?
    }
    var wired: [WiredCandidate] = []
    for i in interfaces where isWiredEthernetName(i.name) && i.mediaType == kIFMETHER
        && i.up && i.running {
        for addr in i.addresses {
            wired.append(WiredCandidate(name: i.name, addr: addr,
                                        linkLocal: isIPv4LinkLocal(addr), baudBps: i.baudBps))
        }
    }
    wired.sort {
        if $0.linkLocal != $1.linkLocal { return !$0.linkLocal }
        if natSuffix($0.name) != natSuffix($1.name) { return natSuffix($0.name) < natSuffix($1.name) }
        return ipv4HostOrder($0.addr) < ipv4HostOrder($1.addr)
    }
    if let pick = wired.first(where: { !$0.linkLocal }) ?? wired.first {
        return BindTarget(addr: pick.addr, label: "\(pick.name) \(ipv4String(pick.addr)) (wired LAN)",
                          kind: .wiredLAN, baudBps: pick.baudBps)
    }

    throw NSError(domain: "boltkvm", code: 2002, userInfo: [NSLocalizedDescriptionKey:
        "no Thunderbolt bridge or wired Ethernet address found; pass --bind <ipv4> (e.g. the LAN address), 127.0.0.1 (loopback test), or 0.0.0.0 (all interfaces)"])
}

/// "auto" picks the first address on a Thunderbolt bridge (`bridge*`), falling
/// back to a wired Ethernet port when the bridge is absent — the
/// 「雷雳降级为有线（同一网段）」scenario. Wi-Fi is deliberately not auto-selected.
/// Pass an explicit IPv4 address to override, e.g. `--bind 127.0.0.1` for
/// same-host tests.
func resolveBindAddress(_ spec: String) throws -> BindTarget {
    if spec == "auto" {
        let target = try pickAutoBind(from: gatherInterfaceSnapshots())
        if target.kind == .wiredLAN {
            // Ends up in ~/Library/Logs/BoltKVM.log on the controlled Mac.
            log("bind: no Thunderbolt bridge; using \(target.label)")
            log("bind: the port is now reachable from the whole LAN segment — prefer the 被控端 panel's 256-bit static key (README 安全)")
        }
        return target
    }
    var a = in_addr()
    guard inet_pton(AF_INET, spec, &a) == 1 else {
        throw NSError(domain: "boltkvm", code: 2003,
                      userInfo: [NSLocalizedDescriptionKey: "invalid --bind address '\(spec)'"])
    }
    return BindTarget(addr: a, label: spec)
}

/// Bind failures that can clear up on their own while the machine is still
/// useful as a display: neither the Thunderbolt bridge nor a wired Ethernet
/// port has an address yet (2002), the previous helper has not released the
/// port, or the address went away between resolving it and binding. The server
/// must not exit on these — it owns the virtual display, and exiting takes the
/// display down with it, which is visible as the desktop flipping between two
/// resolutions on a remote console.
func isTransientBindError(_ error: Error) -> Bool {
    let ns = error as NSError
    if ns.domain == "boltkvm" && ns.code == 2002 { return true }
    if let posix = error as? POSIXError {
        switch posix.code {
        case .EADDRINUSE, .EADDRNOTAVAIL, .ENETDOWN: return true
        default: return false
        }
    }
    return false
}

final class TCPListener: @unchecked Sendable {
    let fd: Int32
    let label: String
    /// Why the bound address was chosen (bridge / wired-LAN fallback / explicit).
    /// The server startup path reads it to emit link-appropriate advice.
    let bindKind: BindTarget.Kind
    let bindBaudBps: UInt64?
    init(port: UInt16, bind spec: String = "auto") throws {
        let target = try resolveBindAddress(spec)
        label = target.label
        bindKind = target.kind
        bindBaudBps = target.baudBps
        fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = target.addr
        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard listen(fd, 1) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    func accept() throws -> TCPConnection {
        var addr = sockaddr_storage()
        var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let cfd = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.accept(fd, $0, &len)
            }
        }
        guard cfd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return TCPConnection(fd: cfd)
    }

    /// poll(2)-bounded accept: returns nil after `timeoutSeconds` with no
    /// connection. Without it, `--seconds N` only *intended* to bound the
    /// process — accept(2) blocked a queue thread forever and the deadline was
    /// never reached (found 2026-12-06: a `--seconds 2` server ran until killed).
    func acceptOrTimeout(_ timeoutSeconds: Double) throws -> TCPConnection? {
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let n = withUnsafeMutablePointer(to: &pfd) { p in
            poll(p, 1, Int32((timeoutSeconds * 1000).rounded()))
        }
        guard n > 0 else { return nil } // 0 = timeout; EINTR ends the slice too
        return try accept()
    }

    func close() { Darwin.close(fd) }
}

// MARK: - small helpers

func packet(type: PacketType, flags: UInt8 = 0, ptsMicros: Int64 = 0, payload: Data) -> Data {
    let header = PacketHeader(type: type, flags: flags, ptsMicros: ptsMicros, payloadLength: UInt32(payload.count))
    var d = header.encode()
    d.append(payload)
    return d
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

func tcpConnect(host: String, port: UInt16, timeoutSeconds: Int = 5) throws -> TCPConnection {
    var hints = addrinfo()
    hints.ai_family = AF_UNSPEC
    hints.ai_socktype = SOCK_STREAM
    var info: UnsafeMutablePointer<addrinfo>?
    let gai = getaddrinfo(host, String(port), &hints, &info)
    guard gai == 0, let first = info else {
        throw POSIXError(.EHOSTUNREACH)
    }
    defer { freeaddrinfo(info) }
    var lastErr: Int32 = ECONNREFUSED
    var p: UnsafeMutablePointer<addrinfo>? = first
    while let ai = p {
        let fd = socket(ai.pointee.ai_family, ai.pointee.ai_socktype, ai.pointee.ai_protocol)
        if fd >= 0 {
            var tv = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            // The server sends a 1s heartbeat even when the desktop is static,
            // so a 10s receive timeout only trips on a real network failure.
            var recvTV = timeval(tv_sec: max(10, timeoutSeconds), tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &recvTV, socklen_t(MemoryLayout<timeval>.size))
            if Darwin.connect(fd, ai.pointee.ai_addr, ai.pointee.ai_addrlen) == 0 {
                return TCPConnection(fd: fd)
            }
            lastErr = errno
            Darwin.close(fd)
        }
        p = ai.pointee.ai_next
    }
    throw POSIXError(POSIXErrorCode(rawValue: lastErr) ?? .ECONNREFUSED)
}
