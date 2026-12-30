import XCTest
import Foundation
@testable import BoltKVMCore

/// Microphone return without a real microphone or TCC prompt: the diagnostic
/// test tone goes through the same conversion/accounting/send path as capture,
/// and a stub transport captures the `.micAudio` frames for inspection.
final class MicrophoneTests: XCTestCase {
    private final class CollectTransport: SessionTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var captured: [(PacketHeader, Data)] = []

        var packets: [(PacketHeader, Data)] {
            lock.lock(); defer { lock.unlock() }
            return captured
        }

        var tcpConnection: TCPConnection? { nil }
        func send(_ data: Data) throws {
            guard let header = PacketHeader.decode(data) else { return }
            let payload = data.subdata(in: HEADER_SIZE..<data.count)
            lock.lock()
            captured.append((header, payload))
            lock.unlock()
        }
        func send(header: PacketHeader, payload: Data) throws {
            lock.lock()
            captured.append((header, payload))
            lock.unlock()
        }
        func recvFrame() throws -> (PacketHeader, Data) { throw POSIXError(.ENODEV) }
        func recvFrame(from streamClass: StreamClass) throws -> (PacketHeader, Data) {
            throw POSIXError(.ENODEV)
        }
        func waitReadable(seconds: Int) -> Bool { false }
        func setRecvTimeout(_ seconds: Int) {}
        func setSessionCiphers(send: SessionCipher?, recv: SessionCipher?) {}
        var hasSessionCipher: Bool { false }
        var negotiatedTLSVersion: UInt16 { 0 }
        func close() {}
    }

    func testTestToneSends48kStereoInt16MicAudioPackets() throws {
        let transport = CollectTransport()
        let capture = MicrophoneCapture(transport: transport, testToneHz: 440)
        capture.start()
        let deadline = Date().addingTimeInterval(1.0)
        while transport.packets.isEmpty && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        capture.stop()

        let packets = transport.packets
        XCTAssertFalse(packets.isEmpty, "test tone must emit micAudio packets")
        for (header, payload) in packets {
            XCTAssertEqual(header.type, .micAudio)
            XCTAssertEqual(header.payloadLength, UInt32(payload.count))
            XCTAssertEqual(payload.count % 4, 0, "48 kHz stereo int16 = 4 bytes/frame")
        }
        let payload = try XCTUnwrap(packets.first?.1)
        let peak = payload.withUnsafeBytes { raw -> Int16 in
            raw.bindMemory(to: Int16.self).map { $0 == Int16.min ? Int16.max : abs($0) }.max() ?? 0
        }
        XCTAssertGreaterThan(peak, 1000, "the generated tone must not be silent")
    }

    /// Hardware-gated: the real default input must deliver small (≈10.7 ms)
    /// packets rather than the 100 ms AVAudioEngine tap buffers. Skipped unless
    /// BOLTKVM_MIC_DEVICE_TEST=1 (needs a microphone and TCC permission).
    func testHardwareCaptureDeliversSmallPackets() throws {
        guard ProcessInfo.processInfo.environment["BOLTKVM_MIC_DEVICE_TEST"] == "1" else {
            throw XCTSkip("set BOLTKVM_MIC_DEVICE_TEST=1 with a microphone to run")
        }
        let transport = CollectTransport()
        let capture = MicrophoneCapture(transport: transport, testToneHz: nil)
        capture.start()
        let deadline = Date().addingTimeInterval(1.5)
        while transport.packets.count < 80 && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        capture.stop()

        let packets = transport.packets
        XCTAssertGreaterThanOrEqual(packets.count, 60, "≈10.7 ms callbacks should yield ~93 packets/s")
        for (header, payload) in packets {
            XCTAssertEqual(header.type, .micAudio)
            XCTAssertEqual(payload.count % 4, 0, "48 kHz stereo int16 = 4 bytes/frame")
            XCTAssertLessThanOrEqual(payload.count, 4096, "captured packets must stay small (≤ ~21 ms)")
        }
    }
}
