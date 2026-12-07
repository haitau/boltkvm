import XCTest
@testable import BoltKVMCore
import Darwin

/// T1 display-privacy and session guards. Everything here runs against the
/// pure helpers extracted from `CLI.runServer` and `Server.start()` — the real
/// paths need ScreenCaptureKit and a live virtual display, which a unit test
/// must not touch (the decision logic itself is what the task asks to pin).
final class ServerDisplayGuardTests: XCTestCase {

    // MARK: 1. builtin 虚拟屏缺失时拒绝回退（code 1002）

    /// `allowFallbackDisplay == false` 且目标 displayID 缺失时，必须拒绝回退，
    /// 绝不能落到 `content.displays.max`（那会把操作员自己的物理桌面推给远端）。
    func testMissingPreferredDisplayRefusesFallbackWhenNotAllowed() {
        let choice = Server.chooseCaptureDisplay(preferredDisplayID: 3,
                                                 shareableDisplayIDs: [1, 2],
                                                 allowFallbackDisplay: false)
        XCTAssertEqual(choice, .refuseFallback)
        XCTAssertEqual((Server.refuseFallbackError as NSError).domain, "boltkvm")
        XCTAssertEqual(Server.refuseFallbackError.code, 1002)
    }

    /// 兼容性钉子：external 模式（无 preferred id）与显式放行时，旧行为不变 ——
    /// 缺失即回退最大屏；preferred id 在列时永远精确选中。
    func testFallbackStillWorksWhenAllowed() {
        XCTAssertEqual(Server.chooseCaptureDisplay(preferredDisplayID: nil,
                                                   shareableDisplayIDs: [1, 2],
                                                   allowFallbackDisplay: false),
                       .largest, "no preferred id at all keeps the legacy largest-screen path")
        XCTAssertEqual(Server.chooseCaptureDisplay(preferredDisplayID: 3,
                                                   shareableDisplayIDs: [1, 2],
                                                   allowFallbackDisplay: true),
                       .largest, "external-mode compatibility: missing id falls back to largest")
        XCTAssertEqual(Server.chooseCaptureDisplay(preferredDisplayID: 2,
                                                   shareableDisplayIDs: [1, 2, 3],
                                                   allowFallbackDisplay: false),
                       .preferred(2), "a present preferred id is used even with fallback forbidden")
        XCTAssertEqual(Server.chooseCaptureDisplay(preferredDisplayID: 3,
                                                   shareableDisplayIDs: [],
                                                   allowFallbackDisplay: false),
                       .refuseFallback, "empty shareable content is still a refusal, not a fallback")
    }

    /// CLI 侧的门禁规则：builtin 虚拟屏 + 有 preferredDisplayID（builtin 模式
    /// 下必然成立）必须强制 allowFallbackDisplay=false；external 模式保持 true。
    func testCLIForcesFallbackOffOnlyForBuiltinWithPreferredID() {
        XCTAssertFalse(CLI.allowsFallbackDisplay(isBuiltinVirtualDisplay: true, preferredDisplayID: 3),
                       "builtin virtual display must never fall back to the physical screen")
        XCTAssertTrue(CLI.allowsFallbackDisplay(isBuiltinVirtualDisplay: false, preferredDisplayID: nil),
                      "external mode keeps the legacy fallback")
        XCTAssertTrue(CLI.allowsFallbackDisplay(isBuiltinVirtualDisplay: true, preferredDisplayID: nil),
                      "no preferred id means nothing to refuse (defensive)")
        XCTAssertTrue(CLI.allowsFallbackDisplay(isBuiltinVirtualDisplay: false, preferredDisplayID: 3),
                      "explicit --display-id with external display keeps the debug fallback")
    }

    /// 默认值必须保持 true：直接构造的 Server（external/测试路径）行为不变。
    func testServerDefaultsToAllowingFallback() throws {
        let server = try makeServer()
        XCTAssertTrue(server.allowFallbackDisplay)
        let strict = try makeServer(allowFallbackDisplay: false)
        XCTAssertFalse(strict.allowFallbackDisplay)
    }

    // MARK: 2. 同逻辑分辨率下 quality=0/1 产出正确的推流宽高

    /// 同一逻辑分辨率下切换 quality 必须改变推流尺寸（这正是把 captureW/H
    /// 计算拆出"尺寸是否变化"判断之外的原因）。
    func testQualitySwitchAtSameLogicalResolutionChangesStreamSize() {
        let q0 = CLI.captureSize(logicalWidth: 1920, logicalHeight: 1080, quality: 0)
        XCTAssertEqual(q0.width, 1920, "quality 0 keeps the logical width")
        XCTAssertEqual(q0.height, 1080, "quality 0 keeps the logical height")
        let q1 = CLI.captureSize(logicalWidth: 1920, logicalHeight: 1080, quality: 1)
        XCTAssertEqual(q1.width, 3840, "quality 1 doubles the logical width")
        XCTAssertEqual(q1.height, 2160, "quality 1 doubles the logical height")
        XCTAssertNotEqual(q0.width, q1.width, "a quality switch at one resolution must change the stream size")
    }

    /// quality 0 的宽度上限是 3840，并按比例缩高。
    func testQuality0CapsWidthAt3840() {
        let capped = CLI.captureSize(logicalWidth: 5120, logicalHeight: 2880, quality: 0)
        XCTAssertEqual(capped.width, 3840)
        XCTAssertEqual(capped.height, 2160)
        let doubled = CLI.captureSize(logicalWidth: 5120, logicalHeight: 2880, quality: 1)
        XCTAssertEqual(doubled.width, 10240)
        XCTAssertEqual(doubled.height, 5760)
    }

    // MARK: 3. quality=0 在奇数逻辑高度下仍为偶数输出

    /// 1728×1117（MacBook Pro 面板的 looks-like 尺寸）高度为奇数；
    /// VideoToolbox 拒绝奇数维度，输出必须经 evenVideoSize 取偶。
    func testQuality0KeepsEvenOutputForOddLogicalHeight() {
        let q0 = CLI.captureSize(logicalWidth: 1728, logicalHeight: 1117, quality: 0)
        XCTAssertEqual(q0.width, 1728, "the width is already even and stays")
        XCTAssertEqual(q0.height, 1116, "odd height rounds down by one row, not up")
        XCTAssertEqual(q0.width % 2, 0)
        XCTAssertEqual(q0.height % 2, 0)
        let q1 = CLI.captureSize(logicalWidth: 1728, logicalHeight: 1117, quality: 1)
        XCTAssertEqual(q1.width, 3456, "the 2× backing is already even and stays so")
        XCTAssertEqual(q1.height, 2234)
        XCTAssertEqual(q1.width % 2, 0)
        XCTAssertEqual(q1.height % 2, 0)
    }

    /// 任意奇数尺寸经 captureSize 后必须输出偶数（含最小值钳制到 2）。
    func testEvenOutputInvariantAcrossOddSizes() {
        for (w, h) in [(1729, 1117), (2561, 1441), (3839, 2161), (641, 481)] {
            for quality: UInt8 in [0, 1] {
                let size = CLI.captureSize(logicalWidth: w, logicalHeight: h, quality: quality)
                XCTAssertEqual(size.width % 2, 0, "\(w)x\(h) q\(quality) width must be even")
                XCTAssertEqual(size.height % 2, 0, "\(w)x\(h) q\(quality) height must be even")
                XCTAssertGreaterThanOrEqual(size.width, 2)
                XCTAssertGreaterThanOrEqual(size.height, 2)
            }
        }
    }

    // MARK: helpers

    private func makeServer(allowFallbackDisplay: Bool = true) throws -> Server {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        return Server(width: 64, height: 64, codec: .hevc,
                      connection: TCPConnection(fd: fds[0]), dumpPath: nil,
                      allowFallbackDisplay: allowFallbackDisplay)
    }
}
