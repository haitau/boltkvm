import XCTest
@testable import BoltKVMCore

/// ⌃⌥←/→ must translate to the remote space-switch semantic commands and
/// nothing else. Plain ⌃←/→ stays the local Mission Control hotkey — the
/// window monitor never sees it, and that accidental behaviour is the
/// keyboard escape hatch back to the controller, so the translation must
/// require Option. 2026-12-02 夜间窗口（方案三）钉死。
final class SpaceSwitchHotkeyTests: XCTestCase {
    private func action(_ key: UInt16, control: Bool, option: Bool) -> RemoteAction? {
        SpaceSwitchHotkey.action(keyCode: key, hasControl: control, hasOption: option)
    }

    func testCtrlOptionArrowsMapToSpaceActions() {
        XCTAssertEqual(action(123, control: true, option: true), .spaceLeft)
        XCTAssertEqual(action(124, control: true, option: true), .spaceRight)
    }

    func testPlainCtrlArrowStaysLocal() {
        // ⌃←/→ 是主控本机切桌面的习惯键，绝不能被翻译或转发。
        XCTAssertNil(action(123, control: true, option: false))
        XCTAssertNil(action(124, control: true, option: false))
    }

    func testOptionAloneOrNoModifiersStayLocal() {
        XCTAssertNil(action(123, control: false, option: true))
        XCTAssertNil(action(123, control: false, option: false))
        XCTAssertNil(action(124, control: false, option: true))
    }

    func testOtherKeysNeverTranslate() {
        // ⌃⌥↑（调度中心热键家族）与 ⌃⌥Q 都必须走原路径。
        XCTAssertNil(action(126, control: true, option: true))
        XCTAssertNil(action(125, control: true, option: true))
        XCTAssertNil(action(12, control: true, option: true))
    }

    func testProtocolRawValuesArePinned() {
        // 服务端按 rawValue 分发；4/5 变更会静默破坏旧服务端兼容。
        XCTAssertEqual(RemoteAction.spaceLeft.rawValue, 4)
        XCTAssertEqual(RemoteAction.spaceRight.rawValue, 5)
    }
}
