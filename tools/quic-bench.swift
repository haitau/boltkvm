// quic-bench.swift
//
// T8 QUIC probe: macOS native Network.framework QUIC (the system NWProtocolQUIC
// stack, Swift 26+ binding: NetworkConnection<QUIC> / openStream) with TLS 1.3
// and a self-signed certificate generated at runtime. The certificate is created
// with the system `/usr/bin/openssl` into a temp PKCS#12 and imported with
// SecPKCS12Import; nothing is persisted and no key material is embedded here.
//
// One QUIC connection carries three client-initiated bidirectional streams:
//   B bulk    : flood 256 KiB chunks for the whole run (simulates a 1 GB push;
//               total is reported, on loopback/Thunderbolt it will exceed 1 GB)
//   V video   : one simulated frame (default 1 MiB) every 16.667 ms (60 fps)
//   C control : 48 B ping every 10 ms, echoed by the peer; RTT P50/P95/P99
//
// The interesting number is Control P95 RTT *while* Bulk saturates the link.
//
// Build:
//   swiftc -O tools/quic-bench.swift -framework Network -o /tmp/quic-bench
// Run (dual-end):
//   /tmp/quic-bench --server [--port 4430]              # on the remote Mac
//   /tmp/quic-bench --client --host <addr> [--port P] [--seconds 5]
// Run (single machine, in-process loopback):
//   /tmp/quic-bench --loopback [--seconds 5]

import Foundation
import Network
import Security
import Darwin

let alpnName = "boltkvm-quic-bench"

// MARK: - Config

struct BenchConfig {
    var seconds: Double = 5
    var port: UInt16 = 4430
    var host: String = "127.0.0.1"
    var chunkBytes: Int = 256 * 1024
    var videoFrameBytes: Int = 1024 * 1024
    var videoIntervalMs: Double = 1000.0 / 60.0
    var controlIntervalMs: Double = 10
    var controlPingBytes: Int = 48
}

// MARK: - Small helpers

final class Locked<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    var current: T { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ v: T) { lock.lock(); value = v; lock.unlock() }
}

func cpuSeconds() -> Double {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    let user = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1e6
    let sys = Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1e6
    return user + sys
}

func pct(_ xs: [Double], _ p: Double) -> Double {
    guard !xs.isEmpty else { return 0 }
    let s = xs.sorted()
    let idx = max(0, min(s.count - 1, Int((p / 100.0) * Double(s.count - 1))))
    return s[idx]
}

func fmtGiB(_ bytes: Int) -> String {
    if bytes >= 1 << 30 { return String(format: "%.2f GiB", Double(bytes) / Double(1 << 30)) }
    if bytes >= 1 << 20 { return String(format: "%.1f MiB", Double(bytes) / Double(1 << 20)) }
    return String(format: "%.1f KiB", Double(bytes) / Double(1 << 10))
}

func littleEndian(_ v: UInt64) -> [UInt8] {
    var le = v.littleEndian
    return withUnsafeBytes(of: &le) { Array($0) }
}

// MARK: - Self-signed identity (runtime, temp files only)

func findOpenSSL() -> String? {
    for path in ["/usr/bin/openssl", "/opt/homebrew/bin/openssl", "/usr/local/bin/openssl"] {
        if FileManager.default.isExecutableFile(atPath: path) { return path }
    }
    return nil
}

func makeSelfSignedIdentity() -> sec_identity_t? {
    guard let openssl = findOpenSSL() else {
        print("error: openssl CLI not found (tried /usr/bin/openssl, /opt/homebrew/bin/openssl)")
        return nil
    }
    let dir = "/tmp/quic-bench-cert-\(Int.random(in: 100_000...999_999))"
    let key = dir + "/key.pem"
    let crt = dir + "/cert.pem"
    let p12 = dir + "/bundle.p12"
    let pass = "boltkvm-quic-bench"

    func run(_ args: [String], step: String) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: openssl)
        p.arguments = args
        let errPipe = Pipe()
        p.standardError = errPipe
        p.standardOutput = FileHandle.nullDevice
        do { try p.run() } catch { print("error: openssl \(step) spawn failed: \(error)"); return false }
        p.waitUntilExit()
        if p.terminationStatus != 0 {
            let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            print("error: openssl \(step) exited \(p.terminationStatus): \(err.suffix(400))")
        }
        return p.terminationStatus == 0
    }

    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let okKey = run(["req", "-x509", "-newkey", "rsa:2048", "-nodes",
                     "-keyout", key, "-out", crt, "-days", "2",
                     "-subj", "/CN=boltkvm-quic-bench", "-sha256"], step: "req")
    let okP12 = run(["pkcs12", "-export", "-inkey", key, "-in", crt,
                     "-out", p12, "-passout", "pass:\(pass)", "-name", "boltkvm-quic-bench"],
                    step: "pkcs12")
    let data = okKey && okP12 ? (try? Data(contentsOf: URL(fileURLWithPath: p12))) ?? Data() : Data()
    try? FileManager.default.removeItem(atPath: dir)

    guard !data.isEmpty else {
        print("error: failed to generate self-signed cert with \(openssl)")
        return nil
    }
    var items: CFArray?
    let opts = [kSecImportExportPassphrase as String: pass] as CFDictionary
    let status = SecPKCS12Import(data as CFData, opts, &items)
    guard status == errSecSuccess,
          let arr = items as? [[String: Any]],
          let identity = arr.first?[kSecImportItemIdentity as String] as! SecIdentity? else {
        print("error: SecPKCS12Import failed (\(status))")
        return nil
    }
    return sec_identity_create(identity)
}

// MARK: - QUIC options

func makeQUIC(identity: sec_identity_t?, trustPeer: Bool) -> QUIC {
    var q = QUIC(alpn: [alpnName])
    q = q.idleTimeout(30)
        .initialMaxData(1 << 30)
        .initialMaxStreamDataBidirectionalLocal(16 << 20)
        .initialMaxStreamDataBidirectionalRemote(16 << 20)
        .initialMaxBidirectionalStreams(8)
        .initialMaxUnidirectionalStreams(8)
    q = q.tls.peerAuthentication(.none)
    if let id = identity { q = q.tls.localIdentity(id) }
    if trustPeer {
        // Probe context: the server presents a runtime-generated self-signed cert.
        q = q.tls.certificateValidator { _, _ in true }
    }
    return q
}

// MARK: - Server

final class ServerCounters: @unchecked Sendable {
    private let lock = NSLock()
    private var bulkBytes = 0
    private var videoBytes = 0
    var totalBulk: Int { lock.lock(); defer { lock.unlock() }; return bulkBytes }
    func addBulk(_ n: Int) { lock.lock(); bulkBytes += n; lock.unlock() }
    func addVideo(_ n: Int) { lock.lock(); videoBytes += n; lock.unlock() }
}

func handleInbound(_ stream: QUIC.Stream<QUICStream>, _ counters: ServerCounters) async {
    let id = stream.streamID
    do {
        let (tagData, _) = try await stream.receive(exactly: 1)
        guard let tag = tagData.first else { return }
        switch tag {
        case UInt8(ascii: "B"):
            var received = 0
            while true {
                let (data, meta) = try await stream.receive(atMost: 1 << 20)
                received += data.count
                if meta.endOfStream { break }
            }
            counters.addBulk(received)
            print("server: bulk stream \(id) received \(fmtGiB(received))")
        case UInt8(ascii: "V"):
            var received = 0
            var messages = 0
            while true {
                let (data, meta) = try await stream.receive(atMost: 1 << 20)
                received += data.count
                messages += 1
                if meta.endOfStream { break }
            }
            counters.addVideo(received)
            print("server: video stream \(id) received \(fmtGiB(received)) in \(messages) messages")
        case UInt8(ascii: "C"):
            var echoes = 0
            while true {
                let (data, meta) = try await stream.receive(exactly: 48)
                try await stream.send(data)
                echoes += 1
                if meta.endOfStream { break }
            }
            print("server: control stream \(id) echoed \(echoes) pings")
        default:
            print("server: stream \(id) unknown tag \(tag)")
        }
    } catch {
        print("server: stream \(id) closed mid-run (\(String(describing: type(of: error))))")
    }
}

func runServer(port: UInt16, identity: sec_identity_t?) async throws {
    let counters = ServerCounters()
    let params = NWParameters()
    params.requiredLocalEndpoint = NWEndpoint.hostPort(
        host: .ipv4(.any), port: NWEndpoint.Port(rawValue: port)!)
    let listener = try NetworkListener<QUIC>(
        for: nil,
        using: .parameters(initialParameters: params) { makeQUIC(identity: identity, trustPeer: false) })
    listener.onStateUpdate { l, state in
        if case .ready = state {
            print("server: listening on port \(l.port?.rawValue ?? port), alpn=\(alpnName)")
        }
        if case .failed(let e) = state {
            print("server: listener failed: \(e)")
            exit(4)
        }
    }
    try await listener.run { conn in
        print("server: QUIC session established")
        try await conn.inboundStreams { stream in
            Task { await handleInbound(stream, counters) }
        }
    }
}

// MARK: - Client streams

func runBulkStream(_ s: QUIC.Stream<QUICStream>, _ cfg: BenchConfig) async throws -> Int {
    try await s.send(Data([UInt8(ascii: "B")]))
    let chunk = Data(repeating: 0xA5, count: cfg.chunkBytes)
    var bytes = 0
    let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(cfg.seconds * 1e9)
    while DispatchTime.now().uptimeNanoseconds < deadline {
        try await s.send(chunk)
        bytes += chunk.count
    }
    try await s.send(Data(), endOfStream: true)
    return bytes
}

func runVideoStream(_ s: QUIC.Stream<QUICStream>, _ cfg: BenchConfig) async throws -> (frames: Int, sendMs: [Double]) {
    try await s.send(Data([UInt8(ascii: "V")]))
    let payload = Data(repeating: 0x5A, count: cfg.videoFrameBytes)
    let intervalNs = UInt64(cfg.videoIntervalMs * 1_000_000)
    let target = max(1, Int(cfg.seconds * 1000.0 / cfg.videoIntervalMs))
    var frames = 0
    var sendMs: [Double] = []
    var nextTick = DispatchTime.now().uptimeNanoseconds
    for seq in 0..<target {
        let now = DispatchTime.now().uptimeNanoseconds
        if now < nextTick {
            try await Task.sleep(nanoseconds: nextTick - now)
        }
        let t0 = DispatchTime.now().uptimeNanoseconds
        var hdr = [UInt8]()
        hdr.append(UInt8(ascii: "F"))
        hdr.append(contentsOf: littleEndian(UInt64(seq)))
        hdr.append(contentsOf: littleEndian(t0))
        try await s.send(Data(hdr))
        try await s.send(payload)
        sendMs.append(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6)
        frames += 1
        nextTick += intervalNs
    }
    try await s.send(Data(), endOfStream: true)
    return (frames, sendMs)
}

func runControlStream(_ s: QUIC.Stream<QUICStream>, _ cfg: BenchConfig) async throws -> (rttMs: [Double], sent: Int) {
    try await s.send(Data([UInt8(ascii: "C")]))
    let pingSize = cfg.controlPingBytes
    let intervalNs = UInt64(cfg.controlIntervalMs * 1_000_000)
    let target = max(1, Int(cfg.seconds * 1000.0 / cfg.controlIntervalMs))
    var sent = 0
    var rttMs: [Double] = []
    var seq: UInt64 = 0
    var nextTick = DispatchTime.now().uptimeNanoseconds
    for _ in 0..<target {
        let now = DispatchTime.now().uptimeNanoseconds
        if now < nextTick {
            try await Task.sleep(nanoseconds: nextTick - now)
        }
        // Layout: [0]='P' tag, [1..9]=seq LE, [9..17]=send ts ns LE, rest 0xC3 filler.
        // The peer echoes the 48 bytes verbatim, so only the client needs to parse.
        var ping = [UInt8](repeating: 0xC3, count: pingSize)
        ping[0] = UInt8(ascii: "P")
        let seqLe = littleEndian(seq)
        for i in 0..<8 { ping[1 + i] = seqLe[i] }
        let tSend = DispatchTime.now().uptimeNanoseconds
        let tsLe = littleEndian(tSend)
        for i in 0..<8 { ping[9 + i] = tsLe[i] }
        try await s.send(Data(ping))
        let (echo, _) = try await s.receive(exactly: pingSize)
        if echo.first == UInt8(ascii: "P"), echo.count == pingSize {
            rttMs.append(Double(DispatchTime.now().uptimeNanoseconds - tSend) / 1e6)
            sent += 1
        }
        seq += 1
        nextTick += intervalNs
    }
    try await s.send(Data(), endOfStream: true)
    return (rttMs, sent)
}

// MARK: - Client

func runClient(cfg: BenchConfig, host: String, trustPeer: Bool = true) async throws {
    guard let port = NWEndpoint.Port(rawValue: cfg.port) else { throw NSError(domain: "quic-bench", code: 1) }
    let conn: NetworkConnection<QUIC> = NetworkConnection(
        to: NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: port),
        using: { makeQUIC(identity: nil, trustPeer: trustPeer) })
    conn.onStateUpdate { _, state in
        if case .failed(let e) = state { print("client: connection failed: \(e)") }
    }
    _ = conn.start()
    let t0 = DispatchTime.now().uptimeNanoseconds
    while conn.state != .ready {
        if case .failed(let e) = conn.state { throw e }
        if Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e9 > 10 {
            throw NSError(domain: "quic-bench", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "handshake timeout"])
        }
        try await Task.sleep(nanoseconds: 5_000_000)
    }

    let meta = conn.securityProtocolMetadata
    let tlsRaw = sec_protocol_metadata_get_negotiated_tls_protocol_version(meta)
    let alpn = sec_protocol_metadata_copy_negotiated_protocol(meta).map { String(cString: $0) } ?? "?"
    print("client: QUIC ready, alpn=\(alpn), tls_version=0x\(String(tlsRaw.rawValue, radix: 16)) (0x0304 = TLS 1.3)")

    let bulk = try await conn.openStream()
    let video = try await conn.openStream()
    let control = try await conn.openStream()
    print("client: one connection, streams bulk=\(bulk.streamID) video=\(video.streamID) control=\(control.streamID)")

    let cpu0 = cpuSeconds()
    let wall0 = DispatchTime.now().uptimeNanoseconds
    async let bulkBytes = runBulkStream(bulk, cfg)
    async let videoRes = runVideoStream(video, cfg)
    async let ctrlRes = runControlStream(control, cfg)
    let (bytes, vid, ctrl) = try await (bulkBytes, videoRes, ctrlRes)
    let wall = Double(DispatchTime.now().uptimeNanoseconds - wall0) / 1e9
    let cpu = cpuSeconds() - cpu0

    let late = vid.sendMs.filter { $0 > cfg.videoIntervalMs * 1.5 }.count
    print(String(format: "bulk: sent=%@ gbps=%.2f (chunk=%d)",
                 fmtGiB(bytes), Double(bytes) * 8 / wall / 1e9, cfg.chunkBytes))
    print(String(format: "video: frames=%d/%d sendMs avg=%.3f p95=%.3f max=%.3f late(>%.1fms)=%d",
                 vid.frames, Int(cfg.seconds * 60),
                 vid.sendMs.reduce(0, +) / Double(max(1, vid.sendMs.count)),
                 pct(vid.sendMs, 95), vid.sendMs.max() ?? 0,
                 cfg.videoIntervalMs * 1.5, late))
    print(String(format: "control: pings=%d rttMs p50=%.3f p95=%.3f p99=%.3f max=%.3f",
                 ctrl.sent, pct(ctrl.rttMs, 50), pct(ctrl.rttMs, 95), pct(ctrl.rttMs, 99),
                 ctrl.rttMs.max() ?? 0))
    print(String(format: "cpu: used=%.2fs wall=%.2fs utilization=%.0f%% (loopback: one process serves both ends)",
                 cpu, wall, cpu / wall * 100))
}

// MARK: - Modes

func runLoopback(cfg: BenchConfig) async throws {
    guard let identity = makeSelfSignedIdentity() else { exit(5) }
    let server = Task { try await runServer(port: cfg.port, identity: identity) }
    try await Task.sleep(nanoseconds: 1_000_000_000)
    do {
        try await runClient(cfg: cfg, host: "127.0.0.1")
    } catch {
        print("client error: \(error)")
    }
    server.cancel()
    exit(0)
}

func parseArgs(_ a: [String]) -> (mode: String, cfg: BenchConfig) {
    var cfg = BenchConfig()
    var mode = "loopback"
    var i = 1
    while i < a.count {
        switch a[i] {
        case "--server": mode = "server"
        case "--client": mode = "client"
        case "--loopback": mode = "loopback"
        case "--host": i += 1; cfg.host = a[i]
        case "--port": i += 1; cfg.port = UInt16(a[i]) ?? cfg.port
        case "--seconds": i += 1; cfg.seconds = Double(a[i]) ?? cfg.seconds
        case "--chunk": i += 1; cfg.chunkBytes = Int(a[i]) ?? cfg.chunkBytes
        case "--video-frame-bytes": i += 1; cfg.videoFrameBytes = Int(a[i]) ?? cfg.videoFrameBytes
        default:
            print("unknown arg \(a[i]); usage: [--server|--client|--loopback] [--host H] [--port P] [--seconds S]")
            exit(64)
        }
        i += 1
    }
    return (mode, cfg)
}

let (mode, cfg) = parseArgs(CommandLine.arguments)
print("== quic-bench mode=\(mode) seconds=\(cfg.seconds) port=\(cfg.port) ==")
do {
    switch mode {
    case "server":
        guard let identity = makeSelfSignedIdentity() else { exit(5) }
        try await runServer(port: cfg.port, identity: identity)
    case "client":
        try await runClient(cfg: cfg, host: cfg.host)
    default:
        try await runLoopback(cfg: cfg)
    }
} catch {
    print("fatal: \(error)")
    exit(1)
}
