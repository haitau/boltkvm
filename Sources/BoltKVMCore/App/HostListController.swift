import AppKit
import SwiftUI

// T6：连接列表迁 SwiftUI。窗口外壳与对外接口（onConnect / onClosed / reload）
// 保持不变——AppMain 接线零改动。isSameMachine / dismissalKey / 分辨率目录
// statics 原位保留：HostListDedupTests 直接钉住它们的行为。编辑表单改为
// sheet。工具链注：CLT 无 SwiftUI 宏插件（@State 编不过），可编辑字段用
// ObservableObject + @Published 承载同一绑定语义。

/// 列表行模型：保存主机在前、未被合并的发现行在后（一台机器一行）。
struct HostRow: Identifiable {
    /// 保存行用主机 UUID；发现行用 "nearby:" + dismissalKey。
    let id: String
    let saved: SavedHost?
    let nearby: DiscoveredHost?
    /// 发现行已并到保存行上的「在线」信息（链路 + QUIC 能力）。
    let online: (link: LinkKind, quic: Bool)?
}

/// 列表状态、发现浏览与动作。Bonjour/链路回调在私有队列到达，统一先跳主队列。
final class HostListModel: ObservableObject {
    @Published var rows: [HostRow] = []
    @Published var selection: String?
    /// 非 nil 时弹出主机编辑 sheet。
    @Published var editor: HostEditorDraft?
    /// 主机列表文件读写警示（损坏无法加载 / 保存失败），nil = 正常。
    /// 之前这两个错误只落在日志里，用户看到的是「列表莫名变空」；
    /// reload 后与每次 store 变更后核对，非 nil 时在列表顶部展示一行。
    @Published var storeWarning: String?
    var onConnect: ((SavedHost) -> Void)?

    /// 默认挂真实存储；测试注入临时目录的实例，避免碰用户真实列表。
    private let store: HostStore
    init(store: HostStore = HostStore.shared) {
        self.store = store
    }
    private let browser = BonjourBrowser()
    private let linkMonitor = LinkPathMonitor()
    private var discovered: [DiscoveredHost] = []
    /// 本会话被「删除」按掉的发现行（存储里没有它，删除只能是不再展示）。
    private var dismissedDiscoveries: Set<String> = []
    /// 程序化恢复选中不应被当成用户选择持久化。
    private var restoringSelection = false

    func startDiscovery() {
        browser.onChange = { [weak self] hosts in
            guard let self else { return }
            DispatchQueue.main.async {
                self.discovered = hosts
                self.rebuildRows()
            }
        }
        browser.start()
        linkMonitor.onSnapshot = { [weak self] snap in
            guard let self else { return }
            DispatchQueue.main.async {
                // 链路上线/掉线只影响展示口径；桥/有线在线时自动重浏览一次。
                if snap.hasSupportedLink { self.browser.start() }
            }
        }
        linkMonitor.start()
    }

    func stopDiscovery() {
        browser.stop()
        linkMonitor.stop()
    }

    func reload() {
        store.reload()
        refreshStoreWarning()
        // The restore below must not be persisted back as if the user had
        // selected a row.
        let preferred = Prefs.lastSelectedHostID.flatMap(UUID.init(uuidString:))
        restoringSelection = true
        defer { restoringSelection = false }
        rebuildRows()
        if let preferred, let index = store.hosts.firstIndex(where: { $0.id == preferred }) {
            // A relaunch or a return from a session puts the highlight back on
            // the last selected host, so 连接 is one Return away.
            selection = rows[index].id
            log("host list: restored selection to row \(index) (\(store.hosts[index].name))")
        } else {
            selection = nil
        }
    }

    /// reload 后与每次 store 变更后核对两个错误标记；可能同时存在，合并展示。
    /// 本类所有 store 变更（addSelected/applyEditor/removeSelected）之后都会
    /// 走 reload，这里再显式补一次核对，防止未来新增变更路径漏掉刷新。
    private func refreshStoreWarning() {
        assert(Thread.isMainThread, "HostListModel 状态只在主线程更新")
        var reasons: [String] = []
        if let error = store.lastLoadError { reasons.append(error) }
        if let error = store.lastPersistError { reasons.append(error) }
        storeWarning = reasons.isEmpty
            ? nil
            : L.f("client.hosts.storeWarning", reasons.joined(separator: "；"))
    }

    private func rebuildRows() {
        var r: [HostRow] = []
        let nearby = DiscoveredHost.displayOrder(discovered)
        for h in store.hosts {
            // 同一台机器的发现行并到保存行上；保存行借用链路/QUIC 信息显示「在线」。
            let online = nearby.first { HostListController.isSameMachine(h, $0) }
            r.append(HostRow(id: h.id.uuidString, saved: h, nearby: nil,
                             online: online.map { ($0.link, $0.quic) }))
        }
        for d in nearby where !store.hosts.contains(where: { HostListController.isSameMachine($0, d) })
            && !dismissedDiscoveries.contains(HostListController.dismissalKey(d)) {
            r.append(HostRow(id: "nearby:\(HostListController.dismissalKey(d))",
                             saved: nil, nearby: d, online: nil))
        }
        rows = r
    }

    /// 用户驱动的选中变化；reload 的恢复不经过这里。
    func selectionDidChange(_ id: String?) {
        guard !restoringSelection else { return }
        selection = id
        Prefs.lastSelectedHostID = rows.first { $0.id == id }?.saved?.id.uuidString
    }

    private var selectedRow: HostRow? { rows.first { $0.id == selection } }
    private var selectedHost: SavedHost? { selectedRow?.saved }
    private var selectedNearby: DiscoveredHost? { selectedRow?.nearby }

    // MARK: - Actions

    /// 由 Bonjour 附近发现记录构造直连临时 SavedHost：若对端广播支持 QUIC
    /// （`d.quic == true`），默认采用 `.auto`（优先 QUIC，不可用时显式降级 TCP），
    /// 不再留 `nil` 静默落回 TCP。
    static func transientHost(for discovered: DiscoveredHost, pskAccount: String?) -> SavedHost {
        SavedHost(name: discovered.name, host: discovered.host, port: discovered.port,
                  pskAccount: pskAccount,
                  width: nil, height: nil,
                  transport: discovered.quic ? ServerTransportChoice.auto.rawValue : nil)
    }

    /// 「+」保存附近主机用的记录：在 transientHost 基础上补指纹前缀。保存与双击
    /// 直连共用同一 transport 规则，避免保存后回落 TCP。
    static func nearbySavedHost(for discovered: DiscoveredHost, pskAccount: String?) -> SavedHost {
        var host = transientHost(for: discovered, pskAccount: pskAccount)
        host.lastSeenFingerprint = discovered.fingerprintPrefix.isEmpty ? nil : discovered.fingerprintPrefix
        return host
    }

    /// 双击/回车连接。附近行双击 = 直连：包成临时 SavedHost 走既有连接流程
    /// （没有存过钥匙的会在认证时被拒，与手动填 IP 一致）。
    func connectSelected() {
        if let d = selectedNearby {
            guard !d.host.isEmpty else { return }
            let account = "\(d.host):\(d.port)"
            let psk = HostSecrets.get(account: account) != nil ? account : nil
            let transient = Self.transientHost(for: d, pskAccount: psk)
            Prefs.lastSelectedHostID = nil
            onConnect?(transient)
            return
        }
        guard let host = selectedHost ?? store.hosts.first else { return }
        // The keyboard path (Return with no selection) connects to the first
        // host without a visible selection; remember it too.
        Prefs.lastSelectedHostID = host.id.uuidString
        onConnect?(host)
    }

    /// + 键：选中的是附近行时把它存成正式主机（预填 + 记指纹，存完立刻能
    /// 对账去重）；否则进编辑器。
    func addSelected() {
        if let d = selectedNearby, !d.host.isEmpty {
            let account = "\(d.host):\(d.port)"
            let psk = HostSecrets.get(account: account) != nil ? account : nil
            // 与双击直连共用同一构造：支持 QUIC 的附近主机保存后同样默认 auto。
            let added = store.add(Self.nearbySavedHost(for: d, pskAccount: psk))
            refreshStoreWarning()
            Prefs.lastSelectedHostID = added.id.uuidString
            reload()
            return
        }
        presentEditor(host: nil)
    }

    func editSelected() {
        guard let host = selectedHost else { return }
        presentEditor(host: host)
    }

    /// 删除：保存行从存储移除；附近行本会话不再展示（存储里没有这条数据）。
    func removeSelected() {
        if let host = selectedHost {
            store.remove(id: host.id)
            refreshStoreWarning()
            reload()
            return
        }
        if let d = selectedNearby {
            dismissedDiscoveries.insert(HostListController.dismissalKey(d))
            rebuildRows()
            // 只动视觉选择；记住的保存行 id 不擦（下次 reload 照常恢复高亮）。
            selection = nil
            log("host list: dismissed discovery \(d.name) for this session")
        }
    }

    func presentEditor(host: SavedHost?) {
        editor = HostEditorDraft(host: host)
    }

    /// 编辑表单 OK。保存语义与旧 presentEditor 逐段一致；返回 false 表示
    /// 用户在自定义分辨率对话框里取消（sheet 保持打开）。
    @discardableResult
    func applyEditor(_ draft: HostEditorDraft) -> Bool {
        let host = draft.original
        let port = UInt16(draft.port) ?? 7474
        // 自定义分辨率：选了「添加自定义分辨率」再点 OK 才询问 W×H。
        var size: (Int, Int)
        if draft.resolutionKey == HostEditorDraft.customResolutionKey {
            guard let custom = askForCustomResolution() else { return false }
            size = custom
            HostListController.rememberCustomResolution(custom)
        } else if let parsed = DisplaySize.parse(draft.resolutionKey) {
            size = (parsed.width, parsed.height)
        } else {
            size = HostListController.defaultSize
        }
        let name = draft.name.isEmpty ? draft.host : draft.name
        let account = "\(draft.host):\(port)"
        // `K7M3-P9QX`、`k7m3 p9qx` 与 `k7m3p9qx` 是同一个密码，文件存规范形。
        let keyText = PSK.isGeneratedPassword(draft.keyText)
            ? PSK.normalize(draft.keyText)
            : draft.keyText
        // 改密钥前的旧钥匙（指纹作废判定用；下面的 HostSecrets.set 会覆盖它）。
        let previousKey = host?.pskAccount.flatMap { HostSecrets.get(account: $0) } ?? ""
        let hasKey = !keyText.isEmpty
        if hasKey {
            // 密钥文件写失败时不能把主机指向不存在的密钥（下一次连接会报
            // missing key），也不应删掉旧密钥：保持编辑面板打开并提示。
            guard HostSecrets.set(keyText, account: account) else {
                presentKeySaveError()
                return false
            }
        } else if let old = host?.pskAccount {
            HostSecrets.delete(account: old)
        }
        let keyAccount = hasKey ? account : nil
        // 剪贴板与断线锁屏是会话/离场属性，全局保存；色域改变的是被控端的
        // 采集，按主机保存。
        Prefs.clipboard = draft.clipboard
        Prefs.lockOnDisconnect = draft.lock
        let color = draft.colorWide ? ColorMode.wide.rawValue : ColorMode.standard.rawValue
        if var existing = host {
            // 端点或密钥变了，旧指纹不再代表这台机器——清掉，等下一次握手
            // 成功再回填，免得拿旧指纹把别的发现行误并进来。
            if existing.host != draft.host || existing.port != port || previousKey != keyText {
                existing.lastSeenFingerprint = nil
            }
            existing.name = name
            existing.host = draft.host
            existing.port = port
            existing.width = size.0
            existing.height = size.1
            existing.pskAccount = keyAccount
            existing.forwardInput = draft.forwardInput
            existing.audio = draft.audio
            existing.mic = draft.mic
            existing.transport = draft.transport
            existing.color = color
            store.update(existing)
            refreshStoreWarning()
            Prefs.lastSelectedHostID = existing.id.uuidString
        } else {
            let added = store.add(SavedHost(name: name, host: draft.host, port: port,
                                            pskAccount: keyAccount,
                                            width: size.0, height: size.1,
                                            forwardInput: draft.forwardInput, audio: draft.audio,
                                            mic: draft.mic,
                                            color: color, transport: draft.transport))
            refreshStoreWarning()
            Prefs.lastSelectedHostID = added.id.uuidString
        }
        editor = nil
        // The row just written becomes the remembered selection, so the reload
        // below highlights it — and a later relaunch does the same.
        reload()
        return true
    }

    private func presentKeySaveError() {
        let alert = NSAlert()
        alert.messageText = L.t("client.hosts.keySaveFailed")
        alert.addButton(withTitle: L.t("common.ok"))
        alert.runModal()
    }

    /// Asks for an explicit W×H. Returns nil when cancelled or invalid.
    private func askForCustomResolution() -> (Int, Int)? {
        let alert = NSAlert()
        alert.messageText = L.t("client.hosts.addResolution")
        alert.addButton(withTitle: L.t("common.ok"))
        alert.addButton(withTitle: L.t("common.cancel"))
        let widthField = NSTextField(string: String(HostListController.defaultSize.0))
        let heightField = NSTextField(string: String(HostListController.defaultSize.1))
        alert.accessoryView = ServerSettingsModel.widthHeightForm(width: widthField, height: heightField)
        guard alert.runModal() == .alertFirstButtonReturn,
              let size = DisplaySize.parse("\(widthField.stringValue)x\(heightField.stringValue)")
        else { return nil }
        return (size.width, size.height)
    }
}

/// 编辑 sheet 的可编辑字段（引用语义承载绑定；OK 时由 applyEditor 整体回交）。
final class HostEditorDraft: ObservableObject, Identifiable {
    static let customResolutionKey = "__custom__"
    let id = UUID()
    /// nil = 新增。
    let original: SavedHost?
    @Published var name: String
    @Published var host: String
    @Published var port: String
    @Published var resolutionKey: String
    @Published var keyText: String
    @Published var colorWide: Bool
    @Published var forwardInput: Bool
    @Published var audio: Bool
    @Published var mic: Bool
    @Published var clipboard: Bool
    @Published var lock: Bool
    /// 每主机传输："tcp"（默认）/ "quic"（严格）/ "auto"（QUIC 优先回退）。
    /// QUIC 会话不经 SessionCipher（T3 单层加密），大帧解密页错误病理不适用。
    @Published var transport: String

    init(host: SavedHost?) {
        original = host
        name = host?.name ?? ""
        self.host = host?.host ?? Prefs.host
        port = String(host?.port ?? UInt16(Prefs.port))
        // Concrete resolutions only: what you see is what gets saved. The
        // editor appends the current size to the catalog when it is a custom
        // one remembered earlier；选「添加自定义分辨率」则保存时询问 W×H。
        let options = HostListController.resolutionOptions()
        let current = (host?.width.flatMap { w in host?.height.map { (w, $0) } })
            ?? HostListController.defaultSize
        resolutionKey = "\(current.0)x\(current.1)"
        keyText = host?.pskAccount.flatMap { HostSecrets.get(account: $0) } ?? ""
        colorWide = (host?.color ?? 0) == ColorMode.wide.rawValue
        forwardInput = host?.forwardInput ?? Prefs.forwardInput
        audio = host?.audio ?? Prefs.audio
        mic = host?.mic ?? Prefs.mic
        clipboard = Prefs.clipboard
        lock = Prefs.lockOnDisconnect
        transport = host?.transport ?? "tcp"
    }
}

/// 列表内容视图。底部按钮组与旧版一致：+ / 编辑 / 删除 / 版本 / 连接（回车）。
struct HostListView: View {
    @ObservedObject var model: HostListModel

    var body: some View {
        VStack(spacing: 10) {
            // 存储读写警示（损坏/保存失败）：一行与 keyHint 同字号的提示行，
            // 放在列表上方让用户第一眼看到「列表为什么变了」。
            if let warning = model.storeWarning {
                Text(warning)
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
            }
            if model.rows.isEmpty {
                Text(L.t("client.hosts.empty"))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // 选中不走 List(selection:)：macOS SwiftUI List 的选中机制与行
                // 手势互斥且行为随版本漂移（onTapGesture 与 simultaneousGesture
                // 两种形态都实测吞掉单击选中，2026-12-09/10）。这里显式接管
                // 全部交互——单击选中、双击直连，高亮用 listRowBackground 手绘，
                // model.selection 是唯一事实源。失去的只有 List 内建的方向键
                // 移动选中（回车连接走 connect 按钮的 defaultAction 不受影响）。
                List {
                    ForEach(model.rows) { row in
                        rowView(row)
                            .contentShape(Rectangle())
                            .onTapGesture(count: 1) { model.selectionDidChange(row.id) }
                            .onTapGesture(count: 2) { model.connectSelected() }
                            .listRowBackground(
                                RoundedRectangle(cornerRadius: 5)
                                    .fill(row.id == model.selection
                                          ? Color(nsColor: .selectedContentBackgroundColor).opacity(0.8)
                                          : Color.clear)
                            )
                    }
                }
                .listStyle(.inset)
                .padding(.horizontal, 12)
                .contentShape(Rectangle())
                .onTapGesture { model.selectionDidChange(nil) }
            }
            HStack(spacing: 8) {
                Button { model.addSelected() } label: { Image(systemName: "plus") }
                    .buttonStyle(.bordered)
                    .help(L.t("client.hosts.add"))
                Button(L.t("client.hosts.edit")) { model.editSelected() }
                    .buttonStyle(.bordered)
                Button(L.t("client.hosts.remove")) { model.removeSelected() }
                    .buttonStyle(.bordered)
                Spacer()
                Text("BoltKVM \(AppVersion.display)")
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(.secondary)
                Button(L.t("client.button.connect")) { model.connectSelected() }
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.rows.isEmpty)
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
        }
        .padding(.top, 10)
        .sheet(item: $model.editor) { draft in
            HostEditorView(draft: draft, model: model)
        }
    }

    /// 行视图：名字 + 明细两行；明细文案与旧版逐字一致（含在线/附近标记）。
    @ViewBuilder private func rowView(_ row: HostRow) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if let host = row.saved {
                Text(host.name).font(.system(size: 13, weight: .medium))
                Text(Self.savedDetail(host, online: row.online))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            } else if let d = row.nearby {
                Text("（附近）\(d.name)").font(.system(size: 13, weight: .regular))
                Text(Self.nearbyDetail(d))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
    }

    private static func savedDetail(_ host: SavedHost,
                                    online: (link: LinkKind, quic: Bool)?) -> String {
        let size = host.width.flatMap { w in host.height.map { "\(w)×\($0)" } } ?? "—"
        var detailText = "\(host.host):\(host.port) · \(size)"
        // 发现行已并到这一行：把「在线」写在这里，用户就不会再去找那条
        // 已经消失的（附近）行。
        if let online {
            detailText += " · 在线 \(online.quic ? "QUIC · " : "")\(online.link.displayName)"
        }
        return detailText
    }

    private static func nearbyDetail(_ d: DiscoveredHost) -> String {
        // Wi-Fi/未知链路不参与自动直连，列表里照样显示（用户自己判断）。
        let auto = d.link.autoSelectRank != nil ? "" : "（不自动直连）"
        return "\(d.host.isEmpty ? "地址待解析" : "\(d.host):\(d.port)") · \(d.link.displayName)\(d.quic ? " · QUIC" : "")\(auto) · 指纹 \(d.fingerprintPrefix)"
    }
}

/// 主机编辑 sheet：名称/地址/端口/分辨率/密钥/色域 + 输入/音频/剪贴板/锁屏。
struct HostEditorView: View {
    @ObservedObject var draft: HostEditorDraft
    @ObservedObject var model: HostListModel
    private let optionKeys: [String]

    init(draft: HostEditorDraft, model: HostListModel) {
        self.draft = draft
        self.model = model
        var opts = HostListController.resolutionOptions()
        if let current = DisplaySize.parse(draft.resolutionKey),
           !opts.contains(where: { $0.0 == current.width && $0.1 == current.height }) {
            opts.append((current.width, current.height))
        }
        optionKeys = opts.map { "\($0.0)x\($0.1)" }
    }

    var body: some View {
        VStack(spacing: 12) {
            Form {
                LabeledRow(label: L.t("client.hosts.name")) {
                    TextField("", text: $draft.name, prompt: Text(L.t("client.label.hostName")))
                }
                LabeledRow(label: L.t("client.label.host")) {
                    TextField("", text: $draft.host, prompt: Text(L.t("client.label.host")))
                }
                LabeledRow(label: L.t("client.label.port")) {
                    TextField("", text: $draft.port, prompt: Text(L.t("client.label.port")))
                }
                LabeledRow(label: L.t("client.hosts.resolution")) {
                    Picker("", selection: $draft.resolutionKey) {
                        ForEach(optionKeys, id: \.self) { key in
                            Text(HostListController.sizeTitle(
                                DisplaySize.parse(key).map { ($0.width, $0.height) }
                                    ?? HostListController.defaultSize))
                                .tag(key)
                        }
                        Text(L.t("client.hosts.addResolution"))
                            .tag(HostEditorDraft.customResolutionKey)
                    }
                    .labelsHidden()
                    .frame(width: 240)
                }
                LabeledRow(label: L.t("client.label.key")) {
                    SecureField("", text: $draft.keyText, prompt: Text(L.t("client.placeholder.key")))
                }
                LabeledRow(label: L.t("client.hosts.color")) {
                    Picker("", selection: $draft.colorWide) {
                        Text(L.t("client.color.standard")).tag(false)
                        Text(L.t("client.color.wide")).tag(true)
                    }
                    .labelsHidden()
                    .frame(width: 240)
                }
                Toggle(L.t("client.check.input"), isOn: $draft.forwardInput)
                Toggle(L.t("client.check.audio"), isOn: $draft.audio)
                Toggle(L.t("client.check.mic"), isOn: $draft.mic)
                Toggle(L.t("client.check.clipboard"), isOn: $draft.clipboard)
                Toggle(L.t("client.check.lockScreen"), isOn: $draft.lock)
                LabeledRow(label: L.t("client.hosts.transport")) {
                    // QUIC（严格）：会话不经 SessionCipher（T3 单层加密），
                    // 大帧解密页错误病理（2026-12-10 卡顿根因）不适用；失败
                    // 不回退 TCP（明确性优先）。auto：QUIC 优先回退 TCP。
                    Picker("", selection: $draft.transport) {
                        Text("TCP").tag("tcp")
                        Text("QUIC").tag("quic")
                        Text(L.t("client.transport.auto")).tag("auto")
                    }
                    .labelsHidden()
                    .frame(width: 240)
                }
            }
            Text(L.t("client.hosts.keyHint"))
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(L.t("common.cancel")) { model.editor = nil }
                    .buttonStyle(.bordered)
                Button(L.t("common.ok")) { model.applyEditor(draft) }
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .padding(16)
        .frame(width: 460)
    }
}

/// The connection list (R1): saved remote Macs, with add / edit / delete and
/// double-click to connect. Bonjour 自动发现行（带链路类型标记）并进保存行展示；
/// 广播端在被控端（--advertise 显式开启），本类只浏览，不注册任何服务。
final class HostListController: NSWindowController {
    /// Called when the user picks a host to connect to.
    var onConnect: ((SavedHost) -> Void)?
    /// Called when the list window closes and nothing else is open.
    var onClosed: (() -> Void)?

    private let model = HostListModel()

    init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 380),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered,
                              defer: false)
        window.title = "\(L.t("client.hosts.title"))  ·  \(AppVersion.display)"
        window.isReleasedWhenClosed = false
        window.center()
        super.init(window: window)
        model.onConnect = { [weak self] host in self?.onConnect?(host) }
        window.delegate = self
        window.contentView = NSHostingView(rootView: HostListView(model: model))
        reload()
        model.startDiscovery()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not supported") }

    func reload() { model.reload() }

    /// 启动参数 --connect-last 用：等价于在列表里点「连接」当前选中项。
    func connectSelected() { model.connectSelected() }

    // MARK: - 纯函数（HostListDedupTests 钉住；编辑面板与被控端面板共用）

    /// 3008×1692 is the virtual display the mini runs today; a new entry starts
    /// from it instead of a meaningless "default".
    static let defaultSize = (3008, 1692)

    /// The one catalog shared with the controlled Mac's menu: built-in presets
    /// plus the custom sizes remembered on this Mac.
    static func resolutionOptions() -> [(Int, Int)] {
        Prefs.displayOptions
    }

    static func rememberCustomResolution(_ size: (Int, Int)) {
        Prefs.rememberDisplaySize(size)
    }

    static func sizeTitle(_ size: (Int, Int)) -> String {
        Prefs.displayTitle("\(size.0)x\(size.1)")
    }

    /// 发现行删除/对账共用的稳定身份键：只取 名字|指纹。地址解析（host 从空
    /// 到有 IP）会变，不附；SRV 端口回填（7474→7475 之类）会变，也不附。
    /// 名字由 dnssd 保证唯一（同名服务自动改名）。
    static func dismissalKey(_ d: DiscoveredHost) -> String {
        "\(d.name)|\(d.fingerprintPrefix)"
    }

    /// 发现行与保存行是否同一台机器。判据两条，任一成立即同机：
    /// ① host:port 精确相等（发现行解析出了地址时）；
    /// ② PSK 指纹前缀相等——指纹由握手成功时记下的派生密钥算出，与被控端
    ///    广播的 TXT `fp` 同源，与「解析出哪个接口的 IP」无关。纯函数，单测直喂。
    static func isSameMachine(_ saved: SavedHost, _ nearby: DiscoveredHost) -> Bool {
        if saved.host == nearby.host, saved.port == nearby.port { return true }
        guard let seen = saved.lastSeenFingerprint, !seen.isEmpty,
              !nearby.fingerprintPrefix.isEmpty else { return false }
        return seen == nearby.fingerprintPrefix
    }
}

extension HostListController: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        // 停浏览/链路监视，别让它们挂在已关闭的窗口后面。
        model.stopDiscovery()
        onClosed?()
    }
}
