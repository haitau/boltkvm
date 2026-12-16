import XCTest
@testable import BoltKVMCore

/// 熄屏断言不变量：GUI 客户端会话只持有 userInitiated + latencyCritical，
/// 不持有 idleDisplaySleepDisabled——否则主控 Mac 永不熄屏。
/// 三处保留点（Server / CLI render / pattern）由 grep 分布检查覆盖。
final class ClientSessionActivityTests: XCTestCase {
    func testSessionActivityDoesNotDisableDisplaySleep() {
        let options = ClientSessionActivityPolicy.options
        XCTAssertFalse(options.contains(.idleDisplaySleepDisabled),
                       "GUI 客户端熄屏后会话应继续，不能锁死 display sleep")
        XCTAssertTrue(options.contains(.userInitiated),
                      "仍须防止 App Nap / 系统空闲睡眠，保证会话不断")
        XCTAssertTrue(options.contains(.latencyCritical))
    }
}
