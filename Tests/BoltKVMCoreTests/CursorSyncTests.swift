import XCTest
@testable import BoltKVMCore
import AppKit
import Darwin
import Metal

/// T7 硬件光标同步：CursorPacket 编解码（含超大宽高/坏长度拒收）、服务端
/// 30 Hz seed 去重、客户端 32 seed 缓存与 push/pop 决策、SessionPump 分发。
/// 全部纯逻辑 + socketpair，不需要显示器和网络。
final class CursorSyncTests: XCTestCase {
    // MARK: helpers

    private func makePacket(seed: UInt32 = 1, width: UInt16 = 8, height: UInt16 = 8,
                            hotX: UInt16 = 1, hotY: UInt16 = 1, scale: UInt8 = 1,
                            visible: Bool = true,
                            png: Data = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 1, 2])) -> CursorPacket {
        CursorPacket(seed: seed, width: width, height: height, hotX: hotX, hotY: hotY,
                     scale: scale, visible: visible, png: png)
    }

    private func writeAll(_ fd: Int32, _ data: Data) {
        data.withUnsafeBytes { raw in
            var off = 0
            guard let base = raw.baseAddress else { return }
            while off < raw.count {
                let n = Darwin.send(fd, base.advanced(by: off), raw.count - off, 0)
                if n <= 0 { return }
                off += n
            }
        }
    }

    private func makePair() -> (TCPConnection, Int32) {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        return (TCPConnection(fd: fds[0]), fds[1])
    }

    /// 测试进程不是 GUI 应用（裸 xctest），`NSCursor.arrow` 在这里返回 nil；
    /// 用本地构造的光标替代，语义相同（非 nil、可用作 push/pop 计数载体）。
    private func fakeCursor() -> NSCursor {
        NSCursor(image: NSImage(size: NSSize(width: 4, height: 4)), hotSpot: NSPoint(x: 1, y: 1))
    }

    // MARK: CursorPacket 编解码

    /// 线上格式逐字节断言：seed(4) width(2) height(2) hotX(2) hotY(2)
    /// scale(1) visible(1) pngLength(4) + png，全部大端。
    func testWireLayoutIsBigEndianWithPNGAppended() {
        let pkt = makePacket(seed: 0x01020304, width: 0x0011, height: 0x0022,
                             hotX: 0x0003, hotY: 0x0004, scale: 2, visible: true,
                             png: Data([0xAA, 0xBB]))
        let raw = pkt.encode()
        XCTAssertEqual(raw.count, CursorPacket.headerSize + 2)
        XCTAssertEqual(Array(raw.prefix(CursorPacket.headerSize)),
                       [0x01, 0x02, 0x03, 0x04,   // seed
                        0x00, 0x11,               // width
                        0x00, 0x22,               // height
                        0x00, 0x03,               // hotX
                        0x00, 0x04,               // hotY
                        0x02,                     // scale
                        0x01,                     // visible
                        0x00, 0x00, 0x00, 0x02])  // pngLength
        XCTAssertEqual(raw.suffix(2), Data([0xAA, 0xBB]))
    }

    /// 编解码往返：所有字段原样保留。
    func testEncodeDecodeRoundTrip() {
        let pkt = makePacket(seed: 987_654_321, width: 64, height: 32,
                             hotX: 5, hotY: 7, scale: 2, visible: true,
                             png: Data(repeating: 0x5A, count: 64))
        XCTAssertEqual(CursorPacket.decode(pkt.encode()), pkt)
    }

    /// 隐藏光标（visible=0）：几何必须全零且无位图，往返成立。
    func testHiddenCursorRoundTrip() {
        let pkt = makePacket(seed: 5, width: 0, height: 0, hotX: 0, hotY: 0,
                             scale: 0, visible: false, png: Data())
        XCTAssertEqual(CursorPacket.decode(pkt.encode()), pkt)
    }

    /// 超大宽高拒收：超过 1024 px 的“光标”只可能是畸形或恶意包。
    func testRejectsOversizedDimensions() {
        let wide = makePacket(width: CursorPacket.maxDimension + 1, height: 8)
        XCTAssertNil(CursorPacket.decode(wide.encode()))
        let tall = makePacket(width: 8, height: 5000)
        XCTAssertNil(CursorPacket.decode(tall.encode()))
    }

    /// 短包、pngLength 与实际不符、pngLength 超上限：全部拒收。
    func testRejectsBadLengths() {
        XCTAssertNil(CursorPacket.decode(Data([0, 1, 2])))
        let pkt = makePacket(png: Data(repeating: 9, count: 10))
        var raw = pkt.encode()
        // 截断 PNG：pngLength 声称 10，实际只剩 4。
        raw.removeLast(4)
        XCTAssertNil(CursorPacket.decode(raw))
        // 尾随垃圾：长度不严丝合缝。
        var padded = pkt.encode()
        padded.append(0)
        XCTAssertNil(CursorPacket.decode(padded))
        // pngLength 字段超上限：手工构造，解码必须在读 PNG 前拒绝。
        var hostile = Data(count: CursorPacket.headerSize)
        hostile.withUnsafeMutableBytes { base in
            base.storeBytes(of: UInt32(7).bigEndian, toByteOffset: 0, as: UInt32.self)
            base.storeBytes(of: UInt16(8).bigEndian, toByteOffset: 4, as: UInt16.self)
            base.storeBytes(of: UInt16(8).bigEndian, toByteOffset: 6, as: UInt16.self)
            base.storeBytes(of: UInt16(1).bigEndian, toByteOffset: 8, as: UInt16.self)
            base.storeBytes(of: UInt16(1).bigEndian, toByteOffset: 10, as: UInt16.self)
            base.storeBytes(of: UInt8(1), toByteOffset: 12, as: UInt8.self)
            base.storeBytes(of: UInt8(1), toByteOffset: 13, as: UInt8.self)
            base.storeBytes(of: UInt32(CursorPacket.maxPNGBytes + 1).bigEndian, toByteOffset: 14, as: UInt32.self)
        }
        XCTAssertNil(CursorPacket.decode(hostile))
    }

    /// visible 包必须有位图，且热点必须落在位图内。
    func testRejectsVisiblePacketWithoutBitmapOrHotspotInside() {
        let noPNG = makePacket(png: Data())
        XCTAssertNil(CursorPacket.decode(noPNG.encode()))
        let zeroSize = makePacket(width: 0, height: 0)
        XCTAssertNil(CursorPacket.decode(zeroSize.encode()))
        let hotOutsideX = makePacket(hotX: 8, hotY: 1)
        XCTAssertNil(CursorPacket.decode(hotOutsideX.encode()))
        let hotOutsideY = makePacket(hotX: 1, hotY: 9)
        XCTAssertNil(CursorPacket.decode(hotOutsideY.encode()))
    }

    // MARK: ServerCursorTracker（服务端 seed 去重）

    /// 同一 seed 的 30 Hz 轮询只抓一次位图、发一个包；seed 变化才再来一次。
    func testTrackerSendsExactlyOnePacketPerSeed() {
        let seeds: [UInt32?] = [7, 7, 7, 9, 9, 3]
        var idx = 0
        var snapshotSeeds: [UInt32] = []
        var sent: [UInt32] = []
        let tracker = ServerCursorTracker(hooks: ServerCursorTracker.Hooks(
            currentSeed: {
                defer { idx += 1 }
                return seeds[idx]
            },
            snapshot: { seed in
                snapshotSeeds.append(seed)
                return ServerCursorTracker.Frame(seed: seed, width: 8, height: 8,
                                                 hotX: 1, hotY: 1, scale: 1,
                                                 visible: true, png: Data([1, 2, 3]))
            }))
        tracker.sendHandler = { sent.append($0.seed) }
        for _ in seeds { tracker.pollOnce() }
        XCTAssertEqual(sent, [7, 9, 3], "按 seed 去重：每颗 seed 至多一个包")
        XCTAssertEqual(snapshotSeeds, [7, 9, 3], "seed 未变时轻量路径绝不抓位图")
        XCTAssertEqual(tracker.snapshotCalls, 3)
    }

    /// 来源不可用（currentSeed 返回 nil）：静默跳过，不发包也不抓位图。
    func testTrackerStaysSilentWhenSourceUnavailable() {
        var snapshots = 0
        let tracker = ServerCursorTracker(hooks: ServerCursorTracker.Hooks(
            currentSeed: { nil },
            snapshot: { _ in snapshots += 1; return nil }))
        var sent = 0
        tracker.sendHandler = { _ in sent += 1 }
        for _ in 0..<5 { tracker.pollOnce() }
        XCTAssertEqual(sent, 0)
        XCTAssertEqual(snapshots, 0)
    }

    /// 抓取失败的那颗 seed 不重试（毫秒级操作不能进 30 Hz 循环），
    /// 下一颗 seed 恢复发送。
    func testTrackerDoesNotRetryFailedSnapshotWithinSameSeed() {
        var seedValue: UInt32 = 100
        var calls = 0
        let tracker = ServerCursorTracker(hooks: ServerCursorTracker.Hooks(
            currentSeed: { seedValue },
            snapshot: { _ in calls += 1; return nil }))
        tracker.pollOnce()
        tracker.pollOnce()
        XCTAssertEqual(calls, 1, "同一 seed 的失败抓取不重试")
        seedValue = 101
        tracker.pollOnce()
        XCTAssertEqual(calls, 2)
    }

    /// Frame → 包：UInt16 放不下的几何拒绝构造，合法几何原样转换。
    func testFramePacketConversionBounds() {
        let ok = ServerCursorTracker.Frame(seed: 1, width: 64, height: 64,
                                           hotX: 5, hotY: 6, scale: 2,
                                           visible: true, png: Data([1]))
        XCTAssertEqual(ok.packet, makePacket(seed: 1, width: 64, height: 64,
                                             hotX: 5, hotY: 6, scale: 2, visible: true,
                                             png: Data([1])))
        let overflow = ServerCursorTracker.Frame(seed: 1, width: 70_000, height: 8,
                                                 hotX: 0, hotY: 0, scale: 1,
                                                 visible: true, png: Data([1]))
        XCTAssertNil(overflow.packet)
    }

    /// 客户端按包内 scale 把位图 px 折回 pt：scale 由位图自身 px/pt 比例
    /// 自描述（服务端实测 28×40pt 箭头返回 280×400px，ratio=10），上限只防
    /// UInt8 溢出、不再钳 4——2026-12-09 巨型箭头回归的根因（旧 1...4 钳制
    /// 是 2026-12-08 光标过大回归的启发式，被 ratio=10 证伪）。
    func testMakeCursorScaleDivisionAndClamp() throws {
        let pixels = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 32, pixelsHigh: 16,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let png = try XCTUnwrap(pixels.representation(using: .png, properties: [:]))
        let packet = CursorPacket(seed: 1, width: 32, height: 16,
                                  hotX: 16, hotY: 8, scale: 2,
                                  visible: true, png: png)
        let oneX = try XCTUnwrap(ClientCursorApplier.makeCursor(packet))
        XCTAssertEqual(oneX.image.size.width, 16, "2x 位图按 scale=2 折回 16pt")
        XCTAssertEqual(oneX.hotSpot.x, 8, "hotspot 同步折算")
        let nineX = CursorPacket(seed: 2, width: 32, height: 16,
                                 hotX: 16, hotY: 8, scale: 9,
                                 visible: true, png: png)
        let nineCursor = try XCTUnwrap(ClientCursorApplier.makeCursor(nineX))
        XCTAssertEqual(nineCursor.image.size.width, 32.0 / 9.0, accuracy: 0.01,
                       "9× 位图按 scale=9 忠实折回（不钳 4）")
        XCTAssertGreaterThanOrEqual(nineCursor.hotSpot.x, 0)
        XCTAssertLessThanOrEqual(nineCursor.hotSpot.x, 16)
    }

    // MARK: ClientCursorApplier（客户端 seed 缓存）

    /// seed 缓存命中：同一 seed 重复收包只构建一次 NSCursor。
    func testApplierCacheHitAvoidsRebuild() {
        let applier = ClientCursorApplier()
        let fake = fakeCursor()
        applier.cursorBuilder = { _ in fake }
        applier.pointerContextProvider = { .outside }
        for _ in 0..<5 { applier.apply(makePacket(seed: 42)) }
        XCTAssertEqual(applier.buildCount, 1)
        XCTAssertEqual(applier.cacheHitCount, 4)
    }

    /// 缓存容量 32：第 33 颗 seed 淘汰最旧的；命中区内的 seed 不重建。
    func testApplierEvictsBeyond32Seeds() {
        let applier = ClientCursorApplier()
        let fake = fakeCursor()
        applier.cursorBuilder = { _ in fake }
        applier.pointerContextProvider = { .outside }
        for seed in UInt32(1)...UInt32(33) {
            applier.apply(makePacket(seed: seed))
        }
        XCTAssertEqual(applier.buildCount, 33)
        // seed 1 已被淘汰 → 重建；重建后 seed 1 成为最新，LRU 末尾的 seed 2
        // 被挤出（33 条 > 32）；seed 33 是最新之前仍在缓存 → 命中。
        applier.apply(makePacket(seed: 1))
        XCTAssertEqual(applier.buildCount, 34)
        applier.apply(makePacket(seed: 33))
        XCTAssertEqual(applier.buildCount, 34)
        XCTAssertEqual(applier.cacheHitCount, 1)
    }

    /// 指针在画面内 push 远端光标；移出画面 pop；悬停 HUD（overHUD）同样
    /// pop；回到画面重新 push。任意路径下光标栈最多只多一层。
    func testApplierPushPopBalanceAcrossPointerContexts() {
        let applier = ClientCursorApplier()
        let fake = fakeCursor()
        applier.cursorBuilder = { _ in fake }
        var ctx = ClientCursorApplier.PointerContext(inVideo: true, overHUD: false)
        applier.pointerContextProvider = { ctx }
        var pushes = 0, pops = 0
        applier.pushHandler = { _ in pushes += 1 }
        applier.popHandler = { pops += 1 }

        applier.apply(makePacket(seed: 5))
        XCTAssertEqual(pushes, 1)
        XCTAssertEqual(pops, 0)

        ctx.inVideo = false
        applier.refresh()
        XCTAssertEqual(pushes, 1)
        XCTAssertEqual(pops, 1, "移出画面还原本地光标")

        ctx.inVideo = true
        ctx.overHUD = true
        applier.refresh()
        XCTAssertEqual(pops, 1, "悬停 HUD 不应用远端光标，且没有多余 pop")
        XCTAssertEqual(pushes, 1)

        ctx.overHUD = false
        applier.refresh()
        XCTAssertEqual(pushes, 2)
        XCTAssertEqual(pops, 1)
    }

    /// 画面内同一 seed 移动不重复 push；换 seed 先 pop 旧的再 push 新的。
    func testApplierShapeChangeSwapsWithoutStackGrowth() {
        let applier = ClientCursorApplier()
        let fake = fakeCursor()
        applier.cursorBuilder = { _ in fake }
        applier.pointerContextProvider = { ClientCursorApplier.PointerContext(inVideo: true, overHUD: false) }
        var pushes = 0, pops = 0
        applier.pushHandler = { _ in pushes += 1 }
        applier.popHandler = { pops += 1 }

        applier.apply(makePacket(seed: 5))
        applier.apply(makePacket(seed: 5))
        XCTAssertEqual(pushes, 1, "同 seed 不重复 push")
        XCTAssertEqual(pops, 0)
        applier.apply(makePacket(seed: 6))
        XCTAssertEqual(pushes, 2)
        XCTAssertEqual(pops, 1, "换 seed 先 pop 再 push，栈深恒为 1")
    }

    /// 远端隐藏光标（visible=0）：立即 pop 还原本地光标。
    func testApplierHiddenRemoteCursorRestoresArrow() {
        let applier = ClientCursorApplier()
        let fake = fakeCursor()
        applier.cursorBuilder = { _ in fake }
        applier.pointerContextProvider = { ClientCursorApplier.PointerContext(inVideo: true, overHUD: false) }
        var pops = 0
        applier.popHandler = { pops += 1 }
        applier.apply(makePacket(seed: 5))
        applier.apply(makePacket(seed: 6, width: 0, height: 0, hotX: 0, hotY: 0,
                                 scale: 0, visible: false, png: Data()))
        XCTAssertEqual(pops, 1)
    }

    /// 坏 PNG：构建失败不缓存、不 push，画面内保持本地光标。
    func testApplierUndecodablePNGNeverPushes() {
        let applier = ClientCursorApplier()
        applier.pointerContextProvider = { ClientCursorApplier.PointerContext(inVideo: true, overHUD: false) }
        var pushes = 0
        applier.pushHandler = { _ in pushes += 1 }
        applier.apply(makePacket(png: Data([0x00, 0x01, 0x02, 0x03])))  // 不是 PNG
        XCTAssertEqual(pushes, 0)
        XCTAssertEqual(applier.buildCount, 0)
    }

    /// 真实 PNG → NSCursor：scale 决定 pt 尺寸（2x 位图折半），hotspot 同步折算。
    func testMakeCursorBuildsFromRealPNGWithScale() throws {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 6,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                         isPlanar: false, colorSpaceName: NSColorSpaceName.deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else {
            return XCTFail("NSBitmapImageRep allocation failed")
        }
        let png = rep.representation(using: .png, properties: [:])
        XCTAssertNotNil(png)

        let oneX = try XCTUnwrap(ClientCursorApplier.makeCursor(
            makePacket(scale: 1, png: png ?? Data())))
        XCTAssertEqual(oneX.image.size.width, 4, accuracy: 0.01)
        XCTAssertEqual(oneX.image.size.height, 6, accuracy: 0.01)
        XCTAssertEqual(oneX.hotSpot.x, 1, accuracy: 0.01)
        XCTAssertEqual(oneX.hotSpot.y, 1, accuracy: 0.01)

        let twoX = try XCTUnwrap(ClientCursorApplier.makeCursor(
            makePacket(scale: 2, png: png ?? Data())))
        XCTAssertEqual(twoX.image.size.width, 2, accuracy: 0.01)
        XCTAssertEqual(twoX.image.size.height, 3, accuracy: 0.01)
        XCTAssertEqual(twoX.hotSpot.x, 0.5, accuracy: 0.01)
        XCTAssertEqual(twoX.hotSpot.y, 0.5, accuracy: 0.01)
    }

    /// letterbox 数学与 WindowInputCapture 同一套：宽视图左右黑边、高视图上下黑边。
    func testFittedRectMatchesLetterboxRules() {
        let wide = ClientCursorApplier.fittedRect(in: CGRect(x: 0, y: 0, width: 200, height: 100),
                                                  aspect: 1)
        XCTAssertEqual(wide, CGRect(x: 50, y: 0, width: 100, height: 100))
        let tall = ClientCursorApplier.fittedRect(in: CGRect(x: 0, y: 0, width: 100, height: 200),
                                                  aspect: 1)
        XCTAssertEqual(tall, CGRect(x: 0, y: 50, width: 100, height: 100))
        let unknown = ClientCursorApplier.fittedRect(in: CGRect(x: 0, y: 0, width: 100, height: 100),
                                                     aspect: 0)
        XCTAssertEqual(unknown, CGRect(x: 0, y: 0, width: 100, height: 100),
                       "首帧前没有宽高比：整幅视图都算画面")
    }

    /// endSession：pop 一次并清空缓存，之后 refresh 不再 push。
    /// （测试运行在主线程，endSession 同步执行。）
    func testEndSessionPopsAndClearsCache() {
        let applier = ClientCursorApplier()
        let fake = fakeCursor()
        applier.cursorBuilder = { _ in fake }
        applier.pointerContextProvider = { ClientCursorApplier.PointerContext(inVideo: true, overHUD: false) }
        var pushes = 0, pops = 0
        applier.pushHandler = { _ in pushes += 1 }
        applier.popHandler = { pops += 1 }
        applier.apply(makePacket(seed: 5))
        XCTAssertEqual(pushes, 1)

        applier.endSession()
        XCTAssertEqual(pops, 1)
        applier.refresh()  // provider 仍说“在画面内”，但缓存已空 → 不 push
        XCTAssertEqual(pushes, 1)
    }

    /// T4：默认 push/pop handler 下的端到端配平，用内置 `private(set)`
    /// pushCount/popCount 自省计数器（首次使用，不注入局部计数替身）：
    /// 画面内 apply 恰好 push 一次；endSession pop 一次；缓存清空后
    /// refresh 不再重推旧光标。
    func testApplierBuiltinCountersTrackPushPopAcrossEndSession() {
        let applier = ClientCursorApplier()
        let fake = fakeCursor()
        applier.cursorBuilder = { _ in fake }
        applier.pointerContextProvider = { ClientCursorApplier.PointerContext(inVideo: true, overHUD: false) }

        applier.apply(makePacket(seed: 5))
        XCTAssertEqual(applier.pushCount, 1)
        XCTAssertEqual(applier.popCount, 0)

        applier.endSession()
        XCTAssertEqual(applier.popCount, 1)

        // provider 仍说“在画面内”，但 endSession 已清缓存 → 不重推旧光标。
        applier.refresh()
        XCTAssertEqual(applier.pushCount, 1)
        XCTAssertEqual(applier.popCount, 1)
    }

    // MARK: SessionPump 分发

    /// `.cursor` 经 pump 解码后回调 onCursor，载荷逐字段一致。
    func testPumpDispatchesCursorPacket() throws {
        let (conn, peer) = makePair()
        defer { close(peer) }
        let pump = SessionPump(transport: LegacyTCPTransport(conn), decoder: VideoDecoder())
        var received: [CursorPacket] = []
        pump.onCursor = { received.append($0) }
        let pkt = makePacket(seed: 4242, width: 10, height: 12, hotX: 3, hotY: 4,
                             scale: 2, visible: true, png: Data(repeating: 7, count: 16))
        writeAll(peer, packet(type: .cursor, payload: pkt.encode()))
        close(peer)

        XCTAssertThrowsError(try pump.run())
        XCTAssertEqual(received, [pkt])
        XCTAssertEqual(pump.lastType, .cursor)
    }

    /// 畸形载荷（超大宽高 / 长度不符）被丢弃：不回调、不断会话。
    func testPumpDropsMalformedCursorPayloadAndKeepsLoopAlive() throws {
        let (conn, peer) = makePair()
        defer { close(peer) }
        let pump = SessionPump(transport: LegacyTCPTransport(conn), decoder: VideoDecoder())
        var received = 0
        pump.onCursor = { _ in received += 1 }
        let oversized = makePacket(width: 4000, height: 8)
        let truncated = makePacket(png: Data(repeating: 1, count: 8))
        var cut = truncated.encode()
        cut.removeLast(2)
        writeAll(peer, packet(type: .cursor, payload: oversized.encode()))
        writeAll(peer, packet(type: .cursor, payload: cut))
        // 循环必须继续活着处理后续合法包。
        let good = makePacket(seed: 77, png: Data([1, 2, 3]))
        writeAll(peer, packet(type: .cursor, payload: good.encode()))
        close(peer)

        XCTAssertThrowsError(try pump.run())
        XCTAssertEqual(received, 1)
        XCTAssertEqual(pump.lastType, .cursor)
    }

    // MARK: CGS 解析探针（本机实证）

    /// 输出并断言本机的 CGS 符号解析档位。macOS 15+ 上
    /// `CGSCurrentCursorSeed` 必然导出，档位不应是 nsCursorFallback；
    /// 若未来系统摘除符号，这条失败本身就是最有用的信号。
    func testCGSResolutionProbeOnThisMachine() {
        let mode = CGSCursorSupport.mode
        print("T7 probe: mode=\(mode) — \(CGSCursorSupport.describe())")
        XCTAssertNotEqual(mode, CGSCursorSupport.Mode.nsCursorFallback,
                          "本机 macOS 应当解析到 CGSCurrentCursorSeed")
        XCTAssertFalse(CGSCursorSupport.describe().isEmpty)
    }

    // MARK: 生产构造器面向 SessionTransport（2026-12-08 审计 P1 / T10 遗留）

    /// QUIC 会话替身：`tcpConnection` 恒为 nil（解耦前 Server.start 在这条
    /// 路径上根本不安装 tracker），send 只收集帧不真发网。
    private final class StubQUICSession: SessionTransport, @unchecked Sendable {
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

    /// tcpConnection == nil 的 QUIC 会话经生产构造器照常发出 `.cursor` 包：
    /// 头类型、载荷逐字节、发送计数都对得上。
    func testProductionTrackerSendsCursorOverTransportWithoutTCP() throws {
        let session = StubQUICSession()
        let tracker = ServerCursorTracker(transport: session)
        XCTAssertNil(session.tcpConnection, "用例前提：QUIC 会话没有底层 TCP 连接")
        let pkt = makePacket(seed: 4242, width: 10, height: 12, hotX: 3, hotY: 4,
                             scale: 2, visible: true, png: Data(repeating: 7, count: 16))
        let send = try XCTUnwrap(tracker.sendHandler, "生产构造器必须安装发送闭包")
        send(pkt)
        XCTAssertEqual(session.frames.count, 1, "QUIC 会话不再降级：包必须真的发出去")
        XCTAssertEqual(session.frames[0].0.type, .cursor)
        XCTAssertEqual(CursorPacket.decode(session.frames[0].1), pkt, "载荷必须是 .cursor 包本体")
        XCTAssertEqual(tracker.sentPackets, 1)
    }

    /// 同一生产构造器在 TCP 会话（socketpair）上行为不变：线上帧
    /// `.cursor` + 原载荷，对端照常解出。
    func testProductionTrackerStillSendsCursorOverTCPTransport() throws {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        let transport = LegacyTCPTransport(TCPConnection(fd: fds[0]))
        let peer = TCPConnection(fd: fds[1])
        defer { transport.close(); peer.close() }
        let tracker = ServerCursorTracker(transport: transport)
        let pkt = makePacket(seed: 7, png: Data([1, 2, 3]))
        let send = try XCTUnwrap(tracker.sendHandler)
        send(pkt)
        peer.setRecvTimeout(2)
        let (header, payload) = try peer.recvFrame()
        XCTAssertEqual(header.type, .cursor)
        XCTAssertEqual(CursorPacket.decode(payload), pkt)
    }

    // MARK: T4 主动断连还原光标（ClientSession.disconnect）

    /// 全仓首个构造 Renderer 的测试（真 Metal device：MTKView + 运行时
    /// shader 编译；拿不到 device 直接失败，不用替身）：未连接会话上把
    /// 远端光标 push 上去再 disconnect——主动断开路径走不到 finish(gen:)，
    /// disconnect 本体必须显式 endSession，否则指针卡死在远端光标。
    /// disconnect 全链 nil 守卫，未连接会话上安全。
    func testDisconnectRestoresCursorOnUnconnectedSession() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            return XCTFail("测试机拿不到 Metal device：本测试需要真实 Renderer，禁止替身")
        }
        let renderer = try Renderer(device: device)
        let session = ClientSession(renderer: renderer)
        let fake = fakeCursor()
        session.cursorApplier.cursorBuilder = { _ in fake }
        session.cursorApplier.pointerContextProvider = {
            ClientCursorApplier.PointerContext(inVideo: true, overHUD: false)
        }

        session.cursorApplier.apply(makePacket(seed: 9))
        XCTAssertEqual(session.cursorApplier.pushCount, 1, "前提：远端光标已 push")
        XCTAssertEqual(session.cursorApplier.popCount, 0)

        session.disconnect(pauseRemoteMedia: false)
        XCTAssertEqual(session.cursorApplier.popCount, 1,
                       "主动断开必须在 disconnect 本体还原本地光标")
    }
}
