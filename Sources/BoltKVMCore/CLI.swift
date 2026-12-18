import Foundation
import CoreMedia
import CoreVideo
import Darwin
import AppKit
import ApplicationServices
import Carbon

/// The process owns the virtual display, and `exit()` does not run Swift
/// deinits. A helper killed with SIGTERM therefore leaves its display in the
/// system's list with the same identity, and the replacement helper is refused
/// for up to 20 s — exactly the gap a resolution change cannot afford. Release
/// the display explicitly on every exit path (normal exit, SIGTERM/SIGINT, stdin
/// EOF and the display-lost callback all end in `exit`).
nonisolated(unsafe) var displayToRelease: BuiltinVirtualDisplay?
nonisolated(unsafe) private var terminationSources: [DispatchSourceSignal] = []
nonisolated(unsafe) private var displayCleanupInstalled = false

/// The helper lives inside BoltKVM.app, so LaunchServices registers it under
/// the bundle's identity ("BoltKVM"). Beyond hiding the Dock icon, the
/// background-application transform is REQUIRED for the virtual display: an
/// unregistered process only gets a single-mode static display from the
/// WindowServer (no HiDPI variant, empty mode list). The Activity Monitor
/// responsiveness ping that this registration invites is answered by the
/// NSApplication runloop installed for the server mode (boltkvm main.swift).
private func becomeBackgroundApp() {
    var psn = ProcessSerialNumber(highLongOfPSN: 0, lowLongOfPSN: UInt32(kCurrentProcess))
    let status = TransformProcessType(
        &psn,
        ProcessApplicationTransformState(kProcessTransformToBackgroundApplication)
    )
    if status != noErr { log("process: could not switch to background app (status \(status))") }
}

func installDisplayCleanup(_ display: BuiltinVirtualDisplay) {
    displayToRelease = display
    guard !displayCleanupInstalled else { return }
    displayCleanupInstalled = true
    atexit {
        displayToRelease?.stop()
        displayToRelease = nil
    }
}

private func installTerminationSignalHandling() {
    for sig in [SIGTERM, SIGINT] {
        signal(sig, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        source.setEventHandler {
            log("terminating: releasing the virtual display")
            displayToRelease?.stop()
            displayToRelease = nil
            exit(0)
        }
        source.resume()
        terminationSources.append(source)
    }
}

// T3：客户端共用的 argv 小件（剪贴板上限、A-2 路由暂停钩子、
// --request-size 解析）随握手闭环一起搬去了 ClientConnector.swift——CLI 客户端
// 三处重复代码的统一抽取；两个客户端入口的运行器也并入那边，本文件只剩
// 分发转发。（T5 复查注：曾随搬运的中途 config 切换钩子（--switch-* 参数族
// 与 afterHandshake 钩子）已随 T4 热切退役整链删除——服务端忽略
// mid-session `.config`，客户端再发只是死路径。）
// 剪贴板上限的两个小件虽然 serveAcceptedSession 也在用，但它们是同模块内
// 可见的全局函数，调用方不受文件位置影响。

/// 服务端/客户端的 `--transport` 选项。tcp 是默认（既有部署的线序基线）。
enum ServerTransportChoice: String, Equatable {
    case tcp
    case quic
    case auto
}

public enum CLI {

    /// `--transport` 解码。未知值落回 tcp（协议一层的容错哲学），并打日志。
    static func parseTransportChoice(_ raw: String) -> ServerTransportChoice {
        switch raw {
        case "quic": return .quic
        case "auto": return .auto
        case "tcp": return .tcp
        default:
            if !raw.isEmpty {
                log("unknown --transport '\(raw)'; using tcp")
            }
            return .tcp
        }
    }

    /// `--codec` 名称解码。未知值落回 hevc（历史行为：旧三元链把一切非
    /// prores/hybrid 名都当 hevc）。抽成纯函数供 GpuRawServerTests 钉住
    /// gpu-raw 解析；gpu-raw 保持 opt-in，默认值不在这层决定。
    static func parseCodecName(_ raw: String) -> VideoCodec {
        switch raw {
        case "prores": return .prores422
        case "hybrid": return .hybrid444
        case "hybrid-prores": return .hybridProRes
        case "gpu-raw": return .gpuRawTile
        case "auto-hybrid-prores": return .autoHybridProRes
        default: return .hevc
        }
    }

    /// Fired on the main queue right after the builtin virtual display has
    /// been created. The app entry point uses it to start its NSApplication
    /// event loop only after the display's HiDPI negotiation has finished.
    public static var onVirtualDisplayReady: (() -> Void)?

    /// 在独立队列上执行阻塞式 QUIC 监听准备，避免占住 Swift 协作线程池。
    private static func prepareQUICListenerAsync(port: UInt16, bindSpec: String,
                                                 txtRecord: [String: String]?) async throws -> QUICTransport.Handle {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    cont.resume(returning: try QUICTransport.prepareListener(
                        port: port, bindSpec: bindSpec, txtRecord: txtRecord))
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    /// 在独立队列上等待 QUIC 入站连接，避免信号量 wait 阻塞 Swift 协作线程池。
    private static func waitQUICConnectionAsync(_ handle: QUICTransport.Handle,
                                                timeoutSeconds: Double) async throws -> QUICTransport? {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    cont.resume(returning: try handle.waitConnection(timeoutSeconds: timeoutSeconds))
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    public static func runServer(_ args: [String]) async {
        // A previous helper may have been killed while it had muted the local
        // output for a client. Restore it before doing anything else.
        AudioOutputMute.restoreStaleState()
        // Required for the virtual display: without an application identity the
        // WindowServer only negotiates a single-mode static display for this
        // process — applySettings for the HiDPI variant is accepted but never
        // delivered, CGDisplayCopyAllDisplayModes returns an empty list and the
        // stream degrades to 1:1 (blurry; 2026-11-13 mini). TransformProcessType
        // also registers the process with LaunchServices as "BoltKVM", which
        // used to earn a permanent 未响应 badge in Activity Monitor — that half
        // is fixed by the NSApplication runloop the entry point installs for
        // this mode (see the `boltkvm` target's main.swift), which answers the
        // responsiveness ping.
        becomeBackgroundApp()
        if let owner = SingleInstance.acquire(.server) {
            FileHandle.standardError.write(Data("boltkvm: another server is already running (pid \(owner))\n".utf8))
            exit(9)
        }
        installTerminationSignalHandling()
        exitWhenParentGoesAway()
        // T6b: the helper half of the control plane. The app hands us
        // --control-socket <path> and speaks HelperCommand/HelperEvent NDJSON
        // over it. This is attached equipment, never a dependency: when the
        // socket cannot come up, only the app's typed status feed is lost (it
        // keeps scraping this process's stderr, the pre-T6 transport), so any
        // failure here degrades to a log line and the stream server continues
        // untouched.
        let ctx = HelperServerControlContext()
        var controlServer: HelperControlServer?
        // All display work runs through one serialized gate, whether it comes
        // from a command or from the accept loop draining a parked request:
        // two rebuilds of the same display must never race.
        let displayWorker = HelperDisplayRequestSerializer { request in
            await CLI.applyDisplayRequest(request, ctx: ctx, control: controlServer)
        }
        let controlSocketPath = argValue(args, "--control-socket", "")
        if !controlSocketPath.isEmpty {
            let control = HelperControlServer(path: controlSocketPath)
            control.onCommand = { command in
                // Runs on the control server's worker thread; anything slow is
                // handed to the serializer so this channel stays responsive.
                CLI.handleControlCommand(command, ctx: ctx, control: control, worker: displayWorker)
            }
            do {
                try control.start()
                controlServer = control
                log("control: listening on \(controlSocketPath)")
            } catch {
                log("control: could not listen on \(controlSocketPath): \(error); continuing without the control plane (the app falls back to scraping this log)")
            }
        }
        // Held for the process lifetime; a sleeping display means no frames.
        let sleepAssertion = DisplaySleepAssertion(reason: "BoltKVM is serving a remote screen")
        defer { sleepAssertion.release() }
        // Creation must happen on the main thread, so hop there before the
        // async server loop starts.
        var virtualDisplay = await MainActor.run { prepareVirtualDisplay(args: args) }
        // The entry point starts its NSApplication event loop only AFTER this
        // hook fires: creating the virtual display while an NSApp runloop is
        // already active makes the private API's HiDPI negotiation silently
        // degrade to 1:1 (2026-11-13 mini regression, see the report).
        // The control plane reads the current display through ctx; the accept
        // loop keeps the two in sync at each place that swaps the display.
        ctx.virtualDisplay = virtualDisplay
        if let virtualDisplay {
            CLI.onVirtualDisplayReady?()
            installDisplayCleanup(virtualDisplay)
            // T6b: exactly the fields of the "virtual display: id=..." line
            // the app used to scrape; the event replaces that scraping.
            CLI.emitVirtualDisplayEvent(virtualDisplay, to: controlServer)
        } else {
            // External mode (--virtual-display external): no builtin virtual
            // display will ever be created by this process.
            controlServer?.send(.displayOnly)
        }
        let width = argInt(args, "--width", 3840)
        let height = argInt(args, "--height", 2160)
        let port = UInt16(argInt(args, "--port", 7474))
        let seconds = Double(argInt(args, "--seconds", 0))
        let dump = argValue(args, "--dump", "")
        let codecName = argValue(args, "--codec", "auto-hybrid-prores")
        let codec = parseCodecName(codecName)
        let bindSpec = argValue(args, "--bind", "auto")
        // T10：传输选择。默认 tcp（与既有部署逐字节一致，双端实测完成前
        // QUIC 不做默认）；quic 仅 macOS 26+；auto = QUIC 可用才与 TCP 并存。
        let transportChoice = CLI.parseTransportChoice(argValue(args, "--transport", "tcp"))
        let advertise = args.contains("--advertise")
        let insecure = args.contains("--insecure")
        // The raw stored secret: the auth key is derived at challenge time with
        // the per-deployment salt this server offers (R-4).
        var authSecret = resolveAuthSecret(args)
        if authSecret == nil && !insecure {
            // Fresh install: nobody has a key yet, and copying one around is not
            // an option on machines without SSH. Generate it here and let the
            // operator read the password off the 被控端 panel.
            if PSK.ensureKey(args: args) != nil {
                // Not the password itself: this log ends up in a file on the
                // remote machine (the app redirects helper output into
                // ~/Library/Logs/BoltKVM.log). The panel shows it on demand.
                log("auth: generated a new connection password (saved to ~/.boltkvm-key; the 被控端 panel shows it)")
                // Re-resolve through the normal path so the generated password gets
                // the same treatment a client will apply to what the user types.
                authSecret = resolveAuthSecret(args)
            } else {
                log("refusing to start: no pre-shared key and cannot create ~/.boltkvm-key; pass --key, set $BOLTKVM_KEY, or use --insecure")
                exit(2)
            }
        }
        if insecure { log("WARNING: --insecure — anyone who can reach this port controls the machine") }
        if let authKey = resolveAuthKey(args) { log("auth: key fingerprint \(PSK.fingerprint(authKey))") }
        if let virtualDisplay {
            // Losing the display means capture is meaningless; exit and let the
            // supervisor recreate the process (and with it, the display).
            virtualDisplay.onLost = {
                log("virtual display: removed by the system; exiting so the supervisor can recreate it")
                exit(3)
            }
        }
        // T10：广告 TXT 只装配一次（--advertise 显式开启才广播；Wi-Fi/
        // 未知链路拒绝广播——makeAdvertisedTXT 里有裁定与日志）。广播挂在
        // QUIC 监听上：TCP-only（默认）没有可广播的 QUIC 端点，保持现状。
        var advertiseTXT: [String: String]?
        if advertise {
            if !quicTransportAvailable {
                log("advertise: --advertise 需要 QUIC（macOS 26+）；当前传输只有 TCP，保持手动填 IP")
            } else {
                do {
                    let target = try resolveBindAddress(bindSpec)
                    if let made = makeAdvertisedTXT(bindKind: target.kind, address: target.addr,
                                                    port: port, quic: true,
                                                    authKey: resolveAuthKey(args),
                                                    interfaces: gatherInterfaceSnapshots(),
                                                    hostName: Host.current().localizedName ?? "boltkvm") {
                        advertiseTXT = made.txt
                        log("advertise: _boltkvm._udp 就绪（link=\(made.link.rawValue), quic=1）")
                    }
                } catch {
                    log("advertise: bind 地址未就绪（\(error.localizedDescription)）；不广播")
                }
            }
        }
        let sessionSlot = SessionSlot()
        do {
            // T10：--transport quic 走纯 QUIC 监听（不绑 TCP）。监听准备
            //（证书/端口）沿用 TCP 的「网络没就绪就等」语义：虚拟显示保着，
            // 每 2 s 重试。
            if transportChoice == .quic {
                var handle: QUICTransport.Handle?
                var waitedForNetwork = false
                while handle == nil {
                    do {
                        handle = try await prepareQUICListenerAsync(port: port, bindSpec: bindSpec,
                                                                    txtRecord: advertiseTXT)
                    } catch {
                        guard isTransientBindError(error) else { throw error }
                        if !waitedForNetwork {
                            log("network: QUIC 监听未就绪（\(error.localizedDescription)）；保留虚拟显示，每 2 s 重试")
                            controlServer?.send(.displayOnly)
                            waitedForNetwork = true
                        }
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                    }
                }
                let quicHandle = handle!
                if waitedForNetwork { log("network: network is available again; starting to listen (QUIC)") }
                log("listening (QUIC) on \(bindSpec):\(port) (\(seconds > 0 ? "\(Int(seconds))s total" : "forever")), auth=\(authSecret == nil ? "OFF" : "psk"); waiting for client")
                controlServer?.send(.listening(label: "QUIC \(bindSpec)", port: Int(port), bindKind: "explicit"))
                let deadline: UInt64? = seconds > 0
                    ? DispatchTime.now().uptimeNanoseconds + UInt64(seconds * 1_000_000_000)
                    : nil
                while true {
                    while let pending = ctx.pendingDisplay {
                        ctx.pendingDisplay = nil
                        await displayWorker.applyNow(pending)
                    }
                    if let d = deadline, DispatchTime.now().uptimeNanoseconds >= d { break }
                    let remaining: Double = deadline.map {
                        Double($0 - DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
                    } ?? 3600
                    guard let qconn = try await waitQUICConnectionAsync(quicHandle, timeoutSeconds: min(1, remaining)) else {
                        continue
                    }
                    _ = await CLI.serveAcceptedSession(
                        on: qconn, ctx: ctx, control: controlServer,
                        authSecret: authSecret, args: args,
                        width: width, height: height, codec: codec,
                        dumpPath: dump, deadline: deadline, slot: sessionSlot,
                        transportLabel: "QUIC")
                    if let d = deadline, DispatchTime.now().uptimeNanoseconds >= d { break }
                }
                quicHandle.close()
                controlServer?.stop()
                exit(0)
            }
            // auto 模式先完成 QUIC 监听就绪，再对外开放 TCP 监听与接受连接，
            // 彻底消除重启窗口内「TCP 先活、QUIC 还在生成证书/绑端口」导致的
            // 客户端 auto 静默降级 TCP 竞态。
            var autoQUICHandle: QUICTransport.Handle?
            var waitedForNetwork = false
            if transportChoice == .auto {
                if quicTransportAvailable {
                    while autoQUICHandle == nil {
                        do {
                            autoQUICHandle = try await prepareQUICListenerAsync(
                                port: port, bindSpec: bindSpec, txtRecord: advertiseTXT)
                        } catch {
                            guard isTransientBindError(error) else {
                                log("transport: QUIC 监听失败（\(error)）；auto 模式继续只提供 TCP")
                                break
                            }
                            if !waitedForNetwork {
                                log("network: QUIC 监听未就绪（\(error.localizedDescription)）；保留虚拟显示，每 2 s 重试")
                                controlServer?.send(.displayOnly)
                                waitedForNetwork = true
                            }
                            try? await Task.sleep(nanoseconds: 2_000_000_000)
                        }
                    }
                } else {
                    log("transport: QUIC 不可用（需要 macOS 26+）；auto 模式只提供 TCP")
                }
            }
            // The virtual display is already on screen at this point, and it is
            // owned by this process. Exiting because the port cannot be bound
            // (no Thunderbolt bridge on a headless Mac reached through UU/ARD,
            // or the previous helper still holding the port) destroyed that
            // display every few seconds: the supervisor restarted us, we made a
            // new display, failed to bind and died again. On a remote console
            // that reads as the desktop flipping between two resolutions.
            // Keep the display and wait for a usable network instead.
            var listener: TCPListener
            while true {
                do {
                    listener = try TCPListener(port: port, bind: bindSpec)
                    if waitedForNetwork { log("network: network is available again; starting to listen") }
                    break
                } catch {
                    guard isTransientBindError(error) else {
                        autoQUICHandle?.close()
                        throw error
                    }
                    if !waitedForNetwork {
                        let reason = (error as? POSIXError)?.code == .EADDRINUSE
                            ? "port \(port) is still in use"
                            : error.localizedDescription
                        log("network: \(reason); keeping the virtual display up and retrying every 2 s")
                        log("network: waiting for a usable network (virtual display stays up)")
                        // T6b: display-only — the display is up, but there is
                        // nowhere to serve it yet.
                        controlServer?.send(.displayOnly)
                        waitedForNetwork = true
                    }
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                }
            }
            let deadline: UInt64? = seconds > 0
                ? DispatchTime.now().uptimeNanoseconds + UInt64(seconds * 1_000_000_000)
                : nil
            log("listening on \(listener.label):\(port) (\(seconds > 0 ? "\(Int(seconds))s total" : "forever")), auth=\(authSecret == nil ? "OFF" : "psk"); waiting for client")
            // T6b: same label/kind the line above prints.
            controlServer?.send(.listening(label: listener.label, port: Int(port),
                                           bindKind: CLI.bindKindName(listener.bindKind)))
            if listener.bindKind == .wiredLAN {
                // A bridge keeps the stream inside a two-machine subnet; a wired
                // LAN bind exposes the port to the segment and usually caps the
                // link at 1GbE, which full-motion ProRes outgrows (ADR-0003).
                let baud = listener.bindBaudBps.map { " at \(String(format: "%.1f", Double($0) / 1_000_000_000)) Gbps" } ?? ""
                log("bind: wired LAN fallback\(baud); the 8-char password's threat model assumed a physically-reachable bridge — on a LAN prefer the panel's 256-bit static key")
                if codec == .prores422 {
                    log("bind: ProRes 422 full motion can exceed 1GbE; consider --codec hevc and a lower resolution (README: 局域网/Wi-Fi 限制)")
                }
                if codec == .hybrid444 {
                    // T9: lossless tiles ride the same TCP link; bandwidth now
                    // tracks the dirty area instead of the frame rate, but the
                    // mode itself is still pending dual-machine validation.
                    log("bind: hybrid444 (dirty-rect LZ4 + HEVC LL) selected; dual-machine validation pending, --codec hevc/prores stays the fallback (docs/reports/2026-12-07-m3-spikes.md)")
                }
            }
            // T10：--transport auto = QUIC（已前置就绪）+ TCP 并存。两个监听竞争
            // 同一个 SessionSlot：同一时刻仍只有一条活动会话（共用一块虚拟显示），
            // 后到者等当前会话结束。
            var quicAcceptTask: Task<Void, Never>?
            if let qHandle = autoQUICHandle {
                let bindKindName = CLI.bindKindName(listener.bindKind)
                log("transport: QUIC 已就绪（macOS 26+），auto 模式与 TCP 并存（bind kind \(bindKindName)）；--transport tcp 保持原行为")
                quicAcceptTask = Task { [ctx, controlServer, authSecret, args, width, height, codec, dump,
                                         deadline, sessionSlot] in
                    defer { qHandle.close() }
                    while !Task.isCancelled {
                        if let d = deadline, DispatchTime.now().uptimeNanoseconds >= d { break }
                        let qconn: QUICTransport?
                        do {
                            qconn = try await CLI.waitQUICConnectionAsync(qHandle, timeoutSeconds: 1)
                        } catch {
                            log("transport: QUIC accept failed (\(error)); continuing on TCP")
                            break
                        }
                        if let qconn {
                            _ = await CLI.serveAcceptedSession(
                                on: qconn, ctx: ctx, control: controlServer,
                                authSecret: authSecret, args: args,
                                width: width, height: height, codec: codec,
                                dumpPath: dump, deadline: deadline, slot: sessionSlot,
                                transportLabel: "QUIC, auto")
                        }
                    }
                }
            }
            while true {
                // T6b: an updateDisplay that arrived mid-session applies here,
                // once the wire is idle again — the same place a helper
                // restart (the pre-T6 way to change resolution) would have
                // rebuilt the display. Through the shared gate, so this can
                // never race a command that lands while the rebuild runs.
                while let pending = ctx.pendingDisplay {
                    ctx.pendingDisplay = nil
                    await displayWorker.applyNow(pending)
                }
                if let d = deadline, DispatchTime.now().uptimeNanoseconds >= d { break }
                // With a deadline, accept waits in poll-bounded slices so this
                // loop can actually reach the deadline; without one (seconds=0)
                // it parks in accept(2) forever by design.
                let conn: TCPConnection
                if let deadline {
                    let remaining = Double(deadline - DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
                    guard let c = try await acceptAsync(listener, timeoutSeconds: remaining) else { continue }
                    conn = c
                } else {
                    conn = try await acceptAsync(listener)
                }
                _ = await CLI.serveAcceptedSession(
                    on: conn, ctx: ctx, control: controlServer,
                    authSecret: authSecret, args: args,
                    width: width, height: height, codec: codec,
                    dumpPath: dump, deadline: deadline, slot: sessionSlot)
                if let d = deadline, DispatchTime.now().uptimeNanoseconds >= d { break }
            }
            quicAcceptTask?.cancel()
            autoQUICHandle?.close()
            listener.close()
            // T6b: a bounded run removes its socket file; an unexpected exit
            // (SIGTERM, crash) leaves it, and start()'s removeStaleSocket
            // clears that on the next launch.
            controlServer?.stop()
            exit(0)
        } catch {
            log("server error: \(error)")
            exit(1)
        }
    }
}
