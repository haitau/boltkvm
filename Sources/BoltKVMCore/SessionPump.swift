import Foundation

/// The packet loop both clients share: authenticate, then feed the decoder and
/// report counters. Everything UI- or CLI-specific — state changes, config
/// requests, stats formatting — is a callback, so the wire behaviour lives in
/// one place instead of two nearly identical loops (B8).
final class SessionPump {
    /// Traffic since the previous `onWindow` call (roughly one second).
    struct Window {
        let packets: Int
        let frames: Int
        let bytes: Int
        let seconds: Double

        var fps: Double { seconds > 0 ? Double(frames) / seconds : 0 }
        var mbps: Double { seconds > 0 ? Double(bytes) * 8 / seconds / 1e6 : 0 }
    }

    var onChallenge: ((Data) throws -> Void)?
    var onAuthOk: ((PacketHeader, Data) throws -> Void)?
    var onFormat: ((StreamFormat) -> Void)?
    var onAudio: ((Data) -> Void)?
    var onClipboard: ((Data) -> Void)?
    var onFileTransfer: ((Data) -> Void)?
    /// Server → client operational notice (`.notice`, UTF-8 text): e.g. the
    /// input-injection permission was lost at runtime and clicks/keys will not
    /// reach the remote until it is re-granted.
    var onNotice: ((String) -> Void)?
    /// Server → client hardware cursor shape (T7, `.cursor`): fired with the
    /// decoded `CursorPacket` whenever the remote's cursor shape changed. The
    /// GUI client applies it as a native `NSCursor`; the CLI leaves it nil and
    /// the packet is simply dropped after decode. Malformed payloads (oversized
    /// dimensions, truncated PNG) never fire the callback.
    var onCursor: ((CursorPacket) -> Void)?
    var onWindow: ((Window) -> Void)?
    /// Lifetime totals every 60 s; the CLI smoke test uses it to prove the loop
    /// is still alive on a quiet screen.
    var onLongWindow: ((_ packets: Int, _ frames: Int) -> Void)?
    /// Set by real GUI/CLI clients. Tests that drive the pump with raw packets
    /// leave it false; production paths must not accept frames before auth.
    var requireAuthenticatedTransport = false
    private var authenticated = false
    private let keepAliveLock = NSLock()
    private var keepAliveAllowed = false

    let decoder: VideoDecoder
    private let conn: TCPConnection
    private(set) var lastType: PacketType?
    /// Lifetime totals, for the caller's final report.
    private(set) var packets = 0
    private(set) var frames = 0
    /// R-2 measurement: when the client asked for a keyframe (HEVC drop path)
    /// and the next keyframe arrives, log the request→keyframe latency. That
    /// bounds the visible corruption window after a client-side drop. Written
    /// from the decoder callback thread, read from the packet loop, hence the
    /// lock.
    private let keyframeRequestLock = NSLock()
    private var keyframeRequestSentAt: UInt64 = 0

    init(conn: TCPConnection, decoder: VideoDecoder) {
        self.conn = conn
        self.decoder = decoder
        // A client-side HEVC drop (decode queue full / decode failure) leaves
        // the reference chain broken until the next IDR (~1 s of artefacts).
        // VideoDecoder rate-limits the decision; here we only forward it as a
        // `requestKeyframe` command once the session is encrypted. Old servers
        // ignore the unknown command byte, so this stays version-safe.
        decoder.onRequestKeyframe = { [weak self] in
            guard let self, self.conn.hasSessionCipher else { return }
            do {
                try self.conn.send(packet(type: .command,
                                          payload: Data([RemoteAction.requestKeyframe.rawValue])))
                self.keyframeRequestLock.lock()
                self.keyframeRequestSentAt = DispatchTime.now().uptimeNanoseconds
                self.keyframeRequestLock.unlock()
                log("hevc: client dropped frame; requested keyframe from server")
            } catch {
                log("hevc: keyframe request send failed: \(error)")
            }
        }
    }

    /// Keyframe-after-request measurement (see `keyframeRequestSentAt`).
    private func noteKeyframeArrival(_ header: PacketHeader) {
        guard header.flags & 1 != 0 else { return }
        keyframeRequestLock.lock()
        let sentAt = keyframeRequestSentAt
        keyframeRequestSentAt = 0
        keyframeRequestLock.unlock()
        guard sentAt != 0 else { return }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - sentAt) / 1e6
        log("hevc: keyframe arrived \(String(format: "%.0f", ms)) ms after client request")
    }

    /// Runs until the connection fails or `deadline` passes. Throws the socket
    /// error so the caller can decide whether it means "wrong key" (CLI/app
    /// state) or an ordinary disconnect.
    func run(deadline: DispatchTime? = nil) throws {
        // Keep-alive in the client→server direction: the server's read loop only
        // sees input when the user acts, so without a periodic packet an idle
        // session would look dead to a read timeout.
        let ping = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "boltkvm.clock.ping"))
        ping.schedule(deadline: .now() + 3, repeating: 3)
        ping.setEventHandler { [weak self, conn] in
            // The handshake swaps ciphers; a ping sealed with the old key is
            // rejected by the peer and tears down a valid session.
            guard self?.allowsKeepAlive == true else { return }
            _ = try? conn.send(timeSyncRequest())
        }
        ping.resume()
        defer { ping.cancel() }

        var winPackets = 0, winFrames = 0, winBytes = 0
        var last = DispatchTime.now().uptimeNanoseconds
        var lastLong = last
        while true {
            if let deadline, DispatchTime.now() >= deadline { return }
            let (header, payload) = try conn.recvFrame()
            lastType = header.type
            packets += 1
            winPackets += 1
            winBytes += payload.count
            switch header.type {
            case .command, .input, .config, .authExchange, .authResponse, .heartbeat, .unknown:
                break  // client never receives these, needs no action, or predates us
            case .authChallenge:
                try onChallenge?(payload)
            case .authOk:
                try onAuthOk?(header, payload)
                authenticated = true
            case .format:
                try requireSession()
                if let f = StreamFormat.decode(payload) {
                    try decoder.configure(f)
                    onFormat?(f)
                }
            case .frame:
                try requireSession()
                frames += 1
                winFrames += 1
                noteKeyframeArrival(header)
                decoder.decode(payload, ptsMicros: header.ptsMicros)
            case .tileFrame:
                // T9 hybrid 4:4:4: lossless dirty-rect patches. The decoder
                // drops them unless a hybrid444 format packet was configured
                // (the wire contract: tiles only exist on negotiated
                // sessions), so a non-hybrid session that somehow received
                // type 17 cannot touch the screen. This case exists because
                // PacketType gained an enum member and the switch must stay
                // exhaustive — the pump adds no logic of its own beyond the
                // session gate.
                try requireSession()
                decoder.handleTileFrame(payload: payload, ptsMicros: header.ptsMicros)
            case .audio:
                try requireSession()
                onAudio?(payload)
            case .clipboard:
                try requireSession()
                onClipboard?(payload)
            case .fileTransfer:
                try requireSession()
                onFileTransfer?(payload)
            case .notice:
                if let text = String(data: payload, encoding: .utf8), !text.isEmpty {
                    onNotice?(text)
                }
            case .cursor:
                // T7: only after the session is sealed, like every other
                // server→client content packet. A payload that fails the
                // CursorPacket validation (oversized dimensions, length
                // mismatch) is dropped silently — an old-style forged or
                // corrupt frame must not disturb the session.
                try requireSession()
                if let cursorPacket = CursorPacket.decode(payload) {
                    onCursor?(cursorPacket)
                }
            case .timeSync:
                handleTimeSync(header, payload, decoder: decoder)
            }
            let now = DispatchTime.now().uptimeNanoseconds
            if now - last >= 1_000_000_000 {
                onWindow?(Window(packets: winPackets, frames: winFrames,
                                 bytes: winBytes, seconds: Double(now - last) / 1e9))
                winPackets = 0; winFrames = 0; winBytes = 0
                last = now
            }
            if now - lastLong >= 60_000_000_000 {
                lastLong = now
                onLongWindow?(packets, frames)
            }
        }
    }

    /// Called after the client has installed its session ciphers.
    func allowKeepAlive() {
        keepAliveLock.lock()
        keepAliveAllowed = true
        keepAliveLock.unlock()
    }

    private var allowsKeepAlive: Bool {
        keepAliveLock.lock()
        defer { keepAliveLock.unlock() }
        return keepAliveAllowed
    }

    private func requireSession() throws {
        guard requireAuthenticatedTransport else { return }
        guard authenticated, conn.hasSessionCipher else { throw POSIXError(.EPROTO) }
    }
}
