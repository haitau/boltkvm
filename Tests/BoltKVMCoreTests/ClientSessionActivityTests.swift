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

    /// P2-8（6002fdd 跟进）：缺密钥早退分支此前零测试。connect 在密钥检查前
    /// 只会 disconnect（全链 nil 守卫）+ 挂 activity，真实 Renderer 在测试里
    /// 可构造（先例：CursorSyncTests），无需任何重构即可直测该分支。密钥环境
    /// 不可靠（ProcessInfo.environment 是进程级快照，setenv 改 BOLTKVM_KEY /
    /// HOME 不保证被 resolveAuthSecret 看见），所以注入 authSecretProvider
    /// 返回 nil 强制走分支：断言 activity 收尾、onEnd 有通知、状态报缺密钥、
    /// 不留 worker 线程，全程无异常。
    func testConnectWithoutAuthSecretEndsCleanlyAndNotifiesOnEnd() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            return XCTFail("测试机拿不到 Metal device：本测试需要真实 Renderer，禁止替身")
        }
        let renderer = try Renderer(device: device)
        let session = ClientSession(renderer: renderer)
        session.authSecretProvider = { nil }   // 强制走「缺密钥早退」分支

        let ended = expectation(description: "onEnd notified")
        var states: [ClientSession.State] = []
        session.onEnd = { ended.fulfill() }
        session.onState = { states.append($0) }   // 与 connect 一样都投递到主线程

        session.connect(host: "127.0.0.1", port: 1, secret: nil,
                        forwardInput: false, playAudio: false, shareClipboard: false)

        wait(for: [ended], timeout: 5)
        XCTAssertFalse(session.isActive, "缺密钥不得留下 worker 线程（activity 也应已收尾）")
        XCTAssertEqual(states.count, 2, "disconnect 的 idle + 缺密钥的 failed，各恰好一次")
        guard case .failed(let why) = session.state else {
            return XCTFail("期望 .failed，实际 \(session.state)")
        }
        XCTAssertEqual(why, L.t("client.key.missing"), "状态栏必须报缺密钥")
        XCTAssertFalse(session.isForwardingInput, "未建连不得留下任何输入捕获")
    }
}
