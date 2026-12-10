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
    private var session: ClientSession?

    private var videoView: NSView!
    /// Connection state, mirrored into the toolbar's trailing label.
    private var stateText = L.t("client.state.idle")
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

    private static let tbMission = NSToolbarItem.Identifier("boltkvm.missionControl")
    private static let tbDesktop = NSToolbarItem.Identifier("boltkvm.desktop")
    private static let tbHotkeys = NSToolbarItem.Identifier("boltkvm.hotkeys")
    private static let tbStatus = NSToolbarItem.Identifier("boltkvm.status")
    /// 快捷键说明面板的强引用（关窗后 isReleasedWhenClosed=false 仅隐藏，
    /// 重开复用同一窗口——不能用局部变量创建 NSWindow，见 showHotkeyHelp）。
    private var hotkeysWindow: NSWindow?
    /// Live `fps · bitrate` label hosted in the toolbar's trailing edge.
    private let toolbarStatusLabel = NSTextField(labelWithString: "")
    /// "桌面" becomes "还原窗口" after the remote moved its windows aside, so the
    /// second press does what the title says instead of toggling the remote back.
    private var desktopToolbarItem: NSToolbarItem?
    private var desktopHidden = false
    /// 全屏悬浮胶囊 HUD 及其顶部触发带。只在全屏安装（进入全屏时装、退出时
    /// 拆，见 `reconcileFullScreenChrome`），画面本身始终 100% 铺满。
    private var hud: FullScreenHUDView?
    private var hudPanel: NSPanel?
    private var hudTrigger: FullScreenHUDTriggerStrip?
    /// 指针离开 HUD/触发带后的宽限计时：穿过触发带与 HUD 之间的小缝、在
    /// 按钮之间移动，都不应让 HUD 闪没。
    private var hudHideWorkItem: DispatchWorkItem?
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

    // MARK: - Fullscreen chrome

    /// Where the remote picture lives inside the content view.
    ///
    /// Windowed: below the titlebar + toolbar band, which is what the old
    /// Auto Layout pinning did.
    /// Fullscreen: the whole content view, always. The HUD is a plain overlay
    /// and never moves the picture, so the old 52/82 pt toolbar shift is gone;
    /// the drawable can therefore never change aspect in fullscreen. `chrome`
    /// is the windowed band height (52 pt), passed in so the geometry is unit
    /// testable without a window.
    enum ChromeLayout {
        static func videoFrame(content: CGSize, chrome: CGFloat, fullScreen: Bool) -> CGRect {
            let width = max(0, content.width)
            let height = max(0, content.height)
            if fullScreen {
                return CGRect(origin: .zero, size: CGSize(width: width, height: height))
            }
            return CGRect(x: 0, y: 0, width: width, height: max(0, height - chrome))
        }
    }

    /// Recompute the video frame from the window's current chrome state. There
    /// is no polling any more: this runs on real events (resize, fullscreen
    /// transitions, remote format changes) only.
    private func layoutVideo() {
        guard let window, let content = window.contentView else { return }
        // AppKit can recreate the separator when chrome visibility changes;
        // keep it off on every layout, not only on entry.
        if window.titlebarSeparatorStyle != .none {
            window.titlebarSeparatorStyle = .none
        }
        let fullScreen = window.styleMask.contains(.fullScreen)
        // In fullscreen the titlebar's extra strip otherwise sits over the
        // remote menu bar; hide it there and restore the windowed title so the
        // native controls stay legible.
        let titleVisibility: NSWindow.TitleVisibility = fullScreen ? .hidden : .visible
        if window.titleVisibility != titleVisibility {
            window.titleVisibility = titleVisibility
        }
        let chrome = fullScreen ? 0 : measuredChromeHeight(in: window)
        let frame = ChromeLayout.videoFrame(
            content: content.bounds.size,
            chrome: chrome,
            fullScreen: fullScreen
        )
        if videoView.frame != frame {
            videoView.frame = frame
        }
    }

    // MARK: - Fullscreen transitions

    /// Align the chrome with the style mask. Every fullscreen transition
    /// callback and every resize funnels through here, so the state survives
    /// even if AppKit skips or repeats a callback — and there is no polling:
    /// something happens (transition, resize) or nothing changes.
    ///
    /// Fullscreen: the native toolbar is pinned hidden — no code path sets it
    /// visible again while the mask contains `.fullScreen`, so AppKit never
    /// builds its fullscreen toolbar overlay in the first place — and the HUD
    /// is installed above the picture. Windowed: the native toolbar comes back
    /// untouched and the HUD is removed.
    private func reconcileFullScreenChrome() {
        guard let window else { return }
        let fullScreen = window.styleMask.contains(.fullScreen)
        // 系统菜单栏：过渡彻底结束后原子替换 presentation options。教训两条：
        // ① 326 在过渡回调中途 insert .hideMenuBar（与系统已设的
        //    .autoHideMenuBar 互斥并存）→ AppKit 直接楔死；
        // ② 本模式先在独立 bundle app 实测通过：过渡后 0.6s 原子替换
        //    [.fullScreen, .hideDock, .hideMenuBar] → 无卡死、菜单栏视觉
        //    消失、退出全屏恢复正常。HUD 悬浮面板层级高于菜单栏，二者双保险。
        assertFullScreenOptions(reason: "transition")
        // 过渡那次断言只覆盖一次。AppKit 之后还会在它自己的事件上把 options
        // 重置回 .autoHideMenuBar（应用失活/再激活、显示器重配、窗口成 key），
        // 顶边一悬停菜单栏就随系统默认行为滑出来盖住 HUD（0.19.0 主控端
        // 复现：过渡断言早已跑完，无人再改回）。全屏期间挂事件钩子补位。
        installFullScreenObservers()
        if fullScreen {
            window.toolbar?.isVisible = false
            if hud == nil { installFullScreenHUD() }
        } else if hud != nil {
            removeFullScreenHUD()
            window.toolbar?.isVisible = true
        }
    }

    /// 过渡后 0.6s 把 presentation options 对齐到「全屏隐藏菜单栏」；已不在
    /// 全屏则归还系统默认。幂等。0.6s 延迟是教训①：过渡回调栈里碰 options
    /// 会楔死 AppKit，一律等动画落地；`reason` 进日志，重置事件发生时能
    /// 对出是哪条路径在跟 AppKit 抢状态。
    private func assertFullScreenOptions(reason: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let window = self?.window else { return }
            let stillFS = window.styleMask.contains(.fullScreen)
            if stillFS, !NSApp.presentationOptions.contains(.hideMenuBar) {
                NSApp.presentationOptions = [.fullScreen, .hideDock, .hideMenuBar]
                log("fs: presentation options → hideMenuBar (\(reason))")
            } else if !stillFS, NSApp.presentationOptions.contains(.hideMenuBar) {
                NSApp.presentationOptions = []
                log("fs: presentation options restored (\(reason))")
            }
        }
    }

    /// 全屏期间的事件钩子。AppKit 重设 presentation options 的时机不经过
    /// 任何窗口回调（再激活、显示器重配、窗口成 key），这里逐个补跑断言；
    /// 仍是事件驱动（无轮询）：有事件才查，无事件零开销。
    private var fullScreenObservers: [NSObjectProtocol] = []
    private func installFullScreenObservers() {
        guard fullScreenObservers.isEmpty, window != nil else { return }
        let sources: [(NSNotification.Name, String)] = [
            (NSApplication.didBecomeActiveNotification, "app reactivated"),
            (NSApplication.didChangeScreenParametersNotification, "screen reconfigured"),
            (NSWindow.didBecomeKeyNotification, "window became key"),
        ]
        let center = NotificationCenter.default
        for (name, reason) in sources {
            fullScreenObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let self, let fsWindow = self.window,
                      fsWindow.styleMask.contains(.fullScreen) else { return }
                // 成 key 只认会话窗口自己，列表/HUD 面板成 key 不触发。
                if name == NSWindow.didBecomeKeyNotification,
                   (note.object as? NSWindow) !== fsWindow { return }
                self.assertFullScreenOptions(reason: reason)
            })
        }
    }

    private func removeFullScreenObservers() {
        for observer in fullScreenObservers { NotificationCenter.default.removeObserver(observer) }
        fullScreenObservers = []
    }

    func windowWillEnterFullScreen(_ notification: Notification) {
        guard let window else { return }
        window.toolbar?.isVisible = false
        window.titleVisibility = .hidden
        window.titlebarSeparatorStyle = .none
        reconcileFullScreenChrome()
        log("fs: will enter fullscreen; toolbar pinned hidden, HUD armed")
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        // AppKit toggles the visibility once itself during the transition; pin
        // it again after the animation settles, then lay out against the final
        // content rect.
        window?.toolbar?.isVisible = false
        reconcileFullScreenChrome()
        layoutVideo()
        log("fs: did enter fullscreen; picture fills the screen, HUD on the top edge")
    }

    func windowWillExitFullScreen(_ notification: Notification) {
        // Leaving fullscreen drops the HUD immediately (no fade while the
        // window is mid-transition) and hands chrome back to windowed mode.
        cancelHUDHide()
        hud?.hide(animated: false)
        log("fs: will exit fullscreen; HUD dropped, toolbar comes back")
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        removeFullScreenObservers()
        reconcileFullScreenChrome()
        layoutVideo()
        log("fs: did exit fullscreen; native toolbar restored")
    }

    // MARK: - Fullscreen HUD

    /// 指针离开 HUD/触发带后，留这么长的时间再淡出：跨过触发带与 HUD 之间
    /// 的小缝、或在按钮之间移动时，不应让 HUD 闪没。
    private static let hudHideGrace: TimeInterval = 0.3

    /// 安装悬浮 HUD：胶囊挂在独立 NSPanel 里——层级压过系统菜单栏
    /// （.statusBar > .mainMenu），菜单栏滑下也盖不住（2026-12-08 两次遮挡
    /// 实测）；非激活面板不抢键盘焦点，点按钮不中断输入转发。面板初始忽略
    /// 鼠标，胶囊隐藏时顶部区域的事件照常转发远端。
    private func installFullScreenHUD() {
        guard let window, hud == nil else { return }
        let screen = window.screen ?? NSScreen.main
        guard let screenFrame = screen?.frame else { return }

        let strip = FullScreenHUDTriggerStrip()
        strip.translatesAutoresizingMaskIntoConstraints = false
        if let content = window.contentView {
            content.addSubview(strip, positioned: .above, relativeTo: videoView)
            NSLayoutConstraint.activate([
                strip.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                strip.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                strip.topAnchor.constraint(equalTo: content.topAnchor),
                strip.heightAnchor.constraint(equalToConstant: FullScreenHUDView.topTriggerBandHeight),
            ])
        }
        strip.onPointerEntered = { [weak self] in self?.hudDidEnterTriggerBand() }
        strip.onPointerExited = { [weak self] in self?.hudDidLeaveTriggerBand() }

        let view = FullScreenHUDView(actions: FullScreenHUDView.Actions(
            missionControl: { [weak self] in self?.showMissionControl() },
            desktop: { [weak self] in self?.showDesktop() },
            hotkeys: { [weak self] in self?.showHotkeyHelp() },
            exitFullScreen: { [weak self] in self?.toggleFullScreenAction(nil) },
            pointerEntered: { [weak self] in
                // 取消待执行的淡出；若淡出动画已在途，show() 会从头重播入场。
                self?.cancelHUDHide()
                self?.hudPanel?.ignoresMouseEvents = false
                self?.hud?.show()
            },
            pointerLeft: { [weak self] in self?.evaluateHUDVisibility() }
        ))
        let panel = NSPanel(contentRect: NSRect(x: screenFrame.minX,
                                                y: screenFrame.maxY - FullScreenHUDView.panelHeight,
                                                width: screenFrame.width,
                                                height: FullScreenHUDView.panelHeight),
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isMovable = false
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        if let host = panel.contentView {
            view.install(in: host)
        }
        view.setStatus(statusLine)
        view.setDesktop(title: desktopHidden ? L.t("client.toolbar.desktop.restore")
                                             : L.t("client.toolbar.desktop"))
        panel.orderFrontRegardless()
        hud = view
        hudPanel = panel
        hudTrigger = strip
        // WindowInputCapture 用这个静态引用判断“点在不在 HUD 上”。
        FullScreenHUDView.current = view
        log("fs: HUD installed as floating panel (level \(panel.level.rawValue))")
    }

    private func removeFullScreenHUD() {
        cancelHUDHide()
        hud?.removeFromSuperview()
        hudPanel?.orderOut(nil)
        hudPanel = nil
        hudTrigger?.removeFromSuperview()
        hud = nil
        hudTrigger = nil
        FullScreenHUDView.current = nil
    }

    private func cancelHUDHide() {
        hudHideWorkItem?.cancel()
        hudHideWorkItem = nil
    }

    private func isPointerInHUDSafeZone() -> Bool {
        guard let window, let hud,
              let screenFrame = (window.screen ?? NSScreen.main)?.frame else { return false }
        hud.layoutSubtreeIfNeeded()
        let capsuleFrame = FullScreenHUDHoverPolicy.settledCapsuleScreenFrame(
            screenFrame: screenFrame,
            capsuleSize: hud.fittingSize
        )
        return FullScreenHUDHoverPolicy.shouldKeepVisible(
            mouseScreenPoint: NSEvent.mouseLocation,
            screenFrame: screenFrame,
            capsuleScreenFrame: capsuleFrame
        )
    }

    /// 以屏幕坐标安全区作为唯一真源：指针仍在顶边触发带、0..4 pt 顶边缝隙
    /// 或胶囊宽容边距内时立即取消隐藏；离开安全区后按宽限时长收起。
    private func evaluateHUDVisibility() {
        if isPointerInHUDSafeZone() {
            cancelHUDHide()
        } else {
            scheduleHUDHide()
        }
    }

    private func scheduleHUDHide() {
        // 已在倒计时则不重复重置，避免持续移动鼠标导致 HUD 一直拖着不收。
        guard hudHideWorkItem == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.hudHideWorkItem = nil
            // 到期前二次复核屏幕坐标：若指针此时已回到顶边或胶囊安全区则不隐藏。
            guard !self.isPointerInHUDSafeZone() else { return }
            self.hud?.hide()
            // 淡出动画在面板内进行；期间面板已开始忽略鼠标，收尾立即恢复穿透。
            self.hudPanel?.ignoresMouseEvents = true
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.hudHideGrace, execute: item)
        hudHideWorkItem = item
    }

    private func hudDidEnterTriggerBand() {
        // 顶边悬停同时是系统菜单栏的 reveal 手势：如果 AppKit 已把 options
        // 重置回 .autoHideMenuBar（见 installFullScreenObservers 的注释），
        // 菜单栏会随这一悬停滑下来盖住 HUD。当场原子改回——此刻离全屏过渡
        // 已远，不在教训①的过渡回调栈里，同步设置是安全的；日志同时记录了
        // 「曾被重置」这个事实，方便复盘重置源。
        if let window, window.styleMask.contains(.fullScreen),
           !NSApp.presentationOptions.contains(.hideMenuBar) {
            NSApp.presentationOptions = [.fullScreen, .hideDock, .hideMenuBar]
            log("fs: menu bar reveal on hover — re-asserted hideMenuBar")
        }
        cancelHUDHide()
        hudPanel?.ignoresMouseEvents = false
        hud?.show()
    }

    private func hudDidLeaveTriggerBand() {
        evaluateHUDVisibility()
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
    private func measuredChromeHeight(in window: NSWindow) -> CGFloat {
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
    private var statusLine: String {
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

    private func refreshToolbarStatus() {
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

// MARK: - Fullscreen HUD hover policy

/// 全屏胶囊 HUD 悬停安全区纯几何策略（AppKit 全局屏幕坐标，原点左下，
/// `maxY` 为屏幕最顶边）。无状态，直接供单元测试钉住边界。
enum FullScreenHUDHoverPolicy {
    /// 胶囊左右/底部的轻微宽容边距（pt），避免指针擦过圆角边缘即误收。
    static let horizontalGracePadding: CGFloat = 12
    static let bottomGracePadding: CGFloat = 10

    /// 判断当前屏幕指针是否仍在「保持 HUD 展开」的安全区内：
    /// 1. 屏幕顶部触发带（全宽 × `triggerBandHeight`）：指针贴顶或横向滑向胶囊途中不收回；
    /// 2. 胶囊本体 + 顶边无缝桥接区（延伸至 `screenFrame.maxY`）+ 左右/底部宽容边距：
    ///    把 `0..topInset` 的 4 pt 顶边空隙包进安全区，消灭死区并免疫 `hudPanel`
    ///    遮挡 `hudTrigger` 引发的虚假 `mouseExited`。
    static func shouldKeepVisible(
        mouseScreenPoint: CGPoint,
        screenFrame: CGRect,
        capsuleScreenFrame: CGRect,
        triggerBandHeight: CGFloat = FullScreenHUDView.topTriggerBandHeight,
        horizontalGrace: CGFloat = horizontalGracePadding,
        bottomGrace: CGFloat = bottomGracePadding
    ) -> Bool {
        guard screenFrame.width > 0, screenFrame.height > 0 else { return false }
        if mouseScreenPoint.x >= screenFrame.minX,
           mouseScreenPoint.x <= screenFrame.maxX,
           mouseScreenPoint.y >= screenFrame.maxY - max(0, triggerBandHeight),
           mouseScreenPoint.y <= screenFrame.maxY {
            return true
        }
        guard capsuleScreenFrame.width > 0, capsuleScreenFrame.height > 0 else { return false }
        let minX = capsuleScreenFrame.minX - max(0, horizontalGrace)
        let maxX = capsuleScreenFrame.maxX + max(0, horizontalGrace)
        let minY = capsuleScreenFrame.minY - max(0, bottomGrace)
        let maxY = max(screenFrame.maxY, capsuleScreenFrame.maxY)
        return mouseScreenPoint.x >= minX && mouseScreenPoint.x <= maxX
            && mouseScreenPoint.y >= minY && mouseScreenPoint.y <= maxY
    }

    /// 胶囊展开落位后的目标屏幕坐标矩形（与入场/退场动画瞬时进度无关）。
    static func settledCapsuleScreenFrame(
        screenFrame: CGRect,
        capsuleSize: CGSize,
        topInset: CGFloat = FullScreenHUDView.topInset
    ) -> CGRect {
        let width = ceil(max(0, capsuleSize.width))
        let height = ceil(max(0, capsuleSize.height))
        let x = (screenFrame.midX - width / 2).rounded(.down)
        let y = screenFrame.maxY - topInset - height
        return CGRect(x: x, y: y, width: width, height: height)
    }
}

// MARK: - Fullscreen HUD views

/// 全屏悬浮胶囊 HUD：调度中心 / 桌面·还原窗口 / 快捷键说明 / 退出全屏 +
/// 实时状态（`fps · Mbps · P3`），替代全屏下的原生工具栏。
///
/// 只在全屏安装（见 `ClientController.reconcileFullScreenChrome`）；画面
/// 始终 100% 铺满，HUD 只是浮在上面的覆盖层。指针进入窗口顶部 4 pt 触发带
/// （`FullScreenHUDTriggerStrip`）后 0.15 s 淡入并轻轻上滑，指针离开 HUD
/// 后由控制器安排淡出。点击命中由 `WindowInputCapture` 经
/// `FullScreenHUDView.current` 判定后放行为本地点击。
final class FullScreenHUDView: NSVisualEffectView {
    /// 淡入/淡出时长。
    static let fadeDuration: TimeInterval = 0.15
    /// 顶部触发带高度（pt）。与系统菜单栏/旧工具栏 dwell 手感一致。
    static let topTriggerBandHeight: CGFloat = 4
    /// 悬浮面板高度：触发响应余量 + 胶囊滑出动画的出画空间。
    static let panelHeight: CGFloat = 90
    /// 胶囊在面板内的顶边距。面板层级压过菜单栏（.statusBar），贴顶即可。
    static let topInset: CGFloat = 4

    /// 当前活着的 HUD（主控端只有一个客户端窗口）。WindowInputCapture 在
    /// ClientSession 里构造，而 ClientSession 不在本任务允许改动的文件里，
    /// 所以点击路由直接读这个静态弱引用，不经过 session 的属性接线。
    /// 只在主线程读写（HUD 生命周期与本地事件监听都在主线程）。
    static weak var current: FullScreenHUDView?

    /// 可点击状态：未隐藏且 alpha 已脱离 0（淡出动画期间仍算，命中判定
    /// 与 hitTest 的实际结果一致）。
    var isShown: Bool { !isHidden && alphaValue > 0.01 }

    struct Actions {
        let missionControl: () -> Void
        let desktop: () -> Void
        let hotkeys: () -> Void
        let exitFullScreen: () -> Void
        /// 指针进入 HUD（取消待执行的淡出）。
        let pointerEntered: () -> Void
        /// 指针离开 HUD（请求安排淡出）。
        let pointerLeft: () -> Void
    }
    private var actions: Actions?

    private let stack = NSStackView()
    private let desktopButton = NSButton(title: "", target: nil, action: nil)
    private let statusLabel = NSTextField(labelWithString: "")
    private var topConstraint: NSLayoutConstraint?
    /// show/hide 成对出现时作废旧回调。
    private var generation = 0

    init(actions: Actions) {
        self.actions = actions
        super.init(frame: .zero)
        material = .hudWindow
        // 面板透明背景：behindWindow 直接模糊身后的实时画面（浮层 HUD 的
        // 标准做法；withinWindow 在透明面板里没有可模糊的内容）。
        blendingMode = .behindWindow
        wantsLayer = true
        layer?.cornerCurve = .continuous
        buildControls()
        prepareHidden()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layout() {
        super.layout()
        // 胶囊圆角：半径 = 高度一半，随高度变化重算。
        layer?.cornerRadius = max(0, bounds.height / 2)
    }

    /// 初始态：藏在窗口顶边之外、完全透明。
    private func prepareHidden() {
        alphaValue = .zero
        isHidden = true
    }

    private func buildControls() {
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 14
        stack.edgeInsets = NSEdgeInsets(top: 9, left: 18, bottom: 9, right: 18)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])

        let mission = hudButton(L.t("client.toolbar.missionControl"), symbol: "square.grid.2x2",
                                tip: L.t("client.toolbar.missionControl.tip"),
                                action: #selector(missionFired))
        let hotkeys = hudButton(L.t("client.toolbar.hotkeys"), symbol: "keyboard",
                                tip: L.t("client.toolbar.hotkeys.tip"),
                                action: #selector(hotkeysFired))
        let exit = hudButton(Self.exitFullScreenTitle(), symbol: "arrow.down.right.and.arrow.up.left",
                             tip: Self.exitFullScreenTitle(),
                             action: #selector(exitFired))
        statusLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.alignment = .center
        desktopButton.image = NSImage(systemSymbolName: "display", accessibilityDescription: nil)
        desktopButton.imagePosition = .imageLeading
        desktopButton.isBordered = false
        desktopButton.contentTintColor = .labelColor
        desktopButton.font = .systemFont(ofSize: 12, weight: .medium)
        desktopButton.target = self
        desktopButton.action = #selector(desktopFired)

        stack.addArrangedSubview(mission)
        stack.addArrangedSubview(desktopButton)
        stack.addArrangedSubview(hotkeys)
        stack.addArrangedSubview(exit)
        stack.addArrangedSubview(statusLabel)

        // 胶囊定宽：fps/Mbps 的位数随网速变化、桌面按钮在「桌面/还原窗口」
        // 间切换，两者都会让胶囊宽度抖动（2026-12-08 实测）。按当前字体的
        // 最长样例测出这两块的固定宽度——数字已是等宽字体，测量即所见；
        // 胶囊总宽从此恒定，内容居中。
        let sampleWidth: (String, NSFont) -> CGFloat = { text, font in
            (text as NSString).size(withAttributes: [.font: font]).width
        }
        let statusSamples = [
            "已连接 · 888.8 fps · 888.8 Mbps · 100% · P3",
            "Connected · 888.8 fps · 888.8 Mbps · 100% · P3",
            "未连接", "Not Connected",
        ]
        let statusWidth = statusSamples.map { sampleWidth($0, statusLabel.font!) }.max() ?? 160
        statusLabel.widthAnchor.constraint(equalToConstant: ceil(statusWidth) + 2).isActive = true
        let desktopTitles = [L.t("client.toolbar.desktop"), L.t("client.toolbar.desktop.restore")]
        let desktopWidth = desktopTitles.map { sampleWidth($0, desktopButton.font!) }.max() ?? 48
        desktopButton.widthAnchor.constraint(equalToConstant: ceil(desktopWidth) + 24).isActive = true
        desktopButton.alignment = .center
    }

    private func hudButton(_ title: String, symbol: String, tip: String,
                           action: Selector) -> NSButton {
        let button = NSButton(title: title, target: nil, action: nil)
        button.isBordered = false
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        button.imagePosition = .imageLeading
        button.contentTintColor = .labelColor
        button.font = .systemFont(ofSize: 12, weight: .medium)
        button.toolTip = tip
        button.target = self
        button.action = action
        return button
    }

    /// 「退出全屏」在 .strings 里没有现成键（本地化文件不在本任务改动范围），
    /// 按系统首选语言做一次粗分；后续如需严格 l10n，再补键。
    private static func exitFullScreenTitle() -> String {
        let prefersChinese = Locale.preferredLanguages.first?.hasPrefix("zh") == true
        return prefersChinese ? "退出全屏" : "Exit Full Screen"
    }

    /// 挂进容器顶部居中；动画用它自己的 top 约束常数。
    func install(in container: NSView) {
        translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(self, positioned: .above, relativeTo: nil)
        let top = topAnchor.constraint(equalTo: container.topAnchor, constant: Self.topInset)
        NSLayoutConstraint.activate([
            top,
            centerXAnchor.constraint(equalTo: container.centerXAnchor),
        ])
        topConstraint = top
        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    // MARK: HUD state

    /// 淡入 + 轻微下滑入场（0.15 s）。完整在场时不动；淡出进行中被再次
    /// 召回时，从头重播入场（旧实现会 no-op，指针停在触发带里而 HUD 淡没）。
    func show() {
        generation &+= 1
        let gen = generation
        guard isHidden || alphaValue < 0.999 else { return }
        isHidden = false
        topConstraint?.constant = Self.hiddenConstant(height: fittingSize.height)
        alphaValue = .zero
        superview?.layoutSubtreeIfNeeded()
        NSAnimationContext.runAnimationGroup({ [weak self] context in
            guard let self else { return }
            context.duration = Self.fadeDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            context.allowsImplicitAnimation = true
            self.topConstraint?.animator().constant = Self.topInset
            self.animator().alphaValue = 1
            self.superview?.layoutSubtreeIfNeeded()
        }, completionHandler: { [weak self] in
            guard let self, self.generation == gen else { return }
            self.isHidden = false
        })
    }

    /// 淡出 + 上滑退场（0.15 s）；`animated: false` 用于退出全屏的瞬间拆除。
    func hide(animated: Bool = true) {
        guard !isHidden else { return }
        generation &+= 1
        let gen = generation
        let hiddenConstant = Self.hiddenConstant(height: fittingSize.height)
        guard animated else {
            topConstraint?.constant = hiddenConstant
            alphaValue = .zero
            isHidden = true
            superview?.layoutSubtreeIfNeeded()
            return
        }
        NSAnimationContext.runAnimationGroup({ [weak self] context in
            guard let self else { return }
            context.duration = Self.fadeDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            context.allowsImplicitAnimation = true
            self.topConstraint?.animator().constant = hiddenConstant
            self.animator().alphaValue = .zero
            self.superview?.layoutSubtreeIfNeeded()
        }, completionHandler: { [weak self] in
            guard let self, self.generation == gen else { return }
            self.isHidden = true
        })
    }

    /// 藏到窗口顶边之外（滑出动画的终点/滑入动画的起点）。
    private static func hiddenConstant(height: CGFloat) -> CGFloat {
        -(max(0, height) + topInset + 4)
    }

    func setStatus(_ text: String) {
        statusLabel.stringValue = text
    }

    func setDesktop(title: String) {
        desktopButton.title = title
    }

    // MARK: Pointer tracking

    override func mouseEntered(with event: NSEvent) {
        actions?.pointerEntered()
    }

    override func mouseExited(with event: NSEvent) {
        actions?.pointerLeft()
    }

    @objc private func missionFired() { actions?.missionControl() }
    @objc private func hotkeysFired() { actions?.hotkeys() }
    @objc private func exitFired() { actions?.exitFullScreen() }
    @objc private func desktopFired() { actions?.desktop() }
}

/// 窗口最上沿的透明触发带：指针进入即请求 HUD 淡入，离开后交给控制器安排
/// 淡出。独立成视图是为了拿到 mouseEntered/Exited（跟踪区 owner 必须是
/// 视图），顺带让顶部 4 pt 的点击天然落在本层，不穿透到远端画面。
final class FullScreenHUDTriggerStrip: NSView {
    var onPointerEntered: (() -> Void)?
    var onPointerExited: (() -> Void)?
    private var trackingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) { onPointerEntered?() }
    override func mouseExited(with event: NSEvent) { onPointerExited?() }
}
