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
        }
        if !requiredOK {
            print("hint: System Settings > Privacy & Security > Screen Recording / Accessibility / Input Monitoring; grant to the app that launches boltkvm, then restart it.")
        }
        exit(requiredOK ? 0 : 1)
    }

    nonisolated(unsafe) public static var patternTimer: Timer?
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
        patternActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleDisplaySleepDisabled, .latencyCritical],
            reason: "boltkvm test pattern"
        )
        let iv = NSImageView(frame: screen)
        iv.imageScaling = .scaleAxesIndependently
        iv.image = NSImage(contentsOfFile: path)
        // A small moving square keeps ScreenCaptureKit delivering frames even
        // when the test pattern itself is static.
        let dot = NSView(frame: NSRect(x: 0, y: 0, width: 64, height: 64))
        dot.wantsLayer = true
        dot.layer?.backgroundColor = NSColor.red.cgColor
        iv.addSubview(dot)
        var tick = 0
        let timer = Timer(timeInterval: 1.0/60.0, repeats: true) { _ in
            tick = (tick + 11) % Int(screen.width)
            dot.frame.origin.x = CGFloat(tick)
        }
        RunLoop.main.add(timer, forMode: .common)
        self.patternTimer = timer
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
