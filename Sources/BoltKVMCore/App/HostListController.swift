import AppKit

/// The connection list (R1): saved remote Macs, with add / edit / delete and
/// double-click to connect. Replaces the old "launch straight into an empty
/// video window" flow.
///
/// T10：列表下半段是 Bonjour 自动发现（`_boltkvm._udp`，带链路类型标记）。
/// 排序沿用「永不自动选 Wi-Fi」：Wi-Fi/未知链路沉底展示但不参与自动直连，
/// 雷雳桥 > 有线。发现行双击直连（预填 host/port 走既有连接流程，手动填
/// IP 与 `--bind` 全保留）；+ 键在选中发现行时把它存成正式主机。
/// 广播端在被控端（--advertise 显式开启）；本类只浏览，不注册任何服务。
final class HostListController: NSWindowController, NSTableViewDataSource, NSTableViewDelegate {
    /// Called when the user picks a host to connect to.
    var onConnect: ((SavedHost) -> Void)?
    /// Called when the list window closes and nothing else is open.
    var onClosed: (() -> Void)?

    private let store = HostStore.shared
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private let emptyLabel = NSTextField(labelWithString: L.t("client.hosts.empty"))
    private let versionLabel = NSTextField(labelWithString: "BoltKVM \(AppVersion.display)")
    /// T10: Bonjour browse + link monitor. Callbacks arrive on private
    /// queues; they hop to the main queue before touching the table.
    private let browser = BonjourBrowser()
    private let linkMonitor = LinkPathMonitor()
    private var discovered: [DiscoveredHost] = []
    /// Table rows: saved hosts first, then the discovered ones. nil/nil never
    /// occurs (the empty state is handled by emptyLabel). `online` 是并到保存行
    /// 上的发现信息（同一台机器只出现一行，见 `isSameMachine`）。
    private var rows: [(saved: SavedHost?, nearby: DiscoveredHost?,
                        online: (link: LinkKind, quic: Bool)?)] = []
    /// Guard for programmatic selection changes: `reload()`'s restore must not
    /// be persisted back as if the user had selected (or deselected) a row.
    private var restoringSelection = false

    init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 380),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered,
                              defer: false)
        window.title = "\(L.t("client.hosts.title"))  ·  \(AppVersion.display)"
        window.isReleasedWhenClosed = false
        window.center()
        super.init(window: window)
        window.delegate = self
        buildUI()
        reload()
        startDiscovery()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not supported") }

    /// T10: browse `_boltkvm._udp` and watch link up/down. Purely passive —
    /// nothing is registered here. The browse callback fires on the browser's
    /// queue; only the row model is touched there and the table reload is
    /// dispatched to main.
    private func startDiscovery() {
        browser.onChange = { [weak self] hosts in
            guard let self else { return }
            DispatchQueue.main.async {
                self.discovered = hosts
                self.rebuildRows()
                self.table.reloadData()
            }
        }
        browser.start()
        linkMonitor.onSnapshot = { [weak self] snap in
            guard let self else { return }
            DispatchQueue.main.async {
                // 链路上线/掉线只影响展示口径（刷新一次排序）；发现列表本身
                // 由 mDNS 事件驱动。桥/有线在线时自动重浏览一次，加快收敛。
                if snap.hasSupportedLink { self.browser.start() }
            }
        }
        linkMonitor.start()
    }

    /// 本会话被「删除」按掉的发现行。发现行不是保存数据（存储里没有它），
    /// 删除只能是「不再展示」：键取 名字|指纹——地址解析（host 从空到有 IP）
    /// 与 SRV 端口回填（7474→7475 之类）都不改键，不会刚按掉就被解析回填又
    /// 冒出来；dnssd 对同名服务自动改名，实际不会撞键。下次打开列表若它还在
    /// 广播且没能并进保存行（见 isSameMachine）会再出现；真正消灭重复行靠
    /// 对账，不靠这里。
    private var dismissedDiscoveries: Set<String> = []

    private func rebuildRows() {
        var r: [(saved: SavedHost?, nearby: DiscoveredHost?, online: (link: LinkKind, quic: Bool)?)] = []
        let nearby = DiscoveredHost.displayOrder(discovered)
        for h in store.hosts {
            // 同一台机器的发现行并到保存行上（不再多出第二行），保存行借用
            // 发现到的链路/QUIC 信息显示「在线」。用户看到的永远是「一台机器
            // 一行」，不会再有「手动加过的那台又出现在附近」的乌龙。
            let online = nearby.first { Self.isSameMachine(h, $0) }
            r.append((saved: h, nearby: nil, online: online.map { ($0.link, $0.quic) }))
        }
        for d in nearby where !store.hosts.contains(where: { Self.isSameMachine($0, d) })
            && !dismissedDiscoveries.contains(Self.dismissalKey(d)) {
            r.append((saved: nil, nearby: d, online: nil))
        }
        rows = r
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
    ///    广播的 TXT `fp` 同源，与「解析出哪个接口的 IP」无关（地址待解析、
    ///    或桥/Wi-Fi 两个 IP 指向同一台机器时仍然认得出）。纯函数，单测直喂。
    static func isSameMachine(_ saved: SavedHost, _ nearby: DiscoveredHost) -> Bool {
        if saved.host == nearby.host, saved.port == nearby.port { return true }
        guard let seen = saved.lastSeenFingerprint, !seen.isEmpty,
              !nearby.fingerprintPrefix.isEmpty else { return false }
        return seen == nearby.fingerprintPrefix
    }

    private func buildUI() {
        guard let content = window?.contentView else { return }

        let column = NSTableColumn(identifier: .init("host"))
        column.title = L.t("client.hosts.column")
        column.width = 520
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = 44
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(connectSelected)
        table.style = .inset

        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let add = NSButton(image: NSImage(systemSymbolName: "plus", accessibilityDescription: nil) ?? NSImage(),
                           target: self, action: #selector(addHost))
        add.bezelStyle = .texturedRounded
        let edit = NSButton(title: L.t("client.hosts.edit"), target: self, action: #selector(editHost))
        edit.bezelStyle = .rounded
        let remove = NSButton(title: L.t("client.hosts.remove"), target: self, action: #selector(removeHost))
        remove.bezelStyle = .rounded
        let connect = NSButton(title: L.t("client.button.connect"), target: self, action: #selector(connectSelected))
        connect.bezelStyle = .rounded
        connect.keyEquivalent = "\r"

        versionLabel.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        versionLabel.textColor = .secondaryLabelColor
        versionLabel.setContentHuggingPriority(.required, for: .horizontal)
        versionLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        let buttons = NSStackView(views: [add, edit, remove, NSView(), versionLabel, connect])
        buttons.orientation = .horizontal
        buttons.spacing = 8
        buttons.translatesAutoresizingMaskIntoConstraints = false

        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false

        content.addSubview(scroll)
        content.addSubview(buttons)
        content.addSubview(emptyLabel)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: content.topAnchor, constant: 10),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            scroll.bottomAnchor.constraint(equalTo: buttons.topAnchor, constant: -10),
            buttons.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            buttons.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            buttons.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
            emptyLabel.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
        ])
    }

    func reload() {
        store.reload()
        // Capture the remembered row before reloadData: some AppKit paths drop
        // the selection while a table reloads and report it as a change, which
        // must not erase the stored id before the restore below reads it.
        let preferred = Prefs.lastSelectedHostID.flatMap(UUID.init(uuidString:))
        restoringSelection = true
        defer { restoringSelection = false }
        rebuildRows()
        table.reloadData()
        emptyLabel.isHidden = !rows.isEmpty
        if let preferred, let row = store.hosts.firstIndex(where: { $0.id == preferred }) {
            // A relaunch or a return from a session puts the highlight back on
            // the last selected host, so 连接 is one Return away from the
            // machine just used.
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            table.scrollRowToVisible(row)
            log("host list: restored selection to row \(row) (\(store.hosts[row].name))")
        } else {
            // No remembered row (first launch, or the host was deleted): the old
            // behaviour of preselecting nothing stands.
            table.deselectAll(nil)
        }
    }

    // MARK: - Table

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let entry = rows[row]
        let view = NSTableCellView()
        let name: NSTextField
        let detail: NSTextField
        if let host = entry.saved {
            name = NSTextField(labelWithString: host.name)
            name.font = .systemFont(ofSize: 13, weight: .medium)
            let size = host.width.flatMap { w in host.height.map { "\(w)×\($0)" } } ?? "—"
            var detailText = "\(host.host):\(host.port) · \(size)"
            // 发现行已并到这一行：把「在线」写在这里，用户就不会再去找那条
            // 已经消失的（附近）行。
            if let online = entry.online {
                let quicMark = online.quic ? "QUIC · " : ""
                detailText += " · 在线 \(quicMark)\(online.link.displayName)"
            }
            detail = NSTextField(labelWithString: detailText)
        } else if let d = entry.nearby {
            // 发现行：名字带（附近）标记，链路类型 + QUIC 能力随行展示。
            // Wi-Fi/未知链路不参与自动直连，列表里照样显示（用户自己判断）。
            name = NSTextField(labelWithString: "（附近）\(d.name)")
            name.font = .systemFont(ofSize: 13, weight: .regular)
            let auto = d.link.autoSelectRank != nil ? "" : "（不自动直连）"
            let quicMark = d.quic ? " · QUIC" : ""
            detail = NSTextField(labelWithString: "\(d.host.isEmpty ? "地址待解析" : "\(d.host):\(d.port)") · \(d.link.displayName)\(quicMark)\(auto) · 指纹 \(d.fingerprintPrefix)")
        } else {
            return nil
        }
        detail.font = .systemFont(ofSize: 11)
        detail.textColor = .secondaryLabelColor
        let stack = NSStackView(views: [name, detail])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 6),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -6),
        ])
        return view
    }

    /// 选中行对应的保存主机（附近行没有）。
    private var selectedHost: SavedHost? {
        let row = table.selectedRow
        guard row >= 0, row < rows.count, let host = rows[row].saved else { return nil }
        return host
    }

    /// 选中行对应的发现主机（保存行没有）。
    private var selectedNearby: DiscoveredHost? {
        let row = table.selectedRow
        guard row >= 0, row < rows.count else { return nil }
        return rows[row].nearby
    }

    /// User-driven changes (click, keyboard, ⌘-click deselection) update the
    /// remembered host; the guarded restore inside `reload()` does not.
    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !restoringSelection else { return }
        Prefs.lastSelectedHostID = selectedHost?.id.uuidString
    }

    // MARK: - Actions

    @objc private func connectSelected() {
        // 附近行双击 = 直连：把发现到的 host/port 包成临时 SavedHost 走既有
        // 连接流程（密钥按 host:port 账户取；没有存过钥匙的会在认证时被拒，
        // 与手动填 IP 的行为一致）。
        if let d = selectedNearby {
            guard !d.host.isEmpty else { return }
            let account = "\(d.host):\(d.port)"
            let transient = SavedHost(name: d.name, host: d.host, port: d.port,
                                      pskAccount: HostSecrets.get(account: account) != nil ? account : nil,
                                      width: nil, height: nil)
            Prefs.lastSelectedHostID = nil
            onConnect?(transient)
            return
        }
        guard let host = selectedHost ?? store.hosts.first else { return }
        // The keyboard path (Return with no selection) connects to the first
        // host without a visible selection; remember it too, so the reopened
        // list highlights whichever machine the session actually went to.
        Prefs.lastSelectedHostID = host.id.uuidString
        onConnect?(host)
    }

    @objc private func addHost() {
        // 选中的是附近行：+ 把它存成正式主机（预填 host/port/名字）。广播里
        // 带的指纹一并记下——它就是这台机器的身份，存完立刻能对账去重，不必
        // 等一次握手。
        if let d = selectedNearby, !d.host.isEmpty {
            let account = "\(d.host):\(d.port)"
            let added = store.add(SavedHost(name: d.name, host: d.host, port: d.port,
                                            pskAccount: HostSecrets.get(account: account) != nil ? account : nil,
                                            lastSeenFingerprint: d.fingerprintPrefix.isEmpty ? nil : d.fingerprintPrefix))
            Prefs.lastSelectedHostID = added.id.uuidString
            reload()
            return
        }
        presentEditor(host: nil)
    }

    @objc private func editHost() {
        guard let host = selectedHost else { return }
        presentEditor(host: host)
    }

    @objc private func removeHost() {
        if let host = selectedHost {
            store.remove(id: host.id)
            reload()
            return
        }
        // 附近行：存储里没有这条数据，删除 = 本会话不再展示（见
        // dismissedDiscoveries）。之前这里是静默 return，按钮按下去毫无
        // 反应，像坏了（0.19.0 主控端实测反馈）。
        if let d = selectedNearby {
            dismissedDiscoveries.insert(Self.dismissalKey(d))
            rebuildRows()
            table.reloadData()
            emptyLabel.isHidden = !rows.isEmpty
            // 只动视觉选择；记住的保存行 id 不擦（下次 reload 照常恢复高亮）。
            table.deselectAll(nil)
            log("host list: dismissed discovery \(d.name) for this session")
        }
    }


    // MARK: - Resolutions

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

    /// Asks for an explicit W×H. Returns nil when cancelled or invalid.
    private func askForCustomResolution() -> (Int, Int)? {
        let alert = NSAlert()
        alert.messageText = L.t("client.hosts.addResolution")
        alert.addButton(withTitle: L.t("common.ok"))
        alert.addButton(withTitle: L.t("common.cancel"))
        let widthField = NSTextField(string: String(HostListController.defaultSize.0))
        let heightField = NSTextField(string: String(HostListController.defaultSize.1))
        let form = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 72))
        for (index, pair) in [(L.t("client.hosts.width"), widthField), (L.t("client.hosts.height"), heightField)].enumerated() {
            let label = NSTextField(labelWithString: pair.0)
            label.alignment = .right
            label.frame = NSRect(x: 0, y: 46 - index * 32, width: 70, height: 22)
            form.addSubview(label)
            pair.1.frame = NSRect(x: 80, y: 45 - index * 32, width: 200, height: 24)
            form.addSubview(pair.1)
        }
        alert.accessoryView = form
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        guard let size = DisplaySize.parse("\(widthField.stringValue)x\(heightField.stringValue)") else {
            return nil
        }
        return (size.width, size.height)
    }

    private func presentEditor(host: SavedHost?) {
        let alert = NSAlert()
        alert.messageText = host == nil ? L.t("client.hosts.add") : L.t("client.hosts.edit")
        alert.informativeText = L.t("client.hosts.keyHint")
        alert.addButton(withTitle: L.t("common.ok"))
        alert.addButton(withTitle: L.t("common.cancel"))

        let nameField = NSTextField(string: host?.name ?? "")
        nameField.placeholderString = L.t("client.label.hostName")
        let hostField = NSTextField(string: host?.host ?? Prefs.host)
        hostField.placeholderString = L.t("client.label.host")
        let portValue: UInt16 = host?.port ?? UInt16(Prefs.port)
        let portField = NSTextField(string: String(portValue))
        portField.placeholderString = L.t("client.label.port")
        // Concrete resolutions only: no "default" entry, so what you see is what
        // gets saved. Custom sizes are remembered in UserDefaults.
        let resolution = NSPopUpButton(frame: NSRect(x: 90, y: 0, width: 240, height: 25), pullsDown: false)
        let fallback = HostListController.defaultSize
        let current = (host?.width.flatMap { w in host?.height.map { (w, $0) } }) ?? fallback
        var options = HostListController.resolutionOptions()
        if !options.contains(where: { $0.0 == current.0 && $0.1 == current.1 }) {
            options.append(current)
        }
        resolution.addItems(withTitles: options.map { Self.sizeTitle($0) })
        resolution.addItem(withTitle: L.t("client.hosts.addResolution"))
        resolution.selectItem(at: options.firstIndex { $0.0 == current.0 && $0.1 == current.1 } ?? 0)

        // Everything the session window used to carry lives here now: the key,
        // and whether this host gets keyboard/mouse and audio.
        let keyField = NSSecureTextField(string: host?.pskAccount
            .flatMap { HostSecrets.get(account: $0) } ?? "")
        keyField.placeholderString = L.t("client.placeholder.key")
        let inputCheck = NSButton(checkboxWithTitle: L.t("client.check.input"), target: nil, action: nil)
        inputCheck.state = (host?.forwardInput ?? Prefs.forwardInput) ? .on : .off
        let audioCheck = NSButton(checkboxWithTitle: L.t("client.check.audio"), target: nil, action: nil)
        audioCheck.state = (host?.audio ?? Prefs.audio) ? .on : .off
        // Global rather than per host: it is the same two machines on the same
        // link, and a clipboard is a property of the session, not of a display.
        let clipboardCheck = NSButton(checkboxWithTitle: L.t("client.check.clipboard"), target: nil, action: nil)
        clipboardCheck.state = Prefs.clipboard ? .on : .off
        // Global too: locking the controlled Mac when the session ends is a
        // property of the person leaving, not of one host (A-6).
        let lockCheck = NSButton(checkboxWithTitle: L.t("client.check.lockScreen"), target: nil, action: nil)
        lockCheck.state = Prefs.lockOnDisconnect ? .on : .off
        // Colour is per host: it changes what the *server* captures, so it
        // cannot be a global preference shared with a standard-gamut machine.
        let colorPopUp = NSPopUpButton(frame: .zero, pullsDown: false)
        colorPopUp.addItems(withTitles: [L.t("client.color.standard"), L.t("client.color.wide")])
        colorPopUp.selectItem(at: (host?.color ?? 0) == ColorMode.wide.rawValue ? 1 : 0)

        // Manual frames: an NSGridView/NSStackView accessory tripped the Swift
        // compiler here ("failed to produce diagnostic"), and this form is fixed
        // size anyway.
        var rows: [(String, NSView)] = [
            (L.t("client.hosts.name"), nameField),
            (L.t("client.label.host"), hostField),
            (L.t("client.label.port"), portField),
            (L.t("client.hosts.resolution"), resolution),
            (L.t("client.label.key"), keyField),
            (L.t("client.hosts.color"), colorPopUp),
        ]
        rows.append(("", inputCheck))
        rows.append(("", audioCheck))
        rows.append(("", clipboardCheck))
        rows.append(("", lockCheck))
        let rowHeight = 32
        let form = NSView(frame: NSRect(x: 0, y: 0, width: 360, height: CGFloat(rows.count * rowHeight + 10)))
        let formHeight = form.frame.height
        for (index, row) in rows.enumerated() {
            let y = formHeight - CGFloat((index + 1) * rowHeight) + 2
            if !row.0.isEmpty {
                let label = NSTextField(labelWithString: row.0)
                label.alignment = .right
                label.frame = NSRect(x: 0, y: y + 1, width: 82, height: 22)
                form.addSubview(label)
            }
            let control = row.1
            control.frame = NSRect(x: 90, y: y, width: 250, height: 24)
            form.addSubview(control)
        }
        alert.accessoryView = form

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let name = nameField.stringValue.isEmpty ? hostField.stringValue : nameField.stringValue
        let port = UInt16(portField.stringValue) ?? 7474
        let selectedIndex = resolution.indexOfSelectedItem
        var size = options[max(0, min(selectedIndex, options.count - 1))]
        if selectedIndex == options.count {
            guard let custom = askForCustomResolution() else { return }
            size = custom
            HostListController.rememberCustomResolution(custom)
        }
        let account = "\(hostField.stringValue):\(port)"
        // Normalise what the user typed: `K7M3-P9QX`, `k7m3 p9qx` and `k7m3p9qx`
        // are the same password, and the file should hold the canonical form.
        let keyText = PSK.isGeneratedPassword(keyField.stringValue)
            ? PSK.normalize(keyField.stringValue)
            : keyField.stringValue
        // 改密钥前的旧钥匙（指纹作废判定用；下面的 HostSecrets.set 会覆盖它）。
        let previousKey = host?.pskAccount.flatMap { HostSecrets.get(account: $0) } ?? ""
        let hasKey = !keyText.isEmpty
        if hasKey {
            HostSecrets.set(keyText, account: account)
        } else if let old = host?.pskAccount {
            HostSecrets.delete(account: old)
        }
        let keyAccount = hasKey ? account : nil
        let forwardsInput = inputCheck.state == .on
        let playsAudio = audioCheck.state == .on
        Prefs.clipboard = clipboardCheck.state == .on
        Prefs.lockOnDisconnect = lockCheck.state == .on
        let color = colorPopUp.indexOfSelectedItem == 1 ? ColorMode.wide.rawValue : ColorMode.standard.rawValue
        if var existing = host {
            // 端点或密钥变了，旧指纹不再代表这台机器（可能已指到另一台、
            // 或对端换了钥匙）——清掉，等下一次握手成功再回填，免得拿旧
            // 指纹把别的发现行误并进来。
            if existing.host != hostField.stringValue || existing.port != port || previousKey != keyText {
                existing.lastSeenFingerprint = nil
            }
            existing.name = name
            existing.host = hostField.stringValue
            existing.port = port
            existing.width = size.0
            existing.height = size.1
            existing.pskAccount = keyAccount
            existing.forwardInput = forwardsInput
            existing.audio = playsAudio
            existing.color = color
            store.update(existing)
            Prefs.lastSelectedHostID = existing.id.uuidString
        } else {
            let added = store.add(SavedHost(name: name, host: hostField.stringValue, port: port,
                                            pskAccount: keyAccount,
                                            width: size.0, height: size.1,
                                            forwardInput: forwardsInput, audio: playsAudio, color: color))
            Prefs.lastSelectedHostID = added.id.uuidString
        }
        // The row just written becomes the remembered selection, so the reload
        // below highlights it — and a later relaunch does the same.
        reload()
    }
}

extension HostListController: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        // 停浏览/链路监视，别让它们挂在已关闭的窗口后面。
        browser.stop()
        linkMonitor.stop()
        onClosed?()
    }
}
