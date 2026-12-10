import AppKit
import Metal
import Foundation

/// Client role window: the remote screen, and nothing else. Which machine, key,
/// input and audio all come from the connection list (that is where a "连接" is
/// configured); status lives in the toolbar's trailing edge.
final class ClientController: NSWindowController, NSWindowDelegate {
    private var renderer: Renderer?
    /// 60 s windowed report from the renderer, so a long GUI session leaves the
    /// same per-window fps/latency series the CLI client logs.
    private var reportTimer: Timer?
    var session: ClientSession?

    var videoView: NSView!
    /// Connection state, mirrored into the toolbar's trailing label.
    var stateText = L.t("client.state.idle")
    private var statsText = ""
    /// 当前会话实际生效的传输层（QUIC / TCP），在状态栏与全屏 HUD 显式可见。
    private var activeTransport: ClientSession.ActiveTransport?
    /// How much of 1:1 the picture gets, shown in the toolbar ("92%").
    private var scalePercent = 100
    /// Pixel size of the stream, kept so the percentage can be recomputed when
    /// the window resizes (full screen is how you get back to 100%).
    private var remotePixelSize = NSSize.zero
    /// Colour pipeline the stream is actually using, shown as "P3" when wide.
    private var streamColor = ColorMode.standard
    /// Height of the native titlebar + toolbar band, measured while windowed.
    /// Only the windowed layout still needs it: fullscreen shows no toolbar at
    /// all — the picture fills the screen and the HUD is an overlay.
    private var chromeHeight: CGFloat = 52

    static let tbMission = NSToolbarItem.Identifier("boltkvm.missionControl")
    static let tbDesktop = NSToolbarItem.Identifier("boltkvm.desktop")
    static let tbHotkeys = NSToolbarItem.Identifier("boltkvm.hotkeys")
    static let tbStatus = NSToolbarItem.Identifier("boltkvm.status")
    /// 快捷键说明面板的强引用（关窗后 isReleasedWhenClosed=false 仅隐藏，
    /// 重开复用同一窗口——不能用局部变量创建 NSWindow，见 showHotkeyHelp）。
    var hotkeysWindow: NSWindow?
    /// Live `fps · bitrate` label hosted in the toolbar's trailing edge.
    let toolbarStatusLabel = NSTextField(labelWithString: "")
    /// "桌面" becomes "还原窗口" after the remote moved its windows aside, so the
    /// second press does what the title says instead of toggling the remote back.
    var desktopToolbarItem: NSToolbarItem?
    var desktopHidden = false
    /// 全屏悬浮胶囊 HUD 及其顶部触发带。只在全屏安装（进入全屏时装、退出时
    /// 拆，见 `reconcileFullScreenChrome`），画面本身始终 100% 铺满。
    var hud: FullScreenHUDView?
    var hudPanel: NSPanel?
    var hudTrigger: FullScreenHUDTriggerStrip?
    /// 指针离开 HUD/触发带后的宽限计时：穿过触发带与 HUD 之间的小缝、在
    /// 按钮之间移动，都不应让 HUD 闪没。
    var hudHideWorkItem: DispatchWorkItem?
    /// 全屏期间的事件钩子。AppKit 重设 presentation options 的时机不经过
    /// 任何窗口回调（再激活、显示器重配、窗口成 key），这里逐个补跑断言；
    /// 仍是事件驱动（无轮询）：有事件才查，无事件零开销。
    var fullScreenObservers: [NSObjectProtocol] = []
    /// T7: 本地 mouseMoved 监视器，事件驱动的远端光标刷新（进/出画面、
    /// 进/出 HUD 的瞬间还原本地箭头或应用远端光标）。
    private var cursorMoveMonitor: Any?

    /// Set when the list window opens this controller: prefills the fields and
    /// connects right away.
    private let preset: SavedHost?
    /// Called after the window closes, so the app can go back to the list instead
    /// of quitting.
    var onClosed: (() -> Void)?

    init(preset: SavedHost? = nil) {
        self.preset = preset
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 760),
            // Full-size content is what keeps AppKit from *resizing* the
            // window whenever chrome appears or disappears. Without it the
            // window's content height churns on every transition, the Metal
            // drawable changes aspect, and the remote picture is rescaled.
            // Fullscreen shows no native toolbar at all — the HUD is a plain
            // subview — so this also guarantees the content rect is the whole
            // screen from the first frame.
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "\(L.t("client.window.title"))  ·  \(AppVersion.display)"
        window.isReleasedWhenClosed = false
        // Fullscreen puts the content under the titlebar. AppKit still draws a
        // 1 pt separator at the very top while the toolbar is hidden, and its
        // show/hide animation can leave that line flickering above the picture.
        // The window is all video, so there is nothing for a separator to
        // separate (A-4).
        window.titlebarSeparatorStyle = .none
        // Do NOT make the titlebar transparent with a black window background:
        // in light appearance the toolbar's label/icon color stays black, and a
        // transparent titlebar over black makes the whole toolbar (Mission
        // Control, Desktop, fullscreen) invisible. The separator is suppressed
        // by titlebarSeparatorStyle alone; keep the native titlebar material so
        // its controls remain legible.
        window.titlebarAppearsTransparent = false
        window.backgroundColor = .black
        window.minSize = NSSize(width: 720, height: 480)
        super.init(window: window)
        window.delegate = self
        build(in: window)
        window.center()
        if let preset {
            DispatchQueue.main.async { [weak self] in self?.connect(preset) }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    // MARK: - Layout

    private func build(in window: NSWindow) {
        videoView = NSView(frame: .zero)
        videoView.wantsLayer = true
        videoView.layer?.backgroundColor = NSColor.black.cgColor
        videoView.translatesAutoresizingMaskIntoConstraints = true

        let content = window.contentView!
        // The video is laid out by `layoutVideo()` rather than pinned to all
        // four edges: fullscreen always fills the whole content view, while the
        // windowed picture sits below the titlebar + toolbar band.
        content.wantsLayer = true
        content.layer?.backgroundColor = NSColor.black.cgColor
        content.addSubview(videoView)
        layoutVideo()

        do {
            guard let device = MTLCreateSystemDefaultDevice() else {
                throw NSError(domain: "boltkvm", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: L.t("client.no.metal")])
            }
            let renderer = try Renderer(device: device)
            self.renderer = renderer
            renderer.view.translatesAutoresizingMaskIntoConstraints = true
            renderer.view.frame = videoView.bounds
            renderer.view.autoresizingMask = [.width, .height]
            videoView.addSubview(renderer.view)
        } catch {
            stateText = L.f("client.renderer.failed", error.localizedDescription)
            refreshToolbarStatus()
        }

        session = renderer.map { ClientSession(renderer: $0) }
        session?.onState = { [weak self] state in
            guard let self else { return }
            self.stateText = state.text
            self.toolbarStatusLabel.textColor = state == .streaming ? .systemGreen : .secondaryLabelColor
            self.refreshToolbarStatus()
            // Closing the window is the disconnect (R4); there is no button.
            if state == .streaming, self.reportTimer == nil {
                self.reportTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
                    self?.renderer?.reportWindow()
                }
            } else if !(self.session?.isActive == true) {
                self.stopReportTimer(report: true)
            }
        }
        session?.onEnd = { [weak self] in
            guard let self else { return }
            self.stopReportTimer(report: true)
            self.activeTransport = nil
            self.desktopHidden = false
            self.updateDesktopButton()
            self.refreshToolbarStatus()
        }
        session?.onTransport = { [weak self] transport in
            guard let self else { return }
            self.activeTransport = transport
            self.refreshToolbarStatus()
        }
        session?.onFormat = { [weak self] width, height, color in
            guard let self else { return }
            self.streamColor = color
            self.refreshToolbarStatus()
            self.fitWindowToRemote(width: width, height: height)
            // 分辨率切换会改动画面矩形（窗口适配/letterbox），指针可能随之
            // 落到画面外；让远端光标立即按新几何重新判定。
            self.session?.cursorApplier.refresh()
        }
        session?.onStats = { [weak self] text in
            guard let self else { return }
            self.statsText = text
            self.refreshToolbarStatus()
        }
        // Server → client operational notices (e.g. input-injection permission
        // lost on the remote): put them where the user actually looks — the
        // status line — until the next state/stats refresh replaces them.
        session?.onNotice = { [weak self] text in
            guard let self else { return }
            self.stateText = text
            self.refreshToolbarStatus()
            log("server notice: \(text)")
        }
        // T7: 远端光标同步接线。provider 由本控制器回答「指针在不在远端画面
        // 里、有没有悬在 HUD 上」；mouseMoved 监视器保证进出画面的瞬间刷新。
        session?.cursorApplier.pointerContextProvider = { [weak self] in
            self?.cursorPointerContext() ?? .outside
        }
        cursorMoveMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        ) { [weak self] event in
            guard let self else { return event }
            if event.window === self.window || event.window === self.hudPanel {
                self.session?.cursorApplier.refresh()
                if self.hud?.isShown == true {
                    self.evaluateHUDVisibility()
                }
            }
            return event
        }
        toolbarStatusLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        toolbarStatusLabel.textColor = .secondaryLabelColor
        toolbarStatusLabel.alignment = .right
        installToolbar()
        // 跟踪区（HUD 顶部触发带）的 entered/exited 事件由窗口投递；这个开关
        // 保持打开，与旧轮询实现一致。
        window.acceptsMouseMovedEvents = true
        layoutVideo()
    }

    private func stopReportTimer(report: Bool) {
        guard reportTimer != nil else { return }
        reportTimer?.invalidate()
        reportTimer = nil
        if report { renderer?.report() }
    }

    // MARK: - Remote cursor (T7)

    /// T7: 指针上下文（主线程调用，provider 由 applier.refresh 触发）。
    ///
    /// - 会话不活跃或转发关闭：画面外（本地 UI 自己管理光标，远端光标不再
    ///   跟随本机指针，应用它只会是陈旧形态）。
    /// - 全屏 HUD 可见且指针命中其 frame：overHUD，还原本地箭头。判定来源
    ///   与 WindowInputCapture 的点击路由一致（`FullScreenHUDView.current`）。
    /// - 命中画面但落在 letterbox 黑边：也不算画面（与输入转发同规则）。
    private func cursorPointerContext() -> ClientCursorApplier.PointerContext {
        guard let window, let session, session.isActive, session.isForwardingInput,
              let videoView, let content = window.contentView else { return .outside }
        let mouse = window.mouseLocationOutsideOfEventStream
        let inContent = content.convert(mouse, from: nil)
        if let hud = FullScreenHUDView.current, hud.isShown {
            if let panel = hudPanel, hud.window === panel {
                let hudOnScreen = panel.convertToScreen(hud.convert(hud.bounds, to: nil))
                if hudOnScreen.contains(NSEvent.mouseLocation) {
                    return ClientCursorApplier.PointerContext(inVideo: false, overHUD: true)
                }
            } else if hud.window === window {
                let hudFrame = content.convert(hud.frame, from: hud.superview ?? content)
                if hudFrame.contains(inContent) {
                    return ClientCursorApplier.PointerContext(inVideo: false, overHUD: true)
                }
            }
        }
        let local = videoView.convert(inContent, from: content)
        guard videoView.bounds.contains(local) else { return .outside }
        let fit = ClientCursorApplier.fittedRect(in: videoView.bounds,
                                                 aspect: renderer?.imageAspect ?? 0)
        return ClientCursorApplier.PointerContext(inVideo: fit.contains(local), overHUD: false)
    }

    // MARK: - Toolbar

    /// Screen Sharing's layout: 控制 | App 调度中心 桌面 | 全屏.
    /// The toolbar belongs to the windowed mode only. Fullscreen never shows
    /// it (the HUD replaces it), which is also why the remote actions live
    /// here rather than in the connect bar: the HUD buttons reuse the same
    /// targets.
    private func installToolbar() {
        let toolbar = NSToolbar(identifier: "boltkvm.client")
        toolbar.delegate = self
        toolbar.displayMode = .iconAndLabel
        toolbar.allowsUserCustomization = false
        toolbar.autosavesConfiguration = false
        // 用户只要求动作按钮居中：标题和右侧状态保持原样。
        window?.toolbar = toolbar
        window?.toolbarStyle = .unified
        toolbar.centeredItemIdentifiers = [Self.tbMission, Self.tbDesktop]
    }

    /// A standard toolbar item, so AppKit draws the icon, label and pressed
    /// state itself. The old view-based stack was what stayed blank on the first
    /// fullscreen reveal.
    private func actionToolbarItem(_ identifier: NSToolbarItem.Identifier,
                                   title: String, symbol: String,
                                   tip: String, action: Selector) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = title
        item.paletteLabel = title
        item.image = toolbarImage(symbol)
        item.toolTip = tip
        item.target = self
        item.action = action
        return item
    }

    private func toolbarImage(_ name: String) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)
    }

    deinit {
        reportTimer?.invalidate()
        if let cursorMoveMonitor { NSEvent.removeMonitor(cursorMoveMonitor) }
        removeFullScreenObservers()
    }

    // MARK: - Actions

    /// Connect using the saved host. The window has no fields of its own: the
    /// list is where a connection is configured.
    private func connect(_ host: SavedHost) {
        guard let session, !session.isActive else { return }
        guard !host.host.trimmingCharacters(in: .whitespaces).isEmpty else {
            stateText = L.t("client.host.required")
            refreshToolbarStatus()
            return
        }
        Prefs.host = host.host
        Prefs.port = Int(host.port)
        let forwardInput = host.forwardInput ?? Prefs.forwardInput
        let playAudio = host.audio ?? Prefs.audio
        Prefs.forwardInput = forwardInput
        Prefs.audio = playAudio
        let explicitSecret = host.pskAccount
            .flatMap { HostSecrets.get(account: $0) }
        session.inputView = renderer?.view
        let color = (host.color ?? 0) == ColorMode.wide.rawValue ? ColorMode.wide : .standard
        if let width = host.width, let height = host.height, width > 0, height > 0 {
            session.requestedConfig = SessionConfig(width: width, height: height, quality: 1, color: color)
        } else {
            session.requestedConfig = nil
        }
        session.connect(host: host.host, port: host.port, secret: explicitSecret,
                        forwardInput: forwardInput, playAudio: playAudio,
                        shareClipboard: Prefs.clipboard,
                        transportChoice: host.transport.map { CLI.parseTransportChoice($0) })
    }

    /// Match the window to the remote picture, at 1:1 when that fits.
    ///
    /// The window is now full-size content (`styleMask` contains
    /// `.fullSizeContentView`), so its content height includes the titlebar +
    /// toolbar band. The *picture* height is therefore content height minus
    /// that band; the old calculation added the chrome through
    /// `frameRect(forContentRect:)`, which no longer grows the frame. Keeping
    /// the picture area at one stream pixel per physical pixel is what makes
    /// text sharp, and full screen on a matching display is still 100%.
    private func fitWindowToRemote(width: Int, height: Int) {
        guard width > 0, height > 0, let window else { return }
        remotePixelSize = NSSize(width: width, height: height)

        // A resolution change while fullscreen must not resize the window: the
        // renderer letterboxes the new aspect, and layoutVideo keeps the
        // picture filling the screen (the HUD floats above it).
        if window.styleMask.contains(.fullScreen) {
            layoutVideo()
            updateScalePercent()
            log("window: remote \(width)x\(height) px while fullscreen; drawable left unchanged")
            return
        }

        let screen = window.screen ?? NSScreen.main
        let scale = screen?.backingScaleFactor ?? 2
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let chrome = measuredChromeHeight(in: window)
        let ideal = NSSize(width: CGFloat(width) / scale, height: CGFloat(height) / scale)
        let maxWidth = visible.width
        let maxHeight = max(400, visible.height - chrome)
        var picture = ideal
        if ideal.width > maxWidth || ideal.height > maxHeight {
            let factor = min(maxWidth / ideal.width, maxHeight / ideal.height)
            picture = NSSize(width: (ideal.width * factor).rounded(.down),
                             height: (ideal.height * factor).rounded(.down))
        }
        // Keep the window's content aspect equal to picture + chrome; at the
        // fitted size that gives the picture the remote aspect exactly.
        window.contentAspectRatio = NSSize(width: picture.width, height: picture.height + chrome)
        let content = NSSize(width: picture.width, height: picture.height + chrome)
        let frameSize = window.frameRect(forContentRect: NSRect(origin: .zero, size: content)).size
        let origin = NSPoint(x: (visible.width - frameSize.width) / 2,
                             y: (visible.height - frameSize.height) / 2)
        let frame = NSRect(x: visible.minX + origin.x.rounded(.down),
                           y: visible.minY + origin.y.rounded(.down),
                           width: frameSize.width, height: frameSize.height)
        window.setFrame(frame, display: true)
        layoutVideo()
        let percent = Int(((picture.width * scale / CGFloat(width)) * 100).rounded())
        scalePercent = percent
        refreshToolbarStatus()
        log(String(format: "window: remote %dx%d px -> picture %.0fx%.0f pt (%d%% of 1:1, chrome %.0f, window %.0fx%.0f, screen %.0fx%.0f, origin %.0f,%.0f)",
                   width, height, picture.width, picture.height, percent, chrome,
                   frame.width, frame.height, visible.width, visible.height, frame.minX, frame.minY))
    }

    /// Native titlebar + toolbar band height in the current window. Measured
    /// rather than hard-coded: `.unified` vs `.unifiedCompact` and future macOS
    /// releases differ, and fullscreen must shift by exactly that band.
    func measuredChromeHeight(in window: NSWindow) -> CGFloat {
        let contentHeight = window.contentView?.bounds.height ?? window.frame.height
        let measured = max(0, contentHeight - window.contentLayoutRect.height)
        if measured > 0 { chromeHeight = measured }
        return measured > 0 ? measured : chromeHeight
    }

    /// 状态栏拼装纯函数（工具栏与全屏 HUD 共用）：显式包含当前生效传输层
    /// （QUIC / TCP），禁止 auto 静默降级无感知。
    static func formatStatusLine(stateText: String,
                                 transport: ClientSession.ActiveTransport?,
                                 statsText: String,
                                 isActive: Bool,
                                 scalePercent: Int,
                                 streamColor: ColorMode) -> String {
        var parts: [String] = []
        if !stateText.isEmpty { parts.append(stateText) }
        if isActive, let transport {
            parts.append(transport.rawValue)
        }
        if !statsText.isEmpty { parts.append(statsText) }
        if isActive, scalePercent < 100 {
            parts.append("\(scalePercent)%")
        }
        if isActive, streamColor == .wide {
            parts.append("P3")
        }
        return parts.joined(separator: " · ")
    }

    /// `已连接 · QUIC · 24 fps · 385 Mbps · 92%` lives in the toolbar's trailing edge
    /// while windowed and in the HUD's status label while fullscreen. The
    /// trailing percentage is the picture scale: 100% is 1:1 (sharp), lower
    /// means the window is smaller than the stream and the image is resampled.
    var statusLine: String {
        Self.formatStatusLine(
            stateText: stateText,
            transport: activeTransport,
            statsText: statsText,
            isActive: session?.isActive == true,
            scalePercent: scalePercent,
            streamColor: streamColor
        )
    }

    /// 菜单栏「远程」菜单的状态行（AppDelegate 在 menuNeedsUpdate 读取）。
    /// HUD 被系统菜单栏盖住时，这是同一份信息的可达路径。
    var currentStatusLine: String { statusLine }

    func refreshToolbarStatus() {
        let line = statusLine
        toolbarStatusLabel.stringValue = line
        hud?.setStatus(line)
    }

    // MARK: - Remote system shortcuts

    /// Mission Control (Spaces overview).
    @objc func showMissionControl() {
        // Mission Control is a mode, not an action: you have to be able to leave
        // it, and with forwarding off there is no Esc. Say so instead of
        // silently switching forwarding on for the rest of the session (that
        // also overrode a host configured with "no input").
        if session?.isForwardingInput != true {
            stateText = L.t("client.remote.needInput")
            refreshToolbarStatus()
            return
        }
        session?.sendCommand(.missionControl)
    }

    /// Show Desktop.
    @objc func showDesktop() {
        desktopHidden.toggle()
        updateDesktopButton()
        session?.sendCommand(desktopHidden ? .showDesktop : .hideDesktop)
    }

    /// 快捷键说明面板：远控会话里哪些键被翻译成远端动作、哪些保持本机。
    /// 非模态小窗，工具栏按钮与「远端」菜单共用。
    ///
    /// 实现注意（2026-12-03 崩溃复盘）：这里必须用 `NSTextField.label` 而
    /// 不能用 `NSTextView`——NSTextView 是文本输入上下文，按键会经过输入法
    /// 会话（用户是鼠鬚管/Rime），第三方输入法与宿主的交互曾把 BoltKVM 带
    /// 进 pool 排空时的过度释放（EXC_BAD_ACCESS，详见
    /// docs/reports/2026-12-02-space-switch-forwarding.md）。label 不是输入
    /// 上下文，输入法不会被咨询。窗口强引用保留 + isReleasedWhenClosed =
    /// false，避免关窗后的双重释放。
    @objc func showHotkeyHelp() {
        if let hotkeysWindow {
            hotkeysWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let rows: [(String, String)] = [
            ("⌃⌥← / ⌃⌥→", L.t("client.hotkeys.spaces")),
            ("⌃⌥↑", L.t("client.hotkeys.missionControl")),
            ("⌃⌥↓", L.t("client.hotkeys.appWindows")),
            ("⇧⌘Space", L.t("client.hotkeys.spotlight")),
            ("⌃⌥⌘Q", L.t("client.hotkeys.quit")),
            ("Ctrl+←/→/↑/↓", L.t("client.hotkeys.local")),
        ]
        let stack = NSStackView(views: rows.map { keys, what -> NSView in
            let keyLabel = NSTextField(labelWithString: keys)
            keyLabel.font = .monospacedSystemFont(ofSize: 13, weight: .semibold)
            keyLabel.alignment = .left
            keyLabel.setContentHuggingPriority(.required, for: .horizontal)
            keyLabel.widthAnchor.constraint(equalToConstant: 140).isActive = true
            let descLabel = NSTextField(labelWithString: what)
            descLabel.font = .systemFont(ofSize: 13)
            descLabel.alignment = .left
            descLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let row = NSStackView(views: [keyLabel, descLabel])
            row.orientation = .horizontal
            row.spacing = 14
            row.alignment = NSLayoutConstraint.Attribute.centerY
            return row
        })
        stack.orientation = .vertical
        stack.alignment = NSLayoutConstraint.Attribute.leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 18, bottom: 16, right: 18)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: NSSize(width: 540, height: 240)),
                              styleMask: [.titled, .closable],
                              backing: .buffered, defer: false)
        window.identifier = NSUserInterfaceItemIdentifier("boltkvm.hotkeys")
        window.title = L.t("client.hotkeys.title")
        window.isReleasedWhenClosed = false
        window.contentView = stack
        window.setContentSize(NSSize(width: 540, height: stack.fittingSize.height + 30))
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        hotkeysWindow = window
    }

    private func updateDesktopButton() {
        let title = desktopHidden ? L.t("client.toolbar.desktop.restore")
                                  : L.t("client.toolbar.desktop")
        let tip = desktopHidden ? L.t("client.toolbar.desktop.restore.tip")
                                : L.t("client.toolbar.desktop.tip")
        if let item = desktopToolbarItem {
            item.label = title
            item.paletteLabel = title
            item.toolTip = tip
            item.image = toolbarImage(desktopHidden ? "macwindow.on.rectangle" : "display")
        }
        // HUD 里是同一颗按钮的镜像；全屏下没有工具栏，标签必须跟着切。
        hud?.setDesktop(title: title)
    }

    @objc func toggleFullScreenAction(_ sender: Any?) {
        window?.toggleFullScreen(sender)
    }

    /// A deliberate end of the remote session (window close, app quit, role
    /// switch) also locks the controlled Mac (A-6): its operator just walked
    /// away, and the desktop should not stay open behind them. This is *not*
    /// wired into `ClientSession.disconnect` — `connect` reuses that before
    /// replacing a session, and locking right before a reconnect is exactly
    /// the false lock this switch exists to avoid. A dropped network or a
    /// crash never reaches this path either, so those leave the screen alone.
    private func disconnectRemote() {
        guard let session else { return }
        if let action = lockCommandOnDisconnect(enabled: Prefs.lockOnDisconnect) {
            session.sendCommand(action)
        }
        session.disconnect(pauseRemoteMedia: true)
    }

    func shutdown() {
        disconnectRemote()
        session = nil
        // 角色切换/退出可能不经过退出全屏回调（全屏中直接关窗），钩子随会话
        // 一并拆掉，别让它们挂在已关闭的窗口后面。
        removeFullScreenObservers()
        window?.close()
    }

    func windowDidResize(_ notification: Notification) {
        // 事件驱动的 chrome 兜底：即使某个全屏回调缺席，进入/退出全屏必然
        // 伴随 resize，这里会补齐工具栏隐藏/HUD 安装；重复调用幂等。
        reconcileFullScreenChrome()
        layoutVideo()
        updateScalePercent()
    }

    /// Recompute how much of 1:1 the window currently shows. The drawable is
    /// view bounds x backing scale, which is what the picture is resampled to.
    private func updateScalePercent() {
        guard remotePixelSize.width > 0, let window else { return }
        let scale = (window.screen ?? NSScreen.main)?.backingScaleFactor ?? 2
        let points = renderer?.view.bounds.width ?? window.contentLayoutRect.width
        let percent = Int(((points * scale / remotePixelSize.width) * 100).rounded())
        guard percent != scalePercent else { return }
        scalePercent = percent
        refreshToolbarStatus()
    }

    func windowWillClose(_ notification: Notification) {
        log("window: closed by user")
        // Closing the window *is* the disconnect (R4); for the client role the
        // app has nothing left to do, so it quits the way a document window would.
        disconnectRemote()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.onClosed?()
        }
    }
}

extension ClientController: NSToolbarDelegate {
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, Self.tbMission, Self.tbDesktop, Self.tbHotkeys, .flexibleSpace, Self.tbStatus]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar) + [.space]
    }

    func toolbar(_ toolbar: NSToolbar,
                 itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        switch identifier {
        case Self.tbMission:
            return actionToolbarItem(Self.tbMission,
                                     title: L.t("client.toolbar.missionControl"),
                                     symbol: "square.grid.2x2",
                                     tip: L.t("client.toolbar.missionControl.tip"),
                                     action: #selector(showMissionControl))
        case Self.tbDesktop:
            let desktop = actionToolbarItem(Self.tbDesktop,
                                            title: L.t("client.toolbar.desktop"),
                                            symbol: "display",
                                            tip: L.t("client.toolbar.desktop.tip"),
                                            action: #selector(showDesktop))
            desktopToolbarItem = desktop
            return desktop
        case Self.tbHotkeys:
            return actionToolbarItem(Self.tbHotkeys,
                                     title: L.t("client.toolbar.hotkeys"),
                                     symbol: "keyboard",
                                     tip: L.t("client.toolbar.hotkeys.tip"),
                                     action: #selector(showHotkeyHelp))
        case Self.tbStatus:
            toolbarStatusLabel.setFrameSize(NSSize(width: 150, height: 18))
            toolbarStatusLabel.alignment = .right
            let item = NSToolbarItem(itemIdentifier: identifier)
            item.label = ""
            item.paletteLabel = L.t("client.label.stats")
            item.view = toolbarStatusLabel
            return item
        default:
            return nil
        }
    }
}
