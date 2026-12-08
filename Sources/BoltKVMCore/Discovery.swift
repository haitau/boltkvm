import Foundation
import Network
import dnssd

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
    /// 服务 id → 端点与地址解析器（dnssd）。只在本类私有队列上读写（浏览
    /// 回调与解析回调都排在这条队列上），不与 lock 交叉。
    private var endpoints: [String: NWEndpoint] = [:]
    private var resolvers: [String: ServiceAddressResolver] = [:]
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
                // 端口在 SRV 记录里，TXT 与浏览结果都不带：置 0 =「待解析」，
                // 解析收尾经 merging(address:port:forID:into:) 把真实端口随
                // 地址一并回填。此前这里写死 7474，非默认端口的被控端被发现
                // 行双击直连与「+」保存时都会拿错端点。
                let host = DiscoveredHost(name: parsed.name ?? name, host: Self.resolveIPv4(result.endpoint),
                                          port: 0, fingerprintPrefix: parsed.fingerprintPrefix ?? "",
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

    /// 解析出的 IPv4 与 SRV 真实端口并回发现列表（纯函数，单测直接喂）：命中
    /// 同一 id 且仍无地址的行更新地址与端口，其余行原样保留；id 不在列表里
    /// （服务已下线）原样返回。port == 0（SRV 端口缺席）时保留行上既有端口。
    static func merging(address ip: String, port: UInt16, forID id: String,
                        into hosts: [DiscoveredHost]) -> [DiscoveredHost] {
        guard !ip.isEmpty else { return hosts }
        var hosts = hosts
        guard let index = hosts.firstIndex(where: { $0.id == id && $0.host.isEmpty }) else { return hosts }
        let host = hosts[index]
        hosts[index] = DiscoveredHost(name: host.name, host: ip,
                                      port: port != 0 ? port : host.port,
                                      fingerprintPrefix: host.fingerprintPrefix,
                                      link: host.link, quic: host.quic)
        return hosts
    }

    /// 给「地址待解析」的发现在补真实解析。浏览结果端点只带服务名，描述文本
    /// 里没有数字 IP（resolveIPv4 扫不到）→ 这行既不能直连，也进不了
    /// host:port 对账去重，就是列表里的死行。解析走 dnssd（dns-sd 同款 C
    /// API）：DNSServiceResolve 拿 SRV 目标主机名，DNSServiceGetAddrInfo
    /// 枚举它的全部 IPv4（带到达接口），只读不连，对被控端零打扰；多接口
    /// 广播时按 pick 择优（雷雳桥优先，链路本地不用）。跑在本类私有队列上。
    private func resolveMissing(_ host: DiscoveredHost) {
        let key = host.id
        guard resolvers[key] == nil, let endpoint = endpoints[key] else {
            if resolvers[key] == nil { log("discovery: no endpoint for \(key), skip resolve") }
            return
        }
        guard case .service(let name, let type, let domain, let interface) = endpoint else { return }
        log("discovery: resolving \(key)")
        let resolver = ServiceAddressResolver(queue: queue)
        resolvers[key] = resolver
        resolver.start(name: name, type: type, domain: domain,
                       interfaceIndex: UInt32(interface?.index ?? 0),
                       timeout: Self.resolveTimeout) { [weak self] addresses, port in
            guard let self else { return }
            self.finishResolution(key: key, ip: ServiceAddressResolver.pick(addresses) ?? "", port: port)
        }
    }

    /// 解析收尾：撤表；拿到地址且回调仍在位时回填（IP + SRV 真实端口）并重发
    /// onChange（HostListController 拿新地址做去重，保存行从此并成一行）。
    private func finishResolution(key: String, ip: String, port: UInt16) {
        guard resolvers.removeValue(forKey: key) != nil else { return }
        guard !ip.isEmpty else {
            log("discovery: resolve failed/timeout \(key) (row stays 地址待解析)")
            return
        }
        log("discovery: resolved \(key) → \(ip):\(port)")
        lock.lock()
        let updated = Self.merging(address: ip, port: port, forID: key, into: current)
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
        // 解析器一并拆：挂起的收尾看到 resolvers 已空会自行放弃，不会在
        // stop 之后改写 current。
        queue.async { [weak self] in
            guard let self else { return }
            for (_, resolver) in self.resolvers { resolver.cancel() }
            self.resolvers.removeAll()
            self.endpoints.removeAll()
        }
        lock.lock(); current = []; lock.unlock()
        onChange?([])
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
            self.onSnapshot?(Self.classify(path: path))
        }
        monitor.start(queue: queue)
    }

    func stop() { monitor.cancel() }
}

// MARK: - mDNS 服务地址解析（dnssd）

/// 解析一条 Bonjour 服务的 IPv4 地址（dns-sd 同款 C API）。
///
/// 为什么不走 NWConnection：UDP 连接对服务端点的解析是懒的，且在 macOS
/// 27.2.1 上 start 后即使补 send 也不触发——build 342/343 主控端实测探针
/// 2s 超时（无 error、无 .ready），而 dns-sd -L/-G 对同一服务秒回。这里
/// 直接 DNSServiceResolve（拿 SRV 目标主机名）+ DNSServiceGetAddrInfo
/// （枚举该主机全部 IPv4 A 记录，带到达接口索引），只读不连，对被控端
/// 零打扰。
///
/// 线程模型：start/finish 都在调用方传入的队列上；C 回调经 DispatchSource
/// 读事件排同一队列。resolve 与 address 各自的读源分开管理，释放走各源自己的
/// cancel handler（不在 DNSServiceProcessResult 回调栈内同步 Deallocate）；
/// context 用 Unmanaged 保活，retainedContext 锁内记账，finish 恰好释放一次；
/// finish 之后迟到的回调看到 finished 直接返回。
final class ServiceAddressResolver: @unchecked Sendable {
    /// 一条解析结果：IP + 到达接口名（if_indextoname，空串 = 查不到）。
    struct Address: Equatable {
        let ip: String
        let ifName: String
    }

    private var resolveSource: DispatchSourceRead?
    private var addressSource: DispatchSourceRead?
    private var timeoutItem: DispatchWorkItem?
    private var completion: (([Address], UInt16) -> Void)?
    private var addresses: [Address] = []
    /// SRV 端口（已转主机序）。resolve 与 address 都跑在本队列上，顺序读写在
    /// finish 里锁内取走，随解析结果一并回传。
    private var resolvedPort: UInt16 = 0
    private let lock = NSLock()
    private var finished = false
    /// context 的 retain 是否已记账：只有 start() 真正 passRetained(self) 之后
    /// 才为 true，finish() 仅在 true 时清 false 并 release。没有 start 过就
    /// cancel()/finish()（旧实现会无条件 release）不再过释放——那是一颗
    /// 潜伏炸弹，测试 A 钉住。
    private var retainedContext = false
    private let queue: DispatchQueue

    init(queue: DispatchQueue) { self.queue = queue }

    /// 择优（纯函数，单测直喂）：0.0.0.0 与链路本地 169.254 弃用；有
    /// bridge* 接口先取它——雷雳桥是对账去重命中的主路径——否则取第一条
    /// 可用地址；全不可用返回 nil（行保持「地址待解析」原样）。
    static func pick(_ candidates: [Address]) -> String? {
        let usable = candidates.filter { !$0.ip.hasPrefix("169.254.") && $0.ip != "0.0.0.0" }
        return usable.first { $0.ifName.hasPrefix("bridge") }?.ip ?? usable.first?.ip
    }

    /// 解析 `name.type.domain`：SRV（含端口）→ 目标主机名 → 全部 IPv4。
    /// 超时/出错/拿全地址（MoreComing 清零）回调恰好一次。
    func start(name: String, type: String, domain: String,
               interfaceIndex: UInt32, timeout: TimeInterval,
               completion: @escaping ([Address], UInt16) -> Void) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        self.completion = completion
        lock.unlock()
        let item = DispatchWorkItem { [weak self] in
            log("discovery: dns-sd resolve timeout")
            self?.finish()
        }
        lock.lock(); timeoutItem = item; lock.unlock()
        queue.asyncAfter(deadline: .now() + timeout, execute: item)

        // context 的这一次 retain 在锁内记账：finish 只清账 release 一次，
        // 账没记过（未 start 即 cancel/finish）绝不 release。
        let context = Unmanaged.passRetained(self).toOpaque()
        lock.lock(); retainedContext = true; lock.unlock()

        var ref: DNSServiceRef?
        let err = DNSServiceResolve(&ref, 0, interfaceIndex, name, type, domain, { _, _, _, errorCode, _, hosttarget, rawPort, _, _, ctx in
            guard let ctx else { return }
            let resolver = Unmanaged<ServiceAddressResolver>.fromOpaque(ctx).takeUnretainedValue()
            resolver.handleResolve(errorCode: errorCode, hosttarget: hosttarget, rawPort: rawPort)
        }, context)
        guard err == kDNSServiceErr_NoError, let ref else {
            log("discovery: DNSServiceResolve error \(err)")
            finish()
            return
        }
        resolveSource = pump(fd: DNSServiceRefSockFD(ref), ref: ref)
    }

    /// 收尾（恰好一次）：撤读源与超时、释放服务引用与 context，把已收集地址
    /// 与 SRV 端口交回调用方。完成后的迟到回调一律空跑。
    func finish() {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let completion = self.completion
        let addresses = self.addresses
        let port = self.resolvedPort
        let timeoutItem = self.timeoutItem
        let retained = self.retainedContext
        self.completion = nil
        self.retainedContext = false
        lock.unlock()
        timeoutItem?.cancel()
        // 只撤源，不动引用：DNSServiceRefDeallocate 在各源自己的 cancel
        // handler 里异步执行（排在本队列上）——释放不再发生在
        // DNSServiceProcessResult 回调栈内，也不在本同步路径里。
        resolveSource?.cancel()
        resolveSource = nil
        addressSource?.cancel()
        addressSource = nil
        if retained { Unmanaged<ServiceAddressResolver>.passUnretained(self).release() }
        completion?(addresses, port)
    }

    /// 浏览停止时的拆除：语义同 finish（地址可能还没拿全就交回，但浏览端
    /// 已停止监听，收不收都一样）。
    func cancel() { finish() }

    private var isFinished: Bool {
        lock.lock(); defer { lock.unlock() }
        return finished
    }

    private func handleResolve(errorCode: DNSServiceErrorType,
                               hosttarget: UnsafePointer<CChar>?, rawPort: UInt16) {
        if errorCode != kDNSServiceErr_NoError {
            log("discovery: DNSServiceResolve callback error \(errorCode)")
            finish()
            return
        }
        guard let hosttarget else { finish(); return }
        // SRV 端口按网络字节序到达（dns_sd.h 实测：port 注释 In network byte
        // order），转主机序存进状态，随解析结果一并回传。
        resolvedPort = UInt16(bigEndian: rawPort)
        startAddressQuery(host: String(cString: hosttarget))
    }

    /// SRV 目标主机到手，枚举它的 IPv4（interfaceIndex Any = 全接口，与
    /// dns-sd -G 同口径，这样桥/Wi-Fi 多份 A 记录都在，交给 pick 择优）。
    private func startAddressQuery(host: String) {
        guard addressSource == nil else { return }
        // SRV 已到手，resolve 套接字不再需要读：先撤掉它的源（引用由该源自己
        // 的 cancel handler 异步释放），地址查询装自己的源。旧实现往同一个
        // source 存储位上无条件覆盖，resolve 读源成了孤儿——每轮解析泄漏一个
        //（其 handler 有 finished guard，是泄漏而非悬垂访问）。
        resolveSource?.cancel()
        resolveSource = nil
        var ref: DNSServiceRef?
        let err = DNSServiceGetAddrInfo(&ref, 0, 0, DNSServiceProtocol(kDNSServiceProtocol_IPv4), host, { _, flags, interfaceIndex, errorCode, _, address, _, ctx in
            guard let ctx else { return }
            let resolver = Unmanaged<ServiceAddressResolver>.fromOpaque(ctx).takeUnretainedValue()
            resolver.handleAddress(flags: flags, interfaceIndex: interfaceIndex,
                                   errorCode: errorCode, address: address)
        }, Unmanaged.passUnretained(self).toOpaque())
        guard err == kDNSServiceErr_NoError else {
            log("discovery: DNSServiceGetAddrInfo error \(err)")
            finish()
            return
        }
        guard let addressRef = ref else { finish(); return }
        addressSource = pump(fd: DNSServiceRefSockFD(addressRef), ref: addressRef)
    }

    private func handleAddress(flags: DNSServiceFlags, interfaceIndex: UInt32,
                               errorCode: DNSServiceErrorType, address: UnsafePointer<sockaddr>?) {
        if errorCode != kDNSServiceErr_NoError {
            log("discovery: GetAddrInfo callback error \(errorCode)")
            finish()
            return
        }
        if let address, flags & kDNSServiceFlagsAdd != 0,
           UnsafeRawPointer(address).load(as: sockaddr_in.self).sin_family == sa_family_t(AF_INET) {
            var sin = UnsafeRawPointer(address).load(as: sockaddr_in.self)
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            inet_ntop(AF_INET, &sin.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN))
            addresses.append(Address(ip: String(cString: buf), ifName: Self.ifName(forIndex: interfaceIndex)))
        }
        if flags & kDNSServiceFlagsMoreComing == 0 { finish() }
    }

    private static func ifName(forIndex index: UInt32) -> String {
        var buf = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
        guard if_indextoname(index, &buf) != nil else { return "" }
        return String(cString: buf)
    }

    /// 服务引用的套接字挂读事件源；事件到达时驱动 C 回调（finished 后空跑）。
    /// 返回挂好的源，resolve 与 address 各自保存，不再共用一个存储位；返回
    /// nil = fd 无效建不出源，引用在这里安全释放（该引用从未跑过回调、没有
    /// 事件在途，此时不在 DNSServiceProcessResult 的调用栈内）。
    private func pump(fd: Int32, ref: DNSServiceRef) -> DispatchSourceRead? {
        guard fd >= 0 else {
            log("discovery: DNSServiceRefSockFD invalid (\(fd))")
            DNSServiceRefDeallocate(ref)
            finish()
            return nil
        }
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        src.setEventHandler { [weak self] in
            guard let self, !self.isFinished else { return }
            _ = DNSServiceProcessResult(ref)
        }
        // 引用生命周期跟着源走：cancel 请求后源在本队列上异步拆除，拆除完成
        // 才 Deallocate（fd 关闭发生在源已解除监听之后，无 fd 复用竞态），
        // 释放被挪出了 DNSServiceProcessResult 的调用栈。
        src.setCancelHandler { DNSServiceRefDeallocate(ref) }
        src.resume()
        return src
    }
}
