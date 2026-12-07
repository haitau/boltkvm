import Foundation
import Darwin

// MARK: - Socket path

/// The helper control plane rides a Unix domain socket at
/// `~/Library/Application Support/BoltKVM/helper.sock`. The directory is
/// tightened to 0700 and the socket file itself to 0600 right after bind: the
/// connection can drive the helper (shutdown, display changes), so only the
/// same user may talk to it.
enum HelperSocketPath {
    static let fileName = "helper.sock"

    /// `sun_path` is a fixed 104-byte field on macOS; the NUL terminator must
    /// fit, otherwise bind/connect silently truncates and two different paths
    /// can alias the same socket.
    static let maxPathBytes = 103

    /// `~/Library/Application Support/BoltKVM/helper.sock`
    static var defaultPath: String {
        let dir = (NSHomeDirectory() as NSString).appendingPathComponent("Library/Application Support/BoltKVM")
        return (dir as NSString).appendingPathComponent(fileName)
    }

    /// Creates the parent directory (0700) if needed. Only the BoltKVM
    /// subdirectory is tightened; Application Support itself is left alone.
    static func ensureDirectory(for path: String) throws {
        guard path.utf8.count <= maxPathBytes else {
            throw POSIXError(.ENAMETOOLONG)
        }
        let dir = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir)
    }

    /// Removes a socket file left behind by a helper that was killed before its
    /// cleanup ran: bind(2) refuses to overwrite an existing path, so one stale
    /// file would block every future start forever. Only socket files are
    /// removed — if some other file occupies the reserved name, bind fails
    /// loudly instead of deleting user data.
    static func removeStaleSocket(at path: String) {
        var st = stat()
        guard lstat(path, &st) == 0 else { return }
        guard st.st_mode & S_IFMT == S_IFSOCK else { return }
        unlink(path)
    }
}

// MARK: - NDJSON framing

/// Splits a byte stream into newline-delimited lines. Both failure modes of a
/// real socket land here: a chunk may end mid-line (half packet) or carry
/// several lines at once (coalesced writes), and neither may corrupt the other.
struct NDJSONSplitter {
    /// One malformed line must not take the stream down, but it must not grow
    /// memory without bound either: a peer that never sends a newline gets its
    /// buffer dropped at this ceiling.
    static let maxBufferBytes = 1 << 20

    private var buffer = Data()

    /// Consumes a chunk and returns every complete line it finished (UTF-8,
    /// without the trailing newline, CR stripped). Incomplete trailing bytes
    /// stay buffered until the next chunk. Empty lines and non-UTF-8 lines are
    /// skipped so a garbage write cannot desync the parser.
    mutating func feed(_ chunk: Data) -> [String] {
        buffer.append(chunk)
        var lines: [String] = []
        while let newline = buffer.firstIndex(of: 0x0A) {
            let lineData = buffer.subdata(in: buffer.startIndex..<newline)
            buffer.removeSubrange(buffer.startIndex...newline)
            guard let line = String(data: lineData, encoding: .utf8) else { continue }
            let unwound = line.hasSuffix("\r") ? String(line.dropLast()) : line
            // Bare "\r\n" and "\n" lines are keep-alives from over-eager
            // senders, not events; skipping them keeps the parser state clean.
            guard !unwound.isEmpty else { continue }
            lines.append(unwound)
        }
        if buffer.count > Self.maxBufferBytes {
            buffer.removeAll()
        }
        return lines
    }
}

// MARK: - Protocol types

/// Helper → App notifications. One enum case per JSON-RPC method so the menu
/// bar no longer has to scrape `fps=` substrings out of stderr.
enum HelperEvent: Equatable {
    /// The helper bound the stream port. `label` is the interface + address it
    /// actually chose (e.g. "bridge0 10.0.0.2"), `bindKind` is
    /// "bridge" / "wiredLAN" / "explicit".
    case listening(label: String, port: Int, bindKind: String)
    /// The virtual display is up but no usable network exists yet.
    case displayOnly
    case clientConnected
    case sessionEnded
    case stats(fps: Double, mbps: Double, encLatMs: Double)
    /// `id` is the CGDirectDisplayID, `logical*` the looks-like size and
    /// `backing*` the pixel size of the virtual display.
    case virtualDisplay(id: Int, logicalWidth: Int, logicalHeight: Int,
                        backingWidth: Int, backingHeight: Int, hiDPI: Bool)
    case permissionWarning(message: String)
}

/// App → Helper commands. Display/audio/clipboard changes are hot updates; a
/// port or key change still requires relaunching the helper.
enum HelperCommand: Equatable {
    case updateDisplay(width: Int, height: Int, quality: String)
    case updateAudio(enabled: Bool)
    case updateClipboard(enabled: Bool)
    case shutdown
}

/// JSON-RPC 2.0 notifications, one per line (NDJSON). Requests carry no `id`:
/// events are fire-and-forget, and commands are answered by observable state
/// (the next `virtualDisplay`/`stats` event), which keeps the parser immune to
/// response/reply interleaving.
enum HelperMessage {
    private static let jsonrpcVersion = "2.0"
    private static let newline = Data([0x0A])

    // MARK: Encoding

    static func encode(_ event: HelperEvent) -> Data? {
        switch event {
        case .listening(let label, let port, let bindKind):
            return envelope(method: "listening",
                            params: ["label": label, "port": port, "bindKind": bindKind])
        case .displayOnly:
            return envelope(method: "displayOnly", params: [:])
        case .clientConnected:
            return envelope(method: "clientConnected", params: [:])
        case .sessionEnded:
            return envelope(method: "sessionEnded", params: [:])
        case .stats(let fps, let mbps, let encLatMs):
            return envelope(method: "stats",
                            params: ["fps": fps, "mbps": mbps, "encLatMs": encLatMs])
        case .virtualDisplay(let id, let logicalWidth, let logicalHeight,
                             let backingWidth, let backingHeight, let hiDPI):
            return envelope(method: "virtualDisplay",
                            params: ["id": id,
                                     "logicalWidth": logicalWidth, "logicalHeight": logicalHeight,
                                     "backingWidth": backingWidth, "backingHeight": backingHeight,
                                     "hiDPI": hiDPI])
        case .permissionWarning(let message):
            return envelope(method: "permissionWarning", params: ["message": message])
        }
    }

    static func encode(_ command: HelperCommand) -> Data? {
        switch command {
        case .updateDisplay(let width, let height, let quality):
            return envelope(method: "updateDisplay",
                            params: ["width": width, "height": height, "quality": quality])
        case .updateAudio(let enabled):
            return envelope(method: "updateAudio", params: ["enabled": enabled])
        case .updateClipboard(let enabled):
            return envelope(method: "updateClipboard", params: ["enabled": enabled])
        case .shutdown:
            return envelope(method: "shutdown", params: [:])
        }
    }

    /// T6b: the helper's only reply frame (`commandAck`), for commands the
    /// helper cannot honour or wants to confirm. Deliberately NOT a
    /// `HelperEvent` case: `decodeEvent` on the app side rejects unknown
    /// methods, so an app older than this frame drops the line silently and
    /// keeps scraping stderr — the wire stays backward compatible without
    /// touching the app (T6b is the helper half only).
    static func encodeAck(command: String, applied: Bool, detail: String) -> Data? {
        return envelope(method: "commandAck",
                        params: ["command": command, "applied": applied, "detail": detail])
    }

    private static func envelope(method: String, params: [String: Any]) -> Data? {
        let object: [String: Any] = ["jsonrpc": jsonrpcVersion, "method": method, "params": params]
        guard JSONSerialization.isValidJSONObject(object),
              var data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            return nil
        }
        data.append(newline)
        return data
    }

    // MARK: Decoding

    /// Tolerant decode: missing numeric/string fields fall back to zero/empty
    /// defaults so an older helper can still drive a newer app; only unknown
    /// methods and non-JSON lines are rejected. Returns nil for anything that
    /// is not a known event method.
    static func decodeEvent(_ line: String) -> HelperEvent? {
        guard let (method, params) = envelope(from: line) else { return nil }
        switch method {
        case "listening":
            return .listening(label: string(params, "label"),
                              port: int(params, "port"),
                              bindKind: string(params, "bindKind"))
        case "displayOnly":
            return .displayOnly
        case "clientConnected":
            return .clientConnected
        case "sessionEnded":
            return .sessionEnded
        case "stats":
            return .stats(fps: double(params, "fps"),
                          mbps: double(params, "mbps"),
                          encLatMs: double(params, "encLatMs"))
        case "virtualDisplay":
            return .virtualDisplay(id: int(params, "id"),
                                   logicalWidth: int(params, "logicalWidth"),
                                   logicalHeight: int(params, "logicalHeight"),
                                   backingWidth: int(params, "backingWidth"),
                                   backingHeight: int(params, "backingHeight"),
                                   hiDPI: bool(params, "hiDPI"))
        case "permissionWarning":
            return .permissionWarning(message: string(params, "message"))
        default:
            return nil
        }
    }

    /// Same tolerance rules as `decodeEvent`, for the App → Helper direction.
    static func decodeCommand(_ line: String) -> HelperCommand? {
        guard let (method, params) = envelope(from: line) else { return nil }
        switch method {
        case "updateDisplay":
            return .updateDisplay(width: int(params, "width"),
                                  height: int(params, "height"),
                                  quality: string(params, "quality"))
        case "updateAudio":
            return .updateAudio(enabled: bool(params, "enabled"))
        case "updateClipboard":
            return .updateClipboard(enabled: bool(params, "enabled"))
        case "shutdown":
            return .shutdown
        default:
            return nil
        }
    }

    private static func envelope(from line: String) -> (method: String, params: [String: Any])? {
        guard let data = line.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let method = object["method"] as? String else { return nil }
        let params = object["params"] as? [String: Any] ?? [:]
        return (method, params)
    }

    private static func string(_ params: [String: Any], _ key: String, _ def: String = "") -> String {
        params[key] as? String ?? def
    }

    private static func int(_ params: [String: Any], _ key: String, _ def: Int = 0) -> Int {
        (params[key] as? NSNumber)?.intValue ?? def
    }

    private static func double(_ params: [String: Any], _ key: String, _ def: Double = 0) -> Double {
        (params[key] as? NSNumber)?.doubleValue ?? def
    }

    private static func bool(_ params: [String: Any], _ key: String, _ def: Bool = false) -> Bool {
        (params[key] as? NSNumber)?.boolValue ?? def
    }
}

// MARK: - Shared POSIX plumbing

/// Both endpoints run one worker thread that owns all fd lifecycle decisions
/// (`poll` + blocking I/O) and hand fds across threads only while holding the
/// instance lock. `stop()` never closes an fd another thread is using: it sets
/// `stopped`, writes one byte into a self-pipe that every poll loop watches,
/// and waits for the worker to wind down before touching anything.
enum HelperIPCPosix {
    /// Writing to a socket whose peer is gone raises SIGPIPE, and the default
    /// action kills the process — the GUI app must survive a dead helper
    /// socket, so the disposition is cleared once for every process that uses
    /// this file. Idempotent; other code paths (Server, exitWhenParentGoesAway)
    /// already do the same.
    static func ignoreSIGPIPE() {
        signal(SIGPIPE, SIG_IGN)
    }

    static func makePollFDs(fd: Int32, wakeFD: Int32) -> [pollfd] {
        [pollfd(fd: fd, events: Int16(POLLIN), revents: 0),
         pollfd(fd: wakeFD, events: Int16(POLLIN), revents: 0)]
    }

    /// True when `slot` reports readability, EOF or error — anything that makes
    /// the next read return.
    static func readable(_ slot: pollfd) -> Bool {
        slot.revents & (Int16(POLLIN) | Int16(POLLERR) | Int16(POLLHUP) | Int16(POLLNVAL)) != 0
    }

    /// A blocking `write` must not park a worker forever when the peer stalls;
    /// `SO_SNDTIMEO` bounds it and `writeAll` reports the timeout as failure.
    static func applySendTimeout(fd: Int32, seconds: Int32 = 2) {
        var tv = timeval(tv_sec: Int(seconds), tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    /// Writes the whole buffer or fails; handles EINTR and short writes.
    static func writeAll(fd: Int32, data: Data) -> Bool {
        guard !data.isEmpty else { return true }
        return data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            while offset < raw.count {
                let n = write(fd, base.advanced(by: offset), raw.count - offset)
                if n > 0 {
                    offset += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }

    struct UNIXAddress {
        let addr: sockaddr_un

        init?(path: String) {
            guard path.utf8.count <= HelperSocketPath.maxPathBytes else { return nil }
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let copied = path.withCString { p -> Int in
                withUnsafeMutableBytes(of: &addr.sun_path) { dst in
                    let dstPtr = dst.baseAddress!.assumingMemoryBound(to: CChar.self)
                    strncpy(dstPtr, p, HelperSocketPath.maxPathBytes)
                    return strnlen(dstPtr, HelperSocketPath.maxPathBytes + 1)
                }
            }
            guard copied > 0 else { return nil }
            self.addr = addr
        }

        /// Calls `body` with the address reinterpreted as `sockaddr`, the shape
        /// bind/connect expect.
        func withSockAddr<R>(_ body: (UnsafePointer<sockaddr>, socklen_t) throws -> R) rethrows -> R {
            var copy = addr
            return try withUnsafePointer(to: &copy) { ptr in
                try ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    try body(sa, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
        }
    }

    static func bind(listenFD: Int32, path: String) throws {
        guard let address = UNIXAddress(path: path) else { throw POSIXError(.ENAMETOOLONG) }
        try address.withSockAddr { sa, len in
            if Darwin.bind(listenFD, sa, len) != 0 {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        // Bind grabs the path with the process umask; the socket is a control
        // channel that can shut the helper down, so the mode is set explicitly
        // instead of trusting the umask of whoever launched us.
        chmod(path, 0o600)
    }
}

// MARK: - Helper side (server)

/// Listens on the control socket, pushes `HelperEvent`s to the app and receives
/// `HelperCommand`s back. One app connection at a time: while a client is being
/// served, further connects queue in the listen backlog and are picked up after
/// the current one disconnects — the app reconnects only after it saw EOF, so
/// nothing is ever left waiting in the backlog.
///
/// Worker-thread callbacks: `onCommand` fires on the server's worker thread.
/// This class is the helper-side endpoint; the GUI app talks through
/// `HelperControlClient`.
final class HelperControlServer {
    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var clientFD: Int32 = -1
    private var stopped = false
    private var workerStarted = false
    private var workerFinished = false
    private let finished = NSCondition()
    private let wakePipe: (read: Int32, write: Int32)

    /// Called on the worker thread for every decoded command.
    var onCommand: ((HelperCommand) -> Void)?
    let path: String

    /// A worker thread blocked in `poll` wakes within this bound after `stop()`.
    private static let shutdownWait: TimeInterval = 3

    init(path: String = HelperSocketPath.defaultPath) {
        self.path = path
        var fds: [Int32] = [0, 0]
        let ok = pipe(&fds) == 0
        // A failed self-pipe only means stop() cannot interrupt a poll early;
        // the poll loops still exit via their stopped flag.
        wakePipe = ok ? (fds[0], fds[1]) : (-1, -1)
    }

    deinit { stop() }

    /// True while an app is connected on the control socket.
    var isClientConnected: Bool {
        lock.lock(); defer { lock.unlock() }
        return clientFD >= 0
    }

    /// Creates the directory, clears a stale socket file, binds and listens.
    /// Throws when the socket cannot be brought up (bad path, held by a foreign
    /// file, …) — the caller decides whether that is fatal.
    func start() throws {
        HelperIPCPosix.ignoreSIGPIPE()
        try HelperSocketPath.ensureDirectory(for: path)
        HelperSocketPath.removeStaleSocket(at: path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        do {
            var on: Int32 = 1
            _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
            try HelperIPCPosix.bind(listenFD: fd, path: path)
            guard listen(fd, 4) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            close(fd)
            throw error
        }
        lock.lock()
        listenFD = fd
        stopped = false
        workerStarted = true
        workerFinished = false
        lock.unlock()
        let thread = Thread { [weak self] in self?.runAcceptLoop() }
        thread.name = "boltkvm-helper-ipc-server"
        thread.start()
    }

    /// Pushes one event to the connected app. Returns false when no app is
    /// connected (events are not buffered: the app's state comes from stderr
    /// scraping until the socket works, so dropping early events is safe).
    @discardableResult
    func send(_ event: HelperEvent) -> Bool {
        guard let data = HelperMessage.encode(event) else { return false }
        return writeRaw(data)
    }

    /// One raw write, no framing added. Exists so tests can deliver a line in
    /// pieces and prove the half/coalesced packet handling end to end.
    @discardableResult
    func sendRaw(_ data: Data) -> Bool {
        writeRaw(data)
    }

    /// T6b: answers one received command (`commandAck`). Best effort — an app
    /// that already disconnected simply misses the reply; it re-reads state
    /// (events + stderr scrape) after reconnecting. Acking never takes the
    /// connection down: "not supported" and "queued" are answers, not errors.
    @discardableResult
    func sendAck(command: String, applied: Bool, detail: String) -> Bool {
        guard let data = HelperMessage.encodeAck(command: command, applied: applied, detail: detail) else {
            return false
        }
        return writeRaw(data)
    }

    /// Stops accepting, closes any connection, removes the socket file and
    /// waits (bounded) for the worker to exit. Idempotent.
    func stop() {
        lock.lock()
        let wasStopped = stopped
        let wasStarted = workerStarted
        stopped = true
        lock.unlock()
        if wasStarted {
            wakeWorker()
            finished.lock()
            if !workerFinished {
                finished.wait(until: Date().addingTimeInterval(Self.shutdownWait))
            }
            finished.unlock()
        }
        guard !wasStopped else { return }
        // The worker normally closes its own fds on the way out; this is the
        // belt-and-braces pass for the pathological stuck-worker case.
        lock.lock()
        if clientFD >= 0 { close(clientFD); clientFD = -1 }
        if listenFD >= 0 { close(listenFD); listenFD = -1 }
        lock.unlock()
        closePipe()
        HelperSocketPath.removeStaleSocket(at: path)
    }

    // MARK: Worker

    private func runAcceptLoop() {
        while true {
            lock.lock()
            let stopNow = stopped
            let lfd = listenFD
            lock.unlock()
            if stopNow || lfd < 0 { break }
            var fds = HelperIPCPosix.makePollFDs(fd: lfd, wakeFD: wakePipe.read)
            let n = poll(&fds, 2, -1)
            if n < 0 && errno != EINTR { break }
            lock.lock()
            let stopAfterPoll = stopped
            lock.unlock()
            if stopAfterPoll { break }
            // The self-pipe byte exists only so a stop() during a blocking
            // poll wakes this loop immediately; a readable pipe therefore
            // always means the same thing as the stopped flag.
            if fds[1].revents & Int16(POLLIN) != 0 { break }
            if HelperIPCPosix.readable(fds[0]) {
                let fd = accept(lfd, nil, nil)
                if fd >= 0 { serve(clientFD: fd) }
                // accept() failures here are transient (ECONNABORTED, EINTR);
                // keep accepting instead of tearing the listener down.
            }
        }
        lock.lock()
        if listenFD >= 0 { close(listenFD); listenFD = -1 }
        lock.unlock()
        finishWorker()
    }

    /// Serves one app connection on the worker thread: decodes commands until
    /// EOF, error or shutdown, then returns so the accept loop can pick up the
    /// next client.
    private func serve(clientFD newFD: Int32) {
        HelperIPCPosix.applySendTimeout(fd: newFD)
        lock.lock()
        clientFD = newFD
        lock.unlock()
        var splitter = NDJSONSplitter()
        while true {
            lock.lock()
            let stopNow = stopped
            let fd = clientFD
            lock.unlock()
            if stopNow || fd < 0 { break }
            var fds = HelperIPCPosix.makePollFDs(fd: fd, wakeFD: wakePipe.read)
            let n = poll(&fds, 2, -1)
            if n < 0 && errno != EINTR { break }
            lock.lock()
            let stopAfterPoll = stopped
            lock.unlock()
            if stopAfterPoll { break }
            if fds[1].revents & Int16(POLLIN) != 0 { break }
            guard HelperIPCPosix.readable(fds[0]) else { continue }
            var buf = [UInt8](repeating: 0, count: 65536)
            let r = read(fd, &buf, buf.count)
            if r > 0 {
                for line in splitter.feed(Data(buf[0..<r])) {
                    if let command = HelperMessage.decodeCommand(line) {
                        onCommand?(command)
                    }
                }
            } else if r == 0 {
                break // EOF: the app closed or died
            } else if errno != EINTR {
                break
            }
        }
        lock.lock()
        if clientFD == newFD {
            clientFD = -1
            close(newFD)
        }
        lock.unlock()
    }

    private func writeRaw(_ data: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !stopped, clientFD >= 0 else { return false }
        let ok = HelperIPCPosix.writeAll(fd: clientFD, data: data)
        if !ok {
            // The peer died mid-event; drop it here and let the reader notice
            // (EOF/EBADF) so the accept loop can take the next connection.
            close(clientFD)
            clientFD = -1
        }
        return ok
    }

    private func wakeWorker() {
        guard wakePipe.write >= 0 else { return }
        var byte: UInt8 = 1
        _ = write(wakePipe.write, &byte, 1)
    }

    private func finishWorker() {
        finished.lock()
        workerFinished = true
        finished.signal()
        finished.unlock()
    }

    private func closePipe() {
        if wakePipe.read >= 0 { close(wakePipe.read) }
        if wakePipe.write >= 0 { close(wakePipe.write) }
    }
}

// MARK: - App side (client)

/// Connects to the helper's control socket, turns incoming NDJSON lines into
/// `HelperEvent`s on `onEvent`, and sends `HelperCommand`s upstream. The worker
/// reconnects forever with a fixed delay: the helper is restarted wholesale on
/// settings changes (`restartHelper`) and crashes are restarted by the
/// supervisor, so a dropped socket is normal operation, not an error.
///
/// Callbacks fire on the client's worker thread; callers hop to the main
/// thread themselves (ServerAppController does).
final class HelperControlClient {
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var connected = false
    private var stopped = false
    private var workerStarted = false
    private var workerFinished = false
    private let finished = NSCondition()
    private let wakePipe: (read: Int32, write: Int32)

    var onEvent: ((HelperEvent) -> Void)?
    /// Fires on every connected/disconnected transition, worker thread.
    var onConnectionChange: ((Bool) -> Void)?
    let path: String
    let reconnectDelay: TimeInterval

    private static let shutdownWait: TimeInterval = 3

    init(path: String = HelperSocketPath.defaultPath, reconnectDelay: TimeInterval = 1.0) {
        self.path = path
        self.reconnectDelay = reconnectDelay
        var fds: [Int32] = [0, 0]
        let ok = pipe(&fds) == 0
        wakePipe = ok ? (fds[0], fds[1]) : (-1, -1)
    }

    deinit { stop() }

    var isConnected: Bool {
        lock.lock(); defer { lock.unlock() }
        return connected && !stopped
    }

    /// Starts the connect/reconnect worker. One-shot: after `stop()` the
    /// instance stays stopped (create a new client instead).
    func start() {
        HelperIPCPosix.ignoreSIGPIPE()
        lock.lock()
        guard !stopped, !workerStarted else {
            lock.unlock()
            return
        }
        workerStarted = true
        lock.unlock()
        let thread = Thread { [weak self] in self?.runLoop() }
        thread.name = "boltkvm-helper-ipc-client"
        thread.start()
    }

    /// Sends one command. False when the helper is not currently connected —
    /// callers treat that as "not delivered" and fall back (the app falls back
    /// to restarting the helper; the helper ignores unknown argv anyway).
    @discardableResult
    func send(_ command: HelperCommand) -> Bool {
        guard let data = HelperMessage.encode(command) else { return false }
        return writeRaw(data)
    }

    /// One raw write, no framing added — used by tests to deliver a command
    /// line in pieces.
    @discardableResult
    func sendRaw(_ data: Data) -> Bool {
        writeRaw(data)
    }

    /// Stops the worker and closes the connection. Idempotent, bounded wait.
    func stop() {
        lock.lock()
        let wasStopped = stopped
        let wasStarted = workerStarted
        stopped = true
        lock.unlock()
        if wasStarted {
            wakeWorker()
            finished.lock()
            if !workerFinished {
                finished.wait(until: Date().addingTimeInterval(Self.shutdownWait))
            }
            finished.unlock()
        }
        guard !wasStopped else { return }
        lock.lock()
        if fd >= 0 { close(fd); fd = -1 }
        lock.unlock()
        closePipe()
    }

    // MARK: Worker

    private func runLoop() {
        while true {
            lock.lock()
            let stopNow = stopped
            lock.unlock()
            if stopNow { break }
            if let fd = Self.connect(path: path) {
                setFD(fd)
                setConnected(true)
                readEvents(fd: fd)
                setConnected(false)
                closeFD(fd)
                lock.lock()
                let stopAfterSession = stopped
                lock.unlock()
                if stopAfterSession { break }
                sleepInterruptible(reconnectDelay)
            } else {
                // Helper not up yet (before T1/T5 it does not listen at all):
                // stay quiet and retry instead of treating absence as failure.
                sleepInterruptible(reconnectDelay)
            }
        }
        lock.lock()
        if fd >= 0 { close(fd); fd = -1 }
        lock.unlock()
        setConnected(false)
        finishWorker()
    }

    private func readEvents(fd: Int32) {
        var splitter = NDJSONSplitter()
        while true {
            lock.lock()
            let stopNow = stopped
            lock.unlock()
            if stopNow { break }
            var fds = HelperIPCPosix.makePollFDs(fd: fd, wakeFD: wakePipe.read)
            let n = poll(&fds, 2, -1)
            if n < 0 && errno != EINTR { break }
            lock.lock()
            let stopAfterPoll = stopped
            lock.unlock()
            if stopAfterPoll { break }
            if fds[1].revents & Int16(POLLIN) != 0 { break }
            guard HelperIPCPosix.readable(fds[0]) else { continue }
            var buf = [UInt8](repeating: 0, count: 65536)
            let r = read(fd, &buf, buf.count)
            if r > 0 {
                for line in splitter.feed(Data(buf[0..<r])) {
                    if let event = HelperMessage.decodeEvent(line) {
                        onEvent?(event)
                    }
                }
            } else if r == 0 {
                break // helper closed: normal on restart/crash
            } else if errno != EINTR {
                break
            }
        }
    }

    private func writeRaw(_ data: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !stopped, fd >= 0 else { return false }
        let ok = HelperIPCPosix.writeAll(fd: fd, data: data)
        if !ok {
            close(fd)
            fd = -1
            connected = false
            // Notify outside the lock so a callback that reads isConnected()
            // cannot deadlock.
            lock.unlock()
            onConnectionChange?(false)
            lock.lock()
        }
        return ok
    }

    private func setFD(_ newFD: Int32) {
        lock.lock()
        fd = newFD
        lock.unlock()
    }

    private func closeFD(_ target: Int32) {
        lock.lock()
        if fd == target {
            close(fd)
            fd = -1
        }
        lock.unlock()
    }

    private func setConnected(_ now: Bool) {
        lock.lock()
        let changed = connected != now
        connected = now
        lock.unlock()
        if changed {
            onConnectionChange?(now)
        }
    }

    /// Connect(2) to a UDS path fails immediately when it does not exist or has
    /// no listener (ENOENT / ECONNREFUSED); there is no blocking-connect
    /// timeout to manage.
    private static func connect(path: String) -> Int32? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        guard let address = HelperIPCPosix.UNIXAddress(path: path) else {
            close(fd)
            return nil
        }
        do {
            try address.withSockAddr { sa, len in
                if Darwin.connect(fd, sa, len) != 0 {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
        } catch {
            close(fd)
            return nil
        }
        HelperIPCPosix.applySendTimeout(fd: fd)
        return fd
    }

    private func sleepInterruptible(_ seconds: TimeInterval) {
        guard wakePipe.read >= 0 else {
            Thread.sleep(forTimeInterval: seconds)
            return
        }
        var fds = [pollfd(fd: wakePipe.read, events: Int16(POLLIN), revents: 0)]
        _ = poll(&fds, 1, Int32(seconds * 1000))
    }

    private func wakeWorker() {
        guard wakePipe.write >= 0 else { return }
        var byte: UInt8 = 1
        _ = write(wakePipe.write, &byte, 1)
    }

    private func finishWorker() {
        finished.lock()
        workerFinished = true
        finished.signal()
        finished.unlock()
    }

    private func closePipe() {
        if wakePipe.read >= 0 { close(wakePipe.read) }
        if wakePipe.write >= 0 { close(wakePipe.write) }
    }
}
