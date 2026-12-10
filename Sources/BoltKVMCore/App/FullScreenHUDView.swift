import AppKit
import Foundation

/// 全屏胶囊 HUD 视图、悬停安全区几何策略与顶部触发带。
/// 从 ClientController.swift 拆出（硬伤 1 大文件拆分，纯搬移）。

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
