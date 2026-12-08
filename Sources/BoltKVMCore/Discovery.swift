import Foundation
import Network

// MARK: - T10 零配置发现（Bonjour）与链路标识
//
// 永不自动选 Wi-Fi：广播与浏览都带链路类型标记，主控端排序/自动连接把 Wi-Fi
// 排除在外（只剩展示）。被控端 --advertise（默认关）显式开启才广播，广播挂在
// QUIC 监听上（macOS 26+ 的 NetworkListener Bonjour provider，_boltkvm._udp）；
// TCP-only 部署没有可广播的 QUIC 端点，Wi-Fi/未知链路拒绝广播——广播一个不存在
// 的端点是谎报。单测不真实注册服务（本机局域网权限/干扰），只测纯逻辑。

/// Bonjour 常量与 TXT 键。集中一处，广播端与浏览端不会写岔。
enum DiscoveryConstants {
    /// QUIC 跑在 UDP 上，服务类型按 RFC 6335 惯例用 _udp。
    static let serviceType = "_boltkvm._udp"
    static let txtVersion = "v"
    static let txtQUIC = "quic"      // 1 = 该端点有 QUIC 监听
    static let txtFingerprint = "fp" // 应用层 PSK 指纹前 8 hex（展示/比对，非认证材料）
    static let txtLink = "link"      // thunderboltBridge | wiredEthernet | wifi | loopback | unknown
    static let txtName = "name"      // 被控端自报的友好名
}

/// 链路类型。取值与 BindTarget.Kind / InterfaceSnapshot 的判定对齐，Wi-Fi 永远
/// 可以被识别出来，以便两端都执行「永不自动选 Wi-Fi」。
enum LinkKind: String, Equatable, CaseIterable {
    case thunderboltBridge = "thunderboltBridge"
    case wiredEthernet = "wiredEthernet"
    case wifi = "wifi"
    case loopback = "loopback"
    case unknown = "unknown"

    /// 自动连接权重：桥 > 有线 > loopback；Wi-Fi/未知返回 nil = 不参与自动选择
    ///（WiredFallbackTests「Wi-Fi 绝不自动选中」裁定在发现层的对应物）。
    var autoSelectRank: Int? {
        switch self {
        case .thunderboltBridge: return 0
        case .wiredEthernet: return 1
        case .wifi: return nil
        case .loopback: return 2
        case .unknown: return nil
        }
    }

    var displayName: String {
        switch self {
        case .thunderboltBridge: return "雷雳桥 Thunderbolt bridge"
        case .wiredEthernet: return "有线 Ethernet"
        case .wifi: return "Wi-Fi"
        case .loopback: return "本机 loopback"
        case .unknown: return "未知链路"
        }
    }
}

/// 广播/浏览共用的 TXT 编解码。容忍解码：缺键/坏值落默认，旧版本广播不会被
/// 新版本浏览端丢弃。
enum DiscoveryTXT {
    static func encode(name: String, port: UInt16, quic: Bool,
                       fingerprintPrefix: String, link: LinkKind) -> [String: String] {
        [DiscoveryConstants.txtVersion: "1",
         DiscoveryConstants.txtName: name,
         DiscoveryConstants.txtQUIC: quic ? "1" : "0",
         DiscoveryConstants.txtFingerprint: fingerprintPrefix,
         DiscoveryConstants.txtLink: link.rawValue]
    }

    static func decode(_ record: [String: String]) -> (name: String?, quic: Bool,
                                                        fingerprintPrefix: String?, link: LinkKind) {
        (record[DiscoveryConstants.txtName].flatMap { $0.isEmpty ? nil : $0 },
         record[DiscoveryConstants.txtQUIC] == "1",
         record[DiscoveryConstants.txtFingerprint].flatMap { $0.isEmpty ? nil : $0 },
         LinkKind(rawValue: record[DiscoveryConstants.txtLink] ?? "") ?? .unknown)
    }
}

/// 浏览端看到的一台被控端。host 来自浏览结果的解析地址（IPv4 优先），没解析出
/// 地址时为空——排序时沉底。
struct DiscoveredHost: Identifiable, Equatable {
    var id: String { "\(name)|\(host)|\(port)" }
    let name: String
    let host: String
    let port: UInt16
    let fingerprintPrefix: String
    let link: LinkKind
    let quic: Bool

    /// 展示排序：等级升序（Wi-Fi/未知沉底），无地址再沉底，同级按名字稳定排。
    static func displayOrder(_ hosts: [DiscoveredHost]) -> [DiscoveredHost] {
        hosts.sorted {
            let a = $0.link.autoSelectRank ?? 99, b = $1.link.autoSelectRank ?? 99
            if a != b { return a < b }
            if $0.host.isEmpty != $1.host.isEmpty { return !$0.host.isEmpty }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    /// 自动连接候选：桥 > 有线 > loopback；Wi-Fi/未知绝不进候选（仍会展示）。
    static func autoConnectCandidates(_ hosts: [DiscoveredHost]) -> [DiscoveredHost] {
        displayOrder(hosts.filter { !$0.host.isEmpty && $0.link.autoSelectRank != nil })
    }
}

/// 这个链路该不该广播？纯决策函数：Wi-Fi 一律拒绝（永不广播 Wi-Fi）；未知链路
/// 拒绝（分不清是什么就当可能是 Wi-Fi 处理）。
func advertisementDecision(link: LinkKind) -> (allowed: Bool, reason: String) {
    switch link {
    case .thunderboltBridge, .wiredEthernet, .loopback:
        return (true, "")
    case .wifi:
        return (false, "Wi-Fi 链路不广播（永不自动选 Wi-Fi 语义，见 WiredFallbackTests）")
    case .unknown:
        return (false, "链路类型未知（分不清是否 Wi-Fi），按最保守处理：不广播")
    }
}

/// BindTarget/接口快照 → 链路类型（纯函数，快照由调用方注入）。127.0.0.1 →
/// loopback；显式 bridge bind 或 bridge*/ifi 0xd1 → 雷雳桥（桥口拿不到 media，
/// 靠名字/ifi_type 判）；SIOCGIFMEDIA 0x20 → 有线、0x80 → Wi-Fi；其余 unknown。
func classifyLink(bindKind: BindTarget.Kind, address: in_addr,
                  interfaces: [InterfaceSnapshot]) -> LinkKind {
    let addrStr = ipv4String(address)
    if addrStr == "127.0.0.1" { return .loopback }
    if bindKind == .bridge { return .thunderboltBridge }
    let owner = interfaces.first { $0.addresses.contains { ipv4String($0) == addrStr } }
    if owner?.name.hasPrefix("bridge") == true { return .thunderboltBridge }
    if owner?.ifType == 0xd1 { return .thunderboltBridge }
    switch owner?.mediaType {
    case 0x20: return .wiredEthernet     // IFM_ETHER
    case 0x80: return .wifi              // IFM_IEEE80211
    default: break
    }
    return bindKind == .wiredLAN ? .wiredEthernet : .unknown
}

/// 被控端侧的广播决策装配：bind 结果 → QUIC 监听要带的 TXT 记录。返回 nil =
/// 决定不广播（Wi-Fi/未知链路），reason 已写日志。
func makeAdvertisedTXT(bindKind: BindTarget.Kind, address: in_addr,
                       port: UInt16, quic: Bool, authKey: Data?,
                       interfaces: [InterfaceSnapshot],
                       hostName: String) -> (txt: [String: String], link: LinkKind)? {
    let link = classifyLink(bindKind: bindKind, address: address, interfaces: interfaces)
    let decision = advertisementDecision(link: link)
    guard decision.allowed else {
        log("advertise: \(decision.reason)")
        return nil
    }
    let prefix = authKey.map { String(PSK.fingerprint($0).prefix(8)) } ?? ""   // --insecure 没有指纹
    return (DiscoveryTXT.encode(name: hostName, port: port, quic: quic,
                                fingerprintPrefix: prefix, link: link), link)
}

// MARK: - 浏览器（经典 NWBrowser API，macOS 15 即可用）

/// 主控端侧浏览。真实 mDNS 只在 GUI/CLI 运行时发生；解析与排序全走纯函数，
/// 单测不构造本类型。
final class BonjourBrowser: @unchecked Sendable {
    var onChange: (([DiscoveredHost]) -> Void)?
    private let browser: NWBrowser
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var current: [DiscoveredHost] = []
    private(set) var browsing = false
    /// 服务 id → 端点与解析探针。只在本类私有队列上读写（浏览回调与探针
    /// 回调都排在这条队列上），不与 lock 交叉。
    private var endpoints: [String: NWEndpoint] = [:]
    private var resolvers: [String: NWConnection] = [:]
    /// 单条解析探针的放弃时限：解析不出来（服务已下线/权限未给）就保持
    /// 「地址待解析」原样，不再挂连接。
    static let resolveTimeout: TimeInterval = 2

    init() {
        queue = DispatchQueue(label: "boltkvm.discovery.browse")
        let params = NWParameters()
        params.includePeerToPeer = true
        browser = NWBrowser(for: .bonjourWithTXTRecord(type: DiscoveryConstants.serviceType, domain: nil),
                            using: params)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self else { return }
            var hosts: [DiscoveredHost] = []
            // 端点表与行 id 同源构建：行的 id 由（展示）名字生成，端点键必须
            // 用同一个 id——TXT `name` 与服务实例名可能不同，按服务名另立
            // 键会让 resolveMissing 永远找不到端点，「地址待解析」修不好。
            var eps: [String: NWEndpoint] = [:]
            for result in results {
                guard case .service(let name, _, _, _) = result.endpoint,
                      case .bonjour(let txt) = result.metadata else { continue }
                // 逐键读取：NWTXTRecord.entries 在部分 SDK 上是 26.4+，getEntry
                // 在部署目标内全可用。
                var dict: [String: String] = [:]
                for key in [DiscoveryConstants.txtName, DiscoveryConstants.txtQUIC,
                            DiscoveryConstants.txtFingerprint, DiscoveryConstants.txtLink,
                            DiscoveryConstants.txtVersion] {
                    if let entry = txt.getEntry(for: key), case .string(let value) = entry { dict[key] = value }
                }
                let parsed = DiscoveryTXT.decode(dict)
                let host = DiscoveredHost(name: parsed.name ?? name, host: Self.resolveIPv4(result.endpoint),
                                          port: 7474, fingerprintPrefix: parsed.fingerprintPrefix ?? "",
                                          link: parsed.link, quic: parsed.quic)
                // 同一服务在多个接口上广播会到多份结果（同 id）：只留第一份，
                // 列表与端点表都不会被重复行灌爆。
                guard !hosts.contains(where: { $0.id == host.id }) else { continue }
                hosts.append(host)
                eps[host.id] = result.endpoint
            }
            self.lock.lock()
            self.current = hosts
            let snapshot = DiscoveredHost.displayOrder(hosts)
            self.lock.unlock()
            self.onChange?(snapshot)
            // 回调本身就跑在 queue 上：整表对齐本次浏览结果，撤掉已下线服务
            // 的探针，再给没解析出地址的发现行补真实解析（见 resolveMissing）。
            self.endpoints = eps
            let ids = Set(hosts.map(\.id))
            for (key, connection) in self.resolvers where !ids.contains(key) {
                connection.cancel()
                self.resolvers[key] = nil
            }
            for host in hosts where host.host.isEmpty { self.resolveMissing(host) }
        }
    }

    /// 同 id 多份结果只留第一份（多接口广播去重）。纯函数，单测钉住。
    static func dedupeByID(_ hosts: [DiscoveredHost]) -> [DiscoveredHost] {
        var seen = Set<String>()
        return hosts.filter { seen.insert($0.id).inserted }
    }

    /// 浏览结果端点 → IPv4 字符串。mDNS 名字解析是异步且依赖本机配置，浏览阶段
    /// 直接从端点描述里取数字地址；失败返回空串（主机仍显示，连接需手动填 IP）。
    static func resolveIPv4(_ endpoint: NWEndpoint) -> String {
        resolveIPv4(fromText: String(describing: endpoint))
    }

    /// 纯函数版（单测直接喂字符串）：四个 0-255 段、点分隔，且段后不再紧跟数字
    /// 或点——"7474" 这类端口数字不会被误当地址。手写扫描不用 Regex 字面量：
    /// Swift 6.4 词法器对 /…/ 内 {1,3} 有已知的解析坑。
    static func resolveIPv4(fromText text: String) -> String {
        let chars = Array(text)
        var i = 0
        while i < chars.count {
            guard chars[i].isNumber else { i += 1; continue }
            var octets: [String] = [], j = i, ok = true
            for _ in 0..<4 {
                var digits = ""
                while j < chars.count, chars[j].isNumber, digits.count < 3 {
                    digits.append(chars[j]); j += 1
                }
                guard !digits.isEmpty, Int(digits) ?? 256 <= 255 else { ok = false; break }
                octets.append(digits)
                if octets.count < 4 {
                    guard j < chars.count, chars[j] == "." else { ok = false; break }
                    j += 1
                }
            }
            // 后面紧跟数字说明这不是完整地址（"1.2.3.45" 被截断读成 "1.2.3.4"）；
            // 跟点（服务类型 "_udp" 等）或字母是合法边界。
            if ok, octets.count == 4, !(j < chars.count && chars[j].isNumber) {
                return octets.joined(separator: ".")
            }
            i = max(i + 1, j > i ? j : i + 1)
        }
        return ""
    }

    func start() {
        lock.lock()
        guard !browsing else { lock.unlock(); return }
        browsing = true
        lock.unlock()
        browser.start(queue: queue)
    }

    // MARK: 未解析端点的地址补齐

    /// 解析出的 IPv4 并回发现列表（纯函数，单测直接喂）：命中同一 id 且仍无
    /// 地址的行更新地址，其余行原样保留；id 不在列表里（服务已下线）原样返回。
    static func merging(address ip: String, forID id: String,
                        into hosts: [DiscoveredHost]) -> [DiscoveredHost] {
        guard !ip.isEmpty else { return hosts }
        var hosts = hosts
        guard let index = hosts.firstIndex(where: { $0.id == id && $0.host.isEmpty }) else { return hosts }
        let host = hosts[index]
        hosts[index] = DiscoveredHost(name: host.name, host: ip, port: host.port,
                                      fingerprintPrefix: host.fingerprintPrefix,
                                      link: host.link, quic: host.quic)
        return hosts
    }

    /// 给「地址待解析」的发现在补真实解析。浏览结果端点只带服务名，描述文本
    /// 里没有数字 IP（resolveIPv4 扫不到）→ 这行既不能直连，也进不了
    /// host:port 对账去重，就是列表里的死行。起一条只为解析而设的 UDP 连接
    /// 逼 NW 框架把 mDNS 名字解出来：就绪后读路径远端拿 IPv4，回填并重发
    /// onChange；解析不出/超时/失败则保持原样，2s 放弃。探针不发送任何
    /// 应用层数据，对被控端零打扰。跑在本类私有队列上。
    private func resolveMissing(_ host: DiscoveredHost) {
        let key = host.id
        guard resolvers[key] == nil, let endpoint = endpoints[key] else {
            if resolvers[key] == nil { log("discovery: no endpoint for \(key), skip resolve") }
            return
        }
        log("discovery: probing \(key)")
        let params = NWParameters.udp
        params.includePeerToPeer = true
        let connection = NWConnection(to: endpoint, using: params)
        resolvers[key] = connection
        let timeout = DispatchWorkItem { [weak self] in
            self?.finishResolution(key: key, ip: "", connection: connection)
        }
        queue.asyncAfter(deadline: .now() + Self.resolveTimeout, execute: timeout)
        connection.stateUpdateHandler = { [weak self] (state: NWConnection.State) in
            switch state {
            case .ready:
                let remote = connection.currentPath?.remoteEndpoint ?? endpoint
                let ip = Self.resolveIPv4(remote)
                timeout.cancel()
                self?.finishResolution(key: key, ip: ip, connection: connection)
            case .failed, .cancelled:
                timeout.cancel()
                self?.finishResolution(key: key, ip: "", connection: connection)
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    /// 探针收尾：撤表、取消连接；拿到地址且回调仍在位时回填并重发 onChange
    /// （HostListController 拿新地址做去重，保存行从此并成一行）。
    private func finishResolution(key: String, ip: String, connection: NWConnection?) {
        connection?.cancel()
        guard resolvers[key] != nil else { return }
        resolvers[key] = nil
        guard !ip.isEmpty else {
            log("discovery: resolve failed/timeout \(key) (row stays 地址待解析)")
            return
        }
        log("discovery: resolved \(key) → \(ip)")
        lock.lock()
        let updated = Self.merging(address: ip, forID: key, into: current)
        guard updated != current else {
            lock.unlock()
            return
        }
        current = updated
        let snapshot = DiscoveredHost.displayOrder(updated)
        lock.unlock()
        onChange?(snapshot)
    }

    func stop() {
        lock.lock()
        guard browsing else { lock.unlock(); return }
        browsing = false
        lock.unlock()
        browser.cancel()
        // 解析探针一并拆：挂起的 finishResolution 看到 resolvers 已空会自行
        // 放弃，不会在 stop 之后改写 current。
        queue.async { [weak self] in
            guard let self else { return }
            for (_, connection) in self.resolvers { connection.cancel() }
            self.resolvers.removeAll()
            self.endpoints.removeAll()
        }
        lock.lock(); current = []; lock.unlock()
        onChange?([])
    }

    var hosts: [DiscoveredHost] {
        lock.lock(); defer { lock.unlock() }
        return DiscoveredHost.displayOrder(current)
    }
}

// MARK: - 链路监听（NWPathMonitor：雷雳桥/有线上下线）

/// 主控端侧的链路监视。NWPathMonitor 不直接暴露「桥接口」，但路径携带可用
/// 接口名——bridge0/en* 上线即触发回调。
final class LinkPathMonitor: @unchecked Sendable {
    struct Snapshot: Equatable {
        let satisfied: Bool
        let wired: Bool
        let bridge: Bool
        let wifi: Bool
        /// 自动连接口径：桥或有线在线才算「有受支持链路」。
        var hasSupportedLink: Bool { (wired || bridge) && satisfied }
    }

    var onSnapshot: ((Snapshot) -> Void)?
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "boltkvm.discovery.path")
    private let lock = NSLock()
    private var latest: Snapshot?
    private var started = false

    /// 纯状态分类单独导出供测试。
    static func classify(path: NWPath) -> Snapshot {
        var wired = false, bridge = false, wifi = false
        for i in path.availableInterfaces {
            switch i.type {
            case .wiredEthernet:
                // 桥接口在 NWPath 里也报 wiredEthernet，靠名字分开。
                if i.name.hasPrefix("bridge") { bridge = true } else { wired = true }
            case .wifi: wifi = true
            default: break
            }
        }
        return Snapshot(satisfied: path.status == .satisfied, wired: wired, bridge: bridge, wifi: wifi)
    }

    func start() {
        lock.lock()
        guard !started else { lock.unlock(); return }
        started = true
        lock.unlock()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let snap = Self.classify(path: path)
            self.lock.lock(); self.latest = snap; self.lock.unlock()
            self.onSnapshot?(snap)
        }
        monitor.start(queue: queue)
    }

    var snapshot: Snapshot? {
        lock.lock(); defer { lock.unlock() }
        return latest
    }

    func stop() { monitor.cancel() }
}
