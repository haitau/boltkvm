import XCTest
import Metal
import Darwin
@testable import BoltKVMCore

/// T3 gpu-raw 客户端落屏链路：`VideoDecoder` 的 rawTileFrame 门禁/放行/拒收、
/// `SessionPump` 的 type 20 分派、`Renderer.hybridRawPassOrder` 纯函数，以及
/// `RawTileBlitUploader` 在真实 Metal 设备上的逐块 blit 往返（非 64 倍数
/// 尺寸的边缘块 clamp、staging 池复用）。
///
/// 不创建 MTKView/NSWindow（2026-12-07 panic 红线）：渲染器内部把
/// "staging 池 + 逐块 blit" 抽成了可独立驱动的 `RawTileBlitUploader`，这里
/// 直接对离屏纹理驱动它并 `getBytes` 读回逐像素比对；Renderer.drawHybrid
/// 只负责接线（编码顺序由源码位置钉住，见 `hybridRawPassOrder` 注释）。
final class RawTileRendererTests: XCTestCase {

    // MARK: - 测试素材

    /// 生成一块线格式的 64×64 BGRA：有效区域（clamped）是确定性图案，
    /// 越界区填 0——与发送端契约一致（越界像素发送端填 0，接收端只 blit
    /// 有效区域）。
    private func tilePixels(tx: Int, ty: Int, width: Int, height: Int, seed: UInt8) -> [UInt8] {
        var bgra = [UInt8](repeating: 0, count: RawTileLayout.tileByteCount)
        let clamp = RawTileCodec.clampedTileSize(tx: tx, ty: ty, width: width, height: height)
        let rowBytes = RawTileLayout.tileRowBytes
        for y in 0..<clamp.height {
            for x in 0..<clamp.width {
                let px = tx * RawTileLayout.tileSize + x
                let py = ty * RawTileLayout.tileSize + y
                let off = y * rowBytes + x * RawTileLayout.bytesPerPixel
                bgra[off + 0] = UInt8(px & 0xFF) ^ seed
                bgra[off + 1] = UInt8(py & 0xFF) &+ seed
                bgra[off + 2] = UInt8((px * 3 + py * 7) & 0xFF) ^ (seed &+ 0x5A)
                bgra[off + 3] = 0xFF
            }
        }
        return bgra
    }

    /// 一份合法的裸块集合：左上一个整块、一个内点整块、右下角边缘块
    /// （右/下都被 clamp）、右缘与下缘的边缘块。非重叠，便于逐像素断言。
    private func validTiles(width: Int, height: Int) -> [(tx: Int, ty: Int, bgra: [UInt8])] {
        let txMax = RawTileLayout.tilesAcross(width) - 1
        let tyMax = RawTileLayout.tilesAcross(height) - 1
        func tile(_ tx: Int, _ ty: Int, _ seed: UInt8) -> (tx: Int, ty: Int, bgra: [UInt8]) {
            (tx: tx, ty: ty, bgra: tilePixels(tx: tx, ty: ty, width: width, height: height, seed: seed))
        }
        return [
            tile(0, 0, 0x11),
            tile(txMax / 2, tyMax / 2, 0x77),
            tile(txMax, tyMax, 0xEE),
            tile(txMax, 0, 0x33),
            tile(0, tyMax, 0x99),
        ]
    }

    // MARK: - VideoDecoder 门禁

    /// 未协商 gpuRawTile 时 rawTileFrame 静默丢弃：`dropped` 都不加
    /// （与 handleTileFrame 的 hybridActive 门禁同构），tilesApplied 不动。
    func testUnnegotiatedSessionDropsRawTileFrameSilently() throws {
        let payload = RawTileCodec.pack(validTiles(width: 3840, height: 2160))

        // 1) 完全未 configure：没有流尺寸可校验坐标，连解析都不做。
        let unconfigured = VideoDecoder()
        unconfigured.handleRawTileFrame(payload: payload, ptsMicros: 1_000)
        XCTAssertEqual(unconfigured.dropped, 0, "未协商会话必须静默丢弃，不占用 dropped 计数")
        XCTAssertEqual(unconfigured.tilesApplied, 0)

        // 2) configure 成其他 codec（prores422 建真实 VT 会话，纯软件可用）：
        //    rawTileActive 必须被关掉。
        let prores = VideoDecoder()
        try prores.configure(StreamFormat(width: 3840, height: 2160, codec: .prores422,
                                          parameterSets: []))
        prores.handleRawTileFrame(payload: payload, ptsMicros: 1_000)
        XCTAssertEqual(prores.dropped, 0)
        XCTAssertEqual(prores.tilesApplied, 0)
    }

    /// gpuRawTile 会话：合法载荷放行（tilesApplied += 块数，dropped 不动），
    /// 畸形载荷整帧拒收（dropped += 1，tilesApplied 不动）。
    func testGpuRawSessionAcceptsValidAndRejectsMalformed() throws {
        let dec = VideoDecoder()
        try dec.configure(StreamFormat(width: 3840, height: 2160, codec: .gpuRawTile,
                                       parameterSets: []))
        let tiles = validTiles(width: 3840, height: 2160)
        let payload = RawTileCodec.pack(tiles)

        // 合法 → 放行。
        dec.handleRawTileFrame(payload: payload, ptsMicros: 9_000)
        XCTAssertEqual(dec.tilesApplied, tiles.count, "合法载荷必须交给 renderer 计数")
        XCTAssertEqual(dec.dropped, 0)
        XCTAssertEqual(dec.decoded, 0, "裸块路径不经过 VideoToolbox，不动 decoded")

        // 截断 → 整帧拒收。
        dec.handleRawTileFrame(payload: payload.dropLast(1), ptsMicros: 9_001)
        XCTAssertEqual(dec.dropped, 1)
        XCTAssertEqual(dec.tilesApplied, tiles.count)

        // 尾随垃圾 → 整帧拒收（长度与布局必须严丝合缝）。
        var trailing = payload
        trailing.append(0x00)
        dec.handleRawTileFrame(payload: trailing, ptsMicros: 9_002)
        XCTAssertEqual(dec.dropped, 2)
        XCTAssertEqual(dec.tilesApplied, tiles.count)

        // 越界坐标：3840×2160 只有 60×34 个格点，tx=60 越界。
        let oob = RawTileCodec.pack([
            (tx: 60, ty: 33,
             bgra: tilePixels(tx: 0, ty: 0, width: 3840, height: 2160, seed: 0)),
        ])
        dec.handleRawTileFrame(payload: oob, ptsMicros: 9_003)
        XCTAssertEqual(dec.dropped, 3)

        // 契约外的 tileSize（64 之外）→ 拒收。
        var wrongTileSize = payload
        wrongTileSize[0] = 0x00
        wrongTileSize[1] = 0x20   // 32
        dec.handleRawTileFrame(payload: wrongTileSize, ptsMicros: 9_004)
        XCTAssertEqual(dec.dropped, 4)

        // 流尺寸不匹配：同一份载荷对 128×128 的会话（2×2 格点）越界 → 拒收。
        let small = VideoDecoder()
        try small.configure(StreamFormat(width: 128, height: 128, codec: .gpuRawTile,
                                         parameterSets: []))
        small.handleRawTileFrame(payload: payload, ptsMicros: 9_005)
        XCTAssertEqual(small.dropped, 1)
        XCTAssertEqual(small.tilesApplied, 0)
    }

    /// 反复 configure 时门禁随 codec 切换：gpuRawTile → prores422 后
    /// rawTileFrame 必须重新变成静默丢弃（非 gpu-raw 的 configure 关掉开关）。
    func testReconfigureAwayFromGpuRawClosesTheGate() throws {
        let dec = VideoDecoder()
        try dec.configure(StreamFormat(width: 3840, height: 2160, codec: .gpuRawTile,
                                       parameterSets: []))
        let tiles = validTiles(width: 3840, height: 2160)
        let payload = RawTileCodec.pack(tiles)
        dec.handleRawTileFrame(payload: payload, ptsMicros: 1)
        XCTAssertEqual(dec.tilesApplied, tiles.count)

        try dec.configure(StreamFormat(width: 3840, height: 2160, codec: .prores422,
                                       parameterSets: []))
        dec.handleRawTileFrame(payload: payload, ptsMicros: 2)
        XCTAssertEqual(dec.tilesApplied, tiles.count, "门禁关掉后不得再计数")
        XCTAssertEqual(dec.dropped, 0, "静默丢弃，不进 dropped")
    }

    // MARK: - SessionPump 分派

    /// type 20 必须过会话门禁后原样转交 decoder.handleRawTileFrame
    /// （与 .tileFrame 对称），而不是停在泵里的 `break`。
    func testPumpDispatchesRawTileFrameToDecoder() throws {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        let (conn, peer) = (TCPConnection(fd: fds[0]), fds[1])

        let dec = VideoDecoder()
        try dec.configure(StreamFormat(width: 3840, height: 2160, codec: .gpuRawTile,
                                       parameterSets: []))
        let pump = SessionPump(transport: LegacyTCPTransport(conn), decoder: dec)
        let tiles = validTiles(width: 3840, height: 2160)
        let packetBytes = packet(type: .rawTileFrame, ptsMicros: 42,
                                 payload: RawTileCodec.pack(tiles))
        // 一份合法的 5 块载荷约 82 KB，默认 8 KB 的 socketpair 缓冲会在
        // pump 开始读之前把 send 堵死（这里是同进程测试，先写后跑）；
        // 把收发缓冲放大到 1 MiB 让它一次写完（macOS 允许到 maxsockbuf）。
        enlargeSocketBuffer(fd: fds[1], option: SO_SNDBUF)
        enlargeSocketBuffer(fd: fds[0], option: SO_RCVBUF)
        writeAll(peer, packetBytes)
        close(peer)

        XCTAssertThrowsError(try pump.run())
        XCTAssertEqual(pump.lastType, .rawTileFrame)
        XCTAssertEqual(pump.packets, 1)
        XCTAssertEqual(dec.tilesApplied, tiles.count,
                       "pump 必须把 type 20 转交给 decoder.handleRawTileFrame")
        XCTAssertEqual(dec.dropped, 0)
    }

    // MARK: - hybridRawPassOrder 纯函数

    /// 三种时序 + 相等 + 缺一路（`nil`）的判定，与 hybridPassOrder 平行：
    /// 裸块不旧于整帧 → 同一 command buffer 先视频后 blit；整帧严格更新 →
    /// 旧裸块丢弃；只有裸块 → blit + 呈屏。
    func testHybridRawPassOrderBranches() {
        XCTAssertEqual(Renderer.hybridRawPassOrder(captureMicros: 1_000, rawMicros: 2_000),
                       .videoThenRawBlit,
                       "裸块更新：同一 command buffer 内视频 pass 先、blit 后")
        XCTAssertEqual(Renderer.hybridRawPassOrder(captureMicros: 3_000, rawMicros: 2_000),
                       .videoOnly,
                       "回退整帧严格更新：旧裸块直接丢弃")
        XCTAssertEqual(Renderer.hybridRawPassOrder(captureMicros: nil, rawMicros: 2_000),
                       .rawBlitOnly,
                       "只有裸块：blit + 呈屏")
        XCTAssertEqual(Renderer.hybridRawPassOrder(captureMicros: 1_000, rawMicros: nil),
                       .videoOnly,
                       "只有整帧：走原视频 pass")
        XCTAssertEqual(Renderer.hybridRawPassOrder(captureMicros: 5_000, rawMicros: 5_000),
                       .videoThenRawBlit,
                       "时间戳相等按不旧处理（blit 排在视频 pass 之后）")
        // 平行实现，另一条路的判定不受影响（回归哨兵）。
        XCTAssertEqual(Renderer.hybridPassOrder(captureMicros: 1_000, tileMicros: 2_000),
                       .videoThenTileBlit)
        XCTAssertEqual(Renderer.hybridPassOrder(captureMicros: 3_000, tileMicros: 2_000),
                       .videoOnly)
    }

    /// T7（2026-12-15 6K 真机残影）：在途整帧（VT 解码中）对裸块批次的划分。
    /// 更新整帧在途 → 过期裸块丢弃；更旧/同帧在途 → 裸块等待随整帧一起落屏；
    /// 没有在途整帧 → 立即可落屏。
    func testPartitionRawTilesBehindPendingVideo() throws {
        func view(_ seed: UInt8) throws -> RawTileFrameView {
            try XCTUnwrap(RawTileCodec.validate(
                RawTileCodec.pack([(tx: 0, ty: 0,
                                    bgra: tilePixels(tx: 0, ty: 0, width: 1920, height: 1080,
                                                     seed: seed))]),
                expectedWidth: 1920, expectedHeight: 1080))
        }
        let v50 = try view(0x50), v100 = try view(0x60), v150 = try view(0x70)
        let entries: [(frame: RawTileFrameView, micros: Int64)] = [
            (frame: v50, micros: 50), (frame: v100, micros: 100), (frame: v150, micros: 150),
        ]

        // 无在途整帧：全部立即可落屏。
        let none = Renderer.partitionRawTiles(entries, pendingVideoMicros: [])
        XCTAssertEqual(none.ready.map(\.micros), [50, 100, 150])
        XCTAssertTrue(none.held.isEmpty)

        // 在途整帧 100：50 过期丢弃；100 同帧与 150 更新裸块都要等整帧落屏。
        let p1 = Renderer.partitionRawTiles(entries, pendingVideoMicros: [100])
        XCTAssertTrue(p1.ready.isEmpty)
        XCTAssertEqual(p1.held.map(\.micros), [100, 150])

        // 在途整帧 200（比所有裸块都新）：全批过期丢弃。
        let p2 = Renderer.partitionRawTiles(entries, pendingVideoMicros: [200])
        XCTAssertTrue(p2.ready.isEmpty && p2.held.isEmpty)

        // 多帧在途：最晚的在途整帧 200 把 50/100/150 全部判过期。
        let p3 = Renderer.partitionRawTiles(entries, pendingVideoMicros: [100, 200])
        XCTAssertTrue(p3.ready.isEmpty && p3.held.isEmpty)

        // 更旧整帧 50 在途：50 同帧与 100/150 更新裸块等待随整帧落屏。
        let p4 = Renderer.partitionRawTiles(entries, pendingVideoMicros: [50])
        XCTAssertTrue(p4.ready.isEmpty)
        XCTAssertEqual(p4.held.map(\.micros), [50, 100, 150])
    }

    /// auto-hybrid-prores / hybrid*：在途整帧（VT 解码中）对 LZ4 贴片批次的划分，
    /// 与 `partitionRawTiles` 同构，防止迟到的 ProRes 整帧覆盖已落屏的新贴片导致永久残影。
    func testPartitionTilesBehindPendingVideo() {
        let entries: [(patches: [TilePatch], micros: Int64)] = [
            (patches: tileBatch(64, 64, seed: 0x50), micros: 50),
            (patches: tileBatch(64, 64, seed: 0x60), micros: 100),
            (patches: tileBatch(64, 64, seed: 0x70), micros: 150),
        ]

        let none = Renderer.partitionTiles(entries, pendingVideoMicros: [])
        XCTAssertEqual(none.ready.map(\.micros), [50, 100, 150])
        XCTAssertTrue(none.held.isEmpty)

        let p1 = Renderer.partitionTiles(entries, pendingVideoMicros: [100])
        XCTAssertTrue(p1.ready.isEmpty)
        XCTAssertEqual(p1.held.map(\.micros), [100, 150])

        let p2 = Renderer.partitionTiles(entries, pendingVideoMicros: [200])
        XCTAssertTrue(p2.ready.isEmpty && p2.held.isEmpty)

        let p3 = Renderer.partitionTiles(entries, pendingVideoMicros: [100, 200])
        XCTAssertTrue(p3.ready.isEmpty && p3.held.isEmpty)

        let p4 = Renderer.partitionTiles(entries, pendingVideoMicros: [50])
        XCTAssertTrue(p4.ready.isEmpty)
        XCTAssertEqual(p4.held.map(\.micros), [50, 100, 150])
    }

    // MARK: - 裸块队列上限与溢出重锚定

    /// Renderer 裸块队列裁剪纯函数：超帧数/超字节时按到达顺序丢最旧，
    /// 未超限返回 0；同时超限以两者都满足为准。
    func testTrimRawTileQueuePureFunction() {
        XCTAssertEqual(Renderer.trimRawTileQueue(payloadBytes: [10, 10, 10],
                                                  maxFrames: 32, maxBytes: 1_000), 0,
                       "未超限不丢弃")
        XCTAssertEqual(Renderer.trimRawTileQueue(payloadBytes: Array(repeating: 10, count: 40),
                                                  maxFrames: 32, maxBytes: 1_000), 8,
                       "40 帧上限 32 → 丢最旧 8 帧")
        XCTAssertEqual(Renderer.trimRawTileQueue(payloadBytes: [600, 500, 100],
                                                  maxFrames: 32, maxBytes: 1_000), 1,
                       "字节 1200 超 1000 → 丢最旧 600 后 600 不超限")
        XCTAssertEqual(Renderer.trimRawTileQueue(payloadBytes: [600, 600, 600],
                                                  maxFrames: 32, maxBytes: 1_000), 2,
                       "三个 600 需丢两个才 ≤ 1000")
        XCTAssertEqual(Renderer.trimRawTileQueue(payloadBytes: [900, 900],
                                                  maxFrames: 1, maxBytes: 1_000), 1,
                       "帧数与字节同时超限")
        XCTAssertEqual(Renderer.trimRawTileQueue(payloadBytes: [], maxFrames: 32, maxBytes: 1_000), 0)
        XCTAssertEqual(Renderer.trimRawTileQueue(payloadBytes: [5], maxFrames: 0, maxBytes: 0), 1,
                       "极端上限 0 时全部丢弃")
    }

    /// gpu-raw 裸块队列溢出必须绕过 `needsKeyframes=false`（ProRes 子编码）
    /// 限速请求 `requestKeyframe`，且同一间隔内不重复发。
    func testRawTileOverflowRequestsReanchorRateLimited() throws {
        let dec = VideoDecoder()
        try dec.configure(StreamFormat(width: 3840, height: 2160, codec: .gpuRawTile,
                                       parameterSets: []))
        var requests = 0
        dec.onRequestKeyframe = { requests += 1 }
        // 600ms 间隔内两次溢出只触发一次；超过间隔后才再次触发。
        dec.noteRawTileOverflow(now: 1_000_000_000)
        dec.noteRawTileOverflow(now: 1_100_000_000)
        XCTAssertEqual(requests, 1, "溢出重锚定请求必须限速")
        dec.noteRawTileOverflow(now: 1_400_000_000)
        XCTAssertEqual(requests, 2, "超过 300ms 间隔后可再次请求")
    }

    // MARK: - hybrid 贴片队列上限（P2-5）

    /// 单 patch 批次：rect w×h，BGRA 字节 = w*h*4；seed 标记内容以便断言
    /// 丢弃的确实是最旧（前缀）批次。
    private func tileBatch(_ w: Int, _ h: Int, seed: UInt8 = 1) -> [TilePatch] {
        [TilePatch(rect: DirtyRect(x: 0, y: 0, width: w, height: h),
                   bgra: [UInt8](repeating: seed, count: w * h * TileFrameLayout.bytesPerPixel))]
    }

    /// 生产常量（32 批次 / 32 MiB，与裸块 maxPendingRawFrames/Bytes 一致）
    /// 下的批次上限：40 批超限 → 恰好丢最旧 8 批，深度与字节都回落上限内。
    func testTrimPendingTilesDropsOldestBatchesUnderProductionCaps() {
        let w = 64, h = 64   // 每 patch 16384 B
        // 未超限：原样返回（含逐字节内容相等）。
        let ten = (0..<10).map { tileBatch(w, h, seed: UInt8($0 &+ 1)) }
        XCTAssertEqual(Renderer.trimPendingTiles(ten, maxFrames: Renderer.maxPendingTileFrames,
                                                  maxBytes: Renderer.maxPendingTileBytes), ten)
        // 40 批 > 32 → 丢最旧 8 批（seed 可区分，证明丢的是前缀）。
        let forty = (0..<40).map { tileBatch(w, h, seed: UInt8($0 &+ 1)) }
        let kept = Renderer.trimPendingTiles(forty, maxFrames: Renderer.maxPendingTileFrames,
                                             maxBytes: Renderer.maxPendingTileBytes)
        XCTAssertEqual(kept.count, Renderer.maxPendingTileFrames, "队列深度必须回落到上限内")
        let keptBytes = kept.reduce(0) { $0 + $1.reduce(0) { $0 + $1.bgra.count } }
        XCTAssertLessThanOrEqual(keptBytes, Renderer.maxPendingTileBytes)
        XCTAssertEqual(kept, Array(forty.dropFirst(8)), "丢弃的必须是最旧（前缀）批次")
    }

    /// 生产常量下的字节上限：20 批 × 2 MiB = 40 MiB > 32 MiB → 恰好丢最旧
    /// 4 批，存留 16 批 = 32 MiB 贴着上限（不多丢）。
    func testTrimPendingTilesByteCapUnderProductionCaps() {
        let big = (0..<20).map { tileBatch(1024, 512, seed: UInt8($0 &+ 1)) }   // 每批 2 MiB
        let kept = Renderer.trimPendingTiles(big, maxFrames: Renderer.maxPendingTileFrames,
                                             maxBytes: Renderer.maxPendingTileBytes)
        let keptBytes = kept.reduce(0) { $0 + $1.reduce(0) { $0 + $1.bgra.count } }
        XCTAssertLessThanOrEqual(keptBytes, Renderer.maxPendingTileBytes, "字节必须回落到上限内")
        XCTAssertLessThanOrEqual(kept.count, Renderer.maxPendingTileFrames)
        XCTAssertEqual(kept, Array(big.dropFirst(4)), "字节超限同样按到达序丢最旧")
        XCTAssertEqual(keptBytes, 32 << 20, "16 批 × 2 MiB 恰好贴着 32 MiB 上限，不得多丢")
    }

    /// 显式小上限下的混合尺寸与边界（复用 `trimRawTileQueue` 语义的哨兵）：
    /// 字节与批次两个条件都要满足才停；空队列不动；单批超字节整批丢弃
    /// （批次不可拆）；丢弃计数 = 旧深度 − 存留深度，被丢 patch 数为计数器
    /// 的被加数。
    func testTrimPendingTilesPureSemanticsWithExplicitCaps() {
        // 600 + 500 + 100 = 1200 > 1000 → 丢最旧 600 一批。
        let mixed = [tileBatch(10, 15), tileBatch(5, 25), tileBatch(5, 5)]
        XCTAssertEqual(Renderer.trimPendingTiles(mixed, maxFrames: 32, maxBytes: 1_000).count, 2)
        // 批次上限：3 批上限 1 → 丢 2 批。
        XCTAssertEqual(Renderer.trimPendingTiles([tileBatch(64, 64), tileBatch(64, 64), tileBatch(64, 64)],
                                                  maxFrames: 1, maxBytes: 1_000_000).count, 1)
        XCTAssertEqual(Renderer.trimPendingTiles([], maxFrames: 32, maxBytes: 1_000).count, 0,
                       "空队列不丢弃")
        XCTAssertEqual(Renderer.trimPendingTiles([tileBatch(32, 32)], maxFrames: 32, maxBytes: 1_000).count, 0,
                       "单批 4096 B 超字节上限 → 整批丢弃")
        // 溢出计数的被加数：被丢批次里的 patch 总数（trimPendingTilesLocked
        // 累加的就是这个差值；Renderer 不可实例化——MTKView 红线——计数接线
        // 由该等式钉住）。
        let forty = (0..<40).map { _ in tileBatch(64, 64) }
        let kept = Renderer.trimPendingTiles(forty, maxFrames: 32, maxBytes: Renderer.maxPendingTileBytes)
        XCTAssertEqual(forty.count - kept.count, 8)
        XCTAssertEqual(forty.prefix(8).reduce(0) { $0 + $1.count }, 8)
    }

    // MARK: - 真实 Metal 设备上的 blit 往返

    private func makeBaseTexture(_ device: MTLDevice, width: Int, height: Int) throws -> MTLTexture {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
                                                            width: width, height: height,
                                                            mipmapped: false)
        // 与 Renderer.setHybridStream 同构：统一内存用 .shared，否则 .managed。
        desc.usage = [.shaderRead, .renderTarget]
        desc.storageMode = device.hasUnifiedMemory ? .shared : .managed
        return try XCTUnwrap(device.makeTexture(descriptor: desc),
                             "base texture \(width)x\(height) creation failed")
    }

    private func zeroTexture(_ tex: MTLTexture) throws {
        let rowBytes = tex.width * RawTileLayout.bytesPerPixel
        let zeros = [UInt8](repeating: 0, count: rowBytes * tex.height)
        let base = try XCTUnwrap(zeros.withUnsafeBytes { $0.baseAddress })
        tex.replace(region: MTLRegion(origin: MTLOrigin(x: 0, y: 0, z: 0),
                                      size: MTLSize(width: tex.width, height: tex.height, depth: 1)),
                    mipmapLevel: 0, withBytes: base, bytesPerRow: rowBytes)
    }

    private func readBack(_ tex: MTLTexture) throws -> [UInt8] {
        let rowBytes = tex.width * RawTileLayout.bytesPerPixel
        var out = [UInt8](repeating: 0, count: rowBytes * tex.height)
        let base = try XCTUnwrap(out.withUnsafeMutableBytes { $0.baseAddress })
        tex.getBytes(base, bytesPerRow: rowBytes,
                     from: MTLRegion(origin: MTLOrigin(x: 0, y: 0, z: 0),
                                     size: MTLSize(width: tex.width, height: tex.height, depth: 1)),
                     mipmapLevel: 0)
        return out
    }

    /// 提交并等待；读回 `.managed` 纹理前显式 synchronize（GPU→CPU）。
    /// `.shared`（Apple Silicon 统一内存）不需要，blit 从 shared buffer 拷进
    /// 纹理本身也不需要 CPU→GPU 同步。
    private func commitAndWait(_ cmd: MTLCommandBuffer, texture: MTLTexture) throws {
        if texture.storageMode == .managed {
            let sync = try XCTUnwrap(cmd.makeBlitCommandEncoder())
            sync.synchronize(resource: texture)
            sync.endEncoding()
        }
        cmd.commit()
        cmd.waitUntilCompleted()
        XCTAssertEqual(cmd.status, .completed, "blit command buffer must complete")
    }

    /// 期望帧 = 全 0 + 每块 clamped 有效区域的源像素；与读回帧整体比对
    /// （块外像素必须仍为 0，即证明没有越界写）。
    private func assertTexture(_ tex: MTLTexture, matches tiles: [(tx: Int, ty: Int, bgra: [UInt8])],
                               file: StaticString = #filePath, line: UInt = #line) throws {
        let width = tex.width
        let height = tex.height
        let rowBytes = width * RawTileLayout.bytesPerPixel
        let got = try readBack(tex)
        var expected = [UInt8](repeating: 0, count: rowBytes * height)
        for t in tiles {
            let clamp = RawTileCodec.clampedTileSize(tx: t.tx, ty: t.ty, width: width, height: height)
            for y in 0..<clamp.height {
                let srcRow = y * RawTileLayout.tileRowBytes
                let dstRow = (t.ty * RawTileLayout.tileSize + y) * rowBytes
                    + t.tx * RawTileLayout.tileSize * RawTileLayout.bytesPerPixel
                for x in 0..<(clamp.width * RawTileLayout.bytesPerPixel) {
                    expected[dstRow + x] = t.bgra[srcRow + x]
                }
            }
        }
        if got != expected {
            let first = zip(got, expected).enumerated().first { $0.element.0 != $0.element.1 }?.offset ?? -1
            let x = first >= 0 ? (first % rowBytes) / RawTileLayout.bytesPerPixel : -1
            let y = first >= 0 ? first / rowBytes : -1
            XCTFail("blit readback mismatch at \(width)x\(height): first differing byte \(first) (x=\(x), y=\(y))",
                    file: file, line: line)
        }
    }

    /// 非 64 倍数尺寸（3840×2160 底缘高 48；1728×1117 底缘高 29）下，
    /// 裸块经 staging + 逐块 blit 写入 bgra8Unorm 纹理后逐像素一致；同一
    /// command buffer 内多帧、完成回调归还后复用 staging 两种形态都验证。
    func testBlitUploaderRoundTripsPixelsAtNonTileMultipleSizes() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice(),
                                   "raw blit 路径需要真实的 Metal 设备")
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let uploader = RawTileBlitUploader(device: device, queue: queue)

        for (width, height) in [(3840, 2160), (1728, 1117)] {
            let tex = try makeBaseTexture(device, width: width, height: height)
            try zeroTexture(tex)
            let all = validTiles(width: width, height: height)

            // 1) 一次 draw 里合并两帧（两个 apply 共用一个 command buffer，
            //    需要两块 staging 同时存活）。
            let cmd = try XCTUnwrap(queue.makeCommandBuffer())
            for part in [Array(all.prefix(2)), Array(all.dropFirst(2))] {
                let payload = RawTileCodec.pack(part)
                let view = try XCTUnwrap(RawTileCodec.validate(payload,
                                                               expectedWidth: width,
                                                               expectedHeight: height),
                                         "well-formed payload rejected at \(width)x\(height)")
                XCTAssertTrue(uploader.apply(frame: view, to: tex, cmd: cmd))
            }
            try commitAndWait(cmd, texture: tex)
            try assertTexture(tex, matches: all)

            // 2) 完成回调已归还 staging：下一帧复用池里的 buffer，仍须
            //    逐像素正确（复写仍在飞的 staging 会在这里暴露）。
            let extra: [(tx: Int, ty: Int, bgra: [UInt8])] = [
                (tx: 1, ty: 1,
                 bgra: tilePixels(tx: 1, ty: 1, width: width, height: height, seed: 0x33)),
            ]
            let payload2 = RawTileCodec.pack(extra)
            let view2 = try XCTUnwrap(RawTileCodec.validate(payload2,
                                                            expectedWidth: width,
                                                            expectedHeight: height))
            let cmd2 = try XCTUnwrap(queue.makeCommandBuffer())
            XCTAssertTrue(uploader.apply(frame: view2, to: tex, cmd: cmd2))
            try commitAndWait(cmd2, texture: tex)
            try assertTexture(tex, matches: all + extra)
        }
    }

    /// T5(P1)：apply 的失败路径必须返回 false 且**不产生任何 blit**——
    /// Renderer.drawHybrid 拿这个返回值把失败帧及后续帧 requeue（那里无法
    /// 在单测里驱动：MVKView 红线），本用例钉住它的另一半契约：同 command
    /// buffer 里前序已应用的帧不受影响、失败帧一个字节都不落纹理。
    func testBlitUploaderFailureWritesNothingAndKeepsPriorFrames() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice(),
                                   "raw blit 路径需要真实的 Metal 设备")
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let uploader = RawTileBlitUploader(device: device, queue: queue)
        let width = 1920, height = 1080
        let tex = try makeBaseTexture(device, width: width, height: height)
        try zeroTexture(tex)
        let all = validTiles(width: width, height: height)
        let first = Array(all.prefix(2))
        let second = Array(all.dropFirst(2).prefix(2))

        func view(_ tiles: [(tx: Int, ty: Int, bgra: [UInt8])]) throws -> RawTileFrameView {
            try XCTUnwrap(RawTileCodec.validate(RawTileCodec.pack(tiles),
                                               expectedWidth: width, expectedHeight: height))
        }

        let cmd = try XCTUnwrap(queue.makeCommandBuffer())
        XCTAssertTrue(try uploader.apply(frame: view(first), to: tex, cmd: cmd))
        // staging 分配失败 → false，绝不静默吞掉。
        uploader.testForceStagingFailure = true
        XCTAssertFalse(try uploader.apply(frame: view(second), to: tex, cmd: cmd),
                      "staging 分配失败必须返回 false（调用方据此 requeue）")
        uploader.testForceStagingFailure = false
        try commitAndWait(cmd, texture: tex)
        // 只有第一帧落纹理：失败帧零写入、成功帧不受影响。
        try assertTexture(tex, matches: first)
    }

    // MARK: - LZ4 贴片 GPU blit（2026-12-18 审计 P1）

    private func tilePatch(x: Int, y: Int, width: Int, height: Int, seed: UInt8) -> TilePatch {
        var bgra = [UInt8](repeating: 0, count: width * height * TileFrameLayout.bytesPerPixel)
        for yy in 0..<height {
            for xx in 0..<width {
                let off = (yy * width + xx) * TileFrameLayout.bytesPerPixel
                bgra[off + 0] = UInt8((x + xx) & 0xFF) ^ seed
                bgra[off + 1] = UInt8((y + yy) & 0xFF) &+ seed
                bgra[off + 2] = UInt8((xx * 3 + yy * 7) & 0xFF) ^ (seed &+ 0x5A)
                bgra[off + 3] = 0xFF
            }
        }
        return TilePatch(rect: DirtyRect(x: x, y: y, width: width, height: height), bgra: bgra)
    }

    /// 期望画面：全 0，再按到达顺序把每个合法贴片写进对应矩形。
    private func expectedPixels(after patches: [TilePatch], width: Int, height: Int) -> [UInt8] {
        let rowBytes = width * TileFrameLayout.bytesPerPixel
        var out = [UInt8](repeating: 0, count: rowBytes * height)
        for p in patches {
            let r = p.rect
            guard r.x >= 0, r.y >= 0, r.right <= width, r.bottom <= height,
                  p.bgra.count == r.area * TileFrameLayout.bytesPerPixel else { continue }
            for yy in 0..<r.height {
                let src = yy * p.bytesPerRow
                let dst = (r.y + yy) * rowBytes + r.x * TileFrameLayout.bytesPerPixel
                out.replaceSubrange(dst..<(dst + p.bytesPerRow),
                                    with: p.bgra[src..<(src + p.bytesPerRow)])
            }
        }
        return out
    }

    /// staging 布局：任意宽度贴片的行跨度与块起点都按 256 字节对齐（blit 的
    /// sourceBytesPerRow / sourceOffset 约束），越界或长度不符的贴片沿用旧
    /// replace 路径语义被跳过，且不占 staging。
    func testTilePatchStagingPlanAlignsRowsAndSkipsInvalidPatches() {
        let narrow = tilePatch(x: 1, y: 1, width: 5, height: 3, seed: 0x10)   // 20B 行 → 256
        let wide = tilePatch(x: 13, y: 7, width: 65, height: 2, seed: 0x20)  // 260B 行 → 512
        let oob = tilePatch(x: 90, y: 90, width: 20, height: 20, seed: 0x30)
        let short = TilePatch(rect: DirtyRect(x: 0, y: 0, width: 10, height: 10),
                              bgra: [UInt8](repeating: 0, count: 39))
        let plan = TilePatchBlitUploader.plan(patches: [narrow, wide, oob, short],
                                              textureWidth: 100, textureHeight: 100)
        XCTAssertEqual(plan.placements.map(\.patchIndex), [0, 1])
        XCTAssertEqual(plan.placements[0].stagingOffset, 0)
        XCTAssertEqual(plan.placements[0].rowBytes, 256)
        XCTAssertEqual(plan.placements[0].imageBytes, 256 * 3)
        XCTAssertEqual(plan.placements[1].stagingOffset, 256 * 3,
                       "下一贴片的起点必须从对齐后的 imageBytes 之后开始")
        XCTAssertEqual(plan.placements[1].rowBytes, 512)
        XCTAssertEqual(plan.placements[1].imageBytes, 512 * 2)
        XCTAssertEqual(plan.totalBytes, 256 * 3 + 512 * 2)
        // 恰为 256 倍数的 64 像素整块行不额外膨胀。
        let aligned = tilePatch(x: 0, y: 0, width: 64, height: 1, seed: 1)
        let p2 = TilePatchBlitUploader.plan(patches: [aligned], textureWidth: 64, textureHeight: 1)
        XCTAssertEqual(p2.placements.first?.rowBytes, 256)
        XCTAssertEqual(p2.totalBytes, 256)
    }

    /// 真实 Metal 设备上的贴片 blit 往返：任意非对齐宽高矩形逐像素一致、
    /// 同 command buffer 内多批贴片按编码顺序后者覆盖前者、完成后 staging
    /// 复用仍正确，且矩形外像素保持不变。
    func testTilePatchBlitUploaderRoundTripsAndPoolsStaging() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice(),
                                   "tile patch blit 路径需要真实的 Metal 设备")
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let uploader = TilePatchBlitUploader(device: device)
        let width = 203, height = 121
        let tex = try makeBaseTexture(device, width: width, height: height)
        try zeroTexture(tex)

        let a = tilePatch(x: 1, y: 2, width: 5, height: 3, seed: 0x11)
        let b = tilePatch(x: 17, y: 9, width: 33, height: 17, seed: 0x22)
        let c = tilePatch(x: 20, y: 12, width: 80, height: 30, seed: 0x33)   // 与 b 重叠
        let d = tilePatch(x: 143, y: 41, width: 60, height: 79, seed: 0x44)  // 右缘内侧
        let e = tilePatch(x: 0, y: 100, width: 203, height: 21, seed: 0x55)  // 下缘贴边

        let cmd1 = try XCTUnwrap(queue.makeCommandBuffer())
        XCTAssertTrue(uploader.apply(patches: [a, b], to: tex, cmd: cmd1))
        // 第二批复用同一队列、同一纹理：两批各占一块 staging，blit 按编码
        // 顺序执行，c 必须覆盖它与 b 的重叠区。
        XCTAssertTrue(uploader.apply(patches: [c, d, e], to: tex, cmd: cmd1))
        try commitAndWait(cmd1, texture: tex)
        let afterFirst = try readBack(tex)
        XCTAssertEqual(afterFirst, expectedPixels(after: [a, b, c, d, e], width: width, height: height),
                       "贴片 blit 结果必须与逐像素期望一致")

        // 完成回调已归还 staging：下一批复用池里的 buffer，仍须逐像素正确。
        let f = tilePatch(x: 50, y: 50, width: 13, height: 7, seed: 0x66)
        let cmd2 = try XCTUnwrap(queue.makeCommandBuffer())
        XCTAssertTrue(uploader.apply(patches: [f], to: tex, cmd: cmd2))
        try commitAndWait(cmd2, texture: tex)
        let afterSecond = try readBack(tex)
        XCTAssertEqual(afterSecond, expectedPixels(after: [a, b, c, d, e, f], width: width, height: height))
    }

    /// staging 分配失败：apply 必须返回 false 且不产生任何写入（调用方据此
    /// 把整批贴片退回队头重试），同 command buffer 里此前已应用的贴片不受影响。
    func testTilePatchBlitUploaderFailureWritesNothing() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice(),
                                   "tile patch blit 路径需要真实的 Metal 设备")
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let uploader = TilePatchBlitUploader(device: device)
        let width = 128, height = 80
        let tex = try makeBaseTexture(device, width: width, height: height)
        try zeroTexture(tex)
        let first = tilePatch(x: 3, y: 4, width: 21, height: 9, seed: 0x21)
        let failed = tilePatch(x: 40, y: 20, width: 33, height: 17, seed: 0x77)

        let cmd = try XCTUnwrap(queue.makeCommandBuffer())
        XCTAssertTrue(uploader.apply(patches: [first], to: tex, cmd: cmd))
        uploader.testForceStagingFailure = true
        XCTAssertFalse(uploader.apply(patches: [failed], to: tex, cmd: cmd),
                       "staging 分配失败必须返回 false（调用方据此 requeue）")
        uploader.testForceStagingFailure = false
        try commitAndWait(cmd, texture: tex)
        XCTAssertEqual(try readBack(tex), expectedPixels(after: [first], width: width, height: height),
                       "失败批一个字节都不落纹理，已编码的成功批保留")
    }

    // MARK: - socketpair helpers（同 SessionPumpTests，避免依赖网络）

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

    /// 放大 socketpair 的单向缓冲（默认 8 KB 装不下一帧裸块的 82 KB 载荷）。
    private func enlargeSocketBuffer(fd: Int32, option: Int32) {
        var size: Int32 = 1 << 20
        setsockopt(fd, SOL_SOCKET, option, &size, socklen_t(MemoryLayout<Int32>.size))
    }
}
