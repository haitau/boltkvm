import AppKit
import Foundation

/// 全屏布局、过渡回调与悬浮胶囊 HUD 生命周期。
/// 从 ClientController.swift 拆出（硬伤 1 大文件拆分，纯搬移）。
extension ClientController {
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
    func layoutVideo() {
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
    func reconcileFullScreenChrome() {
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

    func removeFullScreenObservers() {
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
        view.layoutSubtreeIfNeeded()
        panel.orderFrontRegardless()

        // 顶部触发带居中对齐且与定宽胶囊同宽（不再铺满全宽），避免指针移动到
        // 屏幕左上/右上远端菜单栏时误弹胶囊或拦截顶沿点击。
        let strip = FullScreenHUDTriggerStrip()
        strip.translatesAutoresizingMaskIntoConstraints = false
        if let content = window.contentView {
            content.addSubview(strip, positioned: .above, relativeTo: videoView)
            let capsuleWidth = ceil(view.fittingSize.width)
            let widthConstraint = strip.widthAnchor.constraint(equalToConstant: capsuleWidth)
            widthConstraint.priority = .defaultHigh
            NSLayoutConstraint.activate([
                strip.centerXAnchor.constraint(equalTo: content.centerXAnchor),
                widthConstraint,
                strip.widthAnchor.constraint(lessThanOrEqualTo: content.widthAnchor),
                strip.topAnchor.constraint(equalTo: content.topAnchor),
                strip.heightAnchor.constraint(equalToConstant: FullScreenHUDView.topTriggerBandHeight),
            ])
        }
        strip.onPointerEntered = { [weak self] in self?.hudDidEnterTriggerBand() }
        strip.onPointerExited = { [weak self] in self?.hudDidLeaveTriggerBand() }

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
    func evaluateHUDVisibility() {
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

}
