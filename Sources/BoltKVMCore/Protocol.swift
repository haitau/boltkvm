import Foundation
import Darwin
import CryptoKit
import Security

struct BindTarget {
    /// Why this address was chosen. The GUI and the CLI warning hints branch on
    /// it: a wired-LAN fallback is functionally identical to a bridge bind, but
    /// it changes the threat model (the port is reachable from the whole
    /// subnet) and the bandwidth ceiling (1GbE vs ~60 Gbps Thunderbolt).
    enum Kind: Equatable {
        /// First address on a `bridge*` interface — the historical, supported path.
        case bridge
        /// No bridge address existed; this is a wired Ethernet port (`en*`,
        /// IFT_ETHER, up+running, not Wi-Fi). The "雷雳降级为有线" compatibility path.
        case wiredLAN
        /// The operator passed an explicit `--bind <ipv4>`; no advice attached.
        case explicit
    }

    let addr: in_addr
    let label: String
    let kind: Kind
    /// Nominal link rate reported by the interface (`if_data64.ifi_baudrate`),
    /// when known. Informational: ProRes sizing hints read it.
    let baudBps: UInt64?

    init(addr: in_addr, label: String, kind: Kind = .explicit, baudBps: UInt64? = nil) {
        self.addr = addr
        self.label = label
        self.kind = kind
        self.baudBps = baudBps
    }
}

/// Everything `pickAutoBind` needs about one interface. Built from getifaddrs
/// by `gatherInterfaceSnapshots`; the pure struct exists so the selection
/// matrix is unit-testable without monkey-patching the system interface list.
struct InterfaceSnapshot {
    let name: String
    /// `if_data64.ifi_type` from the interface's AF_LINK entry. Informational
    /// only: the kernel registers Wi-Fi with IFT_ETHER too, so this field alone
    /// cannot separate wired from wireless (measured 2026-12-06 — see mediaType).
    let ifType: UInt64?
    /// IFM_TYPE of the current media from SIOCGIFMEDIA: 0x20 (IFM_ETHER) wired,
    /// 0x80 (IFM_IEEE80211) Wi-Fi, nil when the ioctl fails (tunnels, loopback).
    let mediaType: UInt32?
    let up: Bool
    let running: Bool
    let baudBps: UInt64?
    let addresses: [in_addr]
}

// net/if_media.h values, spelled out because Darwin does not expose the macros
// to Swift and the numeric contract is stable across macOS releases.
private let kIFFUP: UInt32 = 0x1
private let kIFFRUNNING: UInt32 = 0x2
private let kIFMETHER: UInt32 = 0x20       // IFM_ETHER
private let kIFMIEEE80211: UInt32 = 0x80   // IFM_IEEE80211

/// SIOCGIFMEDIA as _IOWR('i', 56, struct ifmediareq) with
/// sizeof(struct ifmediareq) == 44 on arm64 macOS. Swift refuses to import the
/// macro ("structure not supported"), so the value is spelled out; verified
/// against the macOS 27.2 SDK with a clang probe on 2026-12-06.
private let kSIOCGIFMEDIA: UInt = 0xc0_2c_69_38

/// IFM_TYPE of the interface's current media, or nil when the ioctl fails
/// (tunnels and loopback return ENOTTY). The kernel registers Wi-Fi with
/// ifi_type == IFT_ETHER in getifaddrs (measured: en0 on Wi-Fi reports 0x06),
/// so SIOCGIFMEDIA is the only reliable wired-vs-Wi-Fi discriminator.
func queryMediaType(_ name: String) -> UInt32? {
    let fd = socket(AF_INET, SOCK_DGRAM, 0)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var ifmr = ifmediareq()
    memset(&ifmr, 0, MemoryLayout<ifmediareq>.size)
    let bytes = Array(name.utf8.prefix(Int(IFNAMSIZ) - 1))
    withUnsafeMutableBytes(of: &ifmr.ifm_name) { dst in
        for (i, b) in bytes.enumerated() { dst[i] = b }
    }
    guard ioctl(fd, kSIOCGIFMEDIA, &ifmr) == 0 else { return nil }
    return UInt32(bitPattern: Int32(ifmr.ifm_current)) & 0xff
}

func ipv4String(_ a: in_addr) -> String {
    var x = a
    var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
    inet_ntop(AF_INET, &x, &buf, socklen_t(INET_ADDRSTRLEN))
    return String(cString: buf)
}

func ipv4HostOrder(_ a: in_addr) -> UInt32 { UInt32(bigEndian: a.s_addr) }

/// 169.254.0.0/16 — self-assigned. On a direct Ethernet cable between two Macs
/// this is the *expected* configuration, so it is usable, only deprioritized.
func isIPv4LinkLocal(_ a: in_addr) -> Bool { (ipv4HostOrder(a) >> 16) == 0xA9FE }

/// Wired candidates must be real NIC ports: `en<N>`. This excludes `anpi*`
/// (Apple's internal network plugin interfaces, which also report IFT_ETHER
/// but never carry the peer), `bridge*` members, tunnels and loopback.
func isWiredEthernetName(_ name: String) -> Bool {
    guard name.hasPrefix("en") else { return false }
    let digits = name.dropFirst(2)
    return !digits.isEmpty && digits.allSatisfy(\.isNumber)
}

private func natSuffix(_ name: String) -> Int { Int(name.dropFirst(2)) ?? 0 }

/// Snapshot the real interface list. Type, flags and baudrate are read from
/// each interface's AF_LINK entry (AF_INET entries do not reliably carry
/// if_data64), addresses from the AF_INET entries.
func gatherInterfaceSnapshots() -> [InterfaceSnapshot] {
    var ifap: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifap) == 0, let head = ifap else { return [] }
    defer { freeifaddrs(ifap) }

    final class Row {
        let name: String
        var ifType: UInt64?
        var up = false
        var running = false
        var baudBps: UInt64?
        var addresses: [in_addr] = []
        init(name: String) { self.name = name }
    }
    var rows: [String: Row] = [:]
    func row(_ rawName: String) -> Row {
        // Aliases can arrive as "en0:1"; they are the same physical interface.
        let name = String(rawName.split(separator: ":").first ?? Substring(rawName))
        if let r = rows[name] { return r }
        let r = Row(name: name)
        rows[name] = r
        return r
    }

    var cur: UnsafeMutablePointer<ifaddrs>? = head
    while let c = cur {
        let r = row(String(cString: c.pointee.ifa_name))
        let flags = c.pointee.ifa_flags
        if flags & kIFFUP != 0 { r.up = true }
        if flags & kIFFRUNNING != 0 { r.running = true }
        if let data = c.pointee.ifa_data {
            let d = data.assumingMemoryBound(to: if_data64.self).pointee
            // ifi_type is u_char in recent SDKs (IFT_ETHER=0x06, IFT_IEEE80211=0xdd)
            r.ifType = UInt64(d.ifi_type)
            r.baudBps = d.ifi_baudrate
        }
        if let sa = c.pointee.ifa_addr, sa.pointee.sa_family == sa_family_t(AF_INET) {
            let a = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            r.addresses.append(a)
        }
        cur = c.pointee.ifa_next
    }
    return rows.values.map { r -> InterfaceSnapshot in
        // Media is queried per candidate NIC only — a plain UDP socket ioctl,
        // no privileged calls, and tunnels/loopback would fail anyway.
        let media = isWiredEthernetName(r.name) ? queryMediaType(r.name) : nil
        return InterfaceSnapshot(name: r.name, ifType: r.ifType, mediaType: media,
                                 up: r.up, running: r.running, baudBps: r.baudBps,
                                 addresses: r.addresses)
    }
}

/// Selection matrix behind `--bind auto`:
///
/// 1. `bridge*` with an IPv4 address — exactly the historical behavior, flags
///    unchecked so an existing deployment never changes its binding decision.
/// 2. Otherwise the first usable address on a wired Ethernet port: name
///    `en<N>`, media class IFM_ETHER from SIOCGIFMEDIA, up and running.
///    Wi-Fi is never selected by auto — its media type is IFM_IEEE80211 even
///    though the kernel reports ifi_type == IFT_ETHER, and it is out of the
///    supported bandwidth and threat envelope anyway (README「局域网/Wi-Fi」).
///    A globally-routable or private address beats a 169.254 link-local one;
///    when only link-local exists it is used, because a bare cable between two
///    Macs self-assigns exactly that.
/// 3. Nothing usable → 2002, which the supervisor treats as "keep the virtual
///    display and wait for a network".
func pickAutoBind(from interfaces: [InterfaceSnapshot]) throws -> BindTarget {
    for i in interfaces where i.name.hasPrefix("bridge") {
        if let addr = i.addresses.first {
            return BindTarget(addr: addr, label: "\(i.name) \(ipv4String(addr))",
                              kind: .bridge, baudBps: i.baudBps)
        }
    }

    struct WiredCandidate {
        let name: String
        let addr: in_addr
        let linkLocal: Bool
        let baudBps: UInt64?
    }
    var wired: [WiredCandidate] = []
    for i in interfaces where isWiredEthernetName(i.name) && i.mediaType == kIFMETHER
        && i.up && i.running {
        for addr in i.addresses {
            wired.append(WiredCandidate(name: i.name, addr: addr,
                                        linkLocal: isIPv4LinkLocal(addr), baudBps: i.baudBps))
        }
    }
    wired.sort {
        if $0.linkLocal != $1.linkLocal { return !$0.linkLocal }
        if natSuffix($0.name) != natSuffix($1.name) { return natSuffix($0.name) < natSuffix($1.name) }
        return ipv4HostOrder($0.addr) < ipv4HostOrder($1.addr)
    }
    if let pick = wired.first(where: { !$0.linkLocal }) ?? wired.first {
        return BindTarget(addr: pick.addr, label: "\(pick.name) \(ipv4String(pick.addr)) (wired LAN)",
                          kind: .wiredLAN, baudBps: pick.baudBps)
    }

    throw NSError(domain: "boltkvm", code: 2002, userInfo: [NSLocalizedDescriptionKey:
        "no Thunderbolt bridge or wired Ethernet address found; pass --bind <ipv4> (e.g. the LAN address), 127.0.0.1 (loopback test), or 0.0.0.0 (all interfaces)"])
}

/// "auto" picks the first address on a Thunderbolt bridge (`bridge*`), falling
/// back to a wired Ethernet port when the bridge is absent — the
/// 「雷雳降级为有线（同一网段）」scenario. Wi-Fi is deliberately not auto-selected.
/// Pass an explicit IPv4 address to override, e.g. `--bind 127.0.0.1` for
/// same-host tests.
func resolveBindAddress(_ spec: String) throws -> BindTarget {
    if spec == "auto" {
        let target = try pickAutoBind(from: gatherInterfaceSnapshots())
        if target.kind == .wiredLAN {
            // Ends up in ~/Library/Logs/BoltKVM.log on the controlled Mac.
            log("bind: no Thunderbolt bridge; using \(target.label)")
            log("bind: the port is now reachable from the whole LAN segment — prefer the 被控端 panel's 256-bit static key (README 安全)")
        }
        return target
    }
    var a = in_addr()
    guard inet_pton(AF_INET, spec, &a) == 1 else {
        throw NSError(domain: "boltkvm", code: 2003,
                      userInfo: [NSLocalizedDescriptionKey: "invalid --bind address '\(spec)'"])
    }
    return BindTarget(addr: a, label: spec)
}

/// Bind failures that can clear up on their own while the machine is still
/// useful as a display: neither the Thunderbolt bridge nor a wired Ethernet
/// port has an address yet (2002), the previous helper has not released the
/// port, or the address went away between resolving it and binding. The server
/// must not exit on these — it owns the virtual display, and exiting takes the
/// display down with it, which is visible as the desktop flipping between two
/// resolutions on a remote console.
func isTransientBindError(_ error: Error) -> Bool {
    let ns = error as NSError
    if ns.domain == "boltkvm" && ns.code == 2002 { return true }
    if let posix = error as? POSIXError {
        switch posix.code {
        case .EADDRINUSE, .EADDRNOTAVAIL, .ENETDOWN: return true
        default: return false
        }
    }
    return false
}
