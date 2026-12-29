import Foundation
import CoreGraphics
import Darwin

extension CLI {
    /// 在独立队列上执行阻塞式应用层认证，避免阻塞 Swift 协作线程池。
    private static func authenticateServerAsync(conn: SessionTransport, secret: String) async throws -> SessionConfig? {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    cont.resume(returning: try authenticateServer(conn: conn, secret: secret))
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    /// T10：一次已接受连接上的完整会话（认证 → 分辨率协商 → 采集推流 →
    /// 收场）。从 runServer 的 TCP 接受循环原样抽出，TCP 之外 QUIC 接受路径
    /// 走同一份代码——单一会话语义由 SessionSlot 串行化（auto 模式下两个
    /// 监听竞争同一块虚拟显示）。
    /// Returns false when the deadline passed while waiting for the slot.
    static func serveAcceptedSession(on transport: SessionTransport,
                                     ctx: HelperServerControlContext,
                                     control controlServer: HelperControlServer?,
                                     authSecret: String?, args: [String],
                                     width: Int, height: Int, codec: VideoCodec,
                                     dumpPath: String?, deadline: UInt64?,
                                     slot: SessionSlot,
                                     transportLabel: String? = nil) async -> Bool {
        // 单会话互斥：TCP 与 QUIC（auto 模式）都可能拿到连接；先到先得，
        // 后到者等当前会话结束（轮询 + 200ms 睡眠，deadline 到点放弃）。
        while !slot.tryAcquire() {
            if let d = deadline, DispatchTime.now().uptimeNanoseconds >= d {
                transport.close()
                return false
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        defer { slot.release() }

    if let transportLabel, !transportLabel.isEmpty {
        log("client connected (\(transportLabel))")
    } else {
        log("client connected")
    }
    controlServer?.send(.clientConnected)
    var requested: SessionConfig?
    if let secret = authSecret {
        do {
            requested = try await authenticateServerAsync(conn: transport, secret: secret)
            log("auth ok")
        } catch {
            log("auth failed: \(error); closing")
            transport.close()
            // 8 characters from a 31-symbol alphabet is ~40 bits, so guessing is already out of
            // reach; the pause just keeps a stuck client from spinning
            // the CPU and slows anyone who tries anyway.
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            return false
        }
    }
    let audio = args.contains("--audio")
    // Microphone return output device. Explicit --mic-output wins; otherwise
    // auto-detect BlackHole 2ch when audio is enabled, which is the common
    // "meeting app on the controlled Mac records BlackHole" setup. A missing
    // device simply leaves microphone return disabled.
    var micOutput = argValue(args, "--mic-output", "")
    if micOutput.isEmpty, audio {
        if AudioDeviceLookup.outputDevice(matching: "BlackHole 2ch") != nil {
            micOutput = "BlackHole 2ch"
            log("audio: microphone return auto-selected BlackHole 2ch")
        } else {
            log("audio: microphone return disabled; BlackHole 2ch output not found (pass --mic-output <device>)")
        }
    }
    // A new client says explicitly whether it selected audio. Do
    // not capture/send audio for an unchecked host; old clients
    // send 0 (unspecified) and keep the legacy server-decides path.
    let audioRequested = requested?.audioRequest != .unselected

    var captureW = width
    var captureH = height
    // The streaming size follows the client's quality choice even
    // when the logical resolution is unchanged: it is computed
    // BEFORE and OUTSIDE the recreation branch below, so a client
    // flipping quality=0/1 at one resolution gets the new backing
    // without needing a display rebuild (T1: the old code only
    // resized when the resolution changed, silently ignoring the
    // quality switch).
    if let req = requested, req.width > 0, req.height > 0, ctx.virtualDisplay != nil {
        let size = Self.captureSize(logicalWidth: req.width,
                                    logicalHeight: req.height,
                                    quality: req.quality)
        captureW = size.width
        captureH = size.height
    }
    if let req = requested, req.width > 0, req.height > 0,
       let current = ctx.virtualDisplay,
       current.logicalWidth != req.width || current.logicalHeight != req.height {
        // Resolution changes take the proven destroy-and-recreate flow, with
        // its T1 privacy gates intact. In-place mode switching is gone for
        // good: the 2026-12-07 spike wedged WindowServer twice and tripped the
        // userspace watchdog into a kernel panic on macOS 27.2.1
        // (docs/reports/2026-12-07-vd-modeswitch-panic.md), and the
        // BOLTKVM_VD_HOT_SWITCH experiment that survived it was retired in T4.
        log("client requested \(req.width)x\(req.height) (quality \(req.quality)); recreating virtual display")
        let previous = ctx.virtualDisplay
        await MainActor.run { previous?.stop() }
        try? await Task.sleep(nanoseconds: 400_000_000)
        let made = await MainActor.run {
            BuiltinVirtualDisplay(name: "boltKVM-\(req.width)x\(req.height)",
                                  width: req.width, height: req.height, hiDPI: true)
        }
        if let made {
            ctx.virtualDisplay = made
            installDisplayCleanup(made)
            made.onLost = {
                log("virtual display: removed by the system; exiting so the supervisor can recreate it")
                exit(3)
            }
            log("virtual display recreated: logical \(req.width)x\(req.height), streaming \(captureW)x\(captureH)")
            // T6b: republish the display event — a newer app
            // shows it, an older one keeps scraping the line.
            CLI.emitVirtualDisplayEvent(made, to: controlServer)
            // Same reason as at startup: a fresh display without user
            // activity is throttled to ~27 fps.
            await MainActor.run { wakeDisplay() }
            // Let WindowServer settle before ScreenCaptureKit looks
            // for the new display, otherwise it enumerates none.
            try? await Task.sleep(nanoseconds: 1_200_000_000)
        } else {
            // previous?.stop() above already destroyed the old
            // display and the rebuild failed, so there is no display
            // left to capture. Pushing the dead handle into
            // Server.start() would fail every session — or, worse,
            // invite a fallback onto the operator's physical screen.
            // Release the cleanup reference and exit: the host
            // watchdog restarts the helper, which rebuilds display,
            // port and session from scratch.
            log("virtual display: rebuild for \(req.width)x\(req.height) failed; exiting so the supervisor can recreate the helper")
            displayToRelease?.stop()
            displayToRelease = nil
            exit(3)
        }
    }

    let desiredColor = requested.flatMap { $0.width > 0 ? $0.color : nil } ?? .standard
    let preferredDisplayID: CGDirectDisplayID? = argInt(args, "--display-id", 0) != 0
        ? CGDirectDisplayID(argInt(args, "--display-id", 0))
        : ctx.virtualDisplay?.displayID
    let server = Server(width: captureW, height: captureH, codec: codec, connection: transport,
                dumpPath: (dumpPath?.isEmpty ?? true) ? nil : dumpPath,
                audioEnabled: audio && audioRequested,
                audioFormat: requested?.audio ?? .int16,
                micOutputDevice: micOutput.isEmpty ? nil : micOutput,
                preferredDisplayID: preferredDisplayID,
                allowFallbackDisplay: Self.allowsFallbackDisplay(
                    isBuiltinVirtualDisplay: ctx.virtualDisplay != nil,
                    preferredDisplayID: preferredDisplayID),
                colorMode: desiredColor,
                clipboardEnabled: !args.contains("--no-clipboard"),
                muteLocalOutput: args.contains("--local-mute")
                    && !args.contains("--no-local-mute"),
                clipboardMaxItemBytes: clipboardMaxItemBytes(args),
                clipboardMaxTransferBytes: clipboardMaxTransferBytes(args))
    ctx.server = server
    // T6b: mirror the stats line and the input-permission warnings
    // onto the control plane, from the same points that log them.
    server.onStats = { fps, mbps, encLatMs in
        controlServer?.send(.stats(fps: fps, mbps: mbps, encLatMs: encLatMs))
    }
    server.onPermissionWarning = { message in
        controlServer?.send(.permissionWarning(message: message))
    }
    do {
        try await server.start()
    } catch {
        log("session start failed: \(error)")
        // T6b: the screen-recording refusal (boltkvm 1001) is the
        // helper's third permission warning point.
        let ns = error as NSError
        if ns.domain == "boltkvm", ns.code == 1001 {
            controlServer?.send(.permissionWarning(message: "Screen Recording permission missing; grant it to the helper app, then restart the controlled Mac's BoltKVM"))
        }
        // start() may have created the clipboard timer or muted the
        // output before the capture failed; unwind both.
        transport.close()
        await server.stop()
        return false
    }
    while !server.isDisconnected {
        if let d = deadline, DispatchTime.now().uptimeNanoseconds >= d { break }
        try? await Task.sleep(nanoseconds: 500_000_000)
    }
    // Closing the socket first stops the reader, so a mute command
    // already queued cannot be processed after stop() restores the
    // output.
    transport.close()
    await server.stop()
    ctx.server = nil
    server.reportLine()
    log("session ended; accepting next client")
    controlServer?.send(.sessionEnded)

        return true
    }

    /// Streaming (capture) size for a client's config request. Kept pure and
    /// OUTSIDE the "did the logical resolution change" branch: quality decides
    /// the backing size on its own, so a client that flips quality=0/1 while
    /// keeping the resolution still gets a new stream size (T1: the old code
    /// only recomputed when the resolution changed, so the quality switch was
    /// silently ignored). quality 0 caps the width at 3840 and keeps the
    /// aspect ratio; quality 1 doubles the logical size. Both go through
    /// evenVideoSize because VideoToolbox rejects odd dimensions (a 1728×1117
    /// panel is odd by one row).
    static func captureSize(logicalWidth: Int, logicalHeight: Int, quality: UInt8) -> (width: Int, height: Int) {
        let w = quality == 0 ? min(logicalWidth, 3840) : logicalWidth * 2
        let h = quality == 0
            ? max(2, w * logicalHeight / logicalWidth)
            : logicalHeight * 2
        let even = evenVideoSize(width: w, height: h)
        return (even.width, even.height)
    }

    /// T1: a builtin virtual display is the operator's privacy screen — if the
    /// id we created is missing at capture time, the server must fail (code
    /// 1002) instead of silently streaming the physical desktop. external mode
    /// has no preferred id at all and keeps the legacy largest-screen fallback.
    static func allowsFallbackDisplay(isBuiltinVirtualDisplay: Bool, preferredDisplayID: CGDirectDisplayID?) -> Bool {
        !(isBuiltinVirtualDisplay && preferredDisplayID != nil)
    }
}
