import XCTest
@testable import BoltKVMCore

/// gpu-raw（T1）：`PacketType.rawTileFrame` 的定长 64×64 BGRA 线格式。
/// 钉住线常量与协商谓词、边缘块 clamp 几何、4 MiB 分片预算、pack/validate
/// 往返，以及全部 fail-closed 拒收路径（截断、尾随垃圾、tileSize≠64、
/// tileCount==0、越界坐标、超流/超分片块数）。纯逻辑，无 Metal、无采集。
final class RawTileCodecTests: XCTestCase {

    // MARK: 线常量与协商谓词

    func testWireConstantsAndNegotiation() {
        XCTAssertEqual(PacketType.rawTileFrame.rawValue, 20)
        XCTAssertEqual(VideoCodec.gpuRawTile.rawValue, 5)
        XCTAssertEqual(VideoCodec.hevc.rawValue, 1)
        XCTAssertEqual(VideoCodec.prores422.rawValue, 2)
        XCTAssertEqual(VideoCodec.hybrid444.rawValue, 3)
        XCTAssertEqual(VideoCodec.hybridProRes.rawValue, 4)
        // gpuRawTile 是独立谓词：不触发旧 CPU 脏块状态机（usesTiles），
        // 回退路复用硬件 ProRes 422（videoSubCodecIsProRes）。
        XCTAssertTrue(VideoCodec.gpuRawTile.usesGpuRawTiles)
        XCTAssertFalse(VideoCodec.hybrid444.usesGpuRawTiles)
        XCTAssertFalse(VideoCodec.hybridProRes.usesGpuRawTiles)
        XCTAssertFalse(VideoCodec.gpuRawTile.usesTiles)
        XCTAssertTrue(VideoCodec.gpuRawTile.videoSubCodecIsProRes)
        XCTAssertFalse(VideoCodec.gpuRawTile.videoSubCodecIsHEVC)
        // format/frame/tileFrame/rawTileFrame 必须同流同序。
        XCTAssertEqual(StreamClass.streamClass(for: .rawTileFrame), .video)
        XCTAssertEqual(StreamClass.streamClass(for: .rawTileFrame),
                       StreamClass.streamClass(for: .frame))
        XCTAssertEqual(StreamClass.streamClass(for: .rawTileFrame),
                       StreamClass.streamClass(for: .tileFrame))
        // 头部往返保住 type 20。
        let p = packet(type: .rawTileFrame, flags: 0, ptsMicros: 4242, payload: Data([1, 2, 3]))
        guard let h = PacketHeader.decode(p.prefix(HEADER_SIZE)) else { return XCTFail("header decode") }
        XCTAssertEqual(h.type, .rawTileFrame)
        XCTAssertEqual(h.payloadLength, 3)
        XCTAssertEqual(h.ptsMicros, 4242)
        // format 协商往返。
        let f = StreamFormat(width: 3840, height: 2160, codec: .gpuRawTile, parameterSets: [])
        guard let d = StreamFormat.decode(f.encode()) else { return XCTFail("gpuRawTile format decode") }
        XCTAssertEqual(d.codec, .gpuRawTile)
        XCTAssertEqual(d.width, 3840)
        XCTAssertEqual(d.height, 2160)
    }

    // MARK: 分片预算与网格几何

    func testChunkBudgetArithmetic() {
        XCTAssertEqual(RawTileLayout.tileSize, 64)
        XCTAssertEqual(RawTileLayout.tileRowBytes, 256)
        XCTAssertEqual(RawTileLayout.tileByteCount, 16_384)
        XCTAssertEqual(RawTileLayout.maxChunkBytes, 4_194_304)
        XCTAssertEqual(RawTileLayout.maxTilesPerChunk, 255)
        // 4 + 255×(4+16384) = 4,178,944 ≤ 4 MiB；256 块超 1,028 字节。
        XCTAssertEqual(RawTileLayout.payloadLength(tileCount: 255), 4_178_944)
        XCTAssertLessThanOrEqual(RawTileLayout.payloadLength(tileCount: 255),
                                 RawTileLayout.maxChunkBytes)
        XCTAssertEqual(RawTileLayout.payloadLength(tileCount: 256),
                       RawTileLayout.maxChunkBytes + 1_028)
        XCTAssertGreaterThan(RawTileLayout.payloadLength(tileCount: 256),
                             RawTileLayout.maxChunkBytes)
    }

    func testTileGridAndEdgeClamp() {
        XCTAssertEqual(RawTileLayout.tilesAcross(3840), 60)
        XCTAssertEqual(RawTileLayout.tilesAcross(2160), 34)
        XCTAssertEqual(RawTileLayout.maxTiles(forWidth: 3840, height: 2160), 2_040)
        // 1728×1117：27 列 × 18 行（最底行只有 29 像素高）。
        XCTAssertEqual(RawTileLayout.tilesAcross(1728), 27)
        XCTAssertEqual(RawTileLayout.tilesAcross(1117), 18)
        XCTAssertEqual(RawTileLayout.maxTiles(forWidth: 1728, height: 1117), 486)

        // 3840×2160 最底行块高 48（2160 = 33×64 + 48）。
        let bottomEdge = RawTileCodec.clampedTileSize(tx: 0, ty: 33, width: 3840, height: 2160)
        XCTAssertEqual(bottomEdge.width, 64)
        XCTAssertEqual(bottomEdge.height, 48)
        let bottomRight = RawTileCodec.clampedTileSize(tx: 59, ty: 33, width: 3840, height: 2160)
        XCTAssertEqual(bottomRight.width, 64)
        XCTAssertEqual(bottomRight.height, 48)

        // 1728×1117：右列整宽（1728 = 27×64），最底行块高 29。
        let oddRight = RawTileCodec.clampedTileSize(tx: 26, ty: 17, width: 1728, height: 1117)
        XCTAssertEqual(oddRight.width, 64)
        XCTAssertEqual(oddRight.height, 29)
        let middle = RawTileCodec.clampedTileSize(tx: 1, ty: 1, width: 1728, height: 1117)
        XCTAssertEqual(middle.width, 64)
        XCTAssertEqual(middle.height, 64)

        // tileSize 形参可注入（shader 侧同源计算用）。
        let scaled = RawTileCodec.clampedTileSize(tx: 0, ty: 0, width: 100, height: 70, tileSize: 64)
        XCTAssertEqual(scaled.width, 64)
        XCTAssertEqual(scaled.height, 64)
        let scaledClip = RawTileCodec.clampedTileSize(tx: 1, ty: 0, width: 100, height: 70, tileSize: 64)
        XCTAssertEqual(scaledClip.width, 36)
    }

    // MARK: pack / validate 往返

    private func distinctTile(_ seed: UInt8) -> [UInt8] {
        var b = [UInt8](repeating: 0, count: RawTileLayout.tileByteCount)
        for i in 0..<b.count { b[i] = seed &+ UInt8((i / 257) & 0xFF) }
        return b
    }

    func testPackValidateRoundTrip() {
        let tiles = [
            (tx: 0, ty: 0, bgra: distinctTile(0x11)),
            (tx: 30, ty: 16, bgra: distinctTile(0x77)),
            (tx: 59, ty: 33, bgra: distinctTile(0xEE)),
        ]
        let payload = RawTileCodec.pack(tiles)
        XCTAssertEqual(payload.count, RawTileLayout.payloadLength(tileCount: 3))
        // 线格式头部：tileSize=64、tileCount=3（大端）。
        XCTAssertEqual(payload[payload.startIndex], 0)
        XCTAssertEqual(payload[payload.startIndex + 1], 64)
        XCTAssertEqual(payload[payload.startIndex + 2], 0)
        XCTAssertEqual(payload[payload.startIndex + 3], 3)

        guard let view = RawTileCodec.validate(payload, expectedWidth: 3840, expectedHeight: 2160) else {
            return XCTFail("well-formed payload rejected")
        }
        XCTAssertEqual(view.tileCount, 3)
        XCTAssertEqual(view.coords, [RawTileCoord(tx: 0, ty: 0),
                                     RawTileCoord(tx: 30, ty: 16),
                                     RawTileCoord(tx: 59, ty: 33)])
        for (i, t) in tiles.enumerated() {
            let got = view.tilePixelSubdata(i)
            XCTAssertEqual(got.count, RawTileLayout.tileByteCount)
            XCTAssertEqual(got, Data(t.bgra), "tile \(i) pixels must round-trip byte for byte")
            var zeroCopyOK = false
            view.withTilePixels(i) { raw in
                zeroCopyOK = raw.count == RawTileLayout.tileByteCount && raw[0] == t.bgra[0]
            }
            XCTAssertTrue(zeroCopyOK, "zero-copy pixel access failed for tile \(i)")
        }
        // 边缘块的 clamp 结果与载荷内 64×64 定长数据并存：像素区恒 16384。
        let edge = RawTileCodec.clampedTileSize(tx: 59, ty: 33, width: 3840, height: 2160)
        XCTAssertEqual(edge.height, 48)
    }

    func testValidateAcceptsNonZeroStartIndexSlice() {
        let tiles = [(tx: 2, ty: 3, bgra: distinctTile(0x42)), (tx: 8, ty: 9, bgra: distinctTile(0x99))]
        var container = Data([0xDE, 0xAD, 0xBE, 0xEF, 0x01, 0x02, 0x03])
        container.append(RawTileCodec.pack(tiles))
        let slice = container.dropFirst(7)   // startIndex == 7
        guard let view = RawTileCodec.validate(slice, expectedWidth: 3840, expectedHeight: 2160) else {
            return XCTFail("sliced payload rejected")
        }
        XCTAssertEqual(view.coords.first, RawTileCoord(tx: 2, ty: 3))
        XCTAssertEqual(view.tilePixelSubdata(0), Data(tiles[0].bgra))
        XCTAssertEqual(view.tilePixelSubdata(1), Data(tiles[1].bgra))
    }

    func testValidateAcceptsFullChunk() {
        // 255 块（4,178,944 字节）是分片上限内的最大载荷。
        let tile = distinctTile(0x33)
        let many = (0..<RawTileLayout.maxTilesPerChunk).map { i in
            (tx: i % 60, ty: i / 60, bgra: tile)
        }
        let payload = RawTileCodec.pack(many)
        XCTAssertEqual(payload.count, 4_178_944)
        XCTAssertNotNil(RawTileCodec.validate(payload, expectedWidth: 3840, expectedHeight: 2160))
    }

    // MARK: fail-closed 拒收

    func testValidateRejectsTruncationAtEveryBoundary() {
        let tiles = [(tx: 0, ty: 0, bgra: distinctTile(0x0A)), (tx: 1, ty: 1, bgra: distinctTile(0x0B))]
        let payload = RawTileCodec.pack(tiles)
        // 头、坐标、每块像素区的每一侧边界各截一刀。
        for drop in [1, 4, 5, 8, 9, 16393, 16388 + 1, payload.count - 1] where drop < payload.count {
            let cut = payload.dropLast(drop)
            XCTAssertNil(RawTileCodec.validate(Data(cut), expectedWidth: 3840, expectedHeight: 2160),
                         "truncation by \(drop) bytes must be rejected")
        }
        XCTAssertNil(RawTileCodec.validate(Data(), expectedWidth: 3840, expectedHeight: 2160))
        XCTAssertNil(RawTileCodec.validate(Data([0, 64, 0]), expectedWidth: 3840, expectedHeight: 2160))
    }

    func testValidateRejectsTrailingGarbage() {
        let payload = RawTileCodec.pack([(tx: 0, ty: 0, bgra: distinctTile(0x0C))])
        var trailing = payload
        trailing.append(contentsOf: [0x00, 0x00, 0x00])
        XCTAssertNil(RawTileCodec.validate(trailing, expectedWidth: 3840, expectedHeight: 2160))
    }

    func testValidateRejectsWrongTileSize() {
        let payload = RawTileCodec.pack([(tx: 0, ty: 0, bgra: distinctTile(0x0D))])
        for wrong in [UInt16(32), 63, 65, 128] {
            var p = payload
            p[p.startIndex] = UInt8(wrong >> 8)
            p[p.startIndex + 1] = UInt8(wrong & 0xFF)
            XCTAssertNil(RawTileCodec.validate(p, expectedWidth: 3840, expectedHeight: 2160),
                         "tileSize \(wrong) must be rejected")
        }
    }

    func testValidateRejectsZeroTileCount() {
        XCTAssertNil(RawTileCodec.validate(Data([0, 64, 0, 0]), expectedWidth: 3840, expectedHeight: 2160))
    }

    func testValidateRejectsOutOfBoundsCoordinates() {
        let payload = RawTileCodec.pack([(tx: 0, ty: 0, bgra: distinctTile(0x0E))])
        // 3840/64 = 60 列，索引 0..<60；2160/64 = 34 行，索引 0..<34。
        for (tx, ty) in [(60, 0), (0, 34), (60, 34), (65_535, 65_535)] {
            var p = payload
            p[p.startIndex + RawTileLayout.headerBytes] = UInt8(tx >> 8)
            p[p.startIndex + RawTileLayout.headerBytes + 1] = UInt8(tx & 0xFF)
            p[p.startIndex + RawTileLayout.headerBytes + 2] = UInt8(ty >> 8)
            p[p.startIndex + RawTileLayout.headerBytes + 3] = UInt8(ty & 0xFF)
            XCTAssertNil(RawTileCodec.validate(p, expectedWidth: 3840, expectedHeight: 2160),
                         "coord (\(tx),\(ty)) must be rejected")
        }
        // 小流尺寸下同样拒收：1728×1117 只有 27×18 格点。
        let smallStream = RawTileCodec.pack([(tx: 27, ty: 0, bgra: distinctTile(0x0F))])
        XCTAssertNil(RawTileCodec.validate(smallStream, expectedWidth: 1728, expectedHeight: 1117))
    }

    func testValidateRejectsCountsBeyondStreamAndChunkCaps() {
        let tile = distinctTile(0x20)
        // 256 块 > maxTilesPerChunk（即便 3840×2160 有 2040 个格点）。
        let overChunk = RawTileCodec.pack((0..<256).map { (tx: $0 % 60, ty: $0 / 60, bgra: tile) })
        XCTAssertNil(RawTileCodec.validate(overChunk, expectedWidth: 3840, expectedHeight: 2160))
        // 5 块 > 128×128 流的 2×2 格点。
        let overStream = RawTileCodec.pack((0..<5).map { (tx: $0 % 2, ty: $0 / 2, bgra: tile) })
        XCTAssertNil(RawTileCodec.validate(overStream, expectedWidth: 128, expectedHeight: 128))
        // 流尺寸本身非法也拒收。
        XCTAssertNil(RawTileCodec.validate(RawTileCodec.pack([(tx: 0, ty: 0, bgra: tile)]),
                                           expectedWidth: 0, expectedHeight: 2160))
    }
}
