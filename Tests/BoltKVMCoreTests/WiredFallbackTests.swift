import XCTest
@testable import BoltKVMCore
import Darwin

/// `--bind auto` used to mean "first IPv4 on bridge*, or wait forever", which
/// made the「雷雳降级为有线（同一网段）」downgrade a hard stop: the controlled
/// Mac kept the virtual display but never listened. The selection matrix is
/// pinned here so a wired-LAN fallback can never silently swallow a bridge,
/// never grab Wi-Fi, and stays deterministic.
///
/// The Wi-Fi cases mirror the measured kernel behavior, not the documentation:
/// getifaddrs reports ifi_type == IFT_ETHER for Wi-Fi interfaces, so only the
/// SIOCGIFMEDIA media class (0x20 wired, 0x80 wireless) separates them.
final class WiredFallbackTests: XCTestCase {
    private let wiredMedia: UInt32 = 0x20      // IFM_ETHER
    private let wifiMedia: UInt32 = 0x80       // IFM_IEEE80211
    private let kernelEtherType: UInt64 = 0x06 // IFT_ETHER, also reported for Wi-Fi

    private func addr(_ s: String) -> in_addr {
        var a = in_addr()
        XCTAssertEqual(inet_pton(AF_INET, s, &a), 1, "bad test address \(s)")
        return a
    }

    private func iface(_ name: String, media: UInt32?, ifi: UInt64? = 0x06, // IFT_ETHER as kernels report it, even for Wi-Fi
                       up: Bool = true, running: Bool = true,
                       baud: UInt64? = 1_000_000_000, addrs: [String]) -> InterfaceSnapshot {
        InterfaceSnapshot(name: name, ifType: ifi, mediaType: media, up: up,
                          running: running, baudBps: baud, addresses: addrs.map(addr))
    }

    private func wired(_ name: String, addrs: [String], baud: UInt64? = 1_000_000_000) -> InterfaceSnapshot {
        iface(name, media: wiredMedia, baud: baud, addrs: addrs)
    }

    private func wifi(_ name: String, addrs: [String]) -> InterfaceSnapshot {
        iface(name, media: wifiMedia, ifi: kernelEtherType, baud: nil, addrs: addrs)
    }

    func testBridgeBeatsWired() throws {
        let t = try pickAutoBind(from: [
            wired("en0", addrs: ["192.0.2.10"]),
            iface("bridge0", media: nil, ifi: 0xd1, baud: nil, addrs: ["10.0.0.2"]),
        ])
        XCTAssertEqual(t.kind, .bridge)
        XCTAssertEqual(ipv4String(t.addr), "10.0.0.2")
        XCTAssertEqual(t.label, "bridge0 10.0.0.2")
        XCTAssertNil(t.baudBps)
    }

    func testWiredFallbackWhenBridgeAbsent() throws {
        let t = try pickAutoBind(from: [
            wired("en0", addrs: ["192.0.2.10"], baud: 1_000_000_000),
        ])
        XCTAssertEqual(t.kind, .wiredLAN)
        XCTAssertEqual(ipv4String(t.addr), "192.0.2.10")
        XCTAssertEqual(t.label, "en0 192.0.2.10 (wired LAN)")
        XCTAssertEqual(t.baudBps, 1_000_000_000)
    }

    func testWiFiIsNeverAutoSelected() {
        // Measured trap: the kernel reports ifi_type == IFT_ETHER for Wi-Fi,
        // so a candidate with the wrong media class must be rejected even when
        // ifi_type looks wired.
        let only = [wifi("en0", addrs: ["198.51.100.40"])]
        XCTAssertThrowsError(try pickAutoBind(from: only)) { e in
            XCTAssertEqual((e as NSError).code, 2002)
            XCTAssertTrue(((e as NSError).userInfo[NSLocalizedDescriptionKey] as? String)?.contains("wired Ethernet") == true)
        }
    }

    func testWiFiLosesToWired() throws {
        let t = try pickAutoBind(from: [
            wifi("en1", addrs: ["198.51.100.30"]),
            wired("en0", addrs: ["192.0.2.10"]),
        ])
        XCTAssertEqual(t.kind, .wiredLAN)
        XCTAssertEqual(ipv4String(t.addr), "192.0.2.10")
    }

    /// Unknown media (ioctl failed / never queried) must not become a candidate:
    /// an unclassified interface could be anything, including Wi-Fi.
    func testUnknownMediaNeverSelected() {
        XCTAssertThrowsError(try pickAutoBind(from: [
            iface("en7", media: nil, addrs: ["192.0.2.20"]),
        ]))
    }

    /// anpi* is an Apple internal interface that also reports IFT_ETHER; the
    /// `en<N>` name filter is what keeps it (and utun/gif/lo) out.
    func testNonEthernetNamesIgnored() {
        let only = [iface("anpi0", media: wiredMedia, ifi: kernelEtherType, baud: nil, addrs: ["10.9.9.9"])]
        XCTAssertThrowsError(try pickAutoBind(from: only))
    }

    func testDownOrNotRunningIgnored() {
        XCTAssertThrowsError(try pickAutoBind(from: [iface("en7", media: wiredMedia, up: false, addrs: ["192.0.2.20"])]))
        XCTAssertThrowsError(try pickAutoBind(from: [iface("en7", media: wiredMedia, running: false, addrs: ["192.0.2.20"])]))
    }

    func testGlobalAddressBeatsLinkLocal() throws {
        let t = try pickAutoBind(from: [
            wired("en9", addrs: ["169.254.3.9"]),
            wired("en7", addrs: ["192.0.2.20"]),
        ])
        XCTAssertEqual(ipv4String(t.addr), "192.0.2.20")
        XCTAssertEqual(t.label.split(separator: " ").first, "en7")
    }

    /// A bare Ethernet cable between two Macs self-assigns 169.254/16 on both
    /// ends; that is the expected configuration, so it must still be usable.
    func testLinkLocalOnlyIsUsable() throws {
        let t = try pickAutoBind(from: [
            wired("en9", addrs: ["169.254.3.9"]),
        ])
        XCTAssertEqual(t.kind, .wiredLAN)
        XCTAssertEqual(ipv4String(t.addr), "169.254.3.9")
        XCTAssertEqual(t.label.split(separator: " ").first, "en9")
    }

    func testLowerEnIndexWins() throws {
        let t = try pickAutoBind(from: [
            wired("en10", addrs: ["10.0.0.10"]),
            wired("en2", addrs: ["10.0.0.2"]),
        ])
        XCTAssertEqual(t.label.split(separator: " ").first, "en2")
    }

    func testEmptyListThrowsTransientCode() {
        XCTAssertThrowsError(try pickAutoBind(from: [])) { e in
            XCTAssertEqual((e as NSError).code, 2002)
            XCTAssertTrue(isTransientBindError(e), "2002 must stay transient or the supervisor would kill the virtual display loop")
        }
    }

    func testExplicitBindStaysExplicit() throws {
        let t = try resolveBindAddress("127.0.0.1")
        XCTAssertEqual(t.kind, .explicit)
        XCTAssertEqual(t.label, "127.0.0.1")
    }

    /// Real getifaddrs path: the snapshot pass must at least find loopback, and
    /// the live Wi-Fi interface (if any) must be classified as 0x80, never as a
    /// wired candidate.
    func testRealHostSnapshotClassifiesMedia() {
        let snapshots = gatherInterfaceSnapshots()
        XCTAssertTrue(snapshots.contains { $0.name == "lo0" && $0.addresses.contains { ipv4String($0) == "127.0.0.1" } })
        let auto = try? pickAutoBind(from: snapshots)
        // Whatever this host has, auto must never land on a Wi-Fi-classed port.
        if let t = auto, t.kind == .wiredLAN {
            let name = t.label.split(separator: " ").first.map(String.init) ?? ""
            let snap = snapshots.first { $0.name == name }
            XCTAssertEqual(snap?.mediaType, 0x20, "wiredLAN pick \(name) has media \(snap?.mediaType.map(String.init) ?? "nil")")
        }
    }

    /// `--seconds N` must actually bound the server: acceptOrTimeout returns
    /// nil (not a parked thread) when nobody connects. Found 2026-12-06 when a
    /// `--seconds 2` smoke server never exited.
    func testAcceptTimeoutBoundsTheWait() throws {
        let listener = try TCPListener(port: 0, bind: "127.0.0.1")
        defer { listener.close() }
        let start = DispatchTime.now().uptimeNanoseconds
        let result = try listener.acceptOrTimeout(0.3)
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000
        XCTAssertNil(result, "no client dialed this port, so the wait must time out")
        XCTAssertLessThan(elapsed, 3.0, "timeout must be honored, not parked forever")
    }

    func testListenLabelParsing() {
        XCTAssertEqual(listenLabel(fromLine: "listening on bridge0 10.0.0.2:7474 (forever), auth=psk; waiting for client"),
                       "bridge0 10.0.0.2")
        XCTAssertEqual(listenLabel(fromLine: "listening on en7 192.0.2.20 (wired LAN):7474 (forever), auth=psk; waiting for client"),
                       "en7 192.0.2.20 (wired LAN)")
        XCTAssertNil(listenLabel(fromLine: "client connected"))
        XCTAssertNil(listenLabel(fromLine: "listening on "))
    }
}
