import XCTest
@testable import BoltKVMCore

/// BOLTKVM_FRAME_TRACE 逐帧 JSONL：默认关闭；开启后按行写 role/event/pts/字段。
final class FrameTraceTests: XCTestCase {
    func testDisabledTraceIsDisabled() {
        let trace = FrameTrace(path: nil)
        XCTAssertFalse(trace.isEnabled)
        trace.record("server", "encoded", pts: 1, ["encode_ms": 1.0])   // 不应崩溃/写文件
    }

    func testRecordWritesJSONLines() throws {
        let path = NSTemporaryDirectory() + "frame-trace-\(UUID().uuidString).jsonl"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let trace = FrameTrace(path: path)
        XCTAssertTrue(trace.isEnabled)
        trace.record("server", "encoded", pts: 123, ["encode_ms": 1.5, "bytes": 10, "key": true])
        trace.record("client", "recv", pts: 123, ["recv_ms": 2.0])

        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
        XCTAssertEqual(lines.count, 2)
        let first = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any])
        XCTAssertEqual(first["role"] as? String, "server")
        XCTAssertEqual(first["event"] as? String, "encoded")
        XCTAssertEqual((first["pts"] as? NSNumber)?.int64Value, 123)
        XCTAssertEqual((first["encode_ms"] as? NSNumber)?.doubleValue, 1.5)
        XCTAssertEqual((first["bytes"] as? NSNumber)?.intValue, 10)
        XCTAssertEqual(first["key"] as? Bool, true)
        let second = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(lines[1].utf8)) as? [String: Any])
        XCTAssertEqual(second["role"] as? String, "client")
        XCTAssertEqual(second["event"] as? String, "recv")
    }
}
