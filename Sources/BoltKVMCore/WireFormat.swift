import Foundation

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
    /// GPU-diffed raw BGRA tile update (gpu-raw). Payload layout is pinned in
    /// `RawTileLayout` (RawTileCodec.swift): tileSize(UInt16, fixed 64) +
    /// tileCount(UInt16) + tileCount × {tx,ty} (UInt16 each) + tileCount ×
    /// 16384 bytes of uncompressed BGRA (fixed 64×64×4 per tile, row width
    /// 256). No compression on purpose: the tiles come straight off the GPU
    /// diff of two captured frames and ride the wire as-is.
    ///
    /// Compatibility contract (same as tileFrame, appended, never renumbered):
    /// a server emits rawTileFrame ONLY on a session negotiated as
    /// `VideoCodec.gpuRawTile` via the format packet's codec field. An old
    /// peer decodes the type as `.unknown`, skips the length-prefixed payload
    /// and keeps working, so hevc/prores/hybrid sessions never see type 20 on
    /// their wire. Rides the video stream class with format/frame so the
    /// ProRes fallback frame and the tiles it replaces stay strictly ordered.
    case rawTileFrame = 20
    /// Client → server microphone return. Payload is raw PCM, 48 kHz, 2 ch,
    /// signed 16-bit little-endian interleaved (the original audio format).
    /// Opt-in only (`--mic` / the per-host microphone toggle); a server that
    /// predates this decodes `.unknown` and skips it. Appended, never renumbered.
    case micAudio = 21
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

    /// Unicode committed text：payload = [12+1=13, flags UInt64 BE, UTF-8 bytes]。
    /// 主控端「粘贴为 Unicode 文本」用 CGEventKeyboardSetUnicodeString 在被控端
    /// 直接注入已提交文本，不经过远端剪贴板 + ⌘V（那条路会覆盖用户剪贴板、
    /// 在非 ASCII/中文输入法下会触发 composition）。
    case unicodeText = 13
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
    /// Thunderbolt-oriented hybrid 4:4:4: lossless dirty-rect tiles (~1-3 ms)
    /// for typing/small updates paired with intra-frame ProRes 422 (~8 ms,
    /// zero HEVC pipeline/IDR stall) for full-screen motion.
    case hybridProRes = 4
    /// GPU raw tiles: a Metal compute pass diffs the current capture against
    /// the last acknowledged frame in 64×64 BGRA tiles (`PacketType.rawTileFrame`,
    /// uncompressed, ~0.5-1 ms at 4K) and ships only the changed ones; when the
    /// dirty area exceeds the tile budget the session falls back to a ProRes
    /// 422 intra frame, which is why `videoSubCodecIsProRes` includes it.
    /// Negotiation is the format packet's codec field: a client that decodes
    /// `gpuRawTile` must configure for mixed rawTileFrame+frame traffic; a
    /// client that predates the value rejects the whole format packet, and the
    /// mode is opt-in only (`--codec gpu-raw`), so existing sessions are
    /// unaffected byte for byte.
    case gpuRawTile = 5
    /// auto-hybrid-prores（审计原型，opt-in）：服务端用 GPU 精确差分检出 64×64
    /// 脏块，经 LZ4 编码后走现有 `tileFrame`（type 17）线格式；脏区过大/压缩
    /// 字节或耗时超预算/队列吃紧时动态回退 ProRes 422 整帧（与 hybridProRes
    /// 共用客户端混合贴片+ProRes 解码路径）。值 6 为 append-only：旧客户端
    /// 解不出新 version 会拒收整个 format 包；0.30.1 起该模式为默认编码
    /// （ADR-0007），旧客户端须升级双端后使用默认档，或服务端显式
    /// `--codec prores` 保持旧路径。
    case autoHybridProRes = 6

    var usesTiles: Bool { self == .hybrid444 || self == .hybridProRes || self == .autoHybridProRes }
    var usesGpuRawTiles: Bool { self == .gpuRawTile }
    /// GPU 精确差分驱动的 LZ4 脏块通路（auto-hybrid-prores）。
    var usesGpuDiffTiles: Bool { self == .autoHybridProRes }
    var videoSubCodecIsProRes: Bool { self == .prores422 || self == .hybridProRes || self == .gpuRawTile || self == .autoHybridProRes }
    var videoSubCodecIsHEVC: Bool { self == .hevc || self == .hybrid444 }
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

func packet(type: PacketType, flags: UInt8 = 0, ptsMicros: Int64 = 0, payload: Data) -> Data {
    let header = PacketHeader(type: type, flags: flags, ptsMicros: ptsMicros, payloadLength: UInt32(payload.count))
    var d = header.encode()
    d.append(payload)
    return d
}
