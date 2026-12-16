import AppKit
import Foundation

/// 工具栏装配、NSToolbarDelegate 与远端系统快捷键动作（调度中心/桌面/快捷键说明/全屏）。
/// 从 ClientController.swift 拆出（硬伤 1 大文件拆分，纯搬移）。
extension ClientController {
    // MARK: - Toolbar

    /// Screen Sharing's layout: 控制 | App 调度中心 桌面 | 全屏.
    /// The toolbar belongs to the windowed mode only. Fullscreen never shows
    /// it (the HUD replaces it), which is also why the remote actions live
    /// here rather than in the connect bar: the HUD buttons reuse the same
    /// targets.
    func installToolbar() {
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
    func actionToolbarItem(_ identifier: NSToolbarItem.Identifier,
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

    func toolbarImage(_ name: String) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)
    }


    // MARK: - Remote system shortcuts

    /// Mission Control (Spaces overview).
    /// 把主控剪贴板里的已提交文本作为 Unicode 键盘事件注入远端。
    /// 与剪贴板同步 + ⌘V 不同：不覆盖远端剪贴板、不触发中文输入法 composition；
    /// 用于中文/emoji/验证码等需要「一次成字」的场景。
    @objc func pasteUnicodeText() {
        // Same gate as showMissionControl: with input forwarding off there is
        // no keyboard channel to inject into — say so instead of silently
        // doing nothing, and do not silently switch forwarding on for a host
        // configured without input.
        if session?.isForwardingInput != true {
            stateText = L.t("client.remote.needInput")
            refreshToolbarStatus()
            return
        }
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else {
            log("input: unicode paste skipped — clipboard has no plain text")
            return
        }
        session?.sendUnicodeText(text, flags: 0)
    }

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

    func updateDesktopButton() {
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
