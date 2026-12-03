import XCTest
@testable import BoltKVMCore

/// ⌃⌥←/→ 必须翻译为远端空间切换、⌃⌥↑ 远端调度中心、⌃⌥↓ 远端 App
/// Exposé、⇧⌘Space 远端聚焦搜索，其余一律不翻。裸 ⌃箭头与 ⌘Space 是主控
/// 本机的调度中心/聚焦搜索热键——窗口监听根本看不到它们，那个"盲区"是
/// 键盘切回主控桌面的既定出口，所以翻译必须要求多按一个修饰键。
/// 2026-12-02 夜间窗口（方案三）钉死；2026-12-03 增补 ⌃⌥↑、⌃⌥↓、⇧⌘Space。
final class SpaceSwitchHotkeyTests: XCTestCase {
    private func action(_ key: UInt16, control: Bool, option: Bool,
                        command: Bool = false, shift: Bool = false) -> RemoteAction? {
        RemoteHotkeyTranslation.action(keyCode: key, control: control, option: option,
                                       command: command, shift: shift)
    }

    func testCtrlOptionArrowsMapToSpaceActions() {
        XCTAssertEqual(action(123, control: true, option: true), .spaceLeft)
        XCTAssertEqual(action(124, control: true, option: true), .spaceRight)
    }

    func testCtrlOptionUpMapsToMissionControl() {
        XCTAssertEqual(action(126, control: true, option: true), .missionControl)
    }

    func testCtrlOptionDownMapsToAppWindows() {
        XCTAssertEqual(action(125, control: true, option: true), .appWindows)
    }

    func testShiftCommandSpaceMapsToSpotlight() {
        XCTAssertEqual(action(49, control: false, option: false,
                              command: true, shift: true), .spotlight)
    }

    func testPlainCommandSpaceStaysLocal() {
        // ⌘Space 是主控聚焦搜索热键；只按 ⌘ 不按 ⇧ 不得翻译。
        XCTAssertNil(action(49, control: false, option: false,
                            command: true, shift: false))
        XCTAssertNil(action(49, control: false, option: false,
                            command: false, shift: true))
        XCTAssertNil(action(49, control: false, option: false,
                            command: false, shift: false))
    }

    func testPlainCtrlArrowsAndUpDownStayLocal() {
        // ⌃←/→/↑/↓ 是主控本机切桌面/调度中心/应用窗口的习惯键，绝不能被翻译或转发。
        XCTAssertNil(action(123, control: true, option: false))
        XCTAssertNil(action(124, control: true, option: false))
        XCTAssertNil(action(126, control: true, option: false))
        XCTAssertNil(action(125, control: true, option: false))
    }

    func testOptionAloneOrNoModifiersStayLocal() {
        XCTAssertNil(action(123, control: false, option: true))
        XCTAssertNil(action(123, control: false, option: false))
        XCTAssertNil(action(124, control: false, option: true))
        XCTAssertNil(action(126, control: false, option: true))
        XCTAssertNil(action(125, control: false, option: true))
    }

    func testOtherKeysNeverTranslate() {
        // ⌃⌥Q（CLI 退出键）必须走原路径。
        XCTAssertNil(action(12, control: true, option: true))
    }

    func testRepeatPolicy() {
        // 空间切换按住连续切（与原生热键一致）；调度中心 / App Exposé /
        // 聚焦搜索是开合式覆盖层，只在首按触发，按住重复不闪屏。
        XCTAssertTrue(RemoteHotkeyTranslation.shouldFire(.spaceRight, isRepeat: true))
        XCTAssertTrue(RemoteHotkeyTranslation.shouldFire(.spaceLeft, isRepeat: false))
        XCTAssertFalse(RemoteHotkeyTranslation.shouldFire(.missionControl, isRepeat: true))
        XCTAssertTrue(RemoteHotkeyTranslation.shouldFire(.missionControl, isRepeat: false))
        XCTAssertFalse(RemoteHotkeyTranslation.shouldFire(.appWindows, isRepeat: true))
        XCTAssertTrue(RemoteHotkeyTranslation.shouldFire(.appWindows, isRepeat: false))
        XCTAssertFalse(RemoteHotkeyTranslation.shouldFire(.spotlight, isRepeat: true))
        XCTAssertTrue(RemoteHotkeyTranslation.shouldFire(.spotlight, isRepeat: false))
    }

    func testProtocolRawValuesArePinned() {
        // 服务端按 rawValue 分发；变更会静默破坏旧服务端兼容。
        XCTAssertEqual(RemoteAction.spaceLeft.rawValue, 4)
        XCTAssertEqual(RemoteAction.spaceRight.rawValue, 5)
        XCTAssertEqual(RemoteAction.missionControl.rawValue, 1)
        XCTAssertEqual(RemoteAction.appWindows.rawValue, 3)
        XCTAssertEqual(RemoteAction.spotlight.rawValue, 11)
    }
}
