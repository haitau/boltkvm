import Foundation
import Darwin
import AppKit
import ApplicationServices

extension CLI {
    /// Posts an inert mouse move on a fixed cadence. Used to prove the input
    /// chain stays alive over a long run: the events are posted at the HID tap,
    /// so the client's CGEventTap sees them exactly like a physical mouse, and
    /// the server's captured-frame counter proves they landed on the other Mac
    /// (showsCursor is on, so a move changes pixels).
    public static func runInputProbe(_ args: [String]) async {
        let seconds = Double(argInt(args, "--seconds", 60))
        let intervalMs = max(200, argInt(args, "--interval-ms", 60_000))
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(1, seconds) * 1_000_000_000)
        log("inputprobe start seconds=\(Int(seconds)) interval=\(intervalMs)ms")
        var posted = 0
        var dx: CGFloat = 3
        while DispatchTime.now().uptimeNanoseconds < deadline {
            guard let cur = CGEvent(source: nil)?.location else {
                log("inputprobe: cannot read cursor position (no session?)")
                exit(1)
            }
            let target = CGPoint(x: cur.x + dx, y: cur.y)
            guard let ev = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                                   mouseCursorPosition: target, mouseButton: .left) else {
                log("inputprobe: cannot create event")
                exit(1)
            }
            ev.post(tap: .cghidEventTap)
            posted += 1
            log("inputprobe posted=\(posted) at=\(Int(target.x)),\(Int(target.y))")
            dx = -dx
            try? await Task.sleep(nanoseconds: UInt64(intervalMs) * 1_000_000)
        }
        log("inputprobe done posted=\(posted)")
        exit(0)
    }

    public static func runDoctor(_ args: [String]) {
        let role = argValue(args, "--role", "all")
        let screen = CGPreflightScreenCaptureAccess()
        let listen = CGPreflightListenEventAccess()
        let post = CGPreflightPostEventAccess()
        let ax = AXIsProcessTrusted()
        func mark(_ ok: Bool) -> String { ok ? "PASS" : "FAIL" }
        print("boltkvm doctor role=\(role)")
        print("\(mark(screen)) Screen Recording (CGPreflightScreenCaptureAccess)")
        print("\(mark(listen)) Input Monitoring / listen events (CGPreflightListenEventAccess)")
        print("\(mark(post)) Accessibility / post events (CGPreflightPostEventAccess)")
        print("\(mark(ax)) Accessibility trust (AXIsProcessTrusted)")
        if role == "server" || role == "all" {
            print("metal device: \(GpuDirtyTileDiffer.metalDeviceName ?? "none")")
            print("codecs: prores / hevc / hybrid / hybrid-prores / gpu-raw / auto-hybrid-prores")
            print("session profile: \(Prefs.serverSessionProfile ?? "auto (inferred)")")
            print("unicode text injection: available (CGEventKeyboardSetUnicodeString)")
            // What `--bind auto` sees right now: the candidates it walks and the
            // one it would choose. Diagnosing "被控端没有监听" without this means
            // guessing whether the bridge or a wired port carries an address.
            let snapshots = gatherInterfaceSnapshots()
            let chosen = try? pickAutoBind(from: snapshots)
            for i in snapshots.sorted(by: { $0.name < $1.name }) where !i.addresses.isEmpty {
                // media, not ifi_type, is what pickAutoBind trusts: the kernel
                // reports Wi-Fi with ifi_type == IFT_ETHER (measured).
                let media = i.mediaType.map { $0 == 0x20 ? "wired"
                    : ($0 == 0x80 ? "wifi" : String(format: "media0x%02x", $0)) } ?? "media?"
                let ifi = i.ifType.map { "ifi=\($0)" } ?? "ifi=?"
                let state = i.up && i.running ? "up" : "down"
                let addrs = i.addresses.map { ipv4String($0) }.joined(separator: ",")
                print("bind candidate: \(i.name) \(addrs) \(ifi) \(media) \(state)")
            }
            let verdict = chosen.map { "\($0.label) [kind: \($0.kind == .bridge ? "bridge" : ($0.kind == .wiredLAN ? "wired LAN" : "explicit"))]" } ?? "none (2002, would wait for a network)"
            print("bind auto → \(verdict)")
        }
        var requiredOK = true
        if role == "server" || role == "all" {
            requiredOK = requiredOK && screen
            if !post { print("note: server input injection needs Accessibility") }
        }
        if role == "client" || role == "all" {
            requiredOK = requiredOK && listen
            // Host store 只依赖 Foundation（App/HostStore.swift），CLI 进程同步
            // 跑在 @main async 的起始主线程上，实例化只读安全（persist 不会跑，
            // lastPersistError 在新进程里恒 nil；损坏原件会被复制为
            // hosts.corrupt.json，与 GUI 下一次启动的行为一致）。信息行，
            // 不参与 requiredOK——列表损坏不是权限问题，不该改 doctor 退出码。
            let store = HostStore()
            if let error = store.lastLoadError {
                print("host store: LOAD ERROR \(error)")
            } else {
                let count = store.hosts.count
                print("host store: ok (\(count) saved host\(count == 1 ? "" : "s"))")
            }
        }
        if !requiredOK {
            print("hint: System Settings > Privacy & Security > Screen Recording / Accessibility / Input Monitoring; grant to the app that launches boltkvm, then restart it.")
        }
        exit(requiredOK ? 0 : 1)
    }

    nonisolated(unsafe) public static var patternActivity: NSObjectProtocol?

    /// Round-trips the session cipher: both directions, many packets, and the
    /// three failure modes that matter (tampered body, tampered header, wrong
    /// key). No network, no TCC — run it after touching the crypto code.
    /// Every display with the flags that decide whether capture can keep up:
    /// a sleeping or inactive display delivers frames only when content changes.
    public static func runDisplays() {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success else { return }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return }
        print("displays=\(count)")
        for id in ids.prefix(Int(count)) {
            let mode = CGDisplayCopyDisplayMode(id)
            let flags = [
                CGDisplayIsActive(id) != 0 ? "active" : "inactive",
                CGDisplayIsOnline(id) != 0 ? "online" : "offline",
                CGDisplayIsAsleep(id) != 0 ? "ASLEEP" : "awake",
                CGDisplayIsMain(id) != 0 ? "main" : "secondary",
            ].joined(separator: " ")
            print(String(format: "  id=%-3u %@ logical=%dx%d pixel=%dx%d refresh=%.0fHz bounds=%dx%d",
                         id, flags,
                         mode.map { $0.width } ?? 0, mode.map { $0.height } ?? 0,
                         mode.map { $0.pixelWidth } ?? 0, mode.map { $0.pixelHeight } ?? 0,
                         mode?.refreshRate ?? 0,
                         Int(CGDisplayBounds(id).width), Int(CGDisplayBounds(id).height)))
        }
    }

    public static func runCryptoTest() {
        let psk = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        let nonce = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        let keys = deriveSessionKeys(psk: psk, nonce: nonce)
        var failures = 0

        for (label, algo) in [("chacha20-poly1305", SessionCipher.Algorithm.chachaPoly),
                              ("aes-gcm", SessionCipher.Algorithm.aesGCM)] {
            let send = SessionCipher(key: keys.c2s, algorithm: algo)
            let recv = SessionCipher(key: keys.c2s, algorithm: algo)
            var lastFrame = Data()
            for i in 0..<1_000 {
                let body = Data((0..<(i % 500)).map { _ in UInt8.random(in: 0...255) })
                var frame = packet(type: .frame, flags: 0, ptsMicros: Int64(i), payload: body)
                frame = send.seal(frame)
                guard let head = PacketHeader.decode(frame.prefix(HEADER_SIZE)) else {
                    print("FAIL[\(label)]: header decode at \(i)"); failures += 1; break
                }
                guard head.flags & FLAG_ENCRYPTED != 0 else {
                    print("FAIL[\(label)]: encrypted flag missing at \(i)"); failures += 1; break
                }
                // Pass non-zero-startIndex slice directly to verify zero-copy open path.
                let opened = try? recv.open(header: Data(frame.prefix(HEADER_SIZE)),
                                            body: frame.dropFirst(HEADER_SIZE))
                if opened != body { print("FAIL[\(label)]: payload mismatch at \(i)"); failures += 1; break }
                lastFrame = frame
            }

            // Tampered body must fail authentication.
            var tampered = lastFrame
            tampered[tampered.count - 1] ^= 0xFF
            let bodyTamper = try? SessionCipher(key: keys.c2s, algorithm: algo).open(
                header: Data(tampered.prefix(HEADER_SIZE)), body: tampered.dropFirst(HEADER_SIZE))
            if bodyTamper != nil { print("FAIL[\(label)]: tampered body accepted"); failures += 1 }

            // Tampered header is AAD, so it must fail too.
            var headerTampered = lastFrame
            headerTampered[headerTampered.startIndex + 6] ^= 0x01
            let headerTamper = try? SessionCipher(key: keys.c2s, algorithm: algo).open(
                header: Data(headerTampered.prefix(HEADER_SIZE)), body: headerTampered.dropFirst(HEADER_SIZE))
            if headerTamper != nil { print("FAIL[\(label)]: tampered header accepted"); failures += 1 }

            // Wrong key must fail.
            let wrong = SessionCipher(key: deriveSessionKeys(psk: Data(repeating: 0, count: 32), nonce: nonce).c2s,
                                      algorithm: algo)
            let wrongKey = try? wrong.open(header: Data(lastFrame.prefix(HEADER_SIZE)),
                                           body: lastFrame.dropFirst(HEADER_SIZE))
            if wrongKey != nil { print("FAIL[\(label)]: wrong key accepted"); failures += 1 }
        }

        // T12 chunked AEAD: roundtrip across a non-chunk-aligned multi-MB body,
        // counter interop with unchunked frames on the same cipher, and the
        // failure modes chunked framing must reject (tampered chunk, swapped
        // chunks, truncated payload, geometry lies).
        for (label, algo) in [("chacha20-poly1305", SessionCipher.Algorithm.chachaPoly),
                              ("aes-gcm", SessionCipher.Algorithm.aesGCM)] {
            // ~5.3 MB, deliberately not a multiple of the chunk size so the
            // short-tail chunk path is exercised.
            let bigSize = (5 << 20) + 12345
            var bigBytes = [UInt8](repeating: 0, count: bigSize)
            for i in bigBytes.indices { bigBytes[i] = UInt8((i / 7) & 0xFF) }
            let bigBody = Data(bigBytes)
            let plainHead = PacketHeader(type: .frame, flags: 1, ptsMicros: 7,
                                         payloadLength: UInt32(bigBody.count)).encode()

            let enc = SessionCipher(key: keys.c2s, algorithm: algo, chunkedAEAD: true)
            let dec = SessionCipher(key: keys.c2s, algorithm: algo, chunkedAEAD: true)
            let sealed = enc.sealChunked(header: plainHead, body: bigBody)
            var wire = Data()
            for p in sealed.parts { wire.append(p) }
            guard let sealedHead = PacketHeader.decode(sealed.header),
                  sealedHead.flags & FLAG_CHUNKED != 0,
                  Int(sealedHead.payloadLength) == wire.count else {
                print("FAIL[\(label)]: chunked header flags/length"); failures += 1; continue
            }
            if (try? dec.openChunked(header: sealed.header, body: wire)) != bigBody {
                print("FAIL[\(label)]: chunked roundtrip mismatch"); failures += 1
            }

            // An unchunked frame sealed right after must still open: the
            // chunked frame consumed exactly chunkCount nonces on both ends.
            let small = Data((0..<999).map { UInt8($0 & 0xFF) })
            let smallSealed = enc.seal(header: plainHead, body: small)
            var smallWire = Data(capacity: smallSealed.ciphertext.count + 16)
            smallWire.append(smallSealed.ciphertext)
            smallWire.append(smallSealed.tag)
            if (try? dec.open(header: smallSealed.header, body: smallWire)) != small {
                print("FAIL[\(label)]: counter desync after chunked frame"); failures += 1
            }

            // Fresh decoders for every tamper case (counter state is per-cipher).
            let chunkLen = SessionCipher.aeadChunkSize + 16
            // 1. Flip a byte inside the second chunk's ciphertext.
            var tampered = wire
            tampered[tampered.index(tampered.startIndex, offsetBy: chunkLen + 7)] ^= 0xFF
            if (try? SessionCipher(key: keys.c2s, algorithm: algo, chunkedAEAD: true)
                .openChunked(header: sealed.header, body: tampered)) != nil {
                print("FAIL[\(label)]: tampered chunk accepted"); failures += 1
            }
            // 2. Swap the first two chunks wholesale: position is committed by
            //    both nonce order and the AAD index, so this must fail.
            let c1 = wire.index(wire.startIndex, offsetBy: chunkLen)
            let c2 = wire.index(wire.startIndex, offsetBy: 2 * chunkLen)
            var swapped = Data()
            swapped.append(wire[c1..<c2])
            swapped.append(wire[wire.startIndex..<c1])
            swapped.append(wire[c2...])
            if (try? SessionCipher(key: keys.c2s, algorithm: algo, chunkedAEAD: true)
                .openChunked(header: sealed.header, body: swapped)) != nil {
                print("FAIL[\(label)]: swapped chunks accepted"); failures += 1
            }
            // 3. Truncation breaks the geometry the header commits to.
            let truncated = wire.dropLast(1)
            if (try? SessionCipher(key: keys.c2s, algorithm: algo, chunkedAEAD: true)
                .openChunked(header: sealed.header, body: Data(truncated))) != nil {
                print("FAIL[\(label)]: truncated payload accepted"); failures += 1
            }
            // 4. A monolithic-sealed body passed off as chunked must not open:
            //    its tag was computed without the chunk-position AAD.
            let mono = SessionCipher(key: keys.c2s, algorithm: algo).seal(header: plainHead, body: small)
            var monoWire = Data(capacity: mono.ciphertext.count + 16)
            monoWire.append(mono.ciphertext)
            monoWire.append(mono.tag)
            if (try? SessionCipher(key: keys.c2s, algorithm: algo, chunkedAEAD: true)
                .openChunked(header: sealed.header, body: monoWire)) != nil {
                print("FAIL[\(label)]: monolithic frame opened as chunked"); failures += 1
            }
        }

        // T2 benchmark: compare 4 MB frame seal + open latency for ChaChaPoly vs AES-GCM.
        let frameSize = 4 << 20
        let sampleBody = Data((0..<frameSize).map { UInt8($0 & 0xFF) })
        let plainHeader = PacketHeader(type: .frame, flags: 1, ptsMicros: 42,
                                       payloadLength: UInt32(frameSize)).encode()
        let rounds = 30
        for (label, algo) in [("chacha20-poly1305", SessionCipher.Algorithm.chachaPoly),
                              ("aes-gcm", SessionCipher.Algorithm.aesGCM)] {
            let enc = SessionCipher(key: keys.c2s, algorithm: algo)
            let dec = SessionCipher(key: keys.c2s, algorithm: algo)
            // Warmup
            let warm = enc.seal(header: plainHeader, body: sampleBody)
            var warmWire = Data(capacity: warm.ciphertext.count + 16)
            warmWire.append(warm.ciphertext)
            warmWire.append(warm.tag)
            _ = try? dec.open(header: warm.header, body: warmWire)

            var sealNs: UInt64 = 0
            var openNs: UInt64 = 0
            var wireBuf = Data(capacity: frameSize + 16)
            for _ in 0..<rounds {
                let t0 = DispatchTime.now().uptimeNanoseconds
                let s = enc.seal(header: plainHeader, body: sampleBody)
                let t1 = DispatchTime.now().uptimeNanoseconds
                sealNs += (t1 - t0)
                wireBuf.removeAll(keepingCapacity: true)
                wireBuf.append(s.ciphertext)
                wireBuf.append(s.tag)
                let t2 = DispatchTime.now().uptimeNanoseconds
                let pt = try? dec.open(header: s.header, body: wireBuf)
                let t3 = DispatchTime.now().uptimeNanoseconds
                openNs += (t3 - t2)
                if pt?.count != frameSize { failures += 1 }
            }
            let sealMs = Double(sealNs) / Double(rounds) / 1e6
            let openMs = Double(openNs) / Double(rounds) / 1e6
            let sealGBs = (Double(frameSize) / 1e9) / (sealMs / 1e3)
            let openGBs = (Double(frameSize) / 1e9) / (openMs / 1e3)
            print(String(format: "bench 4MB [%@]: seal=%.3fms (%.2f GB/s) open=%.3fms (%.2f GB/s)",
                         label, sealMs, sealGBs, openMs, openGBs))
        }

        // T12: same 4 MB frame through the chunked path — the format every
        // large video frame uses once both ends negotiate it.
        for (label, algo) in [("chacha20-poly1305", SessionCipher.Algorithm.chachaPoly),
                              ("aes-gcm", SessionCipher.Algorithm.aesGCM)] {
            let enc = SessionCipher(key: keys.c2s, algorithm: algo, chunkedAEAD: true)
            let dec = SessionCipher(key: keys.c2s, algorithm: algo, chunkedAEAD: true)
            let warm = enc.sealChunked(header: plainHeader, body: sampleBody)
            var warmWire = Data()
            for p in warm.parts { warmWire.append(p) }
            _ = try? dec.openChunked(header: warm.header, body: warmWire)

            var sealNs: UInt64 = 0
            var openNs: UInt64 = 0
            for _ in 0..<rounds {
                let t0 = DispatchTime.now().uptimeNanoseconds
                let s = enc.sealChunked(header: plainHeader, body: sampleBody)
                let t1 = DispatchTime.now().uptimeNanoseconds
                sealNs += (t1 - t0)
                var wireBuf = Data()
                wireBuf.reserveCapacity(frameSize + 1024)
                for p in s.parts { wireBuf.append(p) }
                let t2 = DispatchTime.now().uptimeNanoseconds
                let pt = try? dec.openChunked(header: s.header, body: wireBuf)
                let t3 = DispatchTime.now().uptimeNanoseconds
                openNs += (t3 - t2)
                if pt?.count != frameSize { failures += 1 }
            }
            let sealMs = Double(sealNs) / Double(rounds) / 1e6
            let openMs = Double(openNs) / Double(rounds) / 1e6
            let sealGBs = (Double(frameSize) / 1e9) / (sealMs / 1e3)
            let openGBs = (Double(frameSize) / 1e9) / (openMs / 1e3)
            print(String(format: "bench 4MB chunked [%@]: seal=%.3fms (%.2f GB/s) open=%.3fms (%.2f GB/s)",
                         label, sealMs, sealGBs, openMs, openGBs))
        }

        print(failures == 0 ? "cryptotest PASS (2000 frames, 6 tamper cases, chunked roundtrip + 8 chunked tamper cases, 4MB bench)" : "cryptotest FAILED (\(failures))")
        exit(failures == 0 ? 0 : 1)
    }

    /// `boltkvm gputest`：在真实 Metal 设备上实测 `GpuDirtyTileDiffer`（4K
    /// IOSurface BGRA8 像素 buffer；不创建 MTKView/NSWindow）。覆盖基线
    /// noChange、1%/10%/35% 脏区耗时与逐字节往返、45% overflow、4 槽占满后
    /// ringBusy 非阻塞、commitBaseline 语义。全过打印 `gputest PASS` 并 exit(0)。
    public static func runGpuTest(_ args: [String]) {
        _ = args
        let width = 3840
        let height = 2160
        let rounds = 20
        let warmups = 3
        var failures = 0
        var packedBytes = 0
        func check(_ ok: Bool, _ name: String) {
            print("\(ok ? "PASS" : "FAIL") \(name)")
            if !ok { failures += 1 }
        }
        func medianMs(_ samples: [UInt64]) -> Double {
            let sorted = samples.sorted()
            return Double(sorted[sorted.count / 2]) / 1e6
        }
        func meanMs(_ samples: [UInt64]) -> Double {
            Double(samples.reduce(0, +)) / Double(samples.count) / 1e6
        }

        let totalTiles = RawTileLayout.maxTiles(forWidth: width, height: height)
        let maxRawTiles = GpuRawBudget.maxRawTiles(width: width, height: height, pct: GpuRawBudget.pct())
        print("gputest device=\(GpuDirtyTileDiffer.metalDeviceName) stream=\(width)x\(height)"
              + " totalTiles=\(totalTiles) maxRawTiles=\(maxRawTiles) pct=\(GpuRawBudget.pct())"
              + " threads=\(GpuDiffThreadgroupShape.t16x16.label)"
              + " timing=diff+makeChunkPayloads wall-clock incl. waitUntilCompleted, mean/median of \(rounds)")

        guard let differ = GpuDirtyTileDiffer(width: width, height: height),
              let base = GpuRawTileTestSupport.makeBGRAByteBuffer(width: width, height: height),
              let frame = GpuRawTileTestSupport.makeBGRAByteBuffer(width: width, height: height) else {
            print("FAIL Metal differ / IOSurface BGRA CVPixelBuffer init")
            print("gputest FAILED (1)")
            exit(1)
        }
        GpuRawTileTestSupport.fillPattern(base, seed: 1)
        GpuRawTileTestSupport.copyPixels(from: base, to: frame)

        // 1) 基线 seed + 全同帧 → .noChange。
        let seedT0 = DispatchTime.now().uptimeNanoseconds
        let seeded = differ.seedBaseline(pixelBuffer: base)
        let seedMs = Double(DispatchTime.now().uptimeNanoseconds - seedT0) / 1e6
        check(seeded, String(format: "seedBaseline 4K IOSurface BGRA (%.3fms)", seedMs))
        var sameSamples: [UInt64] = []
        var sameOK = true
        for _ in 0..<rounds {
            let t0 = DispatchTime.now().uptimeNanoseconds
            let r = differ.diff(pixelBuffer: base)
            let dt = DispatchTime.now().uptimeNanoseconds - t0
            if case .noChange = r {
                sameSamples.append(dt)
            } else {
                sameOK = false
                break
            }
        }
        check(sameOK && sameSamples.count == rounds,
              String(format: "identical frame -> .noChange (%.3fms mean / %.3fms median)",
                     meanMs(sameSamples), medianMs(sameSamples)))

        // 2) 1% / 10% / 35% 脏区：逐字节往返 + 耗时。
        struct Tier { let pct: Int; let tiles: Int }
        let tiers = [Tier(pct: 1, tiles: totalTiles / 100),
                     Tier(pct: 10, tiles: totalTiles / 10),
                     Tier(pct: 35, tiles: maxRawTiles)]
        for (i, tier) in tiers.enumerated() {
            GpuRawTileTestSupport.copyPixels(from: base, to: frame)
            let coords = GpuRawTileTestSupport.selectTiles(width: width, height: height,
                                                           count: tier.tiles, seed: UInt32(100 + i))
            GpuRawTileTestSupport.dirtyTiles(frame, tiles: coords, seed: UInt32(200 + i))

            var verifyError: String?
            var chunkSummary = ""
            let verifyT0 = DispatchTime.now().uptimeNanoseconds
            if case .tiles(let lease, let count, let w, let h) = differ.diff(pixelBuffer: frame) {
                let payloads = lease.makeChunkPayloads()
                verifyError = GpuRawTileTestSupport.verifyPayloads(payloads, expectedCoords: Set(coords),
                                                                   source: frame, width: w, height: h)
                if count != tier.tiles {
                    verifyError = "tileCount \(count) != \(tier.tiles)"
                }
                for p in payloads where p.count > RawTileLayout.maxChunkBytes {
                    verifyError = "chunk \(p.count) bytes > maxChunkBytes \(RawTileLayout.maxChunkBytes)"
                }
                packedBytes += payloads.reduce(0) { $0 + $1.count }
                chunkSummary = "chunks=[" + payloads.map { "\($0.count)" }.joined(separator: ",") + "]"
            } else {
                verifyError = "expected .tiles"
            }
            let verifyMs = Double(DispatchTime.now().uptimeNanoseconds - verifyT0) / 1e6
            check(verifyError == nil,
                  "4K \(tier.pct)% dirty (\(tier.tiles) tiles) roundtrip exact, \(chunkSummary)"
                  + String(format: " verify=%.1fms", verifyMs))
            if let err = verifyError { print("gputest detail: \(err)") }

            var samples: [UInt64] = []
            var timedOK = true
            for iter in 0..<(warmups + rounds) {
                let t0 = DispatchTime.now().uptimeNanoseconds
                let r = differ.diff(pixelBuffer: frame)
                let sink: Int
                switch r {
                case .tiles(let lease, let count, _, _):
                    let sizes = lease.makeChunkPayloads().map { $0.count }
                    sink = sizes.reduce(0, +) + count
                default:
                    sink = 0
                    timedOK = false
                }
                let dt = DispatchTime.now().uptimeNanoseconds - t0
                packedBytes &+= sink
                if iter >= warmups { samples.append(dt) }
            }
            if samples.isEmpty { samples = [0] }
            check(timedOK, "4K \(tier.pct)% dirty timed loop stayed in .tiles")
            print(String(format: "gputest: 4K %d%% dirty diff+pack %.3fms mean / %.3fms median (n=%d)",
                         tier.pct, meanMs(samples), medianMs(samples), samples.count))
        }

        // 3) 45% 脏区 → .overflow，dirtyCount 必须精确。
        let overflowTiles = Int(Double(totalTiles) * 0.45)
        GpuRawTileTestSupport.copyPixels(from: base, to: frame)
        let overCoords = GpuRawTileTestSupport.selectTiles(width: width, height: height,
                                                           count: overflowTiles, seed: 300)
        GpuRawTileTestSupport.dirtyTiles(frame, tiles: overCoords, seed: 301)
        let overflowT0 = DispatchTime.now().uptimeNanoseconds
        let overResult = differ.diff(pixelBuffer: frame)
        let overflowMs = Double(DispatchTime.now().uptimeNanoseconds - overflowT0) / 1e6
        if case .overflow(let dirtyCount) = overResult {
            check(dirtyCount == overflowTiles,
                  String(format: "45%% dirty (%d tiles) -> .overflow dirtyCount=%d (%.3fms)",
                         overflowTiles, dirtyCount, overflowMs))
        } else {
            check(false, "45% dirty -> .overflow (got \(overResult))")
        }

        // 4) 4 槽占满 → 第 5 次 .ringBusy 且非阻塞；释放后恢复。
        GpuRawTileTestSupport.copyPixels(from: base, to: frame)
        let busyCoords = GpuRawTileTestSupport.selectTiles(width: width, height: height, count: 20, seed: 400)
        GpuRawTileTestSupport.dirtyTiles(frame, tiles: busyCoords, seed: 401)
        var held: [GpuRingLease] = []
        for _ in 0..<GpuRawRingLayout.slotCount {
            if case .tiles(let lease, _, _, _) = differ.diff(pixelBuffer: frame) {
                held.append(lease)
            }
        }
        check(held.count == GpuRawRingLayout.slotCount,
              "occupied all \(GpuRawRingLayout.slotCount) ring slots with live leases")
        let busyT0 = DispatchTime.now().uptimeNanoseconds
        let busyResult = differ.diff(pixelBuffer: frame)
        let busyMs = Double(DispatchTime.now().uptimeNanoseconds - busyT0) / 1e6
        var busyOK = false
        if case .ringBusy = busyResult { busyOK = true }
        check(busyOK, "5th diff with 4 slots held -> .ringBusy")
        check(busyMs < 10, String(format: "ringBusy non-blocking: %.4fms (<10ms)", busyMs))
        held.removeAll()
        var recovered = false
        if case .tiles(_, let count, _, _) = differ.diff(pixelBuffer: frame) { recovered = count == 20 }
        check(recovered, "diff recovers after all leases released (20 tiles again)")

        // 5) commitBaseline 语义：不 commit 同内容仍脏；commit 后 noChange。
        var firstCount = -1
        var secondCount = -1
        if case .tiles(_, let count, _, _) = differ.diff(pixelBuffer: frame) { firstCount = count }
        if case .tiles(_, let count, _, _) = differ.diff(pixelBuffer: frame) { secondCount = count }
        check(firstCount == 20 && secondCount == 20,
              "without commitBaseline same frame still reports 20 dirty tiles each diff")
        differ.commitBaseline()
        var committedClean = false
        if case .noChange = differ.diff(pixelBuffer: frame) { committedClean = true }
        check(committedClean, "commitBaseline -> identical frame .noChange")
        let postCoords = GpuRawTileTestSupport.selectTiles(width: width, height: height, count: 30, seed: 500)
        GpuRawTileTestSupport.dirtyTiles(frame, tiles: postCoords, seed: 501)
        var postError: String?
        if case .tiles(let lease, let count, let w, let h) = differ.diff(pixelBuffer: frame) {
            if count != 30 { postError = "tileCount \(count) != 30" }
            postError = postError ?? GpuRawTileTestSupport.verifyPayloads(
                lease.makeChunkPayloads(), expectedCoords: Set(postCoords), source: frame, width: w, height: h)
        } else {
            postError = "expected .tiles after commit"
        }
        check(postError == nil, "post-commit new changes -> exactly 30 dirty tiles, pixels exact")
        if let err = postError { print("gputest detail: \(err)") }

        // 6) 线程组形状实测（8×8×8px vs 16×16×4px），并交叉验证结果一致。
        // 形状实测取"接近预算上限的全脏帧"（714 块）：像素拷贝工作量最大，
        // 线程组形状差异最明显；10% 档耗时几乎全由整帧判脏扫描决定。
        let shapeCoords = GpuRawTileTestSupport.selectTiles(width: width, height: height,
                                                            count: maxRawTiles, seed: 600)
        var shapeTiming: [String: Double] = [:]
        var shapeSignature: [String: String] = [:]
        var shapeError: String?
        for shape in [GpuDiffThreadgroupShape.t8x8, GpuDiffThreadgroupShape.t16x16] {
            guard let d = GpuDirtyTileDiffer(width: width, height: height,
                                             maxDirtyPct: GpuRawBudget.pct(), threadgroupShape: shape) else {
                shapeError = "\(shape.label) init failed"
                break
            }
            GpuRawTileTestSupport.copyPixels(from: base, to: frame)
            GpuRawTileTestSupport.dirtyTiles(frame, tiles: shapeCoords, seed: 601)
            guard d.seedBaseline(pixelBuffer: base) else { shapeError = "\(shape.label) seed failed"; break }
            var samples: [UInt64] = []
            var signature = ""
            for iter in 0..<(warmups + rounds) {
                let t0 = DispatchTime.now().uptimeNanoseconds
                let r = d.diff(pixelBuffer: frame)
                let dt = DispatchTime.now().uptimeNanoseconds - t0
                if case .tiles(let lease, let count, _, _) = r {
                    if iter == 0 {
                        let payloads = lease.makeChunkPayloads()
                        signature = "\(count):" + payloads.map { "\($0.count)" }.joined(separator: ",")
                    }
                } else {
                    shapeError = "\(shape.label) unexpected \(r)"
                    break
                }
                if iter >= warmups { samples.append(dt) }
            }
            if samples.isEmpty { samples = [0] }
            shapeTiming[shape.label] = medianMs(samples)
            shapeSignature[shape.label] = signature
        }
        if let err = shapeError {
            check(false, "threadgroup shape benchmark: \(err)")
        } else {
            let a = GpuDiffThreadgroupShape.t8x8.label
            let b = GpuDiffThreadgroupShape.t16x16.label
            check(shapeSignature[a] == shapeSignature[b],
                  "threadgroup shapes produce identical payload layout (\(shapeSignature[a] ?? "-"))")
            let shapePct = maxRawTiles * 100 / totalTiles
            print(String(format: "gputest: 4K %d%% dirty (%d tiles) threadgroup %@ %.3fms median / %@ %.3fms median",
                         shapePct, maxRawTiles, a, shapeTiming[a] ?? 0, b, shapeTiming[b] ?? 0))
        }

        print("gputest: pack throughput check bytes=\(packedBytes)")
        if failures == 0 {
            print("gputest PASS")
            exit(0)
        }
        print("gputest FAILED (\(failures))")
        exit(1)
    }

    public static func runSelftest() {
        var failures = 0
        func check(_ ok: Bool, _ name: String) {
            print("\(ok ? "PASS" : "FAIL") \(name)")
            if !ok { failures += 1 }
        }

        let sets = [Data([0x40, 0x01, 0x0c]), Data([0x42, 0x01, 0x01]), Data([0x44, 0x01])]
        let hevc = StreamFormat(width: 3840, height: 2160, codec: .hevc, parameterSets: sets)
        if let f = StreamFormat.decode(hevc.encode()) {
            check(f.width == 3840 && f.height == 2160 && f.codec == .hevc, "hevc format width/height/codec")
            check(f.parameterSets == sets, "hevc parameter sets")
        } else { check(false, "hevc format decode") }

        let prores = StreamFormat(width: 3840, height: 2160, codec: .prores422, parameterSets: [])
        if let f = StreamFormat.decode(prores.encode()) {
            check(f.codec == .prores422 && f.parameterSets.isEmpty, "prores format decode")
        } else { check(false, "prores format decode") }

        let hybrid = StreamFormat(width: 3008, height: 1692, codec: .hybrid444, parameterSets: sets)
        if let f = StreamFormat.decode(hybrid.encode()) {
            check(f.codec == .hybrid444 && f.parameterSets == sets, "hybrid444 format decode (T9 negotiation)")
        } else { check(false, "hybrid444 format decode") }

        let hybridProRes = StreamFormat(width: 3008, height: 1692, codec: .hybridProRes, parameterSets: [])
        if let f = StreamFormat.decode(hybridProRes.encode()) {
            check(f.codec == .hybridProRes && f.parameterSets.isEmpty, "hybridProRes format decode (tiles + ProRes)")
        } else { check(false, "hybridProRes format decode") }

        let gpuRawFmt = StreamFormat(width: 3840, height: 2160, codec: .gpuRawTile, parameterSets: [])
        if let f = StreamFormat.decode(gpuRawFmt.encode()) {
            check(f.codec == .gpuRawTile && f.parameterSets.isEmpty, "gpuRawTile format decode (rawTileFrame negotiation)")
        } else { check(false, "gpuRawTile format decode") }

        let autoFmt = StreamFormat(width: 3840, height: 2160, codec: .autoHybridProRes, parameterSets: [])
        if let f = StreamFormat.decode(autoFmt.encode()) {
            check(f.codec == .autoHybridProRes && f.parameterSets.isEmpty, "autoHybridProRes format decode (GPU diff + LZ4)")
        } else { check(false, "autoHybridProRes format decode") }

        do {
            // Unicode committed text: wire 往返与代理对安全的分块边界。
            let sample = "你好😀 Swift"
            let payload = UnicodeTextWire.makePayload(sample, flags: 0x1234)
            check(payload.flatMap { UnicodeTextWire.parse($0)?.text } == sample, "unicode text wire roundtrip")
            check(UnicodeTextWire.parse(Data([RemoteAction.unicodeText.rawValue])) == nil,
                  "unicode text malformed payload rejected")
            let emoji = String(repeating: "😀", count: 2)
            let blocks = UnicodeTextChunker.chunks(emoji, maxUnits: 3)
            check(blocks.map(\.count) == [2, 2] && blocks.flatMap { $0 } == Array(emoji.utf16),
                  "unicode text chunker keeps surrogate pairs")
        }

        do {
            var ledger = FrameLedger(capacity: 4)
            let f1 = ledger.beginFrame(), f2 = ledger.beginFrame()
            _ = ledger.complete(frameID: f1, kind: .proresFrame, capturePTSMicros: 1,
                                admission: .admitted, advanceBaseline: true)
            _ = ledger.complete(frameID: f2, kind: .lz4Tiles, capturePTSMicros: 2,
                                admission: .dropped, advanceBaseline: false)
            check(ledger.baselineID == 1 && ledger.droppedCount == 1,
                  "frame ledger advances baseline only on admission")
        }

        do {
            // gpu-raw: fail-closed checks on the fixed 64x64 BGRA tile payload.
            let tileBytes = [UInt8](repeating: 0x5A, count: RawTileLayout.tileByteCount)
            let good = RawTileCodec.pack([(tx: 0, ty: 0, bgra: tileBytes), (tx: 59, ty: 33, bgra: tileBytes)])
            check(RawTileCodec.validate(good, expectedWidth: 3840, expectedHeight: 2160)?.tileCount == 2,
                  "rawTileFrame well-formed payload accepted")
            var truncated = good
            truncated.removeLast(3)
            check(RawTileCodec.validate(truncated, expectedWidth: 3840, expectedHeight: 2160) == nil,
                  "rawTileFrame truncated payload rejected")
            var trailing = good
            trailing.append(0xFF)
            check(RawTileCodec.validate(trailing, expectedWidth: 3840, expectedHeight: 2160) == nil,
                  "rawTileFrame trailing garbage rejected")
            var badTileSize = good
            badTileSize[badTileSize.startIndex] = 0
            badTileSize[badTileSize.startIndex + 1] = 32   // tileSize 32
            check(RawTileCodec.validate(badTileSize, expectedWidth: 3840, expectedHeight: 2160) == nil,
                  "rawTileFrame wrong tileSize rejected")
            var outOfBounds = good
            // Second tile's tx sits at header + coordBytes; 60 is off the grid
            // (3840/64 = 60 valid columns, indices 0..<60).
            outOfBounds[outOfBounds.startIndex + RawTileLayout.headerBytes + RawTileLayout.coordBytes] = 0
            outOfBounds[outOfBounds.startIndex + RawTileLayout.headerBytes + RawTileLayout.coordBytes + 1] = 60
            check(RawTileCodec.validate(outOfBounds, expectedWidth: 3840, expectedHeight: 2160) == nil,
                  "rawTileFrame out-of-bounds tile rejected")
            check(RawTileCodec.validate(Data([0, 64, 0, 0]), expectedWidth: 3840, expectedHeight: 2160) == nil,
                  "rawTileFrame zero tileCount rejected")
        }

        let payload = Data(repeating: 0xAB, count: 1000)
        let pkt = packet(type: .frame, flags: 1, ptsMicros: 1_234_567_890, payload: payload)
        if let h = PacketHeader.decode(pkt.prefix(HEADER_SIZE)) {
            check(h.type == .frame && h.flags == 1 && h.payloadLength == 1000 && h.ptsMicros == 1_234_567_890, "packet header")
            check(pkt.count == HEADER_SIZE + 1000, "packet length")
            check(pkt.suffix(1000) == payload, "packet payload")
        } else { check(false, "packet header decode") }

        let ie = InputEvent(type: .scroll, keyCode: 12, flags: 0x1234, x: 0.25, y: 0.75,
                            button: 2, scrollX: -3.5, scrollY: 4.25, phase: 2, momentum: 1, isRepeat: true)
        if let back = InputEvent.decode(ie.encode()) {
            check(back.type == .scroll && back.keyCode == 12 && back.flags == 0x1234, "input type/key/flags")
            check(back.x == 0.25 && back.y == 0.75 && back.button == 2, "input position/button")
            check(back.scrollX == -3.5 && back.scrollY == 4.25 && back.phase == 2 && back.momentum == 1 && back.isRepeat, "input scroll/phase")
        } else { check(false, "input event decode") }

        for n in [0, 1, 7, 8, 9, 12, 13, 100] {
            var d = Data(count: n)
            for i in 0..<n { d[i] = UInt8(i & 0xff) }
            let back = StreamFormat.decode(d)
            check(back == nil, "truncated format \(n) rejected")
        }

        print(failures == 0 ? "SELFTEST OK" : "SELFTEST FAILED (\(failures))")
        exit(failures == 0 ? 0 : 1)
    }

    @MainActor
    public static func runPattern(_ args: [String]) async {
        guard args.count >= 3 else {
            print("usage: boltkvm pattern <png> [seconds]")
            exit(2)
        }
        let path = args[2]
        let seconds = args.count > 3 ? Double(args[3]) ?? 0 : 0
        NSApplication.shared.setActivationPolicy(.regular)
        let screen = NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 3008, height: 1692)
        let w = NSWindow(contentRect: screen, styleMask: [.borderless], backing: .buffered, defer: false)
        w.isOpaque = true
        w.backgroundColor = .black
        w.level = .floating
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        // pattern 长跑压测预期防熄屏，勿与 GUI 客户端会话统一。
        patternActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleDisplaySleepDisabled, .latencyCritical],
            reason: "boltkvm test pattern"
        )
        let iv = NSImageView(frame: screen)
        iv.imageScaling = .scaleAxesIndependently
        iv.image = NSImage(contentsOfFile: path)
        // A large moving square keeps ScreenCaptureKit delivering frames even
        // when the test pattern itself is static.
        //
        // 驱动方式是关键（2026-12-16 mini）：① Timer+frame.origin 在长跑里被
        // 系统 App Nap 整体挂起（进程存活、CPU 归零、Timer 永不再触发）——改用
        // CA 隐式动画把运动交给渲染服务器，进程挂起合成仍按 60Hz 进行；② 64px
        // 小红点（0.06% 脏区）在 ~3–4 分钟后被 SCK/WindowServer 的"小脏区
        // 节流"停掉（阵发 18fps 后归零，同日双机长验实测）——放大到 384px
        // （~2.5% 脏区）并加纵向分量，保证持续出帧。
        let dot = NSView(frame: NSRect(x: 0, y: 0, width: 384, height: 384))
        dot.wantsLayer = true
        dot.layer?.backgroundColor = NSColor.red.cgColor
        iv.addSubview(dot)
        if let layer = dot.layer {
            layer.position = CGPoint(x: 192, y: 192)
            let sweepX = CABasicAnimation(keyPath: "position.x")
            sweepX.fromValue = 192
            sweepX.toValue = screen.width - 192
            sweepX.duration = 10
            sweepX.autoreverses = true
            sweepX.repeatDuration = .infinity
            layer.add(sweepX, forKey: "boltkvm-pattern-sweep-x")
            let sweepY = CABasicAnimation(keyPath: "position.y")
            sweepY.fromValue = 192
            sweepY.toValue = screen.height - 192
            sweepY.duration = 7
            sweepY.autoreverses = true
            sweepY.repeatDuration = .infinity
            layer.add(sweepY, forKey: "boltkvm-pattern-sweep-y")
        }
        w.contentView = iv
        NSApplication.shared.presentationOptions = [.hideDock, .hideMenuBar]
        w.orderFrontRegardless()
        w.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
        if seconds > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
                NSApplication.shared.terminate(nil)
            }
        }
        NSApplication.shared.run()
    }

    @MainActor
    public static func runClientRender(_ args: [String]) async {
        // T3：实现（AppKit 装配、统计窗口、重连环、外壳与握手闭环）随客户端
        // 抽取搬去了 ClientConnector.swift；分发入口保持不变。
        await ClientConnector.runRenderClient(args)
    }

    public static func runClient(_ args: [String]) async {
        // T3：实现（T10 传输选择、mid-session 切换验证、--lock-on-exit、
        // 外壳与握手闭环）搬去了 ClientConnector.swift；分发入口保持不变。
        await ClientConnector.runHeadlessClient(args)
    }

    /// `usage()` lives with the other CLI helpers; re-export the one entry the
    /// dispatcher needs.
    public static func printUsage() -> Never { usage() }

    public static func runWatchdog(_ args: [String]) { Watchdog.run(args) }
}
