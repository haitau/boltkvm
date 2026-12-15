import XCTest
@testable import BoltKVMCore

/// gpu-raw（T2）：`GpuDirtyTileDiffer` 的纯逻辑几何 + 真实 Metal 设备用例。
///
/// 红线：测试不创建 MTKView/NSWindow（2026-12-07 panic 教训），只用离屏
/// IOSurface CVPixelBuffer 与 Metal compute。像素往返一律逐字节比对（含边缘
/// 块越界区必须为 0）；不做放宽断言，Metal 不可用即失败（本机为 Apple Silicon）。
final class GpuDirtyTileDifferTests: XCTestCase {

    // MARK: - 纯逻辑：预算解析 / maxRawTiles / chunk 几何

    func testPctParsingAndClamp() {
        let key = GpuRawBudget.envKey
        // 缺失/空/非数字 → 默认 35。
        XCTAssertEqual(GpuRawBudget.pct(fromEnvironment: [:]), 35)
        XCTAssertEqual(GpuRawBudget.pct(fromEnvironment: [key: ""]), 35)
        XCTAssertEqual(GpuRawBudget.pct(fromEnvironment: [key: "abc"]), 35)
        XCTAssertEqual(GpuRawBudget.pct(fromEnvironment: [key: "3.5"]), 35)
        // clamp 到 1...100。
        XCTAssertEqual(GpuRawBudget.pct(fromEnvironment: [key: "0"]), 1)
        XCTAssertEqual(GpuRawBudget.pct(fromEnvironment: [key: "-5"]), 1)
        XCTAssertEqual(GpuRawBudget.pct(fromEnvironment: [key: "300"]), 100)
        XCTAssertEqual(GpuRawBudget.pct(fromEnvironment: [key: "1"]), 1)
        XCTAssertEqual(GpuRawBudget.pct(fromEnvironment: [key: "100"]), 100)
        // 合法值（含前后空白）。
        XCTAssertEqual(GpuRawBudget.pct(fromEnvironment: [key: "50"]), 50)
        XCTAssertEqual(GpuRawBudget.pct(fromEnvironment: [key: " 42 "]), 42)
        XCTAssertEqual(GpuRawBudget.clampPct(0), 1)
        XCTAssertEqual(GpuRawBudget.clampPct(101), 100)
    }

    func testMaxRawTilesBudget() {
        // 4K：60×34 = 2040 格点；35% → 714（任务书口径）。
        XCTAssertEqual(RawTileLayout.maxTiles(forWidth: 3840, height: 2160), 2040)
        XCTAssertEqual(GpuRawBudget.maxRawTiles(width: 3840, height: 2160, pct: 35), 714)
        XCTAssertEqual(GpuRawBudget.maxRawTiles(width: 3840, height: 2160, pct: 1), 20)
        XCTAssertEqual(GpuRawBudget.maxRawTiles(width: 3840, height: 2160, pct: 10), 204)
        XCTAssertEqual(GpuRawBudget.maxRawTiles(width: 3840, height: 2160, pct: 100), 2040)
        // 1728×1117：27×18 = 486；35% → 170。
        XCTAssertEqual(RawTileLayout.maxTiles(forWidth: 1728, height: 1117), 486)
        XCTAssertEqual(GpuRawBudget.maxRawTiles(width: 1728, height: 1117, pct: 35), 170)
        // 极小流至少 1 块。
        XCTAssertEqual(GpuRawBudget.maxRawTiles(width: 64, height: 64, pct: 1), 1)
        XCTAssertEqual(GpuRawBudget.maxRawTiles(width: 1, height: 1, pct: 1), 1)
        // pct 越界先 clamp。
        XCTAssertEqual(GpuRawBudget.maxRawTiles(width: 3840, height: 2160, pct: 0), 20)
        XCTAssertEqual(GpuRawBudget.maxRawTiles(width: 3840, height: 2160, pct: 999), 2040)
    }

    func testChunkSegmentGeometry() {
        XCTAssertEqual(GpuRawRingLayout.slotCount, 4)
        XCTAssertEqual(GpuRawRingLayout.counterBytes, 16)
        // 段容量 = 线格式满块载荷 = 4 + 255×(4+16384) = 4,178,944。
        XCTAssertEqual(GpuRawRingLayout.chunkStrideBytes, 4_178_944)
        XCTAssertEqual(RawTileLayout.payloadLength(tileCount: 255), 4_178_944)
        XCTAssertLessThanOrEqual(GpuRawRingLayout.chunkStrideBytes, RawTileLayout.maxChunkBytes)
        // 16 字节对齐（Data(bytesNoCopy:) 的前置条件）。
        XCTAssertEqual(GpuRawRingLayout.chunkStrideBytes % 16, 0)
        // 覆盖 maxTiles 所需段数。
        XCTAssertEqual(GpuRawRingLayout.chunkCount(forMaxTiles: 1), 1)
        XCTAssertEqual(GpuRawRingLayout.chunkCount(forMaxTiles: 20), 1)
        XCTAssertEqual(GpuRawRingLayout.chunkCount(forMaxTiles: 255), 1)
        XCTAssertEqual(GpuRawRingLayout.chunkCount(forMaxTiles: 256), 2)
        XCTAssertEqual(GpuRawRingLayout.chunkCount(forMaxTiles: 510), 2)
        XCTAssertEqual(GpuRawRingLayout.chunkCount(forMaxTiles: 714), 3)
        XCTAssertEqual(GpuRawRingLayout.chunkCount(forMaxTiles: 2040), 8)
        XCTAssertEqual(GpuRawRingLayout.slotBytes(forMaxTiles: 714),
                       3 * GpuRawRingLayout.chunkStrideBytes)
        // 容量永远 ≥ maxTiles。
        for maxTiles in [1, 20, 170, 255, 256, 510, 714, 2040] {
            XCTAssertGreaterThanOrEqual(GpuRawRingLayout.chunkCount(forMaxTiles: maxTiles) * 255, maxTiles)
        }
    }

    // MARK: - 真实 Metal：小流（双轴边缘块）

    func testNoChangeAndEdgeTilesPixelExact() throws {
        let width = 540     // 8×64=512 后剩 28 列 → 右边缘块有效宽 28
        let height = 300    // 4×64=256 后剩 44 行 → 下边缘块有效高 44
        let differ = try XCTUnwrap(GpuDirtyTileDiffer(width: width, height: height, maxDirtyPct: 50))
        let base = try XCTUnwrap(GpuRawTileTestSupport.makeBGRAByteBuffer(width: width, height: height))
        let frame = try XCTUnwrap(GpuRawTileTestSupport.makeBGRAByteBuffer(width: width, height: height))
        GpuRawTileTestSupport.fillPattern(base, seed: 7)
        XCTAssertTrue(differ.seedBaseline(pixelBuffer: base))

        // 全同帧。
        guard case .noChange = differ.diff(pixelBuffer: base) else {
            return XCTFail("identical frame must be .noChange")
        }

        // 显式覆盖 4 个角（右上/左下/右下都是非完整块）+ 2 个内部块。
        let coords = [RawTileCoord(tx: 8, ty: 0), RawTileCoord(tx: 0, ty: 4),
                      RawTileCoord(tx: 8, ty: 4), RawTileCoord(tx: 3, ty: 2)]
        GpuRawTileTestSupport.copyPixels(from: base, to: frame)
        GpuRawTileTestSupport.dirtyTiles(frame, tiles: coords, seed: 8)
        guard case .tiles(let lease, let count, let w, let h) = differ.diff(pixelBuffer: frame) else {
            return XCTFail("dirty frame must be .tiles")
        }
        XCTAssertEqual(count, coords.count)
        XCTAssertEqual(w, width)
        XCTAssertEqual(h, height)
        let payloads = lease.makeChunkPayloads()
        XCTAssertEqual(payloads.count, 1)
        XCTAssertEqual(payloads[0].count, RawTileLayout.payloadLength(tileCount: coords.count))
        XCTAssertNil(GpuRawTileTestSupport.verifyPayloads(payloads, expectedCoords: Set(coords),
                                                          source: frame, width: width, height: height))
    }

    // MARK: - 真实 Metal：4K 与 1728×1117

    func test4KDirtyRoundtripPixelExact() throws {
        let width = 3840
        let height = 2160
        let differ = try XCTUnwrap(GpuDirtyTileDiffer(width: width, height: height, maxDirtyPct: 35))
        XCTAssertEqual(differ.maxRawTiles, 714)
        let base = try XCTUnwrap(GpuRawTileTestSupport.makeBGRAByteBuffer(width: width, height: height))
        let frame = try XCTUnwrap(GpuRawTileTestSupport.makeBGRAByteBuffer(width: width, height: height))
        GpuRawTileTestSupport.fillPattern(base, seed: 0x4B_0001)
        XCTAssertTrue(differ.seedBaseline(pixelBuffer: base))

        // 1% 档：20 块（随机含底边 ty=33 的非完整块）。
        let coords = GpuRawTileTestSupport.selectTiles(width: width, height: height, count: 20, seed: 11)
        GpuRawTileTestSupport.copyPixels(from: base, to: frame)
        GpuRawTileTestSupport.dirtyTiles(frame, tiles: coords, seed: 12)
        guard case .tiles(let lease, let count, _, _) = differ.diff(pixelBuffer: frame) else {
            return XCTFail("4K 1% dirty must be .tiles")
        }
        XCTAssertEqual(count, 20)
        let payloads = lease.makeChunkPayloads()
        XCTAssertEqual(payloads.count, 1)
        XCTAssertLessThanOrEqual(payloads[0].count, RawTileLayout.maxChunkBytes)
        XCTAssertNil(GpuRawTileTestSupport.verifyPayloads(payloads, expectedCoords: Set(coords),
                                                          source: frame, width: width, height: height))
    }

    func testEdgeSize1728x1117BottomRowPixelExact() throws {
        let width = 1728   // 27×64，右边缘恰整
        let height = 1117  // 17×64=1088 后剩 29 行 → 底边缘块有效高 29
        let differ = try XCTUnwrap(GpuDirtyTileDiffer(width: width, height: height, maxDirtyPct: 35))
        XCTAssertEqual(differ.maxRawTiles, 170)
        let base = try XCTUnwrap(GpuRawTileTestSupport.makeBGRAByteBuffer(width: width, height: height))
        let frame = try XCTUnwrap(GpuRawTileTestSupport.makeBGRAByteBuffer(width: width, height: height))
        GpuRawTileTestSupport.fillPattern(base, seed: 0xED_6E)
        XCTAssertTrue(differ.seedBaseline(pixelBuffer: base))

        // 170 块满预算，强制包含底边行（ty=17）与左右两端。
        var coords = GpuRawTileTestSupport.selectTiles(width: width, height: height, count: 170, seed: 13)
        coords[0] = RawTileCoord(tx: 0, ty: 17)
        coords[1] = RawTileCoord(tx: 26, ty: 17)
        coords[2] = RawTileCoord(tx: 26, ty: 0)
        GpuRawTileTestSupport.copyPixels(from: base, to: frame)
        GpuRawTileTestSupport.dirtyTiles(frame, tiles: coords, seed: 14)
        guard case .tiles(let lease, let count, _, _) = differ.diff(pixelBuffer: frame) else {
            return XCTFail("1728x1117 full budget must be .tiles")
        }
        XCTAssertEqual(count, 170)
        let payloads = lease.makeChunkPayloads()
        XCTAssertEqual(payloads.count, 1)
        XCTAssertNil(GpuRawTileTestSupport.verifyPayloads(payloads, expectedCoords: Set(coords),
                                                          source: frame, width: width, height: height))
    }

    // MARK: - 真实 Metal：overflow / ringBusy / 租约归还

    func testOverflowAndRingBusySemantics() throws {
        let width = 640      // 10×8 = 80 格点
        let height = 480
        let differ = try XCTUnwrap(GpuDirtyTileDiffer(width: width, height: height, maxDirtyPct: 10))
        XCTAssertEqual(differ.maxRawTiles, 8)
        let base = try XCTUnwrap(GpuRawTileTestSupport.makeBGRAByteBuffer(width: width, height: height))
        let frame = try XCTUnwrap(GpuRawTileTestSupport.makeBGRAByteBuffer(width: width, height: height))
        GpuRawTileTestSupport.fillPattern(base, seed: 21)
        XCTAssertTrue(differ.seedBaseline(pixelBuffer: base))

        // 9 块 > 预算 8 → overflow，dirtyCount 精确。
        let over = GpuRawTileTestSupport.selectTiles(width: width, height: height, count: 9, seed: 22)
        GpuRawTileTestSupport.copyPixels(from: base, to: frame)
        GpuRawTileTestSupport.dirtyTiles(frame, tiles: over, seed: 23)
        guard case .overflow(let dirtyCount) = differ.diff(pixelBuffer: frame) else {
            return XCTFail("9 dirty tiles with budget 8 must be .overflow")
        }
        XCTAssertEqual(dirtyCount, 9)

        // 3 块 → tiles；连续 4 次各占一槽（不释放），第 5 次非阻塞 ringBusy。
        let small = GpuRawTileTestSupport.selectTiles(width: width, height: height, count: 3, seed: 24)
        GpuRawTileTestSupport.copyPixels(from: base, to: frame)
        GpuRawTileTestSupport.dirtyTiles(frame, tiles: small, seed: 25)
        var held: [GpuRingLease] = []
        for _ in 0..<GpuRawRingLayout.slotCount {
            guard case .tiles(let lease, let count, _, _) = differ.diff(pixelBuffer: frame) else {
                return XCTFail("holding slot \(held.count) must yield .tiles")
            }
            XCTAssertEqual(count, 3)
            held.append(lease)
        }
        XCTAssertEqual(held.count, 4)
        let t0 = DispatchTime.now().uptimeNanoseconds
        guard case .ringBusy = differ.diff(pixelBuffer: frame) else {
            return XCTFail("5th diff with all slots leased must be .ringBusy")
        }
        let busyMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
        XCTAssertLessThan(busyMs, 10, "ringBusy must not block")

        // 全部释放后槽可复用。
        held.removeAll()
        guard case .tiles(let lease, let count, _, _) = differ.diff(pixelBuffer: frame) else {
            return XCTFail("diff must recover after leases released")
        }
        XCTAssertEqual(count, 3)
        XCTAssertEqual(lease.makeChunkPayloads().count, 1)
    }

    func testPayloadDataKeepsSlotAliveUntilReleased() throws {
        let width = 640
        let height = 480
        let differ = try XCTUnwrap(GpuDirtyTileDiffer(width: width, height: height, maxDirtyPct: 10))
        let base = try XCTUnwrap(GpuRawTileTestSupport.makeBGRAByteBuffer(width: width, height: height))
        let frame = try XCTUnwrap(GpuRawTileTestSupport.makeBGRAByteBuffer(width: width, height: height))
        GpuRawTileTestSupport.fillPattern(base, seed: 31)
        XCTAssertTrue(differ.seedBaseline(pixelBuffer: base))
        let small = GpuRawTileTestSupport.selectTiles(width: width, height: height, count: 2, seed: 32)
        GpuRawTileTestSupport.copyPixels(from: base, to: frame)
        GpuRawTileTestSupport.dirtyTiles(frame, tiles: small, seed: 33)

        // 只保留分片 Data（丢弃 lease）：分片存在期间槽不得被复用。
        var payloads: [[Data]] = []
        for _ in 0..<GpuRawRingLayout.slotCount {
            guard case .tiles(let lease, _, _, _) = differ.diff(pixelBuffer: frame) else {
                return XCTFail("must get .tiles while filling slots")
            }
            payloads.append(lease.makeChunkPayloads())
        }
        guard case .ringBusy = differ.diff(pixelBuffer: frame) else {
            return XCTFail("payload Data must keep slots leased after lease dropped")
        }
        // 分片字节仍可读且合法。
        for chunk in payloads {
            XCTAssertEqual(chunk.count, 1)
            XCTAssertNotNil(RawTileCodec.validate(chunk[0], expectedWidth: width, expectedHeight: height))
        }
        payloads.removeAll()
        guard case .tiles = differ.diff(pixelBuffer: frame) else {
            return XCTFail("slots must recycle after payloads released")
        }
    }

    // MARK: - 真实 Metal：commitBaseline 语义

    func testCommitBaselineSemantics() throws {
        let width = 540
        let height = 300
        let differ = try XCTUnwrap(GpuDirtyTileDiffer(width: width, height: height, maxDirtyPct: 50))
        let base = try XCTUnwrap(GpuRawTileTestSupport.makeBGRAByteBuffer(width: width, height: height))
        let frame = try XCTUnwrap(GpuRawTileTestSupport.makeBGRAByteBuffer(width: width, height: height))
        GpuRawTileTestSupport.fillPattern(base, seed: 41)
        XCTAssertTrue(differ.seedBaseline(pixelBuffer: base))

        let first = [RawTileCoord(tx: 1, ty: 1), RawTileCoord(tx: 2, ty: 2),
                     RawTileCoord(tx: 8, ty: 0), RawTileCoord(tx: 0, ty: 4)]
        GpuRawTileTestSupport.copyPixels(from: base, to: frame)
        GpuRawTileTestSupport.dirtyTiles(frame, tiles: first, seed: 42)

        // 不 commit：同内容下一帧仍检出同一批脏块。
        for round in 0..<2 {
            guard case .tiles(let lease, let count, _, _) = differ.diff(pixelBuffer: frame) else {
                return XCTFail("round \(round): dirty frame must stay .tiles before commit")
            }
            XCTAssertEqual(count, first.count)
            XCTAssertEqual(Set(lease.makeChunkPayloads().flatMap { payload in
                RawTileCodec.validate(payload, expectedWidth: width, expectedHeight: height)?.coords ?? []
            }), Set(first))
        }

        // commit 后 → noChange。
        differ.commitBaseline()
        guard case .noChange = differ.diff(pixelBuffer: frame) else {
            return XCTFail("after commitBaseline the same frame must be .noChange")
        }

        // commit 后只报新增改动（2 块）。
        let added = [RawTileCoord(tx: 3, ty: 1), RawTileCoord(tx: 7, ty: 3)]
        GpuRawTileTestSupport.dirtyTiles(frame, tiles: added, seed: 43)
        guard case .tiles(let lease, let count, _, _) = differ.diff(pixelBuffer: frame) else {
            return XCTFail("post-commit new changes must be .tiles")
        }
        XCTAssertEqual(count, added.count)
        XCTAssertNil(GpuRawTileTestSupport.verifyPayloads(lease.makeChunkPayloads(),
                                                          expectedCoords: Set(added),
                                                          source: frame, width: width, height: height))
    }

    // MARK: - 真实 Metal：多 chunk / 自定义分片 / 幂等

    func testMultiChunkAndCustomChunkSize() throws {
        let width = 1728        // 486 格点；pct 100 → 预算 486
        let height = 1117
        let differ = try XCTUnwrap(GpuDirtyTileDiffer(width: width, height: height, maxDirtyPct: 100))
        XCTAssertEqual(differ.maxRawTiles, 486)
        let base = try XCTUnwrap(GpuRawTileTestSupport.makeBGRAByteBuffer(width: width, height: height))
        let frame = try XCTUnwrap(GpuRawTileTestSupport.makeBGRAByteBuffer(width: width, height: height))
        GpuRawTileTestSupport.fillPattern(base, seed: 51)
        XCTAssertTrue(differ.seedBaseline(pixelBuffer: base))

        // 300 块 → 255 + 45 两段，第二段必须真实长度（压紧路径）。
        let coords = GpuRawTileTestSupport.selectTiles(width: width, height: height, count: 300, seed: 52)
        GpuRawTileTestSupport.copyPixels(from: base, to: frame)
        GpuRawTileTestSupport.dirtyTiles(frame, tiles: coords, seed: 53)
        guard case .tiles(let lease, let count, _, _) = differ.diff(pixelBuffer: frame) else {
            return XCTFail("300 dirty tiles must be .tiles")
        }
        XCTAssertEqual(count, 300)
        let payloads = lease.makeChunkPayloads()
        XCTAssertEqual(payloads.count, 2)
        XCTAssertEqual(payloads[0].count, RawTileLayout.payloadLength(tileCount: 255))
        XCTAssertEqual(payloads[1].count, RawTileLayout.payloadLength(tileCount: 45))
        XCTAssertNil(GpuRawTileTestSupport.verifyPayloads(payloads, expectedCoords: Set(coords),
                                                          source: frame, width: width, height: height))
        // 幂等：重复取载荷字节完全一致（压紧只做一次）。
        XCTAssertEqual(lease.makeChunkPayloads(), payloads)

        // 自定义分片 100：3 片，逐片合法且像素精确（拷贝路径）。
        let custom = lease.makeChunkPayloads(maxTilesPerChunk: 100)
        XCTAssertEqual(custom.count, 3)
        for (i, c) in custom.enumerated() {
            XCTAssertEqual(c.count, RawTileLayout.payloadLength(tileCount: 100), "custom chunk \(i)")
            XCTAssertLessThanOrEqual(c.count, RawTileLayout.maxChunkBytes)
        }
        XCTAssertNil(GpuRawTileTestSupport.verifyPayloads(custom, expectedCoords: Set(coords),
                                                          source: frame, width: width, height: height))
    }

    // MARK: - 真实 Metal：首帧自动 seed / 尺寸校验

    func testAutoSeedAndSizeMismatchFailClosed() throws {
        let width = 320
        let height = 200
        let differ = try XCTUnwrap(GpuDirtyTileDiffer(width: width, height: height, maxDirtyPct: 50))
        let base = try XCTUnwrap(GpuRawTileTestSupport.makeBGRAByteBuffer(width: width, height: height))
        let frame = try XCTUnwrap(GpuRawTileTestSupport.makeBGRAByteBuffer(width: width, height: height))
        GpuRawTileTestSupport.fillPattern(base, seed: 61)

        // 未显式 seed 的首帧自动成为基线 → noChange。
        guard case .noChange = differ.diff(pixelBuffer: base) else {
            return XCTFail("first diff without seed must auto-seed and report .noChange")
        }
        let coords = [RawTileCoord(tx: 0, ty: 0), RawTileCoord(tx: 4, ty: 2), RawTileCoord(tx: 0, ty: 3)]
        GpuRawTileTestSupport.copyPixels(from: base, to: frame)
        GpuRawTileTestSupport.dirtyTiles(frame, tiles: coords, seed: 62)
        guard case .tiles(let lease, let count, _, _) = differ.diff(pixelBuffer: frame) else {
            return XCTFail("second frame must diff against auto-seeded baseline")
        }
        XCTAssertEqual(count, coords.count)
        XCTAssertNil(GpuRawTileTestSupport.verifyPayloads(lease.makeChunkPayloads(),
                                                          expectedCoords: Set(coords),
                                                          source: frame, width: width, height: height))

        // 尺寸不符：seed 返回 false；diff fail-closed 到 overflow（回退 ProRes）。
        let wrong = try XCTUnwrap(GpuRawTileTestSupport.makeBGRAByteBuffer(width: 64, height: 64))
        GpuRawTileTestSupport.fillPattern(wrong, seed: 63)
        XCTAssertFalse(differ.seedBaseline(pixelBuffer: wrong))
        guard case .overflow(let n) = differ.diff(pixelBuffer: wrong) else {
            return XCTFail("size-mismatched diff must fail closed to .overflow")
        }
        XCTAssertEqual(n, 0)
    }
}
