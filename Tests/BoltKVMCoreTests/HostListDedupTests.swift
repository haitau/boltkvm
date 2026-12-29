import XCTest
@testable import BoltKVMCore

/// 主机列表的「发现行 vs 保存行」对账：同一台机器只能占一行。
/// 2026-12-08 主控端乌龙：手动加的 mini 与（附近）shawn-mini 并排出现，
/// 而（附近）那行还写着「地址待解析」，双击连不上。判据两条——host:port
/// 相等，或握手记下的 PSK 指纹前缀相等（与服务端 Bonjour 广播同源）。
final class HostListDedupTests: XCTestCase {
    /// SavedHost 的 transport 字段编码/解码往返（2026-12-10 回归：手写
    /// encode(to:) 漏掉新字段，用户设置的 QUIC 在下一次 persist 时被静默
    /// 丢弃——新字段必须同时进 CodingKeys、init(from:) 与 encode(to:)）。
    func testSavedHostTransportCodableRoundTrip() throws {
        let quic = SavedHost(name: "mini", host: "10.0.20.2", port: 7474, transport: "quic")
        let data = try JSONEncoder().encode([quic])
        let decoded = try JSONDecoder().decode([SavedHost].self, from: data)
        XCTAssertEqual(decoded.first?.transport, "quic")
        XCTAssertTrue(String(data: data, encoding: .utf8)!.contains("transport"), "编码结果必须含 transport 键")

        let legacy = SavedHost(name: "old", host: "10.0.20.2", port: 7474)
        let legacyData = try JSONEncoder().encode([legacy])
        let legacyDecoded = try JSONDecoder().decode([SavedHost].self, from: legacyData)
        XCTAssertNil(legacyDecoded.first?.transport, "未设置传输的旧主机保持 nil")
        let legacyJSON = String(data: legacyData, encoding: .utf8)!
        XCTAssertFalse(legacyJSON.contains("\"transport\""), "nil transport 不写键，保持旧文件形态")
    }

    func testSavedHostMicrophoneCodableRoundTrip() throws {
        let host = SavedHost(name: "mini", host: "192.0.2.20", port: 7474, mic: true)
        let data = try JSONEncoder().encode([host])
        let decoded = try JSONDecoder().decode([SavedHost].self, from: data)
        XCTAssertEqual(decoded.first?.mic, true)
        XCTAssertTrue(String(data: data, encoding: .utf8)!.contains("mic"))

        // Older hosts.json without the key must still decode and default to nil
        // (the global preference, off by default).
        let legacy = try JSONDecoder().decode(
            SavedHost.self,
            from: Data(#"{"id":"11111111-1111-1111-1111-111111111111","name":"old","host":"192.0.2.20","port":7474}"#.utf8))
        XCTAssertNil(legacy.mic)
    }

    private func nearby(_ name: String, host: String, fp: String = "",
                        port: UInt16 = 7474, link: LinkKind = .thunderboltBridge) -> DiscoveredHost {
        DiscoveredHost(name: name, host: host, port: port,
                       fingerprintPrefix: fp, link: link, quic: true)
    }

    // MARK: - isSameMachine

    func testSameMachineByEndpoint() {
        let saved = SavedHost(name: "mini", host: "192.0.2.20", port: 7474)
        XCTAssertTrue(HostListController.isSameMachine(saved, nearby("shawn-mini", host: "192.0.2.20")),
                      "host:port 相等就是同一台机器，名字不同不影响")
        XCTAssertFalse(HostListController.isSameMachine(saved, nearby("mini", host: "192.0.2.21")),
                       "不同地址又没有指纹佐证：不能并")
        XCTAssertFalse(HostListController.isSameMachine(saved, nearby("mini", host: "192.0.2.20", port: 7475)),
                       "端口不同不是同一个端点")
    }

    /// 乌龙原型：发现行地址还没解析出来（host 为空），保存行记过指纹——
    /// 指纹对得上就并成一行，列表不再出现两条一模一样的机器。
    func testSameMachineByFingerprintWhenAddressUnresolved() {
        let saved = SavedHost(name: "mini", host: "192.0.2.20", port: 7474,
                              pskAccount: "192.0.2.20:7474", lastSeenFingerprint: "A1B2 C3D")
        let pending = nearby("shawn-mini", host: "", fp: "A1B2 C3D")
        XCTAssertTrue(HostListController.isSameMachine(saved, pending))

        // 解析出的地址是另一个接口（桥/Wi-Fi 两个 IP 指向同一台机器）也认得出。
        let otherInterface = nearby("shawn-mini", host: "198.51.100.7", fp: "A1B2 C3D")
        XCTAssertTrue(HostListController.isSameMachine(saved, otherInterface))
    }

    /// 宁可多一行，也不能把两台机器并成一台：缺指纹、指纹为空、指纹不等都
    /// 必须各自成行。
    func testMissingOrMismatchedFingerprintKeepsRowsSeparate() {
        let noFingerprint = SavedHost(name: "mini", host: "192.0.2.20", port: 7474)
        XCTAssertFalse(HostListController.isSameMachine(noFingerprint, nearby("mini", host: "", fp: "A1B2 C3D")),
                       "保存行没记过指纹（从没成功连过）时没有依据")

        let saved = SavedHost(name: "mini", host: "192.0.2.20", port: 7474,
                              lastSeenFingerprint: "A1B2 C3D")
        XCTAssertFalse(HostListController.isSameMachine(saved, nearby("mini", host: "", fp: "")),
                       "广播不带指纹（--insecure）时不能凭空并")
        XCTAssertFalse(HostListController.isSameMachine(saved, nearby("other", host: "", fp: "BBBB 2222")),
                       "指纹不同就是另一把钥匙，也就是另一台机器/另一份部署")
    }

    // MARK: - 地址补齐

    func testMergingResolvedAddressUpdatesOnlyUnresolvedRow() {
        let pending = nearby("shawn-mini", host: "")
        let resolved = nearby("other", host: "192.0.2.20")
        let key = pending.id
        let merged = BonjourBrowser.merging(address: "192.0.2.20", port: 0, forID: key, into: [pending, resolved])
        XCTAssertEqual(merged[0].host, "192.0.2.20")
        XCTAssertEqual(merged[0].name, "shawn-mini", "只补地址，其余字段原样")
        XCTAssertEqual(merged[0].fingerprintPrefix, pending.fingerprintPrefix)
        XCTAssertEqual(merged[1], resolved, "别的行不动")

        XCTAssertEqual(BonjourBrowser.merging(address: "192.0.2.20", port: 0, forID: "不存在的行", into: [pending]),
                       [pending], "id 不在列表里（服务已下线）原样返回")
        XCTAssertEqual(BonjourBrowser.merging(address: "", port: 0, forID: key, into: [pending]), [pending],
                       "没解析出地址不写空值")
    }

    // MARK: - SRV 端口回填与 dnssd 生命周期（T3）

    /// 测试 B：SRV 解析回填 IP + 真实端口（7475），isSameMachine 与保存行
    /// host:port 精确匹配（第一分支命中）——非默认端口的被控端，发现行双击
    /// 直连与「+」保存不再拿错端点。port == 0（SRV 端口缺席）不覆盖既有端口。
    func testMergingBackfillsResolvedAddressAndSRVPort() {
        let browseRow = nearby("shawn-mini", host: "", port: 0)  // 浏览行：地址与端口都未知
        let merged = BonjourBrowser.merging(address: "192.0.2.20", port: 7475,
                                            forID: browseRow.id, into: [browseRow])
        XCTAssertEqual(merged[0].host, "192.0.2.20")
        XCTAssertEqual(merged[0].port, 7475, "SRV 真实端口随地址一并回填")

        let saved = SavedHost(name: "mini", host: "192.0.2.20", port: 7475)
        XCTAssertTrue(HostListController.isSameMachine(saved, merged[0]),
                      "解析后与保存行 host:port 精确匹配，不必靠指纹兜底")
        XCTAssertFalse(HostListController.isSameMachine(
            SavedHost(name: "mini", host: "192.0.2.20", port: 7474), merged[0]),
            "端口不同的保存行不能误并")

        let noSRV = nearby("other", host: "", port: 7474)
        XCTAssertEqual(BonjourBrowser.merging(address: "192.0.2.30", port: 0,
                                              forID: noSRV.id, into: [noSRV])[0].port, 7474,
                       "SRV 端口缺席（0）时保留行上既有端口")
    }

    /// 测试 A：过释放潜伏炸弹。未 start() 就反复 cancel()/finish() 必须幂等
    /// 不崩溃——context 还没 retain 过，release 一次就是堆损坏。真实创建点
    /// （BonjourBrowser.resolveMissing）总是同步 start，所以这颗炸弹至今没炸；
    /// 这里不注册、不扫描任何真实 mDNS 服务（finished 的实例 start 只早退）。
    func testResolverCancelFinishWithoutStartIsIdempotent() {
        let resolver = ServiceAddressResolver(queue: DispatchQueue(label: "test.resolver.idempotent"))
        resolver.finish()
        resolver.cancel()
        resolver.cancel()
        resolver.finish()
        // finish 过的实例再 start()：早退，不 retain 也不碰 dnssd。
        resolver.start(name: "shawn-mini", type: DiscoveryConstants.serviceType, domain: "local",
                       interfaceIndex: 0, timeout: 5) { _, _ in }
        resolver.cancel()
    }

    /// 删除附近行按「名字|指纹」记账：地址解析（host 空 → 有 IP）与 SRV 端口
    /// 回填（7474 → 7475）都不改键，不会刚按掉删除就被回填的地址/端口又顶回来。
    func testDismissalKeySurvivesAddressResolution() {
        let pending = nearby("shawn-mini", host: "", fp: "A1B2 C3D")
        let resolved = nearby("shawn-mini", host: "192.0.2.20", fp: "A1B2 C3D")
        XCTAssertEqual(HostListController.dismissalKey(pending), HostListController.dismissalKey(resolved))
        // 接上 SRV 端口后，解析回填会同时变 host 与 port——键必须双变化下不变。
        XCTAssertEqual(HostListController.dismissalKey(pending),
                       HostListController.dismissalKey(nearby("shawn-mini", host: "192.0.2.20", fp: "A1B2 C3D", port: 7475)),
                       "地址 + 端口双变化后键不变，已删除的发现行不会被重新顶出来")
        XCTAssertNotEqual(HostListController.dismissalKey(pending),
                          HostListController.dismissalKey(nearby("other", host: "", fp: "A1B2 C3D")),
                          "另一台机器（不同名）不能被误删")
        XCTAssertNotEqual(HostListController.dismissalKey(pending),
                          HostListController.dismissalKey(nearby("shawn-mini", host: "", fp: "BBBB 2222")),
                          "指纹不同（另一把钥匙）不能被误删")
    }

    // MARK: - 指纹落盘

    func testSavedHostWithoutFingerprintFieldStillDecodes() throws {
        let json = """
        [{"id":"11111111-1111-1111-1111-111111111111","name":"mini",
          "host":"192.0.2.20","port":7474,"width":3008,"height":1692}]
        """
        let decoded = try JSONDecoder().decode([SavedHost].self, from: Data(json.utf8))
        XCTAssertEqual(decoded.count, 1)
        XCTAssertNil(decoded[0].lastSeenFingerprint, "旧 hosts.json 没有这个字段，不能解码失败")

        var host = decoded[0]
        host.lastSeenFingerprint = "A1B2 C3D"
        let round = try JSONDecoder().decode(SavedHost.self, from: JSONEncoder().encode(host))
        XCTAssertEqual(round.lastSeenFingerprint, "A1B2 C3D")
    }

    func testRememberFingerprintAttribution() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("boltkvm-dedup-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = HostStore(directory: directory)
        store.add(SavedHost(name: "mini", host: "192.0.2.20", port: 7474))
        store.add(SavedHost(name: "有指纹的另一台", host: "192.0.2.9", port: 7474,
                            lastSeenFingerprint: "BBBB 2222"))

        store.rememberFingerprint("A1B2 C3D", endpointHost: "192.0.2.20", endpointPort: 7474)
        XCTAssertEqual(store.hosts[0].lastSeenFingerprint, "A1B2 C3D", "按端点归属")

        // 换 IP 后仍按既有指纹认同一台机器（回填的是同一个指纹，内容不变）。
        store.rememberFingerprint("BBBB 2222", endpointHost: "198.51.100.7", endpointPort: 7474)
        XCTAssertEqual(store.hosts[1].lastSeenFingerprint, "BBBB 2222")

        // 找不到可归属的保存行：谁都不动。
        store.rememberFingerprint("CCCC 3333", endpointHost: "203.0.113.5", endpointPort: 7474)
        XCTAssertEqual(store.hosts.map(\.lastSeenFingerprint), ["A1B2 C3D", "BBBB 2222"])

        // 落盘：重启后列表仍能拿指纹对账。
        let reopened = HostStore(directory: directory)
        XCTAssertEqual(reopened.hosts.map(\.lastSeenFingerprint), ["A1B2 C3D", "BBBB 2222"])
    }

/// dnssd 解析结果的择优：雷雳桥优先（与保存行对账命中的主路径），链路
/// 本地与 0.0.0.0 不用，全不可用不编地址。
func testAddressPickPrefersBridge() {
    let bridge = ServiceAddressResolver.Address(ip: "192.0.2.20", ifName: "bridge0")
    let wifi = ServiceAddressResolver.Address(ip: "198.51.100.7", ifName: "en0")
    let linkLocal = ServiceAddressResolver.Address(ip: "169.254.223.35", ifName: "en4")
    XCTAssertEqual(ServiceAddressResolver.pick([linkLocal, wifi, bridge]), "192.0.2.20")
    XCTAssertEqual(ServiceAddressResolver.pick([linkLocal, wifi]), "198.51.100.7",
                   "没有桥接口取第一条可用地址")
    XCTAssertNil(ServiceAddressResolver.pick([linkLocal]), "只剩链路本地时不编地址")
    XCTAssertEqual(ServiceAddressResolver.pick([ServiceAddressResolver.Address(ip: "0.0.0.0", ifName: "en0"), wifi]),
                   "198.51.100.7", "占位 0.0.0.0 不参与")
    XCTAssertNil(ServiceAddressResolver.pick([]))
}

    /// T1：Bonjour 附近主机广播 `quic == true` 时，直连构造的临时 SavedHost 必须
    /// 默认采用 `.auto`（而非 `nil` 静默落回 TCP）；`quic == false` 保持 nil。
    func testNearbyHostTransientDefaultsToAutoWhenQuicSupported() {
        let quicHost = DiscoveredHost(name: "mini-host", host: "192.0.2.20", port: 7474,
                                      fingerprintPrefix: "A1B2 C3D", link: .thunderboltBridge, quic: true)
        let transientQuic = HostListModel.transientHost(for: quicHost, pskAccount: "192.0.2.20:7474")
        XCTAssertEqual(transientQuic.transport, ServerTransportChoice.auto.rawValue,
                       "Bonjour d.quic == true 必须默认使用 auto 传输")

        let tcpHost = DiscoveredHost(name: "old-mini", host: "192.0.2.21", port: 7474,
                                     fingerprintPrefix: "A1B2 C3D", link: .thunderboltBridge, quic: false)
        let transientTCP = HostListModel.transientHost(for: tcpHost, pskAccount: nil)
        XCTAssertNil(transientTCP.transport, "Bonjour d.quic == false 保持默认 nil")
    }

    /// 持久化损坏不得静默覆盖：reload 记录错误并在同目录保留 hosts.corrupt.json。
    /// P2-6 扩展：损坏还要浮出成列表顶部警示（HostListModel.storeWarning），
    /// 文件修复后警示恢复 nil——用户第一次能看到「列表为什么变空」。
    func testCorruptHostsFileIsReportedAndBackedUp() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("boltkvm-corrupt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("{not json}".utf8).write(to: directory.appendingPathComponent("hosts.json"))

        let store = HostStore(directory: directory)
        XCTAssertTrue(store.hosts.isEmpty)
        XCTAssertNotNil(store.lastLoadError)
        let backup = directory.appendingPathComponent("hosts.corrupt.json")
        XCTAssertEqual(try Data(contentsOf: backup), Data("{not json}".utf8))

        // banner：损坏文件加载后警示非 nil（测试宿主无 strings 表，文案是
        // L.t 的键回退 + 合并错误，非 nil 即代表错误已浮出）。
        let model = HostListModel(store: store)
        model.reload()
        XCTAssertNotNil(model.storeWarning, "损坏文件加载后列表必须展示警示")

        // 修复文件后 reload：警示清空，行恢复正常。
        let repaired = """
        [{"id":"11111111-1111-1111-1111-111111111111","name":"mini",
          "host":"192.0.2.20","port":7474}]
        """
        try Data(repaired.utf8).write(to: directory.appendingPathComponent("hosts.json"))
        model.reload()
        XCTAssertNil(model.storeWarning, "文件修复后警示必须恢复 nil")
        XCTAssertEqual(model.rows.count, 1)
    }

    /// P2-6 保存失败路径：注入只读目录，add → persist 失败 → lastPersistError
    /// 非 nil，reload 后警示更新；目录恢复可写、保存成功后错误复位、警示清空。
    func testPersistFailureSurfacesInBannerAndClearsAfterSuccess() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("boltkvm-readonly-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            // 先恢复可写再清理，否则 removeItem 也会失败。
            try? FileManager.default.setAttributes([.posixPermissions: 0o755],
                                                   ofItemAtPath: directory.path)
            try? FileManager.default.removeItem(at: directory)
        }
        let valid = """
        [{"id":"22222222-2222-2222-2222-222222222222","name":"mini",
          "host":"192.0.2.20","port":7474}]
        """
        try Data(valid.utf8).write(to: directory.appendingPathComponent("hosts.json"))
        try FileManager.default.setAttributes([.posixPermissions: 0o555],
                                              ofItemAtPath: directory.path)

        let store = HostStore(directory: directory)
        XCTAssertNil(store.lastLoadError, "只读目录仍可读，加载必须正常")
        XCTAssertNil(store.lastPersistError)

        let model = HostListModel(store: store)
        model.reload()
        XCTAssertNil(model.storeWarning, "初始状态没有警示")

        store.add(SavedHost(name: "second", host: "192.0.2.21", port: 7474))
        XCTAssertNotNil(store.lastPersistError, "只读目录下原子写必须失败并记录错误")
        XCTAssertEqual(store.hosts.count, 2, "内存列表已更新，失败不影响本会话可用性")

        model.reload()
        XCTAssertNotNil(model.storeWarning, "reload 后 persist 错误必须浮成警示")

        // 目录恢复可写后再次变更：成功 persist 复位错误，警示随之清空。
        try FileManager.default.setAttributes([.posixPermissions: 0o755],
                                              ofItemAtPath: directory.path)
        var saved = try XCTUnwrap(store.hosts.first)
        saved.name = "renamed"
        store.update(saved)
        XCTAssertNil(store.lastPersistError, "成功 persist 必须复位 lastPersistError")
        model.reload()
        XCTAssertNil(model.storeWarning, "保存恢复正常后警示清空")
    }

    /// addSelected 保存附近主机必须与 transientHost 一致：支持 QUIC 时默认 auto。
    func testNearbySavedHostCarriesAutoTransportWhenQuicSupported() {
        let quicHost = DiscoveredHost(name: "mini-host", host: "192.0.2.20", port: 7474,
                                      fingerprintPrefix: "A1B2 C3D", link: .thunderboltBridge, quic: true)
        let saved = HostListModel.nearbySavedHost(for: quicHost, pskAccount: nil)
        XCTAssertEqual(saved.transport, ServerTransportChoice.auto.rawValue)
        XCTAssertEqual(saved.lastSeenFingerprint, "A1B2 C3D")

        let tcpHost = DiscoveredHost(name: "old-mini", host: "192.0.2.21", port: 7474,
                                     fingerprintPrefix: "", link: .thunderboltBridge, quic: false)
        let savedTCP = HostListModel.nearbySavedHost(for: tcpHost, pskAccount: nil)
        XCTAssertNil(savedTCP.transport)
        XCTAssertNil(savedTCP.lastSeenFingerprint)
    }

    /// T1：客户端状态栏必须显式指示当前实际生效的传输层（QUIC / TCP）。
    func testClientControllerStatusLineShowsActiveTransport() {
        let quicLine = ClientController.formatStatusLine(
            stateText: "已连接", transport: .quic, statsText: "60 fps · 2400 Mbps",
            isActive: true, scalePercent: 92, streamColor: .wide)
        XCTAssertEqual(quicLine, "已连接 · QUIC · 60 fps · 2400 Mbps · 92% · P3")

        let tcpLine = ClientController.formatStatusLine(
            stateText: "已连接", transport: .tcp, statsText: "60 fps · 2400 Mbps",
            isActive: true, scalePercent: 100, streamColor: .standard)
        XCTAssertEqual(tcpLine, "已连接 · TCP · 60 fps · 2400 Mbps")

        let idleLine = ClientController.formatStatusLine(
            stateText: "未连接", transport: .quic, statsText: "",
            isActive: false, scalePercent: 100, streamColor: .standard)
        XCTAssertEqual(idleLine, "未连接")
    }
}
