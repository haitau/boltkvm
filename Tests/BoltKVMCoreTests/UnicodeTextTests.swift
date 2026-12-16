import XCTest
import Foundation
@testable import BoltKVMCore

/// Unicode committed-text 注入：线格式往返、UTF-16 分块代理对安全、
/// 服务端 command 分派。全程不投递真实 CGEvent（单测不碰窗口/键盘权限）。
final class UnicodeTextTests: XCTestCase {

    private final class NoopTransport: SessionTransport, @unchecked Sendable {
        var tcpConnection: TCPConnection? { nil }
        func send(_ data: Data) throws {}
        func send(header: PacketHeader, payload: Data) throws {}
        func recvFrame() throws -> (PacketHeader, Data) { throw POSIXError(.ENODEV) }
        func waitReadable(seconds: Int) -> Bool { false }
        func setRecvTimeout(_ seconds: Int) {}
        func setSessionCiphers(send: SessionCipher?, recv: SessionCipher?) {}
        var hasSessionCipher: Bool { false }
        func close() {}
    }

    // MARK: 线格式

    func testWireRoundTrip() {
        let text = "你好😀 Swift"
        let payload = UnicodeTextWire.makePayload(text, flags: 0x1234)
        XCTAssertNotNil(payload)
        XCTAssertEqual(payload?.first, RemoteAction.unicodeText.rawValue)
        let parsed = UnicodeTextWire.parse(payload!)
        XCTAssertEqual(parsed?.text, text)
        XCTAssertEqual(parsed?.flags, 0x1234)
    }

    func testWireRejectsEmptyOversizedAndMalformed() {
        XCTAssertNil(UnicodeTextWire.makePayload("", flags: 0))
        let huge = String(repeating: "a", count: UnicodeTextWire.maxTextBytes + 1)
        XCTAssertNil(UnicodeTextWire.makePayload(huge, flags: 0))
        XCTAssertNil(UnicodeTextWire.parse(Data([RemoteAction.unicodeText.rawValue])))
        XCTAssertNil(UnicodeTextWire.parse(
            Data([RemoteAction.unicodeText.rawValue] + [UInt8](repeating: 0, count: 8))))
    }

    func testWireRejectsOversizedAndWrongAction() {
        var oversized = UnicodeTextWire.makePayload(String(repeating: "a", count: UnicodeTextWire.maxTextBytes),
                                                    flags: 0)!
        oversized.append(0x61)
        XCTAssertNil(UnicodeTextWire.parse(oversized), "超过 maxTextBytes 的载荷必须拒收")

        var wrongAction = UnicodeTextWire.makePayload("abc", flags: 0)!
        wrongAction[wrongAction.startIndex] = RemoteAction.requestKeyframe.rawValue
        XCTAssertNil(UnicodeTextWire.parse(wrongAction), "非 unicodeText action 必须拒收")
    }

    // MARK: 分块

    func testChunkerEmptyAndPlainASCII() {
        XCTAssertEqual(UnicodeTextChunker.chunks(""), [])
        XCTAssertEqual(UnicodeTextChunker.chunks("abc"), [Array("abc".utf16)])
    }

    func testChunkerSplitsAtUnitLimit() {
        let text = String(repeating: "a", count: 45)
        let blocks = UnicodeTextChunker.chunks(text, maxUnits: 20)
        XCTAssertEqual(blocks.map(\.count), [20, 20, 5])
        XCTAssertEqual(blocks.flatMap { $0 }, Array(text.utf16))
    }

    func testChunkerNeverSplitsSurrogatePair() {
        // 2 个 emoji = 4 个 UTF-16 码元；上限 3 会切在代理对中间，必须回退到 2+2。
        let pair = String(repeating: "😀", count: 2)
        let blocks = UnicodeTextChunker.chunks(pair, maxUnits: 3)
        XCTAssertEqual(blocks.map(\.count), [2, 2])
        XCTAssertEqual(blocks.flatMap { $0 }, Array(pair.utf16))
        // 默认 20：15 个 emoji = 30 码元 → 10 + 5 个完整 emoji。
        XCTAssertEqual(UnicodeTextChunker.chunks(String(repeating: "😀", count: 15)).map(\.count),
                       [20, 10])
    }

    // MARK: 服务端分派

    func testServerCommandInjectsCommittedText() {
        let server = Server(width: 64, height: 64, codec: .prores422,
                            connection: NoopTransport(), dumpPath: nil)
        var captured: [(String, UInt64)] = []
        server.unicodeTextInjector = { text, flags in captured.append((text, flags)) }
        let payload = UnicodeTextWire.makePayload("验证码 4️⃣", flags: 0x1234)!
        server.handleCommand(payload)
        XCTAssertEqual(captured.count, 1)
        XCTAssertEqual(captured.first?.0, "验证码 4️⃣")
        XCTAssertEqual(captured.first?.1, 0x1234)
    }

    func testServerIgnoresMalformedUnicodeCommand() {
        let server = Server(width: 64, height: 64, codec: .prores422,
                            connection: NoopTransport(), dumpPath: nil)
        var calls = 0
        server.unicodeTextInjector = { _, _ in calls += 1 }
        server.handleCommand(Data([RemoteAction.unicodeText.rawValue]))
        server.handleCommand(Data([RemoteAction.unicodeText.rawValue] + [UInt8](repeating: 0, count: 8)))
        XCTAssertEqual(calls, 0)
    }
}
