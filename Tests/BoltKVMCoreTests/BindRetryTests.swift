import XCTest
@testable import BoltKVMCore
import Darwin

/// The server owns the virtual display, so deciding "retry" instead of "exit"
/// on a bind failure is what keeps the desktop from disappearing and coming back
/// on a headless Mac. Missing bridge, held port and a vanished address are all
/// transient; a bad `--bind` value is not.
final class BindRetryTests: XCTestCase {
    private func boltkvmError(_ code: Int) -> NSError {
        NSError(domain: "boltkvm", code: code,
                userInfo: [NSLocalizedDescriptionKey: "test error \(code)"])
    }

    func testMissingBridgeIsTransient() {
        XCTAssertTrue(isTransientBindError(boltkvmError(2002)))
    }

    func testPortStillHeldIsTransient() {
        XCTAssertTrue(isTransientBindError(POSIXError(.EADDRINUSE)))
    }

    func testAddressDisappearedIsTransient() {
        XCTAssertTrue(isTransientBindError(POSIXError(.EADDRNOTAVAIL)))
    }

    func testInvalidAddressIsFatal() {
        XCTAssertFalse(isTransientBindError(boltkvmError(2003)))
    }

    func testPermissionDeniedIsFatal() {
        XCTAssertFalse(isTransientBindError(POSIXError(.EACCES)))
    }

    private func openDescriptorCount() -> Int {
        (0..<512).reduce(0) { $0 + (fcntl($1, F_GETFD) >= 0 ? 1 : 0) }
    }

    /// 端口被占用是服务端会长期重试的常态；每次失败都必须关闭新 socket，
    /// 不能把「等待网络恢复」变成 fd 耗尽的第二条故障。
    func testRepeatedBindFailureDoesNotLeakDescriptors() throws {
        let listener = try TCPListener(port: 0, bind: "127.0.0.1")
        defer { listener.close() }
        var addr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let status = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(listener.fd, $0, &len)
            }
        }
        XCTAssertEqual(status, 0)
        let port = UInt16(bigEndian: addr.sin_port)

        let before = openDescriptorCount()
        for _ in 0..<64 {
            XCTAssertThrowsError(try TCPListener(port: port, bind: "127.0.0.1")) { error in
                XCTAssertEqual((error as? POSIXError)?.code, .EADDRINUSE)
            }
        }
        XCTAssertEqual(openDescriptorCount(), before,
                       "64 failed bind attempts must not retain 64 descriptors")
    }
}
