import XCTest
@testable import BoltKVMCore

/// `BOLTKVM_SEND_BYTE_CAP_MB` 实测阀门：合法正整数覆盖默认值，其余回退默认。
final class ServerSendByteCapTests: XCTestCase {
    func testSendByteCapOverrideParsesMegabytes() {
        XCTAssertEqual(Server.effectiveSendByteCap(default: 8 << 20,
                                                   environment: ["BOLTKVM_SEND_BYTE_CAP_MB": "16"]),
                       16 << 20)
        XCTAssertEqual(Server.effectiveSendByteCap(default: 8 << 20, environment: [:]), 8 << 20)
        XCTAssertEqual(Server.effectiveSendByteCap(default: 8 << 20,
                                                   environment: ["BOLTKVM_SEND_BYTE_CAP_MB": "0"]),
                       8 << 20)
        XCTAssertEqual(Server.effectiveSendByteCap(default: 8 << 20,
                                                   environment: ["BOLTKVM_SEND_BYTE_CAP_MB": "abc"]),
                       8 << 20)
        XCTAssertEqual(Server.effectiveSendByteCap(default: 16 << 20,
                                                   environment: ["BOLTKVM_SEND_BYTE_CAP_MB": "2048"]),
                       16 << 20, "超出上限的覆盖值视为非法")
    }
}
