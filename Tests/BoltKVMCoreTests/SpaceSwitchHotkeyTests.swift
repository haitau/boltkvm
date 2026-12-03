import XCTest
@testable import BoltKVMCore

/// ⌃⌥←/→ 必须翻译为远端空间切换、⌃⌥↑ 翻译为远端调度中心，其余一律不翻。
/// 裸 ⌃←/→/↑ 是主控本机的调度中心热键——窗口监听根本看不到它们，那个
/// "盲区"是键盘切回主控桌面的既定出口，所以翻译必须要求 Option。
/// 2026-12-02 夜间窗口（方案三）钉死；2026-12-03 增补 ⌃⌥↑。
final class SpaceSwitchHotkeyTests: XCTestCase {
    private func action(_ key: UInt16, control: Bool, option: Bool) -> RemoteAction? {
        RemoteHotkeyTranslation.action(keyCode: key, hasControl: control, hasOption: option)
    }

    func testCtrlOptionArrowsMapToSpaceActions() {
        XCTAssertEqual(action(123, control: true, option: true), .spaceLeft)
        XCTAssertEqual(action(124, control: true, option: true), .spaceRight)
    }

    func testCtrlOptionUpMapsToMissionControl() {
        XCTAssertEqual(action(126, control: true, option: true), .missionControl)
    }

    func testPlainCtrlArrowAndUpStayLocal() {
        // ⌃←/→/↑ 是主控本机切桌面/调度中心的习惯键，绝不能被翻译或转发。
        XCTAssertNil(action(123, control: true, option: false))
        XCTAssertNil(action(124, control: true, option: false))
        XCTAssertNil(action(126, control: true, option: false))
    }

    func testOptionAloneOrNoModifiersStayLocal() {
        XCTAssertNil(action(123, control: false, option: true))
        XCTAssertNil(action(123, control: false, option: false))
        XCTAssertNil(action(124, control: false, option: true))
        XCTAssertNil(action(126, control: false, option: true))
    }

    func testOtherKeysNeverTranslate() {
        // ⌃⌥↓（App Exposé：远端无免授权路径，B1 已移除）与 ⌃⌥Q 都必须走原路径。
        XCTAssertNil(action(125, control: true, option: true))
        XCTAssertNil(action(12, control: true, option: true))
    }

    func testRepeatPolicy() {
        // 空间切换按住连续切（与原生热键一致）；调度中心是开合式覆盖层，
        // 只在首按触发，按住重复不闪屏。
        XCTAssertTrue(RemoteHotkeyTranslation.shouldFire(.spaceRight, isRepeat: true))
        XCTAssertTrue(RemoteHotkeyTranslation.shouldFire(.spaceLeft, isRepeat: false))
        XCTAssertFalse(RemoteHotkeyTranslation.shouldFire(.missionControl, isRepeat: true))
        XCTAssertTrue(RemoteHotkeyTranslation.shouldFire(.missionControl, isRepeat: false))
    }

    func testProtocolRawValuesArePinned() {
        // 服务端按 rawValue 分发；4/5 变更会静默破坏旧服务端兼容。
        XCTAssertEqual(RemoteAction.spaceLeft.rawValue, 4)
        XCTAssertEqual(RemoteAction.spaceRight.rawValue, 5)
        XCTAssertEqual(RemoteAction.missionControl.rawValue, 1)
    }
}
