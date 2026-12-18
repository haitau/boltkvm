import XCTest
import Metal
import CoreVideo
import CoreMedia
import VideoToolbox
@testable import BoltKVMCore

/// gpu-raw 服务端接线（T4 + T5 审计修复）：`--codec gpu-raw` 解析、会话配置
/// （sendByteCap=16MiB/BGRA 管线）、首帧基线锚定状态机、「拥塞丢弃分片时
/// 绝不推进 prevTex 基线」与 T5(P1) 的两条防花屏不变量：
/// 1) `.ringBusy` 回退 ProRes 时基线必须 seed 到**本帧**（而非 commit 过期
///    的 pendingPB，否则基线与客户端刚收到的 ProRes 帧错位）；
/// 2) 回退/锚定的 ProRes 被 inFlight 拥塞丢弃时基线绝不推进（画面从未
///    到达客户端，静态画面会永久卡死）。
/// 真实 Metal 设备驱动 GpuDirtyTileDiffer（无 MTKView/NSWindow，2026-12-07
/// 红线），传输用收集型替身；需要 encode 成功的路径注入真实 ProRes
/// VTCompressionSession（软件编码器任何 Mac 都有）。
///
/// 每帧都用**新的** IOSurface-backed CVPixelBuffer（生产同构：SCK 每帧给
/// 新 buffer）。绝不复用/改写已交给 GPU 的 buffer——GPU blit 与 CPU 写同一
/// 块像素的竞争会让用例本身变成不确定性来源。
final class GpuRawServerTests: XCTestCase {

    // MARK: --codec gpu-raw 解析与会话配置

    func testCodecParsing() {
        XCTAssertEqual(CLI.parseCodecName("gpu-raw"), .gpuRawTile)
        XCTAssertEqual(CLI.parseCodecName("prores"), .prores422)
        XCTAssertEqual(CLI.parseCodecName("hybrid"), .hybrid444)
        XCTAssertEqual(CLI.parseCodecName("hybrid-prores"), .hybridProRes)
        XCTAssertEqual(CLI.parseCodecName("hevc"), .hevc)
        // 未知名称维持历史行为：落回 hevc。
        XCTAssertEqual(CLI.parseCodecName("nope"), .hevc)
        XCTAssertEqual(CLI.parseCodecName(""), .hevc)
    }

    func testSessionConfigBudgets() {
        let gpuRaw = Server(width: 3840, height: 2160, codec: .gpuRawTile,
                            connection: StubCollectTransport(), dumpPath: nil)
        XCTAssertEqual(gpuRaw.sendByteCap, 16 << 20, "gpu-raw 队列字节上限 16 MiB")
        XCTAssertEqual(gpuRaw.captureWidth, 3840)
        XCTAssertEqual(gpuRaw.captureHeight, 2160)
        // 其他 codec 保持 8 MiB 不变。
        let prores = Server(width: 3840, height: 2160, codec: .prores422,
                            connection: StubCollectTransport(), dumpPath: nil)
        XCTAssertEqual(prores.sendByteCap, 8 << 20)
        let hybrid = Server(width: 3840, height: 2160, codec: .hybridProRes,
                            connection: StubCollectTransport(), dumpPath: nil)
        XCTAssertEqual(hybrid.sendByteCap, 8 << 20)
    }

    // MARK: 像素素材

    /// IOSurface-backed BGRA CVPixelBuffer（GPU 零拷贝映射前提），整帧涂色。
    private func makeFrame(width: Int, height: Int, fill: UInt8) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height,
                                  kCVPixelFormatType_32BGRA, attrs as CFDictionary,
                                  &pb) == kCVReturnSuccess, let pb else { return nil }
        guard CVPixelBufferLockBaseAddress(pb, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        if let base = CVPixelBufferGetBaseAddress(pb) {
            memset(base, Int32(fill), CVPixelBufferGetBytesPerRow(pb) * height)
        }
        return pb
    }

    /// 逐行 memcpy 出一帧同内容的**新** buffer（模拟下一次采集）。
    private func copyFrame(_ src: CVPixelBuffer) -> CVPixelBuffer? {
        let w = CVPixelBufferGetWidth(src)
        let h = CVPixelBufferGetHeight(src)
        guard let dst = makeFrame(width: w, height: h, fill: 0) else { return nil }
        guard CVPixelBufferLockBaseAddress(src, .readOnly) == kCVReturnSuccess,
              CVPixelBufferLockBaseAddress(dst, []) == kCVReturnSuccess else { return nil }
        defer {
            CVPixelBufferUnlockBaseAddress(dst, [])
            CVPixelBufferUnlockBaseAddress(src, .readOnly)
        }
        let rowBytes = CVPixelBufferGetBytesPerRow(src)
        let dstRowBytes = CVPixelBufferGetBytesPerRow(dst)
        guard let s = CVPixelBufferGetBaseAddress(src), let d = CVPixelBufferGetBaseAddress(dst) else {
            return nil
        }
        for row in 0..<h {
            memcpy(d + row * dstRowBytes, s + row * rowBytes, min(rowBytes, dstRowBytes))
        }
        return dst
    }

    /// 把 (tx, ty) 块整块涂成 value（制造确定数量的脏块）。
    private func paintTile(_ pb: CVPixelBuffer, tx: Int, ty: Int, value: UInt8) {
        let w = CVPixelBufferGetWidth(pb)
        let rowBytes = CVPixelBufferGetBytesPerRow(pb)
        precondition(CVPixelBufferLockBaseAddress(pb, []) == kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let base = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) else { return }
        let widthPx = min(64, w - tx * 64)
        guard widthPx > 0 else { return }
        for row in 0..<64 {
            let y = ty * 64 + row
            guard y < CVPixelBufferGetHeight(pb) else { break }
            memset(base + y * rowBytes + tx * 64 * 4, Int32(value), widthPx * 4)
        }
    }

    // MARK: 真实 ProRes 编码器注入

    /// 给测试 Server 装一个**真实** ProRes 422 VTCompressionSession（回调接线
    /// 与 Server.start() 同构）。T5(P1) 之后锚定/回退的基线推进以
    /// encodeWithVideoToolbox 的投递结果为门禁，session 缺席（返回 false）
    /// 无法覆盖「encode 成功」那半条路径——软件 ProRes 编码器任何 Mac 都
    /// 有，CI 上也不依赖硬件。返回值供 defer 里 VTCompressionSessionInvalidate。
    @discardableResult
    private func installProResEncoder(on server: Server) throws -> VTCompressionSession {
        var created: VTCompressionSession?
        let refcon = Unmanaged.passUnretained(server).toOpaque()
        let st = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(server.captureWidth),
            height: Int32(server.captureHeight),
            codecType: kCMVideoCodecType_AppleProRes422,
            encoderSpecification: [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true] as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: { refcon, _, status, flags, sampleBuffer in
                guard let refcon else { return }
                let server = Unmanaged<Server>.fromOpaque(refcon).takeUnretainedValue()
                server.onEncoded(status: status, flags: flags, sampleBuffer: sampleBuffer)
            },
            refcon: refcon,
            compressionSessionOut: &created
        )
        guard st == noErr, let session = created else {
            throw NSError(domain: "GpuRawServerTests", code: Int(st),
                          userInfo: [NSLocalizedDescriptionKey: "VTCompressionSessionCreate ProRes \(st)"])
        }
        server.session = session
        return session
    }

    /// 等 VT 异步回调把 `encoded` 推到 ≥count（ProRes 软编 4K 最坏几十 ms；
    /// 不等会让后续 .tiles 的 50ms inFlight 排空窗偶发超时）。
    private func waitUntilEncoded(_ server: Server, atLeast count: Int,
                                  timeout: TimeInterval = 10) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            server.lock.lock()
            let e = server.encoded
            server.lock.unlock()
            if e >= count { return true }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return false
    }

    /// 装好编码器后做首帧锚定并断言成功。
    private func anchor(server: Server, frame: CVPixelBuffer, pts: Int64,
                        file: StaticString = #filePath, line: UInt = #line) throws {
        server.handleGpuRawFrame(pb: frame, pts: CMTime(value: pts, timescale: 600))
        XCTAssertTrue(waitUntilEncoded(server, atLeast: 1), "锚定帧的 ProRes 必须真的编出来",
                     file: file, line: line)
        XCTAssertEqual(server.gpuRawHasBaseline, true,
                       "首帧必须完成 ProRes 锚定 + 基线 seed", file: file, line: line)
        XCTAssertEqual(server.gpuRawProResFrames, 1,
                       "首帧走一帧 ProRes 整帧", file: file, line: line)
    }

    // MARK: 首帧锚定状态机

    /// T5(P1)：encode 没投递（session 缺席）时锚定必须被拒——基线指向一个
    /// 客户端从未收到的帧，静态画面就永久卡死在黑屏。
    func testAnchorRefusedWhenEncodeNotDelivered() throws {
        guard MTLCreateSystemDefaultDevice() != nil else {
            return XCTFail("本用例需要真实 Metal 设备（与 GpuDirtyTileDifferTests 同口径）")
        }
        let stub = StubCollectTransport()
        let server = Server(width: 3840, height: 2160, codec: .gpuRawTile,
                            connection: stub, dumpPath: nil)
        let f1 = try XCTUnwrap(makeFrame(width: 3840, height: 2160, fill: 0x11))
        server.handleGpuRawFrame(pb: f1, pts: CMTime(value: 1, timescale: 600))
        XCTAssertNotNil(server.gpuRawDiffer, "首帧仍要惰性创建 differ")
        XCTAssertFalse(server.gpuRawHasBaseline, "encode 丢弃（session 缺席）时绝不 seed 基线")
        XCTAssertEqual(server.gpuRawProResFrames, 0, "未投递的 ProRes 不计入回退帧数")
        XCTAssertEqual(stub.rawTileFrameCount(), 0)

        // 补上编码器后同帧重锚定即成功（锚定失败可重试）。
        let session = try installProResEncoder(on: server)
        defer { VTCompressionSessionInvalidate(session) }
        let f1b = try XCTUnwrap(copyFrame(f1))
        try anchor(server: server, frame: f1b, pts: 2)
    }

    func testFirstFrameAnchorsBaselineAndProRes() throws {
        guard MTLCreateSystemDefaultDevice() != nil else {
            return XCTFail("本用例需要真实 Metal 设备")
        }
        let stub = StubCollectTransport()
        let server = Server(width: 3840, height: 2160, codec: .gpuRawTile,
                            connection: stub, dumpPath: nil)
        let session = try installProResEncoder(on: server)
        defer { VTCompressionSessionInvalidate(session) }
        let f1 = try XCTUnwrap(makeFrame(width: 3840, height: 2160, fill: 0x11))
        try anchor(server: server, frame: f1, pts: 1)
        XCTAssertNotNil(server.gpuRawDiffer, "首帧后 differ 必须已创建")
        // 锚定帧走 ProRes 整帧（真实编码 + 经 stub 发出），不产生 rawTileFrame。
        XCTAssertEqual(stub.rawTileFrameCount(), 0)
        XCTAssertEqual(stub.frameCount(), 1, "锚定帧必须真的发出一个 .frame 包")
    }

    func testTilesFlowAndNoChangeCleanup() throws {
        guard MTLCreateSystemDefaultDevice() != nil else {
            return XCTFail("本用例需要真实 Metal 设备")
        }
        let stub = StubCollectTransport()
        let server = Server(width: 3840, height: 2160, codec: .gpuRawTile,
                            connection: stub, dumpPath: nil)
        let session = try installProResEncoder(on: server)
        defer { VTCompressionSessionInvalidate(session) }
        let f1 = try XCTUnwrap(makeFrame(width: 3840, height: 2160, fill: 0x22))
        try anchor(server: server, frame: f1, pts: 1)

        // 4 块小脏区 → 裸块分片发出去，基线推进。
        let f2 = try XCTUnwrap(copyFrame(f1))
        for (tx, ty) in [(0, 0), (1, 0), (0, 1), (1, 1)] { paintTile(f2, tx: tx, ty: ty, value: 0xAA) }
        server.handleGpuRawFrame(pb: f2, pts: CMTime(value: 2, timescale: 600))
        XCTAssertTrue(waitFor(rawTileFrames: stub, count: 1), "脏区帧必须发出 rawTileFrame 分片")
        XCTAssertEqual(server.rawTilesDropped, 0)
        XCTAssertGreaterThan(server.rawTilesSent, 0)

        // 同内容下一帧（基线已推进）→ .noChange：feedTimes 被清理、零字节。
        let f3 = try XCTUnwrap(copyFrame(f2))
        server.lock.lock()
        server.feedTimes[3] = Server.FeedStamp(host: 1, wall: 1)
        server.lock.unlock()
        let sentBefore = server.rawTilesSent
        let packetsBefore = stub.rawTileFrameCount()
        server.handleGpuRawFrame(pb: f3, pts: CMTime(value: 3, timescale: 600))
        XCTAssertEqual(server.rawTilesSent, sentBefore, "noChange 帧不得再发裸块")
        XCTAssertEqual(stub.rawTileFrameCount(), packetsBefore)
        server.lock.lock()
        let feedLeft = server.feedTimes[3] != nil
        server.lock.unlock()
        XCTAssertFalse(feedLeft, "noChange 帧的 feedTimes 条目必须被清理")
    }

    /// 防漏块不变量（T7 调整）：拥塞丢分片后不再保留旧基线重发累积脏块
    /// （会在拥塞下放大流量），而是清基线 → 下一帧整帧 ProRes 锚定重同步；
    /// 锚定经投递门禁成功后，再恢复正常裸块路径。
    func testCongestionDropReanchorsNextFrame() throws {
        guard MTLCreateSystemDefaultDevice() != nil else {
            return XCTFail("本用例需要真实 Metal 设备")
        }
        let stub = StubCollectTransport()
        let server = Server(width: 1920, height: 1080, codec: .gpuRawTile,
                            connection: stub, dumpPath: nil)
        let session = try installProResEncoder(on: server)
        defer { VTCompressionSessionInvalidate(session) }
        let f1 = try XCTUnwrap(makeFrame(width: 1920, height: 1080, fill: 0x33))
        try anchor(server: server, frame: f1, pts: 1)
        XCTAssertTrue(waitForFrameCount(stub, count: 1), "锚定帧上线")

        let f2 = try XCTUnwrap(copyFrame(f1))
        paintTile(f2, tx: 5, ty: 7, value: 0xBB)
        paintTile(f2, tx: 6, ty: 7, value: 0xBB)
        // 拥塞：队列字节顶满，分片必被 sendByteCap 拒绝。
        server.lock.lock()
        server.queuedBytes = server.sendByteCap
        server.lock.unlock()
        server.handleGpuRawFrame(pb: f2, pts: CMTime(value: 2, timescale: 600))
        XCTAssertGreaterThan(server.rawTilesDropped, 0, "拥塞下分片必须计入 dropped")
        XCTAssertEqual(stub.rawTileFrameCount(), 0, "拥塞帧不得发出任何 rawTileFrame")
        XCTAssertEqual(server.rawTilesSent, 0)
        XCTAssertFalse(server.gpuRawHasBaseline, "拥塞丢分片后必须清基线以触发下一帧锚定")

        // 释放拥塞后，同内容下一帧：走整帧 ProRes 锚定（不是重发脏块）。
        server.lock.lock()
        server.queuedBytes = 0
        server.lock.unlock()
        let f3 = try XCTUnwrap(copyFrame(f2))
        server.handleGpuRawFrame(pb: f3, pts: CMTime(value: 3, timescale: 600))
        XCTAssertTrue(server.gpuRawHasBaseline, "锚定投递成功后才置回基线就绪")
        XCTAssertTrue(waitForFrameCount(stub, count: 2), "下一帧必须发出 ProRes 整帧锚定")
        XCTAssertEqual(stub.rawTileFrameCount(), 0, "锚定帧不发裸块")

        // 锚定后同内容下一帧 noChange；再变一块仍有裸块恢复。
        let f4 = try XCTUnwrap(copyFrame(f3))
        server.handleGpuRawFrame(pb: f4, pts: CMTime(value: 4, timescale: 600))
        XCTAssertEqual(stub.rawTileFrameCount(), 0, "同内容帧 noChange")
        let f5 = try XCTUnwrap(copyFrame(f3))
        paintTile(f5, tx: 7, ty: 8, value: 0xCC)
        server.handleGpuRawFrame(pb: f5, pts: CMTime(value: 5, timescale: 600))
        XCTAssertTrue(waitFor(rawTileFrames: stub, count: 1), "锚定后裸块路径恢复")
        guard let (header, payload) = stub.rawTileFrames().first else {
            return XCTFail("没有收到 rawTileFrame")
        }
        XCTAssertEqual(header.type, .rawTileFrame)
        XCTAssertNotNil(RawTileCodec.validate(payload, expectedWidth: 1920, expectedHeight: 1080),
                        "发出的分片必须能过 RawTileCodec.validate")
    }

    // MARK: T5(P1) 审计回归：基线推进门禁

    /// T5(P1)-1：`.ringBusy` 回退 ProRes 时基线必须对齐**本帧**。修复前
    /// 用 commitBaseline() 会把过期的 pendingPB（上一帧）刷进 prevTex，与
    /// 客户端刚收到的本帧 ProRes 错位——释放槽后同内容帧会被误判为脏。
    func testRingBusyFallbackSeedsBaselineToCurrentFrame() throws {
        guard MTLCreateSystemDefaultDevice() != nil else {
            return XCTFail("本用例需要真实 Metal 设备")
        }
        let stub = StubCollectTransport()
        let server = Server(width: 3840, height: 2160, codec: .gpuRawTile,
                            connection: stub, dumpPath: nil)
        let session = try installProResEncoder(on: server)
        defer { VTCompressionSessionInvalidate(session) }
        let f1 = try XCTUnwrap(makeFrame(width: 3840, height: 2160, fill: 0x44))
        try anchor(server: server, frame: f1, pts: 1)

        // 连续 4 帧各自新增脏块：stub 保留分片 Data → 4 个环形槽全被租占。
        var current = f1
        for step in 0..<4 {
            let next = try XCTUnwrap(copyFrame(current))
            paintTile(next, tx: step * 2, ty: 0, value: 0xC0 &+ UInt8(step))
            paintTile(next, tx: step * 2 + 1, ty: 0, value: 0xC0 &+ UInt8(step))
            server.handleGpuRawFrame(pb: next, pts: CMTime(value: Int64(10 + step), timescale: 600))
            XCTAssertTrue(waitFor(rawTileFrames: stub, count: step + 1),
                          "第 \(step + 1) 帧裸块必须发出（占住一个环形槽）")
            current = next
        }
        XCTAssertEqual(stub.rawTileFrameCount(), 4, "4 槽应全部在租")

        // 第 5 帧：槽满 → .ringBusy → 回退 ProRes。encode 成功 → 基线必须
        // seed 到**本帧** f6（而非上一帧 current）。
        let f6 = try XCTUnwrap(copyFrame(current))
        paintTile(f6, tx: 8, ty: 0, value: 0xDD)
        paintTile(f6, tx: 9, ty: 0, value: 0xDD)
        server.handleGpuRawFrame(pb: f6, pts: CMTime(value: 20, timescale: 600))
        XCTAssertTrue(waitUntilEncoded(server, atLeast: 2), "ringBusy 回退的 ProRes 必须编出来")
        XCTAssertEqual(server.gpuRawProResFrames, 2)
        XCTAssertEqual(stub.rawTileFrameCount(), 4, "ringBusy 帧本身不得发裸块")

        // 释放全部槽位（丢掉 stub 里锚定分片 Data → ticket 释放 → 槽归还）。
        stub.releaseRawTilePayloads()
        Thread.sleep(forTimeInterval: 0.1)

        // 关键判别：基线若错位到旧帧（修复前行为），同内容 f6 副本会被判脏
        // 并再发裸块；基线对齐本帧 → .noChange，零字节。
        let f6copy = try XCTUnwrap(copyFrame(f6))
        let packetsBefore = stub.rawTileFrameCount()
        server.handleGpuRawFrame(pb: f6copy, pts: CMTime(value: 21, timescale: 600))
        XCTAssertEqual(stub.rawTileFrameCount(), packetsBefore,
                       "基线对齐本帧后，同内容帧必须是 noChange（错位则会误发裸块）")

        // 通道恢复：新增脏块照常检出并发送。
        let f7 = try XCTUnwrap(copyFrame(f6))
        paintTile(f7, tx: 10, ty: 0, value: 0xEE)
        server.handleGpuRawFrame(pb: f7, pts: CMTime(value: 22, timescale: 600))
        XCTAssertTrue(waitFor(rawTileFrames: stub, count: packetsBefore + 1),
                      "槽位释放后新脏块必须恢复正常发送")
    }

    /// T5(P1)-2：`.overflow` 回退的 ProRes 被 inFlight 拥塞丢弃时，基线绝不
    /// 推进——否则本帧从未到达客户端，静态画面永久卡在丢帧前的旧内容。
    /// 外部占住唯一许可证使 encode 确定性丢弃（无需编码器）。
    func testOverflowEncodeDroppedHoldsBaseline() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let differ = GpuDirtyTileDiffer(width: 1920, height: 1080) else {
            return XCTFail("本用例需要真实 Metal 设备")
        }
        let stub = StubCollectTransport()
        let server = Server(width: 1920, height: 1080, codec: .gpuRawTile,
                            connection: stub, dumpPath: nil)
        // 恢复阶段（第二次回退）需要真实编码器；丢弃阶段的确定性来自许可证
        // 门禁（inFlight.wait 在 session 检查**之前**），装了编码器也一样丢。
        let session = try installProResEncoder(on: server)
        defer { VTCompressionSessionInvalidate(session) }
        // 绕过锚定路径直接布置状态：differ 基线 = fA，hasBaseline = true。
        server.gpuRawDiffer = differ
        let fA = try XCTUnwrap(makeFrame(width: 1920, height: 1080, fill: 0x55))
        XCTAssertTrue(differ.seedBaseline(pixelBuffer: fA))
        server.gpuRawHasBaseline = true

        // fB：196 块脏区 > 1920×1080 的 35% 预算（30×17=510 块 → maxRawTiles
        // =178）→ 必走 .overflow 回退。
        let fB = try XCTUnwrap(copyFrame(fA))
        for ty in 0..<14 {
            for tx in 0..<14 { paintTile(fB, tx: tx, ty: ty, value: 0x66) }
        }
        // 外部占住 inFlight 唯一许可证 → encodeWithVideoToolbox 确定性丢弃。
        XCTAssertEqual(server.inFlight.wait(timeout: .now() + 1), .success)
        server.handleGpuRawFrame(pb: fB, pts: CMTime(value: 2, timescale: 600))
        XCTAssertEqual(server.gpuRawProResFrames, 0, "被丢弃的 ProRes 不得计入回退帧数")
        server.inFlight.signal()

        // 判别：基线若被错误推进到 fB（修复前行为），同内容 fB2 会 noChange、
        // 永远不会再有 ProRes；基线停在 fA → fB2 仍然 overflow → 这次 encode
        // 成功（许可证已还）→ 基线 seed 到 fB → 收敛。
        let fB2 = try XCTUnwrap(copyFrame(fB))
        server.handleGpuRawFrame(pb: fB2, pts: CMTime(value: 3, timescale: 600))
        XCTAssertTrue(waitUntilEncoded(server, atLeast: 1),
                      "基线未推进时同内容帧必须再次 overflow 并成功回退 ProRes")
        XCTAssertEqual(server.gpuRawProResFrames, 1)

        // 收敛后同内容帧 noChange（基线此刻才对齐 fB）。
        let fB3 = try XCTUnwrap(copyFrame(fB2))
        let sentBefore = server.rawTilesSent
        server.handleGpuRawFrame(pb: fB3, pts: CMTime(value: 4, timescale: 600))
        XCTAssertEqual(server.rawTilesSent, sentBefore)
        XCTAssertEqual(stub.rawTileFrameCount(), 0, "overflow 路径全程不发裸块")
    }

    // MARK: T6 审计回归：整帧投递门禁（onEncoded 拥塞丢弃）

    /// 首帧锚定的 ProRes 被 VT 接受后又在 onEncoded 里被 sendByteCap 拥塞
    /// 丢弃：基线绝不能 seed（客户端从未收到整幅）；放到下一帧重锚定才成。
    func testAnchorDroppedByCongestionDoesNotSeedBaseline() throws {
        guard MTLCreateSystemDefaultDevice() != nil else {
            return XCTFail("本用例需要真实 Metal 设备")
        }
        let stub = StubCollectTransport()
        let server = Server(width: 1920, height: 1080, codec: .gpuRawTile,
                            connection: stub, dumpPath: nil)
        let session = try installProResEncoder(on: server)
        defer { VTCompressionSessionInvalidate(session) }
        let f1 = try XCTUnwrap(makeFrame(width: 1920, height: 1080, fill: 0x11))
        // 拥塞：队列字节顶满 → onEncoded 里的 sendByteCap 门禁丢弃锚定帧。
        server.lock.lock(); server.queuedBytes = server.sendByteCap; server.lock.unlock()
        server.handleGpuRawFrame(pb: f1, pts: CMTime(value: 1, timescale: 600))
        XCTAssertFalse(server.gpuRawHasBaseline, "被拥塞丢弃的锚定帧不得 seed 基线")
        XCTAssertEqual(server.gpuRawProResFrames, 0)
        XCTAssertEqual(stub.frameCount(), 0, "被丢弃的锚定帧不得出现在线上")

        // 放开拥塞后同帧重试 → 真的入队 → 锚定成功。
        server.lock.lock(); server.queuedBytes = 0; server.lock.unlock()
        let f1b = try XCTUnwrap(copyFrame(f1))
        server.handleGpuRawFrame(pb: f1b, pts: CMTime(value: 2, timescale: 600))
        XCTAssertTrue(waitUntilEncoded(server, atLeast: 2), "重试锚定的 ProRes 必须编出来")
        XCTAssertTrue(server.gpuRawHasBaseline, "重试锚定成功后才置基线就绪")
        XCTAssertEqual(server.gpuRawProResFrames, 1)
        XCTAssertTrue(waitForFrameCount(stub, count: 1), "锚定帧必须真的进 sendQueue")
    }

    /// overflow 回退的整帧在 onEncoded 里被 sendByteCap 丢弃：基线原地不动，
    /// 同内容下一帧必须再次 overflow 并成功回退，绝不出现永久混帧。
    func testOverflowFallbackDroppedByCongestionHoldsBaseline() throws {
        guard MTLCreateSystemDefaultDevice() != nil else {
            return XCTFail("本用例需要真实 Metal 设备")
        }
        let stub = StubCollectTransport()
        let server = Server(width: 1920, height: 1080, codec: .gpuRawTile,
                            connection: stub, dumpPath: nil)
        let session = try installProResEncoder(on: server)
        defer { VTCompressionSessionInvalidate(session) }
        let fA = try XCTUnwrap(makeFrame(width: 1920, height: 1080, fill: 0x55))
        // 正常锚定 fA（空队列）。
        server.handleGpuRawFrame(pb: fA, pts: CMTime(value: 1, timescale: 600))
        XCTAssertTrue(server.gpuRawHasBaseline)
        XCTAssertEqual(server.gpuRawProResFrames, 1)
        XCTAssertTrue(waitForFrameCount(stub, count: 1), "锚定帧必须上线")

        // fB：196 块脏区 > 1920×1080 的 35% 预算（178 块）→ .overflow 回退。
        let fB = try XCTUnwrap(copyFrame(fA))
        for ty in 0..<14 {
            for tx in 0..<14 { paintTile(fB, tx: tx, ty: ty, value: 0x66) }
        }
        // 拥塞：onEncoded 的 sendByteCap 门禁丢弃这帧回退 ProRes。
        server.lock.lock(); server.queuedBytes = server.sendByteCap; server.lock.unlock()
        server.handleGpuRawFrame(pb: fB, pts: CMTime(value: 2, timescale: 600))
        XCTAssertEqual(server.gpuRawProResFrames, 1, "被丢弃的回退帧不得计入")
        XCTAssertTrue(server.gpuRawHasBaseline, "基线仍是 fA，不得被丢弃帧污染")
        XCTAssertEqual(stub.frameCount(), 1, "被丢弃的回退帧不得上线")

        // 放开拥塞后同内容 fB2：基线没动 → 必须再次 overflow 并成功回退。
        server.lock.lock(); server.queuedBytes = 0; server.lock.unlock()
        let fB2 = try XCTUnwrap(copyFrame(fB))
        server.handleGpuRawFrame(pb: fB2, pts: CMTime(value: 3, timescale: 600))
        XCTAssertTrue(waitUntilEncoded(server, atLeast: 2), "重试回退帧必须编出来")
        XCTAssertEqual(server.gpuRawProResFrames, 2)
        XCTAssertTrue(waitForFrameCount(stub, count: 2), "重试回退帧必须上线")

        // 收敛：基线已对齐 fB，同内容帧 noChange、不再发任何帧/裸块。
        let fB3 = try XCTUnwrap(copyFrame(fB2))
        let sentBefore = server.rawTilesSent
        let framesBefore = stub.frameCount()
        server.handleGpuRawFrame(pb: fB3, pts: CMTime(value: 4, timescale: 600))
        XCTAssertEqual(server.rawTilesSent, sentBefore)
        XCTAssertEqual(stub.rawTileFrameCount(), 0, "overflow 路径全程不发裸块")
        XCTAssertEqual(stub.frameCount(), framesBefore, "收敛后的同内容帧不得再发整帧")
    }

    // MARK: P2-9 审计回归：整帧投递信箱的兜底结案仅限 pts==0

    /// F1 超时移除、F2 已注册（唯一存留）时，F1 迟到的**非 0** pts 回调绝不
    /// 得兜底结案 F2 的信箱（修复前 `count == 1` 即兜底：admitted 值错配，
    /// 基线可指向客户端没收到过的帧）。此时按 unknown-pts 处理：无人结案，
    /// F2 继续等自己的回报或 250ms 超时。
    func testLateNonZeroPtsCallbackDoesNotAdoptSoleBox() throws {
        let stub = StubCollectTransport()
        let server = Server(width: 1920, height: 1080, codec: .gpuRawTile,
                            connection: stub, dumpPath: nil)
        let gate = try XCTUnwrap(server.gpuRawPipeline?.admissionGate)
        let f2 = GpuProResAdmissionGate.EncodeBox()
        server.lock.lock()
        gate.boxes[200] = f2
        server.lock.unlock()

        // F1 的迟到回报：pts=100 从未注册（≠0）→ 不得触碰 F2 信箱。
        server.completeGpuRawEncodeAdmission(ptsValue: 100, admitted: true)
        XCTAssertEqual(f2.semaphore.wait(timeout: .now()), .timedOut,
                       "非 0 的未知 pts 不得兜底结案唯一存留信箱")
        server.lock.lock()
        let stillPending = gate.boxes[200] === f2
        server.lock.unlock()
        XCTAssertTrue(stillPending, "F2 信箱必须仍在等自己的回报")

        // pts==0（VT 丢帧，sampleBuffer 无 pts）：唯一存留信箱按兜底结案。
        server.completeGpuRawEncodeAdmission(ptsValue: 0, admitted: false)
        XCTAssertEqual(f2.semaphore.wait(timeout: .now() + 1), .success,
                       "pts==0 兜底必须唤醒唯一存留信箱")
        XCTAssertFalse(f2.admitted, "兜底传递的 admitted 值必须原样到达等待方")
        server.lock.lock()
        let empty = gate.boxes.isEmpty
        server.lock.unlock()
        XCTAssertTrue(empty, "兜底结案后信箱必须被移除")
    }

    /// 兜底的既有条件保持不变：pts==0 但存留信箱多于一个（瞬态）时不兜底；
    /// 精确键匹配不受影响。
    func testZeroPtsFallbackRequiresSoleBoxAndExactKeyStillWorks() throws {
        let stub = StubCollectTransport()
        let server = Server(width: 1920, height: 1080, codec: .gpuRawTile,
                            connection: stub, dumpPath: nil)
        let gate = try XCTUnwrap(server.gpuRawPipeline?.admissionGate)
        let b1 = GpuProResAdmissionGate.EncodeBox()
        let b2 = GpuProResAdmissionGate.EncodeBox()
        server.lock.lock()
        gate.boxes[10] = b1
        gate.boxes[20] = b2
        server.lock.unlock()

        // pts==0 + 两个存留信箱 → 不兜底，谁都不结案。
        server.completeGpuRawEncodeAdmission(ptsValue: 0, admitted: true)
        XCTAssertEqual(b1.semaphore.wait(timeout: .now()), .timedOut)
        XCTAssertEqual(b2.semaphore.wait(timeout: .now()), .timedOut)
        server.lock.lock()
        let count = gate.boxes.count
        server.lock.unlock()
        XCTAssertEqual(count, 2, "不满足唯一存留条件时信箱保持原状")

        // 精确键匹配照常结案（值与信号都原样传递）。
        server.completeGpuRawEncodeAdmission(ptsValue: 10, admitted: true)
        XCTAssertEqual(b1.semaphore.wait(timeout: .now() + 1), .success)
        XCTAssertTrue(b1.admitted)
        XCTAssertEqual(b2.semaphore.wait(timeout: .now()), .timedOut, "只结案精确匹配的信箱")
    }

    // MARK: 客户端溢出重锚定（.requestKeyframe）

    /// 客户端裸块队列溢出（Renderer 丢旧帧导致缺块）会发 `.requestKeyframe`；
    /// gpu-raw 会话必须清基线，下一帧走 ProRes 整帧重锚定，而不是继续发
    /// 增量裸块；锚定完成后裸块路径恢复。
    func testClientRequestKeyframeReanchorsGpuRaw() throws {
        guard MTLCreateSystemDefaultDevice() != nil else {
            return XCTFail("本用例需要真实 Metal 设备")
        }
        let stub = StubCollectTransport()
        let server = Server(width: 1920, height: 1080, codec: .gpuRawTile,
                            connection: stub, dumpPath: nil)
        let session = try installProResEncoder(on: server)
        defer { VTCompressionSessionInvalidate(session) }
        let f1 = try XCTUnwrap(makeFrame(width: 1920, height: 1080, fill: 0x71))
        try anchor(server: server, frame: f1, pts: 1)
        XCTAssertTrue(waitForFrameCount(stub, count: 1), "锚定帧上线")

        // 客户端上报裸块队列溢出。
        server.handleCommand(Data([RemoteAction.requestKeyframe.rawValue]))
        XCTAssertFalse(server.gpuRawHasBaseline, "requestKeyframe 必须废除 gpu-raw 基线")

        let f2 = try XCTUnwrap(copyFrame(f1))
        paintTile(f2, tx: 3, ty: 3, value: 0x99)
        server.handleGpuRawFrame(pb: f2, pts: CMTime(value: 2, timescale: 600))
        XCTAssertTrue(server.gpuRawHasBaseline, "重锚定投递成功后恢复基线")
        XCTAssertTrue(waitForFrameCount(stub, count: 2), "下一帧必须发 ProRes 整帧重锚定")
        XCTAssertEqual(stub.rawTileFrameCount(), 0, "重锚定帧不发裸块")
        XCTAssertEqual(server.gpuRawProResFrames, 2)

        // 重锚定后恢复增量裸块。
        let f3 = try XCTUnwrap(copyFrame(f2))
        paintTile(f3, tx: 4, ty: 3, value: 0xAA)
        server.handleGpuRawFrame(pb: f3, pts: CMTime(value: 3, timescale: 600))
        XCTAssertTrue(waitFor(rawTileFrames: stub, count: 1), "重锚定后裸块路径恢复")
        XCTAssertEqual(server.gpuRawProResFrames, 2, "正常增量帧不计回退帧")
    }

    // MARK: 替身与轮询

    /// 收集型传输：send 只记账不真发网（rawTileFrame 的 payload 引用着环形
    /// 槽字节，记账期间 Data 仍持有 ticket，恰好模拟在途分片）。
    private final class StubCollectTransport: SessionTransport, @unchecked Sendable {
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

        func rawTileFrames() -> [(PacketHeader, Data)] {
            lock.lock(); defer { lock.unlock() }
            return frames.filter { $0.0.type == .rawTileFrame }
        }
        func rawTileFrameCount() -> Int {
            lock.lock(); defer { lock.unlock() }
            return frames.filter { $0.0.type == .rawTileFrame }.count
        }
        func frameCount() -> Int {
            lock.lock(); defer { lock.unlock() }
            return frames.filter { $0.0.type == .frame }.count
        }
        /// 丢弃记账的裸块分片（Data 释放 → ticket deinit → 环形槽归还）。
        func releaseRawTilePayloads() {
            lock.lock(); defer { lock.unlock() }
            frames.removeAll { $0.0.type == .rawTileFrame }
        }
    }

    /// 裸块分片经串行 sendQueue 异步落地，轮询等到位。
    private func waitFor(rawTileFrames stub: StubCollectTransport, count: Int,
                         timeout: TimeInterval = 3) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if stub.rawTileFrameCount() >= count { return true }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return stub.rawTileFrameCount() >= count
    }

    /// 整帧（.frame）经串行 sendQueue 异步落地，轮询等到位。
    private func waitForFrameCount(_ stub: StubCollectTransport, count: Int,
                                   timeout: TimeInterval = 3) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if stub.frameCount() >= count { return true }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return stub.frameCount() >= count
    }
}
