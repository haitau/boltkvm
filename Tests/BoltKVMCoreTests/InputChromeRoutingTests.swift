import XCTest
import AppKit
import Darwin
@testable import BoltKVMCore

/// 点击路由端到端：真实窗口 + 合成 NSEvent，直接驱动
/// `WindowInputCapture.route`。覆盖任务书列的四种情形——窗口模式、
/// 全屏 HUD 隐藏、全屏 HUD 显示时点击 HUD 不转发远端、点击画面正常转发。
/// 路由完全由事件自身位置的 hit test 决定，不再依赖屏幕坐标偏移。
/// AppKit 的窗口/视图只能在主线程动，整个用例挂 @MainActor。
@MainActor
final class InputChromeRoutingTests: XCTestCase {
    private let size = CGSize(width: 1200, height: 800)
    /// socketpair 的另一端，让 InputSender 的发送成功落地。
    private var peerFD: Int32 = -1
    /// 用过的窗口，下一个用例开始时统一收掉（tearDown 的基方法是非隔离
    /// 的，动不了这些主线程状态；改在每个用例开头 reset）。
    private var windows: [NSWindow] = []

    /// 每个用例开头调用：清掉上一个用例可能残留的全局 HUD 引用与窗口。
    private func resetFixture() {
        FullScreenHUDView.current = nil
        for window in windows { window.orderOut(nil) }
        windows.removeAll()
        if peerFD >= 0 { close(peerFD); peerFD = -1 }
    }

    // MARK: - Fixtures

    /// 窗口 + 画面视图。`videoTop` 是画面上沿在 contentView 坐标里的高度：
    /// 传满高即全屏铺满，传“满高-52”即窗口模式（上方留一条 chrome 带）。
    private func makeWindow(videoTop: CGFloat) -> (NSWindow, NSView) {
        // 用 nonactivatingPanel：xctest 宿主激活不了（active=false），普通
        // 窗口做不成 key window；nonactivatingPanel 无需激活即可成为 key，
        // 合成点击才能走到完整的画面路由。
        let window = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .resizable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let video = NSView(frame: CGRect(x: 0, y: 0, width: size.width, height: videoTop))
        window.contentView!.addSubview(video)
        windows.append(window)
        return (window, video)
    }

    /// 在 contentView 顶部挂一个胶囊 HUD（不真正 install，测试里手工定框）。
    private func installHUD(in window: NSWindow) -> FullScreenHUDView {
        let hud = FullScreenHUDView(actions: FullScreenHUDView.Actions(
            missionControl: {}, desktop: {}, hotkeys: {}, exitFullScreen: {},
            pointerEntered: {}, pointerLeft: {}
        ))
        hud.frame = CGRect(x: 300, y: size.height - 60, width: 600, height: 52)
        window.contentView!.addSubview(hud)
        // “HUD 或其子视图”里的子视图：模拟按钮。
        let button = NSView(frame: CGRect(x: 20, y: 10, width: 80, height: 32))
        hud.addSubview(button)
        FullScreenHUDView.current = hud
        return hud
    }

    private func makeCapture(video: NSView) -> WindowInputCapture {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        peerFD = fds[1]
        let capture = WindowInputCapture(transport: LegacyTCPTransport(TCPConnection(fd: fds[0])), view: video)
        // 画面比例 = 视图比例：fit 覆盖整个视图，位置换算不受黑边干扰。
        capture.aspectProvider = { [weak video] in
            guard let video, video.bounds.height > 0 else { return 0 }
            return video.bounds.width / video.bounds.height
        }
        return capture
    }

    /// contentView 坐标 → window base 坐标（合成事件的 locationInWindow）。
    private func location(_ x: CGFloat, _ y: CGFloat, window: NSWindow) -> NSPoint {
        window.contentView!.convert(NSPoint(x: x, y: y), to: nil)
    }

    private func click(_ x: CGFloat, _ y: CGFloat, window: NSWindow) -> NSEvent {
        NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: location(x, y, window: window),
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1.0
        )!
    }

    private func moved(_ x: CGFloat, _ y: CGFloat, window: NSWindow) -> NSEvent {
        NSEvent.mouseEvent(
            with: .mouseMoved,
            location: location(x, y, window: window),
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 0,
            pressure: 0
        )!
    }

    /// 鼠标按下要求 key window（激活点击归 AppKit）。窗口是
    /// nonactivatingPanel（见 makeWindow）：无需激活，orderFront +
    /// makeKey 即可成为 key；直接 makeKey 而不先展示是 no-op。
    @discardableResult
    private func makeKey(_ window: NSWindow) -> Bool {
        window.orderFrontRegardless()
        window.makeKey()
        return window.isKeyWindow
    }

    // MARK: 情形一：窗口模式

    func testWindowedClickInsidePictureForwards() throws {
        resetFixture()
        let (window, video) = makeWindow(videoTop: size.height - 52)
        let capture = makeCapture(video: video)
        guard makeKey(window) else {
            throw XCTSkip("test environment cannot make the window key; run under a GUI session")
        }
        let center = location(size.width / 2, (size.height - 52) / 2, window: window)
        XCTAssertNil(capture.route(click(center.x, center.y, window: window)),
                     "picture click must be forwarded and swallowed locally")
        XCTAssertEqual(capture.forwardedEventCount, 1)
    }

    func testWindowedClickOnChromeBandStaysLocal() throws {
        let (window, video) = makeWindow(videoTop: size.height - 52)
        let capture = makeCapture(video: video)
        guard makeKey(window) else {
            throw XCTSkip("test environment cannot make the window key; run under a GUI session")
        }
        // 画面上沿之上（标题栏+工具栏带）永远是本机 chrome。
        let band = location(size.width / 2, size.height - 20, window: window)
        XCTAssertNotNil(capture.route(click(band.x, band.y, window: window)),
                        "chrome-band click must stay local")
        XCTAssertNotNil(capture.route(moved(band.x, band.y, window: window)),
                        "chrome-band move must stay local")
        XCTAssertEqual(capture.forwardedEventCount, 0)
    }

    // MARK: 情形二：全屏、HUD 隐藏

    func testFullScreenWithHiddenHUDForwardsPictureClick() throws {
        let (window, video) = makeWindow(videoTop: size.height)
        let capture = makeCapture(video: video)
        let hud = installHUD(in: window)
        hud.isHidden = true          // 装了但没显示：不拦点击
        guard makeKey(window) else {
            throw XCTSkip("test environment cannot make the window key; run under a GUI session")
        }
        let center = location(size.width / 2, size.height / 2, window: window)
        let baseline = capture.forwardedEventCount
        XCTAssertNil(capture.route(click(center.x, center.y, window: window)),
                     "hidden HUD must not intercept picture clicks")
        XCTAssertNil(capture.route(moved(center.x, center.y, window: window)),
                     "hidden HUD must not intercept picture moves")
        XCTAssertEqual(capture.forwardedEventCount, baseline + 2,
                       "both the click and the move must reach the remote")
    }

    // MARK: 情形三：全屏、HUD 显示，点在 HUD 上

    func testFullScreenVisibleHUDClickStaysLocal() throws {
        let (window, video) = makeWindow(videoTop: size.height)
        let capture = makeCapture(video: video)
        let hud = installHUD(in: window)
        hud.isHidden = false
        hud.alphaValue = 1
        guard makeKey(window) else {
            throw XCTSkip("test environment cannot make the window key; run under a GUI session")
        }
        // 点在 HUD 本体上。
        let onHud = location(600, size.height - 30, window: window)
        XCTAssertNotNil(capture.route(click(onHud.x, onHud.y, window: window)),
                        "HUD click must stay local")
        // 点在 HUD 的子视图（按钮）上同样放行。
        let onChild = location(340, size.height - 40, window: window)
        XCTAssertNotNil(capture.route(click(onChild.x, onChild.y, window: window)),
                        "HUD child click must stay local")
        // HUD 上的移动也不转发。
        XCTAssertNotNil(capture.route(moved(onHud.x, onHud.y, window: window)),
                        "HUD move must stay local")
        XCTAssertEqual(capture.forwardedEventCount, 0)
    }

    // MARK: 情形四：全屏、HUD 显示，点在画面上

    func testFullScreenVisibleHUDClickOnPictureStillForwards() throws {
        resetFixture()
        let (window, video) = makeWindow(videoTop: size.height)
        let capture = makeCapture(video: video)
        let hud = installHUD(in: window)
        hud.isHidden = false
        hud.alphaValue = 1
        guard makeKey(window) else {
            throw XCTSkip("test environment cannot make the window key; run under a GUI session")
        }
        // HUD 挂在顶部，画面中下部不受它影响。
        let lower = location(size.width / 2, size.height / 4, window: window)
        XCTAssertNil(capture.route(click(lower.x, lower.y, window: window)),
                     "HUD 显示时画面点击仍要正常转发")
        XCTAssertEqual(capture.forwardedEventCount, 1)
    }

    // MARK: 键盘不跟随指针（2026-12-08 回归：按键曾按指针位置门禁，
    // 鼠标停在画面外时整场会话 keys=0）

    private func key(_ type: NSEvent.EventType, _ keyCode: UInt16,
                     at x: CGFloat, _ y: CGFloat, window: NSWindow) -> NSEvent {
        NSEvent.keyEvent(
            with: type,
            location: location(x, y, window: window),
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "a",
            charactersIgnoringModifiers: "a",
            isARepeat: false,
            keyCode: keyCode
        )!
    }

    func testKeyDownForwardsEvenWhenPointerOutsidePicture() throws {
        resetFixture()
        let (window, video) = makeWindow(videoTop: size.height - 52)
        let capture = makeCapture(video: video)
        guard makeKey(window) else {
            throw XCTSkip("test environment cannot make the window key; run under a GUI session")
        }
        // keyDown 的 locationInWindow 落在画面之外（chrome 带 / 窗口边缘），
        // 键盘也必须照常转发——键盘跟随焦点，不跟随指针。
        let outside = location(size.width / 2, size.height - 20, window: window)
        XCTAssertNil(capture.route(key(.keyDown, 0, at: outside.x, outside.y, window: window)),
                     "指针在画面外的 keyDown 仍要转发（回归 2026-12-08）")
        XCTAssertEqual(capture.forwardedEventCount, 1)
        XCTAssertNil(capture.route(key(.keyUp, 0, at: outside.x, outside.y, window: window)),
                     "已转发 keyDown 的 keyUp 必须成对转发")
        XCTAssertEqual(capture.forwardedEventCount, 2)
    }

    func testRemoteHotkeyStaysLocalRegardlessOfPointer() throws {
        resetFixture()
        let (window, video) = makeWindow(videoTop: size.height)
        let capture = makeCapture(video: video)
        guard makeKey(window) else {
            throw XCTSkip("test environment cannot make the window key; run under a GUI session")
        }
        // ⌃⌥←（keyCode 123 + control+option）是远端空间切换语义命令：被
        // 本地吞掉（route 返回 nil）并转成语义动作，绝不产生裸键转发。
        // 用 CGEvent 构造（与真实系统事件同源；NSEvent.keyEvent 合成在部分
        // 环境会丢修饰旗标）。
        let cg = CGEvent(keyboardEventSource: nil, virtualKey: 123, keyDown: true)!
        cg.flags = [.maskControl, .maskAlternate]
        let hotkey = NSEvent(cgEvent: cg)!
        XCTAssertNil(capture.route(hotkey),
                     "语义热键被吞（转成语义动作），不产生裸键转发")
        XCTAssertEqual(capture.forwardedEventCount, 0)
    }

    // MARK: 焦点守卫（2026-12-08 二轮审计 P1：非 key 窗口不转发键盘）

    func testNonKeyWindowKeyDownStaysLocal() throws {
        resetFixture()
        let (window, video) = makeWindow(videoTop: size.height - 52)
        let capture = makeCapture(video: video)
        // 不 makeKey：nonactivatingPanel 默认非 key。键盘焦点在别的窗口时，
        // keyDown 属于持焦窗口，放行本地、绝不转发远端。
        XCTAssertFalse(window.isKeyWindow, "用例前提：窗口不是 key window")
        let anywhere = location(size.width / 2, size.height - 20, window: window)
        XCTAssertNotNil(capture.route(key(.keyDown, 0, at: anywhere.x, anywhere.y, window: window)),
                        "非 key 窗口的 keyDown 放行本地，不转发")
        XCTAssertEqual(capture.forwardedEventCount, 0)
    }

    func testNonKeyWindowStillForwardsPairedKeyUpAndClearsState() throws {
        resetFixture()
        let (window, video) = makeWindow(videoTop: size.height - 52)
        let capture = makeCapture(video: video)
        guard makeKey(window) else {
            throw XCTSkip("test environment cannot make the window key; run under a GUI session")
        }
        let anywhere = location(size.width / 2, size.height - 20, window: window)
        XCTAssertNil(capture.route(key(.keyDown, 0, at: anywhere.x, anywhere.y, window: window)))
        XCTAssertEqual(capture.forwardedEventCount, 1)

        // 切焦瞬间（窗口离开屏幕即失焦）：keyUp 必须成对转发并清理集合，
        // 否则远端卡键（关键不变量）。
        window.orderOut(nil)
        XCTAssertFalse(window.isKeyWindow, "用例前提：切焦后窗口不是 key window")
        XCTAssertNil(capture.route(key(.keyUp, 0, at: anywhere.x, anywhere.y, window: window)),
                      "已记录的 keyUp 在非 key 窗口下仍要成对转发")
        XCTAssertEqual(capture.forwardedEventCount, 2)

        // 集合已清理：同码 keyUp 再次到来没有可配对的 keyDown，放行不转发。
        XCTAssertNotNil(capture.route(key(.keyUp, 0, at: anywhere.x, anywhere.y, window: window)),
                        "成对释放后同码 keyUp 回到放行路径")
        XCTAssertEqual(capture.forwardedEventCount, 2, "清理后的 keyUp 绝不重复转发")
    }

    // MARK: T5：输入链路面向 SessionTransport（无 TCP 底座的 QUIC 形状）

    /// QUIC 形状替身：`tcpConnection == nil`（模拟无 TCP 底座的 QUIC 传输），
    /// send 只收集帧不真发网。T5 之后输入链路对传输的全部依赖就是
    /// SessionTransport 本身——这个替身钉住「QUIC 会话上输入照常工作」。
    private final class StubSessionTransport: SessionTransport, @unchecked Sendable {
        private let lock = NSLock()
        private(set) var frames: [(PacketHeader, Data)] = []

        var tcpConnection: TCPConnection? { nil }
        func send(_ data: Data) throws {
            guard let header = PacketHeader.decode(data) else { return }
            let payload = data.count > HEADER_SIZE ? Data(data.dropFirst(HEADER_SIZE)) : Data()
            lock.lock(); frames.append((header, payload)); lock.unlock()
        }
        func send(header pkt: PacketHeader, payload: Data) throws {
            lock.lock(); frames.append((pkt, payload)); lock.unlock()
        }
        func recvFrame() throws -> (PacketHeader, Data) { throw POSIXError(.ENODEV) }
        func waitReadable(seconds: Int) -> Bool { false }
        func setRecvTimeout(_ seconds: Int) {}
        func setSessionCiphers(send: SessionCipher?, recv: SessionCipher?) {}
        var hasSessionCipher: Bool { false }
        func close() {}
    }

    /// InputSender 的发送在内部串行队列上异步落地，轮询等帧到位。
    private func waitForFrames(_ stub: StubSessionTransport, count: Int,
                               timeout: TimeInterval = 2) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if stub.frames.count >= count { return true }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return stub.frames.count >= count
    }

    /// `.input` 帧经纯 SessionTransport（tcpConnection == nil）正常发出：
    /// 类型对、payload 逐字节一致。不碰窗口，无 GUI 会话也能跑。
    func testInputSenderSendsInputFrameOverTransportWithoutTCP() throws {
        let stub = StubSessionTransport()
        XCTAssertNil(stub.tcpConnection, "用例前提：stub 模拟无 TCP 底座的 QUIC 传输")
        let sender = InputSender(transport: stub)
        let event = InputEvent(type: .keyDown, keyCode: 11, flags: 0, x: 0.5, y: 0.5)
        sender.send(packet(type: .input, ptsMicros: 0, payload: event.encode()))
        XCTAssertTrue(waitForFrames(stub, count: 1), "发送队列应在超时内把帧送达 stub")
        XCTAssertEqual(stub.frames.count, 1)
        XCTAssertEqual(stub.frames[0].0.type, .input)
        XCTAssertEqual(stub.frames[0].1, event.encode())
    }

    /// 语义命令（critical 路径，无视 backlog 上限）同样只依赖 SessionTransport。
    func testInputSenderSendsMissionControlActionOverTransportWithoutTCP() throws {
        let stub = StubSessionTransport()
        let sender = InputSender(transport: stub)
        sender.sendAction(.missionControl)
        XCTAssertTrue(waitForFrames(stub, count: 1), "发送队列应在超时内把命令送达 stub")
        XCTAssertEqual(stub.frames.count, 1)
        XCTAssertEqual(stub.frames[0].0.type, .command)
        XCTAssertEqual(stub.frames[0].1, Data([RemoteAction.missionControl.rawValue]))
    }

    /// `WindowInputCapture(transport: stub)` 的路由在 QUIC 形状下照常工作。
    /// 用 mouseMoved 而非鼠标按下：move 不要求 key window，本用例因此不依赖
    /// GUI 会话，不做任何 XCTSkip 门控。
    func testWindowInputCaptureRoutesPictureMoveOverTransportWithoutTCP() throws {
        resetFixture()
        let stub = StubSessionTransport()
        XCTAssertNil(stub.tcpConnection, "用例前提：stub 模拟无 TCP 底座的 QUIC 传输")
        let (window, video) = makeWindow(videoTop: size.height)
        let capture = WindowInputCapture(transport: stub, view: video)
        capture.aspectProvider = { [weak video] in
            guard let video, video.bounds.height > 0 else { return 0 }
            return video.bounds.width / video.bounds.height
        }
        // 只展示不取 key：mouseMoved 路由不经过 key window 门禁。
        window.orderFrontRegardless()
        let center = location(size.width / 2, size.height / 2, window: window)
        XCTAssertNil(capture.route(moved(center.x, center.y, window: window)),
                     "画面内 mouseMoved 必须转发并本地吞掉")
        XCTAssertEqual(capture.forwardedEventCount, 1)
        XCTAssertTrue(waitForFrames(stub, count: 1), "转发帧应经 SessionTransport 送达 stub")
        XCTAssertEqual(stub.frames.count, 1)
        XCTAssertEqual(stub.frames[0].0.type, .input)
    }

    // MARK: 全屏胶囊 HUD 悬停安全区策略（2026-12-09 回归：顶边 4 pt 缝隙死区与双窗口振荡）

    func testFullScreenHUDHoverPolicyKeepsVisibleInTopEdgeGapAboveCapsule() {
        let screen = CGRect(x: 0, y: 0, width: 1728, height: 1117)
        let capsuleSize = CGSize(width: 540, height: 36)
        let capsule = FullScreenHUDHoverPolicy.settledCapsuleScreenFrame(screenFrame: screen, capsuleSize: capsuleSize)
        // 胶囊正上方 0..4 pt 空隙（y ∈ [1113, 1117]）：此前离开胶囊跟踪区即收回。
        XCTAssertTrue(
            FullScreenHUDHoverPolicy.shouldKeepVisible(
                mouseScreenPoint: CGPoint(x: capsule.midX, y: screen.maxY - 1),
                screenFrame: screen,
                capsuleScreenFrame: capsule
            ),
            "胶囊正上方 0..4 pt 顶边空隙必须保持展开"
        )
        XCTAssertTrue(
            FullScreenHUDHoverPolicy.shouldKeepVisible(
                mouseScreenPoint: CGPoint(x: capsule.midX, y: screen.maxY),
                screenFrame: screen,
                capsuleScreenFrame: capsule
            ),
            "指针顶死屏幕最上沿（maxY）必须保持展开"
        )
    }

    func testFullScreenHUDHoverPolicyKeepsVisibleAcrossCapsuleTopEdgeAndGracePadding() {
        let screen = CGRect(x: 0, y: 0, width: 1728, height: 1117)
        let capsuleSize = CGSize(width: 540, height: 36)
        let capsule = FullScreenHUDHoverPolicy.settledCapsuleScreenFrame(screenFrame: screen, capsuleSize: capsuleSize)

        // 胶囊左右边界之外的顶边（如远端左上/右上菜单栏）不再保活
        XCTAssertFalse(
            FullScreenHUDHoverPolicy.shouldKeepVisible(
                mouseScreenPoint: CGPoint(x: 100, y: screen.maxY - 2),
                screenFrame: screen,
                capsuleScreenFrame: capsule
            ),
            "胶囊水平范围外的顶边左侧不应保活 HUD"
        )
        XCTAssertFalse(
            FullScreenHUDHoverPolicy.shouldKeepVisible(
                mouseScreenPoint: CGPoint(x: screen.maxX - 100, y: screen.maxY - 2),
                screenFrame: screen,
                capsuleScreenFrame: capsule
            ),
            "胶囊水平范围外的顶边右侧不应保活 HUD"
        )
        // 胶囊本体内与左右/底部宽容边距内
        XCTAssertTrue(
            FullScreenHUDHoverPolicy.shouldKeepVisible(
                mouseScreenPoint: CGPoint(x: capsule.minX - FullScreenHUDHoverPolicy.horizontalGracePadding,
                                          y: capsule.minY - FullScreenHUDHoverPolicy.bottomGracePadding),
                screenFrame: screen,
                capsuleScreenFrame: capsule
            )
        )
    }

    func testFullScreenHUDHoverPolicyHidesWhenPointerLeavesSafeZone() {
        let screen = CGRect(x: 0, y: 0, width: 1728, height: 1117)
        let capsuleSize = CGSize(width: 540, height: 36)
        let capsule = FullScreenHUDHoverPolicy.settledCapsuleScreenFrame(screenFrame: screen, capsuleSize: capsuleSize)

        // 向下移出胶囊底边 + 宽容边距
        XCTAssertFalse(
            FullScreenHUDHoverPolicy.shouldKeepVisible(
                mouseScreenPoint: CGPoint(x: capsule.midX,
                                          y: capsule.minY - FullScreenHUDHoverPolicy.bottomGracePadding - 1),
                screenFrame: screen,
                capsuleScreenFrame: capsule
            )
        )
        // 胶囊左侧下方（已低于触发带且不在胶囊水平范围内）
        XCTAssertFalse(
            FullScreenHUDHoverPolicy.shouldKeepVisible(
                mouseScreenPoint: CGPoint(x: 100,
                                          y: screen.maxY - FullScreenHUDView.topTriggerBandHeight - 10),
                screenFrame: screen,
                capsuleScreenFrame: capsule
            )
        )
    }

    func testFullScreenHUDHoverPolicyHandlesSecondaryDisplayNonZeroOrigin() {
        let screen = CGRect(x: 1920, y: 0, width: 2560, height: 1440)
        let capsuleSize = CGSize(width: 540, height: 36)
        let capsule = FullScreenHUDHoverPolicy.settledCapsuleScreenFrame(screenFrame: screen, capsuleSize: capsuleSize)

        XCTAssertTrue(
            FullScreenHUDHoverPolicy.shouldKeepVisible(
                mouseScreenPoint: CGPoint(x: capsule.midX, y: screen.maxY - 2),
                screenFrame: screen,
                capsuleScreenFrame: capsule
            )
        )
        XCTAssertFalse(
            FullScreenHUDHoverPolicy.shouldKeepVisible(
                mouseScreenPoint: CGPoint(x: screen.minX + 50, y: screen.maxY - 2),
                screenFrame: screen,
                capsuleScreenFrame: capsule
            )
        )
    }
}
