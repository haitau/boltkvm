import AppKit
import SwiftUI

// T6：角色选择窗从 AppKit 手工约束迁到 SwiftUI。窗口外壳（NSWindowController
// + 固定尺寸 + isReleasedWhenClosed=false）保持不变，AppMain 的 showChooser
// 接线零改动；内容视图换成 NSHostingView 承载的 SwiftUI 声明式布局。

/// 角色选择的内容视图：两枚「标题 + 说明」大按钮，一次决策——本机是被控端
/// 还是主控端。
struct RoleChooserView: View {
    let onPick: (Role) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L.t("chooser.title"))
                .font(.system(size: 22, weight: .semibold))
            Text(L.t("chooser.subtitle"))
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            RoleChoiceButton(title: L.t("chooser.server"),
                             detail: L.t("chooser.server.detail")) { onPick(.server) }
            RoleChoiceButton(title: L.t("chooser.client"),
                             detail: L.t("chooser.client.detail")) { onPick(.client) }
            Text(L.t("chooser.hint"))
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
            Spacer(minLength: 0)
        }
        .padding(EdgeInsets(top: 28, leading: 28, bottom: 24, trailing: 28))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// 「标题\n说明」双行大按钮（旧 NSButton 两行文案的等价物，64pt 高）。
struct RoleChoiceButton: View {
    let title: String
    let detail: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, minHeight: 62)
        }
        .buttonStyle(.bordered)
        .controlSize(.large)
    }
}

/// First run (and "Choose Role Again") lands here. Two buttons, one decision: this
/// machine is either the one being driven or the one driving.
final class RoleChooserController: NSWindowController {
    private let onPick: (Role) -> Void

    init(onPick: @escaping (Role) -> Void) {
        self.onPick = onPick
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 400),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "BoltKVM"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.contentView = NSHostingView(rootView: RoleChooserView(onPick: onPick))
        window.center()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}
