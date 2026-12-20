import AppKit
import SwiftUI

// T6：被控端设置面板迁 SwiftUI。窗口外壳（NSWindowController）与对外接口
// （init(server:) / showWindow / reload / updateStatus）保持不变——
// ServerAppController 的接线零改动；内容换 NSHostingView + ObservableObject。
// 确认类对话框仍走 NSAlert（runModal 语义与文案键与旧版逐字一致）。

/// 面板状态与动作。发布字段全部在主线程更新（updateStatus 由
/// ServerAppController 从主队列回调）。
final class ServerSettingsModel: ObservableObject {
    @Published var statusText = ""
    @Published var connected = false
    @Published var needsPermission = false
    @Published var needsAccessibility = false
    @Published var wantedState = false
    @Published var hint = ""
    @Published var canCopyPassword = false
    @Published var resolutionKeys: [String] = []
    @Published var resolutionSelection = ""
    @Published var sessionProfile: SessionProfile = .auto
    /// 实际 codec/quality 不在三档内时的摘要（如 "gpu-raw / pixel"）；非 nil 时
    /// 面板显示高级模式而不是 Auto（避免误导）。nil = 三档之一。
    @Published var advancedCodecLabel: String?
    @Published var portText = ""

    weak var server: ServerAppController?
    /// What the copy button puts on the pasteboard (nil when the key is not a
    /// generated password, e.g. an old 64-hex file).
    private(set) var currentPassword: String?
    /// 由控制器注入：SwiftUI 的关闭按钮只关窗口，不销毁控制器。
    var onClose: (() -> Void)?

    init(server: ServerAppController?) { self.server = server }

    func reload() {
        // The PSK is the one setting you cannot set here (both ends must hold the
        // same bytes), so at least show which key this machine will accept:
        // matching fingerprints on both ends is the whole "sync" story.
        var hint = L.t("server.panel.hint")
        currentPassword = nil
        if let key = resolveAuthKey([]) {
            if let stored = PSK.storedText(), PSK.isGeneratedPassword(stored) {
                let normalized = PSK.normalize(stored)
                currentPassword = normalized
                hint += "\n" + L.f("server.panel.password", normalized)
            } else if let stored = PSK.storedText(), PSK.isStaticKey(stored) {
                currentPassword = stored
                hint += "\n" + L.f("server.panel.staticKey", PSK.shortKey(stored))
            }
            hint += "  " + L.f("server.panel.fingerprint", PSK.fingerprint(key))
        } else {
            hint += "\n" + L.t("server.panel.nokey")
        }
        canCopyPassword = currentPassword != nil
        let current = Prefs.serverDisplaySize
        var options = Prefs.displayOptions
        if let size = DisplaySize.parse(current),
           !options.contains(where: { $0.0 == size.width && $0.1 == size.height }) {
            options.append((size.width, size.height))
        }
        resolutionKeys = options.map { "\($0.0)x\($0.1)" }
        resolutionSelection = current
        // 以实际生效的 codec/quality 为准反推档位（写回路径保证二者一致；
        // 只信可能过期的 serverSessionProfile 会把 defaults 高级 codec 显示成 Auto）。
        let display = SessionProfileResolver.display(
            codec: Prefs.serverCodec, quality: Prefs.serverQuality)
        sessionProfile = display.profile ?? .auto
        advancedCodecLabel = display.advancedLabel
        portText = String(Prefs.serverPort)
        updateStatus(server?.statusText ?? "", connected: server?.clientConnected == true,
                     needsPermission: server?.needsScreenRecording == true)
    }

    /// Called by the controller on every state change.
    func updateStatus(_ text: String, connected: Bool, needsPermission: Bool) {
        statusText = text
        // Keep both permission buttons available even after one is granted;
        // hiding the granted one is what previously left users with a single
        // button and no obvious way back to the other settings page.
        needsAccessibility = server?.needsAccessibility == true
        self.connected = connected
        self.needsPermission = needsPermission
        wantedState = server?.wantedState == true
    }

    // MARK: - Actions

    /// 用户主动切换会话档位：写档位及由它决定的 codec/quality。
    /// 只有这条路径能改 codec —— 与分辨率/端口改动分开，避免把通过
    /// `defaults write` 选的 gpu-raw / auto-hybrid-prores 等高级模式抹回 prores。
    func profileChanged() {
        let profile = SessionProfileResolver.config(for: sessionProfile)
        Prefs.serverSessionProfile = sessionProfile.rawValue
        Prefs.serverCodec = profile.codecName
        Prefs.serverQuality = profile.quality
        advancedCodecLabel = nil
        server?.restartForSettings()
    }

    /// 高级 codec（defaults 设置）不在三档内：面板提供显式的「改回自动档」，
    /// 由用户主动点击才会覆盖 codec/quality。
    func resetToAutoProfile() {
        sessionProfile = .auto
        profileChanged()
    }

    /// 分辨率/端口改动：只写这两个字段，绝不覆写 sessionProfile/codec/quality。
    /// 所有设置都要在全新 helper 进程上生效。
    func settingsChanged() {
        if resolutionKeys.contains(resolutionSelection) {
            Prefs.serverDisplaySize = resolutionSelection
        }
        let port = Int(portText) ?? Prefs.serverPort
        Prefs.serverPort = max(1, min(65535, port))
        server?.restartForSettings()
    }

    /// Typing 8 characters on another keyboard is the annoying part, so make the
    /// panel's password one click away (selecting the hint text also works).
    func copyPassword() {
        guard let password = currentPassword else { return }
        let board = NSPasteboard.general
        board.clearContents()
        board.setString(password, forType: .string)
    }

    /// Rotation breaks every stored client key, so it is confirmed first and then
    /// the helper restarts with the new file (clients get `auth failed` until they
    /// are given the new password).
    func rotatePassword() {
        let alert = NSAlert()
        alert.messageText = L.t("server.panel.rotate.confirm.title")
        alert.informativeText = L.t("server.panel.rotate.confirm.body")
        alert.addButton(withTitle: L.t("server.panel.rotate"))
        alert.addButton(withTitle: L.t("common.cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do {
            let password = try PSK.writeNewPassword()
            log("app: rotated connection password")
            server?.restartForSettings()
            reload()
            let done = NSAlert()
            done.messageText = L.f("server.panel.rotate.done", password)
            done.addButton(withTitle: L.t("common.ok"))
            done.runModal()
        } catch {
            Self.showFailure(error)
        }
    }

    /// Swaps the 8-character password for a 256-bit key. Same effect as rotation
    /// (every client needs the new value), so it gets the same confirmation.
    func useStaticKey() {
        let alert = NSAlert()
        alert.messageText = L.t("server.panel.static.confirm.title")
        alert.informativeText = L.t("server.panel.static.confirm.body")
        alert.addButton(withTitle: L.t("server.panel.static"))
        alert.addButton(withTitle: L.t("common.cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do {
            let key = try PSK.writeStaticKey()
            log("app: switched to a 256-bit static key")
            server?.restartForSettings()
            reload()
            let done = NSAlert()
            done.messageText = L.f("server.panel.static.done", key)
            done.addButton(withTitle: L.t("common.ok"))
            done.runModal()
        } catch {
            Self.showFailure(error)
        }
    }

    private static func showFailure(_ error: Error) {
        let failed = NSAlert()
        failed.messageText = L.f("server.panel.rotate.failed", error.localizedDescription)
        failed.addButton(withTitle: L.t("common.ok"))
        failed.runModal()
    }

    func toggleService() {
        if server?.wantedState == true { server?.stop() } else { server?.start() }
        reload()
    }

    func addCustomResolution() {
        let alert = NSAlert()
        alert.messageText = L.t("server.panel.custom")
        alert.addButton(withTitle: L.t("common.ok"))
        alert.addButton(withTitle: L.t("common.cancel"))
        let current = DisplaySize.parse(Prefs.serverDisplaySize)
        let widthField = NSTextField(string: String(current?.width ?? 3008))
        let heightField = NSTextField(string: String(current?.height ?? 1692))
        alert.accessoryView = Self.widthHeightForm(width: widthField, height: heightField)
        guard alert.runModal() == .alertFirstButtonReturn,
              let size = DisplaySize.parse("\(widthField.stringValue)x\(heightField.stringValue)")
        else { return }
        Prefs.rememberDisplaySize((size.width, size.height))
        Prefs.serverDisplaySize = "\(size.width)x\(size.height)"
        reload()
        server?.restartForSettings()
    }

    /// 自定义分辨率对话框共用的 W×H 输入行（被控端面板与主机编辑面板同款）。
    static func widthHeightForm(width: NSTextField, height: NSTextField) -> NSView {
        let form = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 72))
        for (index, pair) in [(L.t("client.hosts.width"), width),
                              (L.t("client.hosts.height"), height)].enumerated() {
            let label = NSTextField(labelWithString: pair.0)
            label.alignment = .right
            label.frame = NSRect(x: 0, y: 46 - index * 32, width: 70, height: 22)
            form.addSubview(label)
            pair.1.frame = NSRect(x: 80, y: 45 - index * 32, width: 200, height: 24)
            form.addSubview(pair.1)
        }
        return form
    }

    func openPrivacySettings() {
        _ = CGRequestScreenCaptureAccess()
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") else { return }
        NSWorkspace.shared.open(url)
    }

    func openAccessibilitySettings() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") else { return }
        NSWorkspace.shared.open(url)
    }
}

/// 面板内容视图。布局沿用旧版的信息顺序：标题/版本 → 状态 → 两个权限按钮 →
/// 分辨率/画质/端口 → 密钥提示 → 底部按钮组。
struct ServerSettingsView: View {
    @ObservedObject var model: ServerSettingsModel

    private var dotColor: Color {
        (model.needsPermission || model.needsAccessibility)
            ? Color(nsColor: .systemOrange)
            : (model.connected ? Color(nsColor: .systemGreen) : Color(nsColor: .secondaryLabelColor))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text(L.t("server.panel.heading")).font(.system(size: 15, weight: .semibold))
                Spacer()
                Text("BoltKVM \(AppVersion.display)")
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Circle().fill(dotColor).frame(width: 10, height: 10)
                Text(model.statusText).font(.system(size: 12)).lineLimit(1)
            }
            HStack(spacing: 8) {
                // Screen Recording and Accessibility are independent TCC services.
                // Both controls stay visible; a missing one must not hide the other.
                Button(L.t("server.panel.openSettings")) { model.openPrivacySettings() }
                    .buttonStyle(.bordered)
                Button(L.t("server.panel.openAccessibility")) { model.openAccessibilitySettings() }
                    .buttonStyle(.bordered)
            }
            LabeledRow(label: L.t("server.menu.resolution")) {
                Picker("", selection: $model.resolutionSelection) {
                    ForEach(model.resolutionKeys, id: \.self) { key in
                        Text(Prefs.displayTitle(key)).tag(key)
                    }
                }
                .labelsHidden()
                .frame(width: 240)
                .onChange(of: model.resolutionSelection) { model.settingsChanged() }
                Button(L.t("server.panel.custom")) { model.addCustomResolution() }
                    .buttonStyle(.bordered)
            }
            LabeledRow(label: L.t("server.panel.profile")) {
                if let advanced = model.advancedCodecLabel {
                    Text(L.f("server.panel.profile.advanced", advanced))
                        .font(.system(size: 12))
                        .frame(width: 240, alignment: .leading)
                    Button(L.t("server.panel.profile.reset")) { model.resetToAutoProfile() }
                        .buttonStyle(.bordered)
                } else {
                    Picker("", selection: $model.sessionProfile) {
                        ForEach(SessionProfile.allCases) { profile in
                            Text(L.t(profile.localizationKey)).tag(profile)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 240)
                    .onChange(of: model.sessionProfile) { model.profileChanged() }
                }
            }
            Text(model.advancedCodecLabel == nil
                 ? L.t(model.sessionProfile.detailKey)
                 : L.t("server.panel.profile.advanced.detail"))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            LabeledRow(label: L.t("server.panel.port")) {
                TextField("", text: $model.portText)
                    .frame(width: 100)
                    .onSubmit { model.settingsChanged() }
            }
            Text(model.hint)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            HStack(spacing: 8) {
                Button(L.t("server.panel.copy")) { model.copyPassword() }
                    .buttonStyle(.bordered)
                    .disabled(!model.canCopyPassword)
                Button(L.t("server.panel.static")) { model.useStaticKey() }
                    .buttonStyle(.bordered)
                Spacer()
            }
            HStack(spacing: 8) {
                Button(model.wantedState ? L.t("server.menu.stop") : L.t("server.menu.start")) {
                    model.toggleService()
                }
                .buttonStyle(.bordered)
                .keyboardShortcut(.defaultAction)
                Button(L.t("server.panel.rotate")) { model.rotatePassword() }
                    .buttonStyle(.bordered)
                Spacer()
                Button(L.t("server.panel.close")) { model.onClose?() }
                    .buttonStyle(.bordered)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// 「右对齐标签 + 控件」一行（分辨率/画质/端口共用）。
struct LabeledRow<Content: View>: View {
    let label: String
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(.primary)
                .frame(width: 80, alignment: .trailing)
            content
        }
    }
}

/// The 被控端 panel: what you get when you switch this Mac to server role.
///
/// Switching used to be silent — no window, and if Screen Recording had not been
/// granted the only hint was a menu-bar item nobody was looking at. This panel is
/// the visible landing place, and it carries the initial configuration
/// (resolution / quality / port) the user asked for.
final class ServerSettingsController: NSWindowController {
    private let model: ServerSettingsModel

    init(server: ServerAppController) {
        model = ServerSettingsModel(server: server)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 400),
                              styleMask: [.titled, .closable],
                              backing: .buffered,
                              defer: false)
        window.title = "\(L.t("server.panel.title"))  ·  \(AppVersion.display)"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.contentView = NSHostingView(rootView: ServerSettingsView(model: model))
        model.onClose = { [weak self] in self?.window?.close() }
        window.center()
        reload()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not supported") }

    /// closePanel 的桥：SwiftUI 按钮只关窗口，不销毁控制器。
    func closePanel() { window?.close() }

    /// Called by the controller on every state change.
    func updateStatus(_ text: String, connected: Bool, needsPermission: Bool) {
        model.updateStatus(text, connected: connected, needsPermission: needsPermission)
    }

    func reload() { model.reload() }
}
