import XCTest
import AppKit
@testable import BoltKVMCore

/// Geometry guard for the fullscreen chrome. The HUD is an overlay, so
/// fullscreen must always map the picture onto the whole content view — no
/// toolbar shift, no drawable resize — while the windowed picture sits below
/// the native titlebar + toolbar band.
final class ClientChromeLayoutTests: XCTestCase {
    private let content = CGSize(width: 3008, height: 1692)
    private let chrome: CGFloat = 52

    // MARK: 窗口模式（原生工具栏保留，画面在其下方）

    func testWindowedPictureSitsBelowChrome() {
        let frame = ClientController.ChromeLayout.videoFrame(
            content: content, chrome: chrome, fullScreen: false
        )
        XCTAssertEqual(frame, CGRect(x: 0, y: 0, width: 3008, height: 1640))
    }

    func testWindowedChromeLargerThanWindowIsClamped() {
        let frame = ClientController.ChromeLayout.videoFrame(
            content: CGSize(width: 800, height: 40), chrome: 100, fullScreen: false
        )
        XCTAssertEqual(frame, CGRect(x: 0, y: 0, width: 800, height: 0))
    }

    func testWindowedZeroContentStaysEmpty() {
        let frame = ClientController.ChromeLayout.videoFrame(
            content: .zero, chrome: chrome, fullScreen: false
        )
        XCTAssertEqual(frame, .zero)
    }

    // MARK: 全屏（HUD 隐藏或显示，几何都一样）

    /// 胶囊 HUD 是覆盖层：任何 chrome 数值都不再参与全屏几何，旧的
    /// 52/68/82 pt 位移彻底废弃。
    func testFullscreenAlwaysUsesWholeScreenRegardlessOfChrome() {
        for value in [CGFloat(0), 52, 68, 82] {
            let frame = ClientController.ChromeLayout.videoFrame(
                content: content, chrome: value, fullScreen: true
            )
            XCTAssertEqual(frame, CGRect(origin: .zero, size: content),
                           "chrome=\(value) must not move the fullscreen picture")
        }
    }

    func testFullscreenNeverResizesDrawable() {
        let frame = ClientController.ChromeLayout.videoFrame(
            content: content, chrome: 82, fullScreen: true
        )
        XCTAssertEqual(frame.width, content.width)
        XCTAssertEqual(frame.height, content.height,
                       "the drawable must not be resized: that is what distorted the picture")
    }

    func testFullscreenZeroContentStaysEmpty() {
        let frame = ClientController.ChromeLayout.videoFrame(
            content: .zero, chrome: 52, fullScreen: true
        )
        XCTAssertEqual(frame, .zero)
    }
}
