import Foundation
import Network

// MARK: - T10 零配置发现（Bonjour）与链路标识
//
// 语义基线（lead 增补 + WiredFallbackTests 的既有裁定）：
//   - 永不自动选 Wi-Fi。广播与浏览都带链路类型标记；主控端排序/自动连接
//     把 Wi-Fi 排除在外，只剩展示。
//   - 被控端 `--advertise`（默认关）显式开启才广播；广播挂在 QUIC 监听上
//     （macOS 26+ 的 NetworkListener Bonjour provider，类型 `_boltkvm._udp`，
//     即 NWListener.Service 的 Swift 绑定等价物）。TCP-only 部署没有可广播
//     的 QUIC 端点，`--advertise` 会打日志拒绝——广播一个不存在的端点是谎报。
//   - 单测不真实注册服务（本机局域网权限/干扰）：只测 TXT 编解码、
//     DiscoveredHost 排序/过滤、链路分类这些纯逻辑。

/// Bonjour 常量与 TXT 键。集中一处，广播端与浏览端不会写岔。
enum DiscoveryConstants {
    /// QUIC 跑在 UDP 上，服务类型按 RFC 6335 惯例用 `_udp`。
    static let serviceType = "_boltkvm._udp"
    static let txtVersion = "v"
    static let txtQUIC = "quic"     // 1 = 该端点有 QUIC 监听
    static let txtFingerprint = "fp" // 应用层 PSK 指纹前 8 hex（展示/比对用）
    static let txtLink = "link"     // thunderboltBridge | wiredEthernet | wifi | loopback | unknown
    static let txtName = "name"     // 被控端自报的友好名
}

/// 链路类型。取值与 BindTarget.Kind / InterfaceSnapshot 的判定对齐，
/// Wi-Fi 永远可以被识别出来，以便两端都执行「永不自动选 Wi-Fi」。
enum LinkKind: String, Equatable, CaseIterable {
    case thunderboltBridge = "thunderboltBridge"
    case wiredEthernet = "wiredEthernet"
    case wifi = "wifi"
    case loopback = "loopback"
    case unknown = "unknown"

    /// 自动连接/自动排序的权重：桥 > 有线 > （Wi-Fi 永不自动）> 其余。
    /// Wi-Fi 返回 nil 表示不参与自动选择——这是 WiredFallbackTests 那条
    /// 「Wi-Fi 绝不自动选中」裁定在发现层的对应物。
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

/// 广播/浏览共用的 TXT 编解码。纯 [String: String] 进出，单测不需要
/// 触碰真实 mDNS。
enum DiscoveryTXT {
    /// 广播记录。fingerprintPrefix 是应用层 PSK 指纹的前 8 个 hex 字符——
    /// 只用于让主控端「认识」这台被控端跑的是哪把钥匙（面板展示/人工比对），
    /// 不是认证材料；认证仍由会话握手的挑战/响应完成。
    static func encode(name: String, port: UInt16, quic: Bool,
                       fingerprintPrefix: String, link: LinkKind) -> [String: String] {
        [
            DiscoveryConstants.txtVersion: "1",
            DiscoveryConstants.txtName: name,
            DiscoveryConstants.txtQUIC: quic ? "1" : "0",
            DiscoveryConstants.txtFingerprint: fingerprintPrefix,
            DiscoveryConstants.txtLink: link.rawValue,
        ]
    }

    /// 容忍解码：缺键/坏值都落到默认（quic=false / unknown），保证旧版本
    /// 广播不会被新版本浏览端丢弃。
    static func decode(_ record: [String: String]) -> (name: String?, quic: Bool,
                                                        fingerprintPrefix: String?, link: LinkKind) {
        let name = record[DiscoveryConstants.txtName].flatMap { $0.isEmpty ? nil : $0 }
        let quic = record[DiscoveryConstants.txtQUIC] == "1"
        let fp = record[DiscoveryConstants.txtFingerprint].flatMap { $0.isEmpty ? nil : $0 }
        let link = LinkKind(rawValue: record[DiscoveryConstants.txtLink] ?? "") ?? .unknown
        return (name, quic, fp, link)
    }
}

/// 浏览端看到的一台被控端。`host` 来自浏览结果的解析地址（IPv4 优先），
/// 没解析出地址时为空——排序时沉底。
struct DiscoveredHost: Identifiable, Equatable {
    var id: String { "\(name)|\(host)|\(port)" }
    let name: String
    let host: String
    let port: UInt16
    let fingerprintPrefix: String
    let link: LinkKind
    let quic: Bool

    /// 自动连接候选排序：桥 > 有线 > loopback；Wi-Fi 与未知链路不参与
    /// 自动选择（展示列表仍会显示，标注链路类型）。同等级按名字稳定排序。
    static func autoConnectCandidates(_ hosts: [DiscoveredHost]) -> [DiscoveredHost] {
        hosts
            .filter { !$0.host.isEmpty && $0.link.autoSelectRank != nil }
            .sorted {
                let a = $0.link.autoSelectRank ?? Int.max
                let b = $1.link.autoSelectRank ?? Int.max
                if a != b { return a < b }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
    }

    /// 展示排序：与自动选择同序，但保留 Wi-Fi/未知（沉底）。
    static func displayOrder(_ hosts: [DiscoveredHost]) -> [DiscoveredHost] {
        hosts.sorted {
            let a = $0.link.autoSelectRank ?? 99
            let b = $1.link.autoSelectRank ?? 99
            if a != b { return a < b }
            if $0.host.isEmpty != $1.host.isEmpty { return !$0.host.isEmpty }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }
}

/// 这个链路该不该广播？纯决策函数：Wi-Fi 一律拒绝（永不广播 Wi-Fi，
/// 除非未来显式开一个不存在的开关——今天的语义就是拒绝），未知链路拒绝
/// （分不清是什么就当可能是 Wi-Fi 处理）。返回 (是否广播, 原因)。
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

/// BindTarget/接口快照 → 链路类型。纯函数（接口快照由调用方注入），单测
/// 直接喂 WiredFallbackTests 同款 InterfaceSnapshot。
/// 判定顺序：显式 bind 的地址先按所在接口分类；127.0.0.1 → loopback；
/// bridge* 或 ifi 0xd1 → 雷雳桥；SIOCGIFMEDIA 0x20 → 有线、0x80 → Wi-Fi；
/// 其余 unknown。
func classifyLink(bindKind: BindTarget.Kind, address: in_addr,
                  interfaces: [InterfaceSnapshot]) -> LinkKind {
    if ipv4String(address) == "127.0.0.1" { return .loopback }
    if bindKind == .bridge { return .thunderboltBridge }
    let addrStr = ipv4String(address)
    let owner = interfaces.first { $0.addresses.contains { ipv4String($0) == addrStr } }
    // 桥接口拿不到 media（ioctl ENOTTY），靠名字/ifi_type 判。
    if let name = owner?.name, name.hasPrefix("bridge") { return .thunderboltBridge }
    if owner?.ifType == 0xd1 { return .thunderboltBridge } // IFT_IEEE8021394 桥族
    switch owner?.mediaType {
    case 0x20: return .wiredEthernet     // IFM_ETHER
    case 0x80: return .wifi              // IFM_IEEE80211
    default: break
    }
    if bindKind == .wiredLAN { return .wiredEthernet }
    return .unknown
}

/// 被控端侧的广播决策装配：把 bind 结果变成 QUIC 监听要带的 TXT 记录。
/// 返回 nil = 决定不广播（Wi-Fi/未知链路），reason 供日志。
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
    let prefix: String
    if let authKey {
        let fp = PSK.fingerprint(authKey)
        prefix = String(fp.prefix(8))
    } else {
        prefix = ""   // --insecure 没有指纹可报
    }
    let txt = DiscoveryTXT.encode(name: hostName, port: port, quic: quic,
                                  fingerprintPrefix: prefix, link: link)
    return (txt, link)
}

// MARK: - 浏览器（经典 NWBrowser API，macOS 15 即可用）

/// 主控端侧浏览。真实 mDNS 只在 GUI/CLI 运行时发生；单测不构造本类型
/// （lead 红线：不真实注册/发现），解析与排序全部走上面的纯函数。
final class BonjourBrowser: @unchecked Sendable {
    var onChange: (([DiscoveredHost]) -> Void)?
    private let browser: NWBrowser
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var current: [DiscoveredHost] = []
    private(set) var browsing = false

    init() {
        queue = DispatchQueue(label: "boltkvm.discovery.browse")
        let params = NWParameters()
        params.includePeerToPeer = true
        browser = NWBrowser(for: .bonjourWithTXTRecord(type: DiscoveryConstants.serviceType, domain: nil),
                            using: params)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self else { return }
            let hosts: [DiscoveredHost] = results.compactMap { result in
                guard case .service(let name, _, _, _) = result.endpoint else { return nil }
                guard case .bonjour(let txt) = result.metadata else { return nil }
                // 逐键读取：NWTXTRecord.entries 在部分 SDK 上是 26.4+，
                // 已知键名用 getEntry 在部署目标内全可用。
                func entryString(_ key: String) -> String? {
                    guard let entry = txt.getEntry(for: key),
                          case .string(let value) = entry else { return nil }
                    return value
                }
                var dict: [String: String] = [:]
                for key in [DiscoveryConstants.txtName, DiscoveryConstants.txtQUIC,
                            DiscoveryConstants.txtFingerprint, DiscoveryConstants.txtLink,
                            DiscoveryConstants.txtVersion] {
                    if let v = entryString(key) { dict[key] = v }
                }
                let parsed = DiscoveryTXT.decode(dict)
                let host = Self.resolveIPv4(result.endpoint)
                return DiscoveredHost(name: parsed.name ?? name,
                                      host: host,
                                      port: 7474,
                                      fingerprintPrefix: parsed.fingerprintPrefix ?? "",
                                      link: parsed.link,
                                      quic: parsed.quic)
            }
            self.lock.lock()
            self.current = hosts
            let snapshot = DiscoveredHost.displayOrder(hosts)
            self.lock.unlock()
            self.onChange?(snapshot)
        }
    }

    /// 浏览结果端点 → IPv4 字符串。mDNS 名字解析是异步且依赖本机配置，
    /// 浏览阶段从端点描述里取数字地址（形如 "10.0.0.2"）；失败返回空串
    /// （该主机仍显示，连接需手动填 IP）。手写扫描而非 Regex 字面量：
    /// Swift 6.4 的词法器对 `/…/` 内的 `{1,3}` 有已知的解析坑，不值得赌。
    static func resolveIPv4(_ endpoint: NWEndpoint) -> String {
        resolveIPv4(fromText: String(describing: endpoint))
    }

    /// 纯函数版（单测直接喂字符串）。规则：四个 0-255 段、点分隔，且段后
    /// 不再紧跟数字或点——"7474" 这类端口数字不会被误当地址。
    static func resolveIPv4(fromText text: String) -> String {
        let chars = Array(text)
        var i = 0
        while i < chars.count {
            guard chars[i].isNumber else { i += 1; continue }
            var octets: [String] = []
            var j = i
            var ok = true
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
            if ok, octets.count == 4 {
                // 后面紧跟数字说明这不是完整地址（如 "1.2.3.45" 被截断读成
                // "1.2.3.4"）；跟点（服务类型 "_udp" 等）或字母是合法边界。
                let nextIsDigit = j < chars.count && chars[j].isNumber
                if !nextIsDigit { return octets.joined(separator: ".") }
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

    func stop() {
        lock.lock()
        guard browsing else { lock.unlock(); return }
        browsing = false
        lock.unlock()
        browser.cancel()
        lock.lock()
        current = []
        lock.unlock()
        onChange?([])
    }

    var hosts: [DiscoveredHost] {
        lock.lock(); defer { lock.unlock() }
        return DiscoveredHost.displayOrder(current)
    }
}

// MARK: - 链路监听（NWPathMonitor：雷雳桥/有线上下线）

/// 主控端侧的链路监视。NWPathMonitor 不直接暴露「桥接口」，但路径携带
/// 可用接口名——bridge0/en* 上线即触发回调。纯状态分类单独导出供测试。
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

    init() {}

    static func classify(path: NWPath) -> Snapshot {
        var wired = false
        var bridge = false
        var wifi = false
        for i in path.availableInterfaces {
            switch i.type {
            case .wiredEthernet:
                // 桥接口在 NWPath 里也报 wiredEthernet，靠名字分开。
                if i.name.hasPrefix("bridge") { bridge = true } else { wired = true }
            case .wifi:
                wifi = true
            default:
                break
            }
        }
        return Snapshot(satisfied: path.status == .satisfied,
                        wired: wired, bridge: bridge, wifi: wifi)
    }

    func start() {
        lock.lock()
        guard !started else { lock.unlock(); return }
        started = true
        lock.unlock()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let snap = Self.classify(path: path)
            self.lock.lock()
            self.latest = snap
            self.lock.unlock()
            self.onSnapshot?(snap)
        }
        monitor.start(queue: queue)
    }

    var snapshot: Snapshot? {
        lock.lock(); defer { lock.unlock() }
        return latest
    }

    func stop() {
        monitor.cancel()
    }
}
