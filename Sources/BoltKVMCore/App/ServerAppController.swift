import AppKit
import ApplicationServices
import Foundation
import ServiceManagement

/// Server role: no window, a menu bar item, and a supervised child process.
///
/// The capture/encode loop runs as the `boltkvm server` CLI bundled inside the
/// app, not in-process. Creating a CGVirtualDisplay from a GUI process turned out
/// to be unreliable (measured 2026-10-22: the same code succeeds from the CLI but
/// inside the app it was refused, or came up LoDPI at 3008x1692 instead of
/// 6016x3384). vdscreen hits the same wall and solves it the same way: a helper
/// owns the display, the app only supervises.
///
/// TCC follows the responsible process, so the Screen Recording grant on
/// BoltKVM.app covers the child.
final class ServerAppController: NSObject, NSMenuDelegate {
    private var statusItem: NSStatusItem?
    private var startStopItem: NSMenuItem?
    private var stateItem: NSMenuItem?
    private var detailItem: NSMenuItem?
    private var permissionItem: NSMenuItem?
    private var accessibilityItem: NSMenuItem?
    private var resolutionMenu: NSMenu?
    private var qualityMenu: NSMenu?
    private var loginItem: NSMenuItem?

    private var process: Process?
    private var pipe: Pipe?
    private var logHandle: FileHandle?
    private var wanted = false
    private var restartWork: DispatchWorkItem?
    /// Pids we terminated on purpose; their exit callbacks must not trigger a
    /// restart or clear the state of the process that replaced them.
    private var expectedExits: Set<Int32> = []
    private var lastStats = ""
    /// Control-plane client over the helper's UDS socket (T6). The helper only
    /// listens once T1/T5 wire `--control-socket` into CLI.runServer; until then
    /// the client retries quietly and the app keeps working off `ingest`.
    private var controlClient: HelperControlClient?

    private var settingsController: ServerSettingsController?
    private(set) var statusText = ""
    private(set) var clientConnected = false
    var wantedState: Bool { wanted }
    var needsScreenRecording: Bool { !CGPreflightScreenCaptureAccess() }
    var needsAccessibility: Bool { !AXIsProcessTrusted() }

    private var running: Bool { process?.isRunning == true }

    // MARK: - Lifecycle

    func startAutomatically() {
        installStatusItem()
        log("app: server role starting (screen recording: \(CGPreflightScreenCaptureAccess()), accessibility: \(AXIsProcessTrusted()))")
        let canCapture = CGPreflightScreenCaptureAccess()
        // Injection needs Accessibility; capture needs Screen Recording. They are
        // separate TCC items and the app owns both now that it is the process the
        // user launched (the helper inherits them as responsible-process child).
        // Both menu entries stay visible even after one grant: the user must be
        // able to see and repair either permission independently (and a
        // checkmark shows the current state).
        let canInject = AXIsProcessTrusted()
        updatePermissionItems()
        guard canCapture else {
            // A server has no window, so the permission lives in the menu bar
            // instead of a modal dialog that would block launch.
            setState(L.t("server.status.needsPermission"), detail: L.t("server.permission.hint"))
            return
        }
        if !canInject {
            setState(L.t("server.status.needsAccessibility"), detail: L.t("server.accessibility.hint"))
        }
        _ = PSK.ensureKey(args: [])
        start()
    }

    func shutdown() {
        wanted = false
        restartWork?.cancel()
        stopProcess()
        if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
        statusItem = nil
    }

    func start() {
        guard !wanted else { return }
        guard process?.isRunning != true else {
            // A helper is already up (its exit has not been reaped yet); mark the
            // service wanted instead of starting a second one that would lose
            // the flock and exit with status 9.
            wanted = true
            return
        }
        wanted = true
        updatePermissionItems()
        reapOrphanHelpers()
        launch()
    }

    /// A helper outlives the app that spawned it if the app is killed outright
    /// (SIGKILL, crash). Left alone it keeps the port bound and the virtual
    /// display alive, so a fresh app would fail to bind. Reap them before launch.
    private func reapOrphanHelpers() {
        guard let id = Bundle.main.bundleIdentifier else { return }
        let mine = ProcessInfo.processInfo.processIdentifier
        let current = process?.processIdentifier
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: id)
        where app.processIdentifier != mine && app.processIdentifier != current
            && app.executableURL?.lastPathComponent == "boltkvm-server" {
            log("app: terminating orphan helper pid \(app.processIdentifier)")
            app.terminate()
        }
    }

    func stop() {
        wanted = false
        restartWork?.cancel()
        stopProcess()
        setState(L.t("server.status.stopped"))
    }

    // MARK: - Menu

    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.image = NSImage(systemSymbolName: "display", accessibilityDescription: "BoltKVM")
            button.image?.isTemplate = true
            button.toolTip = L.t("server.tooltip")
        }
        let menu = NSMenu()

        stateItem = NSMenuItem(title: L.t("server.status.stopped"), action: nil, keyEquivalent: "")
        stateItem?.isEnabled = false
        menu.addItem(stateItem!)
        detailItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        detailItem?.isEnabled = false
        menu.addItem(detailItem!)
        menu.addItem(.separator())

        let permission = NSMenuItem(title: L.t("server.menu.permission"), action: #selector(openPermissions), keyEquivalent: "")
        permission.target = self
        permission.isHidden = false
        menu.addItem(permission)
        permissionItem = permission

        let access = NSMenuItem(title: L.t("server.menu.accessibility"), action: #selector(openAccessibility), keyEquivalent: "")
        access.target = self
        access.isHidden = false
        menu.addItem(access)
        accessibilityItem = access

        let resetItem = NSMenuItem(title: L.t("server.menu.resetPermissions"), action: #selector(resetPermissions), keyEquivalent: "")
        resetItem.target = self
        menu.addItem(resetItem)

        let settings = NSMenuItem(title: L.t("server.menu.settings"), action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)

        let toggle = NSMenuItem(title: L.t("server.menu.start"), action: #selector(toggleService), keyEquivalent: "")
        toggle.target = self
        menu.addItem(toggle)
        startStopItem = toggle

        let resolutionItem = NSMenuItem(title: L.t("server.menu.resolution"), action: nil, keyEquivalent: "")
        resolutionItem.submenu = buildResolutionMenu()
        menu.addItem(resolutionItem)
        resolutionMenu = resolutionItem.submenu

        let qualityItem = NSMenuItem(title: L.t("server.menu.quality"), action: nil, keyEquivalent: "")
        qualityItem.submenu = buildQualityMenu()
        menu.addItem(qualityItem)
        qualityMenu = qualityItem.submenu

        let login = NSMenuItem(title: L.t("server.menu.login"), action: #selector(toggleLoginItem), keyEquivalent: "")
        login.target = self
        menu.addItem(login)
        loginItem = login
        updateLoginItem()

        let logItem = NSMenuItem(title: L.t("server.menu.log"), action: #selector(openLog), keyEquivalent: "")
        logItem.target = self
        menu.addItem(logItem)
        menu.addItem(.separator())

        let quit = NSMenuItem(title: L.t("server.menu.quit"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)

        menu.delegate = self
        item.menu = menu
        statusItem = item
        updateMenu()
    }

    /// TCC remembers the code requirement that was granted. If the app was
    /// re-signed with another identity (or an old ad-hoc entry survived), the
    /// switches in System Settings can look ON while preflight still returns
    /// false. Keep both permissions visible with a state checkmark, and offer a
    /// reset that clears only this bundle's two entries before re-requesting.
    private func updatePermissionItems() {
        permissionItem?.isHidden = false
        accessibilityItem?.isHidden = false
        permissionItem?.state = CGPreflightScreenCaptureAccess() ? .on : .off
        accessibilityItem?.state = AXIsProcessTrusted() ? .on : .off
    }

    func menuWillOpen(_ menu: NSMenu) {
        updatePermissionItems()
    }

    private func updateMenu() {
        startStopItem?.title = wanted ? L.t("server.menu.stop") : L.t("server.menu.start")
        if let button = statusItem?.button {
            button.appearsDisabled = !running
        }
    }

    private func setState(_ text: String, detail: String = "") {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.stateItem?.title = text
            if !detail.isEmpty { self.detailItem?.title = detail }
            self.statusText = text
            self.clientConnected = text == L.t("server.status.connected")
            self.updateMenu()
            self.settingsController?.updateStatus(text, connected: self.clientConnected,
                                                  needsPermission: self.needsScreenRecording)
        }
    }

    /// Shows the 被控端 panel; creates it on first use.
    func showSettings() {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.showSettings() }
            return
        }
        if settingsController == nil {
            settingsController = ServerSettingsController(server: self)
        }
        settingsController?.reload()
        settingsController?.showWindow(nil)
        settingsController?.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Resolution / quality / port are baked into the helper's argv, so a change
    /// means restarting it. Not running means nothing to do.
    func restartForSettings() {
        guard wanted else { return }
        stop()
        start()
    }

    // MARK: - Actions

    @objc private func openSettings() { showSettings() }

    @objc private func toggleService() {
        wanted ? stop() : start()
    }

    private func buildResolutionMenu() -> NSMenu {
        let menu = NSMenu(title: L.t("server.menu.resolution"))
        let current = Prefs.serverDisplaySize
        var entries = Prefs.displayOptions
        if let size = DisplaySize.parse(current),
           !entries.contains(where: { $0.0 == size.width && $0.1 == size.height }) {
            entries.append((size.width, size.height))
        }
        for (w, h) in entries {
            let value = "\(w)x\(h)"
            let item = NSMenuItem(title: Prefs.displayTitle(value),
                                  action: #selector(pickResolution(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = value
            item.state = current == value ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let custom = NSMenuItem(title: L.t("server.menu.resolution.custom"), action: #selector(customResolution), keyEquivalent: "")
        custom.target = self
        menu.addItem(custom)
        return menu
    }

    private func buildQualityMenu() -> NSMenu {
        let menu = NSMenu(title: L.t("server.menu.quality"))
        for (key, title) in [("standard", L.t("server.menu.quality.standard")),
                             ("pixel", L.t("server.menu.quality.pixel"))] {
            let item = NSMenuItem(title: title, action: #selector(pickQuality(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = key
            item.state = Prefs.serverQuality == key ? .on : .off
            menu.addItem(item)
        }
        return menu
    }

    @objc private func pickResolution(_ sender: NSMenuItem) {
        guard let size = sender.representedObject as? String else { return }
        guard size != Prefs.serverDisplaySize else { return }
        Prefs.serverDisplaySize = size
        refreshMenus()
        applyDisplayHotUpdateOrRestart()
    }

    @objc private func pickQuality(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String, key != Prefs.serverQuality else { return }
        Prefs.serverQuality = key
        syncSessionProfileAfterQualityChange(key)
        refreshMenus()
        applyDisplayHotUpdateOrRestart()
    }

    /// 档位面板 reload 以 serverSessionProfile 优先显示；质量菜单直改
    /// standard/pixel 后必须同步重算，否则面板显示的档位与真实配置脱节。
    /// 映射不进三档（gpu-raw 等高级 codec）就清除显式档位，让面板回退到
    /// 推断，而不是把高级模式悄悄包装成某个档位。
    private func syncSessionProfileAfterQualityChange(_ quality: String) {
        if let profile = SessionProfileResolver.profileAfterQualityChange(
            codec: Prefs.serverCodec, quality: quality) {
            Prefs.serverSessionProfile = profile
        } else {
            Prefs.serverSessionProfile = nil
        }
    }

    @objc private func customResolution() {
        let alert = NSAlert()
        alert.messageText = L.t("server.resolution.custom.title")
        alert.informativeText = L.t("server.resolution.custom.detail")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        field.stringValue = Prefs.serverDisplaySize
        alert.accessoryView = field
        alert.addButton(withTitle: L.t("common.ok"))
        alert.addButton(withTitle: L.t("common.cancel"))
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let text = field.stringValue.trimmingCharacters(in: .whitespaces)
        guard let size = DisplaySize.parse(text) else {
            let bad = NSAlert()
            bad.messageText = L.t("server.resolution.custom.invalid")
            bad.addButton(withTitle: L.t("common.ok"))
            bad.runModal()
            return
        }
        Prefs.rememberDisplaySize((size.width, size.height))
        Prefs.serverDisplaySize = "\(size.width)x\(size.height)"
        refreshMenus()
        applyDisplayHotUpdateOrRestart()
    }

    private func refreshMenus() {
        resolutionMenu?.removeAllItems()
        let rebuilt = buildResolutionMenu()
        while let item = rebuilt.items.first {
            rebuilt.removeItem(item)
            resolutionMenu?.addItem(item)
        }
        qualityMenu?.removeAllItems()
        let rebuiltQuality = buildQualityMenu()
        while let item = rebuiltQuality.items.first {
            rebuiltQuality.removeItem(item)
            qualityMenu?.addItem(item)
        }
    }

    /// Resolution and quality only take effect in the child process, so a change
    /// means: stop the old helper, start a new one.
    private func restartHelper() {
        guard wanted else { return }
        log("app: restarting helper for new display settings")
        stopProcess()
        // stopProcess() only returns after the helper is gone, and the helper
        // releases the virtual display in its SIGTERM handler, so the new one
        // can start immediately. The old 2 s sleep made a resolution change
        // feel like a freeze on the client.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.wanted else { return }
            self.launch()
        }
    }

    @objc private func openPermissions() {
        _ = CGRequestScreenCaptureAccess()
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!
        NSWorkspace.shared.open(url)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.updatePermissionItems()
        }
    }

    @objc private func openAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        NSWorkspace.shared.open(url)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.updatePermissionItems()
        }
    }

    /// Clear only this app's Screen Recording and Accessibility entries. This is
    /// the same operation as:
    ///   tccutil reset ScreenCapture io.github.boltkvm
    ///   tccutil reset Accessibility io.github.boltkvm
    /// It is intentionally behind a confirmation: it throws away valid grants.
    @objc private func resetPermissions() {
        let alert = NSAlert()
        alert.messageText = L.t("server.reset.title")
        alert.informativeText = L.t("server.reset.message")
        alert.addButton(withTitle: L.t("server.reset.confirm"))
        alert.addButton(withTitle: L.t("common.cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let bundleID = Bundle.main.bundleIdentifier ?? "io.github.boltkvm"
        for service in ["ScreenCapture", "Accessibility"] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
            process.arguments = ["reset", service, bundleID]
            do {
                try process.run()
                process.waitUntilExit()
            } catch {
                log("permission reset: tccutil \(service) failed: \(error.localizedDescription)")
            }
        }
        updatePermissionItems()
        _ = CGRequestScreenCaptureAccess()
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!
        NSWorkspace.shared.open(url)
        log("permission reset: cleared ScreenCapture and Accessibility; grant both again, then restart")
    }

    @objc private func toggleLoginItem() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            log("login item: \(error)")
            let alert = NSAlert()
            alert.messageText = L.t("server.login.failed.title")
            alert.informativeText = L.f("server.login.failed.detail", error.localizedDescription)
            alert.runModal()
        }
        updateLoginItem()
    }

    private func updateLoginItem() {
        loginItem?.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    @objc private func openLog() {
        NSWorkspace.shared.open(URL(fileURLWithPath: AppLog.path))
    }

    // MARK: - Child process

    private var helperPath: String {
        Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/boltkvm-server").path
    }

    /// Logical size of the virtual display, e.g. (3008, 1692).
    private var displaySize: (Int, Int) {
        let parts = Prefs.serverDisplaySize.lowercased().split(separator: "x")
        if parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]), w > 0, h > 0 {
            return (w, h)
        }
        return (3008, 1692)
    }

/// Encode size. "standard" keeps the stream at most 3840 wide to stay light;
    /// "pixel" matches the virtual display's real pixels so nothing is resampled.
    private var streamSize: (Int, Int) {
        let (w, h) = displaySize
        guard Prefs.serverQuality == "pixel" else {
            guard w > 3840 else { return (w, h) }
            let scale = 3840.0 / Double(w)
            return (3840, Int((Double(h) * scale).rounded()))
        }
        // Even on a fast link there is a ceiling: a 2x stream of an 8K-wide desktop
        // would be absurd, so cap the encoded width at 8192 and keep the aspect.
        guard w * 2 <= 8192 else {
            let scale = 8192.0 / Double(w * 2)
            return (8192, Int((Double(h * 2) * scale).rounded()))
        }
        return (w * 2, h * 2)
    }

    /// helper 的 argv。静态纯函数显式收参（T3）：测试不用实例化 AppKit
    /// 控制器、也不用动 UserDefaults；实例属性只做 Prefs → 参数的搬运。
    static func helperArguments(streamWidth: Int, streamHeight: Int, port: Int,
                                codec: String, audio: Bool, clipboard: Bool,
                                clipboardMaxMB: Int, clipboardMaxGB: Int,
                                displaySize: String) -> [String] {
        var args = ["server",
                    "--width", String(streamWidth),
                    "--height", String(streamHeight),
                    "--port", String(port),
                    "--virtual-display", "builtin",
                    "--virtual-display-size", displaySize]
        // Codec pass-through is unconditional (0.30.1 补充修复): the old
        // "omit when equal to the CLI default" optimization silently ignored
        // a stored codec whenever the helper default moved (0.30.1 switched
        // it to auto-hybrid-prores — a stored "prores" then ran auto-hybrid
        // with no way to notice). Explicit argv beats default inference;
        // single-user deploys upgrade both ends together, so the old
        // pre-hybrid argv-compat concern is obsolete.
        args += ["--codec", codec]
        if audio { args += ["--audio"] }
        if !clipboard { args += ["--no-clipboard"] }
        if clipboardMaxMB != 512 {
            args += ["--clipboard-max-mb", String(clipboardMaxMB)]
        }
        if clipboardMaxGB != 0 {
            args += ["--clipboard-max-gb", String(clipboardMaxGB)]
        }
        // T6: hand the helper its control-socket path. The CLI's argument
        // parsing (argValue/argInt) looks up known flags by name and ignores
        // everything else, so today's helper accepts the flag inertly — the
        // listener itself lands with T1/T5 in CLI.runServer. Passing it now
        // makes the app side turn-on-plug: no further argv change needed then.
        args += ["--control-socket", HelperSocketPath.defaultPath]
        // T3：GUI Bonjour 闭环。--advertise 让 GUI 启动的被控端对外广播
        // _boltkvm._udp，与 HostListController 的 BonjourBrowser 形成双端闭环；
        // 但广播（TXT 记录）挂在 QUIC 监听上，TCP-only（默认）起不了 QUIC
        // 端点、广播是空话——所以同步带 --transport auto（T10 语义：TCP
        // 主监听行为逐字节不变 + macOS 26+ 上 QUIC 共存监听，广播有了挂点，
        // 客户端也从此能走 QUIC）。非 26 系统上 auto 自动只提供 TCP，
        // 广播回退到「手动填 IP」的旧行为，无回归。
        args += ["--advertise", "--transport", "auto"]
        return args
    }

    private var serverArguments: [String] {
        let stream = streamSize
        return Self.helperArguments(streamWidth: stream.0, streamHeight: stream.1,
                                    port: Prefs.serverPort, codec: Prefs.serverCodec,
                                    audio: Prefs.serverAudio, clipboard: Prefs.serverClipboard,
                                    clipboardMaxMB: Prefs.serverClipboardMaxMB,
                                    clipboardMaxGB: Prefs.serverClipboardMaxGB,
                                    displaySize: Prefs.serverDisplaySize)
    }

    private func launch() {
        guard FileManager.default.isExecutableFile(atPath: helperPath) else {
            setState(L.t("server.helper.missing"), detail: helperPath)
            log("app: helper missing at \(helperPath); rebuild with Packaging/build-app.sh")
            return
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: helperPath)
        proc.arguments = serverArguments

        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        // Held open for the app's lifetime and never written: EOF tells the
        // helper we are gone, so it exits and releases the display.
        proc.standardInput = Pipe()
        var env = ProcessInfo.processInfo.environment
        env["BOLTKVM_EXIT_ON_STDIN_EOF"] = "1"
        proc.environment = env
        // Keep the child's output in the app log as well as parsing it: the menu
        // bar only has room for one line.
        if logHandle == nil {
            // O_APPEND, not createFile: truncating here wiped the app's own
            // startup lines, and its stderr FILE keeps its old offset.
            // 0600: this file also receives the helper's own log lines, which
            // have contained key material (a generated password) in the past.
            let fd = open(AppLog.path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
            if fd >= 0 {
                _ = fchmod(fd, 0o600)  // fix an existing file created 0644
                logHandle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            }
        }
        let handle = pipe.fileHandleForReading
        handle.readabilityHandler = { [weak self] h in
            let data = h.availableData
            guard !data.isEmpty else { return }
            self?.logHandle?.write(data)
            guard let text = String(data: data, encoding: .utf8) else { return }
            for line in text.split(separator: "\n") { self?.ingest(String(line)) }
        }
        proc.terminationHandler = { [weak self] p in
            let pid = p.processIdentifier
            let status = p.terminationStatus
            DispatchQueue.main.async { self?.handleExit(status: status, pid: pid) }
        }

        do {
            try proc.run()
        } catch {
            setState(L.t("server.helper.failed"), detail: error.localizedDescription)
            log("app: helper launch failed: \(error)")
            return
        }
        process = proc
        self.pipe = pipe
        startControlClient()
        setState(L.t("server.status.starting"), detail: L.f("server.status.port", Prefs.serverPort))
    }

    /// One client for the whole controller lifetime: the socket path is fixed,
    /// and the client's own reconnect loop covers helper restarts, crashes and
    /// supervisor relaunches without any bookkeeping here. Not started while a
    /// previous instance is still reconnecting — that instance is already
    /// pointed at the right path.
    private func startControlClient() {
        guard controlClient == nil else { return }
        let client = HelperControlClient(path: HelperSocketPath.defaultPath)
        client.onEvent = { [weak self] event in
            self?.handleHelperEvent(event)
        }
        client.onConnectionChange = { connected in
            // Silent while the helper ignores --control-socket (pre-T1/T5):
            // only transitions are logged, so there is no per-second noise.
            log("app: helper control socket \(connected ? "connected" : "disconnected")")
        }
        client.start()
        controlClient = client
    }

    private func stopProcess() {
        // Graceful first: ask a connected helper to exit itself, then tear the
        // client down. SIGTERM below stays the enforcement path (and the only
        // effective one until the helper listens on the socket).
        if let client = controlClient, client.isConnected {
            client.send(.shutdown)
        }
        controlClient?.stop()
        controlClient = nil
        pipe?.fileHandleForReading.readabilityHandler = nil
        pipe = nil
        guard let proc = process else { return }
        process = nil
        guard proc.isRunning else { return }
        // Restarting settings is stop() → start(): if the old helper still holds
        // the SingleInstance lock when the new one starts, the new one exits 9
        // and the service looks "blocked". Wait for it to go away first.
        expectedExits.insert(proc.processIdentifier)
        proc.terminate()
        let deadline = Date().addingTimeInterval(2)
        while proc.isRunning && Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        if proc.isRunning {
            log("app: helper \(proc.processIdentifier) ignored SIGTERM; killing")
            kill(proc.processIdentifier, SIGKILL)
        }
    }

    private func handleExit(status: Int32, pid: Int32) {
        if expectedExits.remove(pid) != nil {
            log("app: helper \(pid) exited as requested")
            return
        }
        if let running = process, running.processIdentifier != pid {
            // The exit belongs to a helper we already replaced; clearing pipe or
            // scheduling a restart here would orphan the current one.
            log("app: ignoring exit of old helper \(pid) (current \(running.processIdentifier))")
            return
        }
        if status == 9 {
            // SingleInstance refused: an orphan helper from a previous app
            // instance still owns the server role. Reap it and try once more
            // rather than leaving the service permanently "blocked".
            process = nil
            log("app: helper refused to start: another server instance owns the lock")
            guard wanted else {
                setState(L.t("server.status.blocked"), detail: L.t("server.status.blocked.detail"))
                return
            }
            reapOrphanHelpers()
            setState(L.t("server.status.restarting"), detail: L.f("server.status.code", 9))
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.wanted else { return }
                self.launch()
            }
            restartWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
            return
        }
        pipe?.fileHandleForReading.readabilityHandler = nil
        pipe = nil
        process = nil
        updateMenu()
        guard wanted else { return }
        // The CLI relies on the supervisor loop; in the app role restarts are the
        // app's job. A small delay keeps a crash loop from spinning.
        setState(L.t("server.status.restarting"), detail: L.f("server.status.code", Int(status)))
        log("app: helper exited with \(status); restarting in 3s")
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.wanted else { return }
            self.launch()
        }
        restartWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    /// Typed control-plane events from the helper (T6). Each case mirrors one
    /// branch of `ingest`, so the menu state is identical whichever path
    /// delivered it; `ingest` stays as the fallback until the helper actually
    /// listens on the socket (T1/T5), and as the transport for stderr-only
    /// information after that.
    private func handleHelperEvent(_ event: HelperEvent) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            switch event {
            case .listening(let label, let port, _):
                self.setState(L.t("server.status.listening"),
                              detail: L.f("server.status.listeningAt", label, port))
                self.lastStats = ""
            case .displayOnly:
                self.setState(L.t("server.status.displayOnly"), detail: L.t("server.status.displayOnly.detail"))
            case .clientConnected:
                self.setState(L.t("server.status.connected"), detail: L.f("server.status.port", Prefs.serverPort))
            case .sessionEnded:
                self.setState(L.t("server.status.listening"),
                              detail: self.lastStats.isEmpty ? L.f("server.status.port", Prefs.serverPort) : self.lastStats)
            case .stats(let fps, _, _):
                // The .strings key takes (fps, port); mbps/encLatMs need new
                // copy and are deliberately not surfaced yet.
                let text = L.f("server.status.stats", Self.statNumber(fps), Prefs.serverPort)
                self.lastStats = text
                self.detailItem?.title = text
            case .virtualDisplay(let id, let logicalWidth, let logicalHeight,
                                 let backingWidth, let backingHeight, let hiDPI):
                // Same shape as the helper's "virtual display: ..." log line so
                // the menu text does not change with the transport.
                self.detailItem?.title = "id=\(id) logical=\(logicalWidth)x\(logicalHeight) "
                    + "backing=\(backingWidth)x\(backingHeight) hiDPI=\(hiDPI ? 1 : 0)"
            case .permissionWarning(let message):
                self.detailItem?.title = message
                log("app: helper permission warning: \(message)")
            }
        }
    }

    /// Formats fps like the stderr lines did: "60" stays "60", "59.94" stays
    /// "59.9"-style one-decimal output.
    private static func statNumber(_ value: Double) -> String {
        value == value.rounded() ? String(Int(value)) : String(format: "%.1f", value)
    }

    /// Resolution/quality changes prefer the `updateDisplay` command: once the
    /// helper listens on the control socket this resizes the virtual display
    /// without dropping the process. Every other case — no IPC yet, command
    /// not delivered, helper rejected it by closing — falls back to the
    /// restart path, which is the pre-T6 behavior and always works.
    private func applyDisplayHotUpdateOrRestart() {
        let (width, height) = displaySize
        if let client = controlClient, client.isConnected,
           client.send(.updateDisplay(width: width, height: height, quality: Prefs.serverQuality)) {
            log("app: display \(width)x\(height) quality \(Prefs.serverQuality) pushed over control socket")
            return
        }
        restartHelper()
    }

    /// T5 wiring point: audio/clipboard toggles do not need a helper restart —
    /// one command each. The settings panel currently calls
    /// `restartForSettings()` directly because a port/key change cannot be
    /// distinguished there; once the IPC path is live the panel can call this
    /// first and restart only when it returns false.
    @discardableResult
    func pushRuntimeSettings() -> Bool {
        guard let client = controlClient, client.isConnected else { return false }
        let audio = client.send(.updateAudio(enabled: Prefs.serverAudio))
        let clipboard = client.send(.updateClipboard(enabled: Prefs.serverClipboard))
        return audio && clipboard
    }

    /// The helper's "listening on <label>:<port> ..." line carries the interface
    /// and address it actually bound. Showing it in the menu is how the operator
    /// learns which IP to type on the controller — indispensable on a wired LAN,
    /// where the address is a DHCP-assigned one nobody memorized.
    func listeningDetail(for line: String) -> String {
        if let label = listenLabel(fromLine: line) {
            return L.f("server.status.listeningAt", label, Prefs.serverPort)
        }
        return L.f("server.status.port", Prefs.serverPort)
    }

    private func ingest(_ line: String) {
        guard !line.isEmpty else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // (remote actions are performed by the server process itself; no relay)
            if line.contains("listening on") {
                self.setState(L.t("server.status.listening"), detail: self.listeningDetail(for: line))
                self.lastStats = ""
            } else if line.contains("waiting for a usable network") {
                // The helper keeps the virtual display up when neither the
                // bridge nor a wired port has an address (remote console at
                // home, UU/ARD): say so instead of leaving the menu on
                // "starting" forever.
                self.setState(L.t("server.status.displayOnly"), detail: L.t("server.status.displayOnly.detail"))
            } else if line.contains("client connected") {
                self.setState(L.t("server.status.connected"), detail: L.f("server.status.port", Prefs.serverPort))
            } else if line.contains("session ended") {
                self.setState(L.t("server.status.listening"), detail: self.lastStats.isEmpty ? L.f("server.status.port", Prefs.serverPort) : self.lastStats)
            } else if let range = line.range(of: "fps=") {
                let fps = line[range.upperBound...].prefix { $0.isNumber || $0 == "." }
                if !fps.isEmpty {
                    self.lastStats = L.f("server.status.stats", String(fps), Prefs.serverPort)
                    self.detailItem?.title = L.f("server.status.stats", String(fps), Prefs.serverPort)
                }
            } else if line.contains("virtual display: id=") {
                self.detailItem?.title = line.replacingOccurrences(of: "virtual display: ", with: "")
            }
        }
    }
}

/// "listening on bridge0 10.0.0.2:7474 ..." → "bridge0 10.0.0.2";
/// "listening on en7 192.0.2.20 (wired LAN):7474 ..." → "en7 192.0.2.20 (wired LAN)".
/// Nil when the line is not a listening line or carries no parseable label.
/// Bind is IPv4-only (Protocol.swift), so the first colon always ends the label.
func listenLabel(fromLine line: String) -> String? {
    guard let r = line.range(of: "listening on ") else { return nil }
    let rest = line[r.upperBound...]
    guard let colon = rest.firstIndex(of: ":"), colon > rest.startIndex else { return nil }
    let label = rest[..<colon].trimmingCharacters(in: .whitespaces)
    return label.isEmpty ? nil : String(label)
}

public enum AppLog {
    public static var path: String {
        let dir = NSHomeDirectory() + "/Library/Logs"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir + "/BoltKVM.log"
    }

    public static func redirect() {
        // A bundled app has nowhere to print to; send stderr to a file the menu
        // can open, and keep it from growing without bound.
        let fm = FileManager.default
        if let size = (try? fm.attributesOfItem(atPath: path)[.size] as? Int) ?? nil, size > 5_000_000 {
            // Rotate instead of deleting: the log is the only cross-restart
            // record of what a hung app did before it was killed, and deleting
            // it at relaunch destroyed the evidence of the 2026-11-12 mini
            // hang. One generation is enough to diagnose the previous run.
            try? fm.removeItem(atPath: path + ".1")
            try? fm.moveItem(atPath: path, toPath: path + ".1")
        }
        freopen(path, "a", stderr)
        // stderr is block-buffered once it is a file, which made the app's own
        // lines show up minutes late (or only at exit) while the child's piped
        // output landed immediately.
        setvbuf(stderr, nil, _IONBF, 0)
    }
}
