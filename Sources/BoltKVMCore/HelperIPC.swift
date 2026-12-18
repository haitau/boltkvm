import Foundation
import Darwin

// Helper control plane: NDJSON JSON-RPC 2.0 over a Unix domain socket. The
// socket's directory is 0700 and the socket file 0600 — the connection can
// shut the helper down, so only the same user may talk to it.
enum HelperSocketPath {
    static let fileName = "helper.sock"
    /// `sun_path` is a fixed 104-byte field; the NUL terminator must fit or two paths alias one socket.
    static let maxPathBytes = 103
    /// `~/Library/Application Support/BoltKVM/helper.sock`
    static var defaultPath: String {
        ((NSHomeDirectory() as NSString).appendingPathComponent("Library/Application Support/BoltKVM") as NSString).appendingPathComponent(fileName)
    }

    /// Creates the parent directory (0700, BoltKVM's subdir only) if needed.
    static func ensureDirectory(for path: String) throws {
        guard path.utf8.count <= maxPathBytes else { throw POSIXError(.ENAMETOOLONG) }
        let dir = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir)
    }

    /// Clears a socket file a killed helper left behind (bind refuses to overwrite); a foreign file fails bind loudly instead.
    static func removeStaleSocket(at path: String) {
        var st = stat()
        guard lstat(path, &st) == 0, st.st_mode & S_IFMT == S_IFSOCK else { return }
        unlink(path)
    }
}

/// Splits a byte stream into lines: half packets stay buffered until their newline lands, coalesced bursts emit one line each; empty and non-UTF-8 lines are skipped; a newline-less peer's buffer is dropped at the ceiling.
struct NDJSONSplitter {
    static let maxBufferBytes = 1 << 20
    private var buffer = Data()

    mutating func feed(_ chunk: Data) -> [String] {
        buffer.append(chunk)
        var lines: [String] = []
        while let newline = buffer.firstIndex(of: 0x0A) {
            let lineData = buffer.subdata(in: buffer.startIndex..<newline)
            buffer.removeSubrange(buffer.startIndex...newline)
            guard let line = String(data: lineData, encoding: .utf8), !line.isEmpty, line != "\r" else { continue }
            lines.append(line.hasSuffix("\r") ? String(line.dropLast()) : line)
        }
        if buffer.count > Self.maxBufferBytes { buffer.removeAll() }
        return lines
    }
}

/// Helper → App notifications (the JSON `"method"` is the case name; `bindKind` is "bridge" / "wiredLAN" / "explicit").
enum HelperEvent: Equatable {
    case listening(label: String, port: Int, bindKind: String)
    case displayOnly, clientConnected, sessionEnded
    case stats(fps: Double, mbps: Double, encLatMs: Double)
    case virtualDisplay(id: Int, logicalWidth: Int, logicalHeight: Int,
                        backingWidth: Int, backingHeight: Int, hiDPI: Bool)
    case permissionWarning(message: String)
}

/// App → Helper commands over the UDS control plane.
///
/// Runtime vs. restart-only contract:
/// - `updateDisplay`: live-applied when idle (destroy-and-recreate builtin virtual
///   display), or queued until the active session ends when streaming.
/// - `shutdown`: live-applied (clean exit equivalent to SIGTERM).
/// - `updateAudio` / `updateClipboard`: **restart-only** — audio capture and
///   clipboard sync are fixed at helper/session startup and are not hot-toggled
///   at runtime. Retained in the wire enum for protocol compatibility (the helper
///   replies `commandAck(applied: false)`); callers must restart the helper for
///   audio/clipboard/port/key changes to take effect.
enum HelperCommand: Equatable {
    case updateDisplay(width: Int, height: Int, quality: String)
    /// Restart-only: retained on wire for compatibility; helper responds `applied: false`.
    case updateAudio(enabled: Bool)
    /// Restart-only: retained on wire for compatibility; helper responds `applied: false`.
    case updateClipboard(enabled: Bool)
    case shutdown
}

/// JSON-RPC 2.0 envelopes, one per NDJSON line, no request `id`. Tolerant decode: missing fields fall back to zero/empty so an older peer still drives a newer one; unknown methods and non-JSON lines are rejected.
enum HelperMessage {
    static func encode(_ event: HelperEvent) -> Data? {
        let (method, params): (String, [String: Any]) = switch event {
        case .listening(let label, let port, let bindKind): ("listening", ["label": label, "port": port, "bindKind": bindKind])
        case .displayOnly: ("displayOnly", [:])
        case .clientConnected: ("clientConnected", [:])
        case .sessionEnded: ("sessionEnded", [:])
        case .stats(let fps, let mbps, let encLatMs): ("stats", ["fps": fps, "mbps": mbps, "encLatMs": encLatMs])
        case .virtualDisplay(let id, let lw, let lh, let bw, let bh, let hiDPI): ("virtualDisplay", ["id": id, "logicalWidth": lw, "logicalHeight": lh, "backingWidth": bw, "backingHeight": bh, "hiDPI": hiDPI])
        case .permissionWarning(let message): ("permissionWarning", ["message": message])
        }
        return envelope(method: method, params: params)
    }

    static func encode(_ command: HelperCommand) -> Data? {
        let (method, params): (String, [String: Any]) = switch command {
        case .updateDisplay(let width, let height, let quality): ("updateDisplay", ["width": width, "height": height, "quality": quality])
        case .updateAudio(let enabled): ("updateAudio", ["enabled": enabled])
        case .updateClipboard(let enabled): ("updateClipboard", ["enabled": enabled])
        case .shutdown: ("shutdown", [:])
        }
        return envelope(method: method, params: params)
    }

    /// T6b reply frame; not a `HelperEvent` case, so a pre-T6b app drops the unknown method silently (backward-compatible wire).
    static func encodeAck(command: String, applied: Bool, detail: String) -> Data? {
        envelope(method: "commandAck", params: ["command": command, "applied": applied, "detail": detail])
    }

    static func decodeEvent(_ line: String) -> HelperEvent? {
        guard let (method, p) = envelope(from: line) else { return nil }
        return switch method {
        case "listening": .listening(label: string(p, "label"), port: int(p, "port"), bindKind: string(p, "bindKind"))
        case "displayOnly": .displayOnly
        case "clientConnected": .clientConnected
        case "sessionEnded": .sessionEnded
        case "stats": .stats(fps: double(p, "fps"), mbps: double(p, "mbps"), encLatMs: double(p, "encLatMs"))
        case "virtualDisplay": .virtualDisplay(id: int(p, "id"), logicalWidth: int(p, "logicalWidth"), logicalHeight: int(p, "logicalHeight"), backingWidth: int(p, "backingWidth"), backingHeight: int(p, "backingHeight"), hiDPI: bool(p, "hiDPI"))
        case "permissionWarning": .permissionWarning(message: string(p, "message"))
        default: nil
        }
    }

    /// Same tolerance rules as `decodeEvent`, for the App → Helper direction.
    static func decodeCommand(_ line: String) -> HelperCommand? {
        guard let (method, p) = envelope(from: line) else { return nil }
        return switch method {
        case "updateDisplay": .updateDisplay(width: int(p, "width"), height: int(p, "height"), quality: string(p, "quality"))
        case "updateAudio": .updateAudio(enabled: bool(p, "enabled"))
        case "updateClipboard": .updateClipboard(enabled: bool(p, "enabled"))
        case "shutdown": .shutdown
        default: nil
        }
    }

    private static func envelope(method: String, params: [String: Any]) -> Data? {
        let object: [String: Any] = ["jsonrpc": "2.0", "method": method, "params": params]
        guard JSONSerialization.isValidJSONObject(object), var data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return nil }
        data.append(0x0A); return data
    }

    private static func envelope(from line: String) -> (method: String, params: [String: Any])? {
        guard let data = line.data(using: .utf8), let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], let method = object["method"] as? String else { return nil }
        return (method, object["params"] as? [String: Any] ?? [:])
    }

    private static func string(_ p: [String: Any], _ k: String) -> String { p[k] as? String ?? "" }
    private static func int(_ p: [String: Any], _ k: String) -> Int { (p[k] as? NSNumber)?.intValue ?? 0 }
    private static func double(_ p: [String: Any], _ k: String) -> Double { (p[k] as? NSNumber)?.doubleValue ?? 0 }
    private static func bool(_ p: [String: Any], _ k: String) -> Bool { (p[k] as? NSNumber)?.boolValue ?? false }
}

/// POSIX plumbing. Worker loops block in read/accept; `stop()` closes the fds under the lock, which wakes them. Only the thread that vacates an fd slot closes it, so writes and reads never double-close. Peer-gone writes raise SIGPIPE (cleared once per process): the GUI must survive a dead helper socket.
enum HelperIPCPosix {
    static func ignoreSIGPIPE() { signal(SIGPIPE, SIG_IGN) }

    /// Bounds a blocking write so a stalled peer cannot park the worker.
    @discardableResult
    static func applySendTimeout(fd: Int32, seconds: Int32 = 2) -> Int32 {
        var tv = timeval(tv_sec: Int(seconds), tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        return fd
    }

    /// Writes the whole buffer or fails; handles EINTR and short writes.
    static func writeAll(fd: Int32, data: Data) -> Bool {
        var offset = 0
        while offset < data.count {
            let n = data.withUnsafeBytes { write(fd, $0.baseAddress!.advanced(by: offset), data.count - offset) }
            if n > 0 { offset += n } else if !(n < 0 && errno == EINTR) { return false }
        }
        return true
    }

    /// connect(2) fails immediately on a missing or refusing path (ENOENT / ECONNREFUSED).
    static func connect(path: String) -> Int32? {
        guard path.utf8.count <= HelperSocketPath.maxPathBytes else { return nil }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        do {
            try withUnixAddress(path: path) { sa, len in
                if Darwin.connect(fd, sa, len) != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            }
        } catch {
            close(fd)
            return nil
        }
        return applySendTimeout(fd: fd)
    }

    /// Bind + listen, then chmod 0600: bind inherits the process umask, and this control channel must stay private to the user.
    static func listen(at path: String) throws -> Int32 {
        guard path.utf8.count <= HelperSocketPath.maxPathBytes else { throw POSIXError(.ENAMETOOLONG) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        do {
            var on: Int32 = 1
            _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
            try withUnixAddress(path: path) { sa, len in
                if Darwin.bind(fd, sa, len) != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            }
            guard Darwin.listen(fd, 4) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        } catch {
            close(fd)
            throw error
        }
        chmod(path, 0o600)
        return fd
    }

    private static func withUnixAddress<R>(path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) throws -> R) rethrows -> R {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        _ = withUnsafeMutableBytes(of: &addr.sun_path) { strncpy($0.baseAddress!.assumingMemoryBound(to: CChar.self), path, HelperSocketPath.maxPathBytes) }
        return try withUnsafePointer(to: &addr) {
            try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { try body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
    }
}

/// Helper-side endpoint: one app connection at a time (further connects queue in the listen backlog). `onCommand` fires on the worker thread; the GUI talks through `HelperControlClient`.
final class HelperControlServer {
    private let lock = NSLock()
    private var listenFD: Int32 = -1, clientFD: Int32 = -1, stopped = false
    var onCommand: ((HelperCommand) -> Void)?
    let path: String

    init(path: String = HelperSocketPath.defaultPath) { self.path = path }
    deinit { stop() }
    /// True while an app is connected on the control socket.
    var isClientConnected: Bool { lock.lock(); defer { lock.unlock() }; return clientFD >= 0 }

    func start() throws {
        HelperIPCPosix.ignoreSIGPIPE()
        try HelperSocketPath.ensureDirectory(for: path)
        HelperSocketPath.removeStaleSocket(at: path)
        let fd = try HelperIPCPosix.listen(at: path)
        lock.lock(); stopped = false; listenFD = fd; lock.unlock()
        Thread { [weak self] in self?.acceptLoop() }.start()
    }

    /// False with no app connected: events are not buffered, so early drops are safe (the app falls back to stderr scraping).
    @discardableResult func send(_ event: HelperEvent) -> Bool {
        guard let data = HelperMessage.encode(event) else { return false }
        return writeRaw(data)
    }

    /// One raw write, no framing — tests deliver a line in pieces with this.
    @discardableResult func sendRaw(_ data: Data) -> Bool { writeRaw(data) }

    /// T6b best-effort reply; "not supported" and "queued" are answers, not errors.
    @discardableResult func sendAck(command: String, applied: Bool, detail: String) -> Bool {
        guard let data = HelperMessage.encodeAck(command: command, applied: applied, detail: detail) else { return false }
        return writeRaw(data)
    }

    /// Idempotent; the closes wake the blocked read/accept. Never joins its worker: the CLI's shutdown path calls stop() from the worker itself.
    func stop() {
        lock.lock(); stopped = true
        if clientFD >= 0 { close(clientFD); clientFD = -1 }
        if listenFD >= 0 { close(listenFD); listenFD = -1 }
        lock.unlock()
        HelperSocketPath.removeStaleSocket(at: path)
    }

    /// Bounded poll keeps stop() responsive even if a close-wake is lost.
    private func acceptLoop() {
        while true {
            lock.lock(); let fd = listenFD, stopNow = stopped; lock.unlock()
            if stopNow || fd < 0 { break }
            var pfd = [pollfd(fd: fd, events: Int16(POLLIN), revents: 0)]
            if poll(&pfd, 1, 200) > 0, pfd[0].revents & (Int16(POLLIN) | Int16(POLLERR) | Int16(POLLHUP) | Int16(POLLNVAL)) != 0 {
                let client = accept(fd, nil, nil)  // transient failures keep the loop going
                if client >= 0 { serve(client) }
            }
        }
        lock.lock(); if listenFD >= 0 { close(listenFD); listenFD = -1 }; lock.unlock()
    }

    /// One app connection: decodes commands until EOF, error or stop. Only the thread that vacates the `clientFD` slot closes the fd, so this loop and `writeRaw` never double-close.
    private func serve(_ fd: Int32) {
        HelperIPCPosix.applySendTimeout(fd: fd)
        lock.lock(); if stopped { lock.unlock(); close(fd); return }; clientFD = fd; lock.unlock()
        var splitter = NDJSONSplitter()
        var buf = [UInt8](repeating: 0, count: 65_536)
        while true {
            let r = read(fd, &buf, buf.count)
            guard r != 0, !(r < 0 && errno != EINTR) else { break }
            guard r > 0 else { continue }
            for command in splitter.feed(Data(buf[0..<r])).compactMap(HelperMessage.decodeCommand) { onCommand?(command) }
        }
        lock.lock(); if clientFD == fd { clientFD = -1; close(fd) }; lock.unlock()
    }

    private func writeRaw(_ data: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !stopped, clientFD >= 0 else { return false }
        guard HelperIPCPosix.writeAll(fd: clientFD, data: data) else {
            close(clientFD); clientFD = -1  // peer died mid-event; the reader notices and exits
            return false
        }
        return true
    }
}

/// App-side endpoint: decodes lines into `HelperEvent`s, sends `HelperCommand`s upstream. The worker reconnects forever with a fixed delay — a dropped socket is normal operation (the helper restarts wholesale on settings changes). Callbacks fire on the worker thread; callers hop to the main thread themselves.
final class HelperControlClient {
    private let lock = NSLock()
    private var fd: Int32 = -1, connected = false, stopped = false, workerStarted = false
    var onEvent: ((HelperEvent) -> Void)?
    /// Fires on every connected/disconnected transition, worker thread.
    var onConnectionChange: ((Bool) -> Void)?
    let path: String
    let reconnectDelay: TimeInterval

    init(path: String = HelperSocketPath.defaultPath, reconnectDelay: TimeInterval = 1.0) {
        self.path = path
        self.reconnectDelay = reconnectDelay
    }

    deinit { stop() }
    var isConnected: Bool { lock.lock(); defer { lock.unlock() }; return connected && !stopped }

    /// One-shot: after `stop()` the instance stays stopped (create a new client instead).
    func start() {
        HelperIPCPosix.ignoreSIGPIPE()
        lock.lock(); guard !stopped, !workerStarted else { lock.unlock(); return }; workerStarted = true; lock.unlock()
        Thread { [weak self] in self?.runLoop() }.start()
    }

    /// False when the helper is not connected — callers treat that as "not delivered" and fall back.
    @discardableResult func send(_ command: HelperCommand) -> Bool {
        guard let data = HelperMessage.encode(command) else { return false }
        return writeRaw(data)
    }

    /// One raw write, no framing — used by tests to deliver a line in pieces.
    @discardableResult func sendRaw(_ data: Data) -> Bool { writeRaw(data) }

    /// Idempotent; a pending reconnect sleep runs out without reconnecting.
    func stop() {
        lock.lock(); stopped = true
        if fd >= 0 { close(fd); fd = -1 }
        lock.unlock()
    }

    private func setConnected(_ now: Bool) {
        lock.lock(); let changed = connected != now; connected = now; lock.unlock()
        if changed { onConnectionChange?(now) }
    }

    private func runLoop() {
        while true {
            lock.lock(); let stopNow = stopped; lock.unlock()
            if stopNow { break }
            guard let conn = HelperIPCPosix.connect(path: path) else {
                Thread.sleep(forTimeInterval: reconnectDelay)  // helper not up yet: quiet retry
                continue
            }
            lock.lock(); if stopped { lock.unlock(); close(conn); break }; fd = conn; lock.unlock()
            setConnected(true)
            readEvents(fd: conn)
            setConnected(false)
            lock.lock(); if fd == conn { close(fd); fd = -1 }; let stopAfter = stopped; lock.unlock()
            if stopAfter { break }
            Thread.sleep(forTimeInterval: reconnectDelay)
        }
    }

    private func readEvents(fd conn: Int32) {
        var splitter = NDJSONSplitter()
        var buf = [UInt8](repeating: 0, count: 65_536)
        while true {
            lock.lock(); let gone = stopped || fd != conn; lock.unlock()
            if gone { return }
            let r = read(conn, &buf, buf.count)
            if r > 0 {
                for event in splitter.feed(Data(buf[0..<r])).compactMap(HelperMessage.decodeEvent) { onEvent?(event) }
            } else if r == 0 || errno != EINTR {
                break  // helper closed: normal on restart/crash
            }
        }
    }

    private func writeRaw(_ data: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !stopped, fd >= 0 else { return false }
        guard HelperIPCPosix.writeAll(fd: fd, data: data) else {
            close(fd); fd = -1  // write side saw the peer go first; the read loop notifies
            return false
        }
        return true
    }
}
