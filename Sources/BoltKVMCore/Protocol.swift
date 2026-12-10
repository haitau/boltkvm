import Foundation
import Darwin
import CryptoKit
import Security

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
