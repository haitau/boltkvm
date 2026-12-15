import Foundation

// MARK: - GPU raw-tile codec（gpu-raw）
//
// `PacketType.rawTileFrame` 的定长线格式（全大端，无压缩）：
//
//   tileSize(UInt16, 固定 64) + tileCount(UInt16)
//   + tileCount × { tx(UInt16), ty(UInt16) }
//   + tileCount × 16384 字节 BGRA 像素区
//     （每块固定 64×64×4，行宽 256 字节，紧排、首行在前）
//
// 定长块是刻意的：GPU 侧（GpuDirtyTileDiffer）按每块 16388 字节直写环形
// MTLBuffer，任意块可零拷贝寻址（偏移 = 4 + tileCount*4 + slot*16384），
// 不需要逐块长度表；分片上限（255 块 / 4 MiB）与 rawTileFrame 单个载荷的
// 字节预算一一对应（4 + 255×(4+16384) = 4,178,944 ≤ 4 MiB；256 块会因头与
// 坐标开销超 1,028 字节）。越界像素（流边缘的非完整块）由发送端填 0，
// 接收端按 `clampedTileSize` 只把有效区域 blit 进 baseTexture。

/// 线格式常量与几何计算（纯函数，单测钉住）。
enum RawTileLayout {
    static let tileSize = 64
    static let bytesPerPixel = 4
    /// 单块行宽：64 像素 × 4 字节（BGRA8）。
    static let tileRowBytes = tileSize * bytesPerPixel                      // 256
    /// 单块像素字节数：64×64×4。
    static let tileByteCount = tileSize * tileSize * bytesPerPixel          // 16384
    /// 载荷头：tileSize(2) + tileCount(2)。
    static let headerBytes = 4
    /// 每块坐标：tx(2) + ty(2)。
    static let coordBytes = 4

    /// 单个 rawTileFrame 载荷的字节预算（4 MiB）。
    static let maxChunkBytes = 4 << 20                                      // 4,194,304
    /// 预算内最大块数：4 + 255×(4+16384) = 4,178,944 ≤ 4 MiB。
    static let maxTilesPerChunk = 255

    static func tilesAcross(_ pixels: Int) -> Int {
        max(0, (pixels + tileSize - 1) / tileSize)
    }

    /// 流尺寸能覆盖的最大块数（格点总数）。
    static func maxTiles(forWidth width: Int, height: Int) -> Int {
        tilesAcross(width) * tilesAcross(height)
    }

    /// 给定块数的完整载荷长度（头 + 坐标 + 像素）。
    static func payloadLength(tileCount: Int) -> Int {
        headerBytes + tileCount * (coordBytes + tileByteCount)
    }
}

/// 一个已解码的 64×64 块坐标（格点空间）。
struct RawTileCoord: Hashable {
    let tx: Int
    let ty: Int
}

/// 校验通过的零拷贝载荷视图：只持有原始 `Data` 引用与切片边界，解析期不
/// 复制像素字节（`Data` 的写时复制让 `Data(payload)` 重定基是 O(1) 的引用
/// 共享）。像素访问走 `withTilePixels` / `tilePixelSubdata`。
struct RawTileFrameView {
    /// 像素区起点在载荷内的字节偏移（0 基）。
    let pixelsOffset: Int
    /// 块坐标（按线序）。
    let coords: [RawTileCoord]
    /// 整个原始载荷；像素字节随引用共享，绝不复制。
    let payload: Data

    var tileCount: Int { coords.count }

    /// 第 i 块像素区的 0 基字节区间（恒为 16384 字节，含边缘块的 0 填充）。
    func tilePixelRange(_ i: Int) -> Range<Int> {
        let start = pixelsOffset + i * RawTileLayout.tileByteCount
        return start..<(start + RawTileLayout.tileByteCount)
    }

    /// 零拷贝读取第 i 块像素：字节在 `body` 返回前有效（载荷未被释放/改写）。
    func withTilePixels<T>(_ i: Int, _ body: (UnsafeRawBufferPointer) throws -> T) rethrows -> T {
        let r = tilePixelRange(i)
        return try payload.withUnsafeBytes { raw in
            try body(UnsafeRawBufferPointer(rebasing: raw[r]))
        }
    }

    /// 便捷拷贝：拿到一份独立于载荷生命周期的 16384 字节 BGRA。
    func tilePixelSubdata(_ i: Int) -> Data {
        payload.subdata(in: tilePixelRange(i))
    }
}

enum RawTileCodec {
    /// 边缘块的实际有效宽高：右/下边缘不足 64 的部分裁掉。如 3840×2160 的
    /// 最底行块高 48、1728×1117 的最底行块高 29。纯函数，双端共用（服务端
    /// 打包、客户端 blit 都以它为准，保证绝不越界写 baseTexture）。
    static func clampedTileSize(tx: Int, ty: Int, width: Int, height: Int,
                                tileSize: Int = RawTileLayout.tileSize) -> (width: Int, height: Int) {
        let w = max(0, min(tileSize, width - tx * tileSize))
        let h = max(0, min(tileSize, height - ty * tileSize))
        return (w, h)
    }

    /// fail-closed 校验：`tileSize == 64`、`tileCount > 0` 且不超过
    /// min(maxTilesPerChunk, 流格点数)、每个 (tx, ty) 落在
    /// 0..<ceil(w/64) × 0..<ceil(h/64) 内、载荷长度与布局严丝合缝。
    /// 截断、尾随垃圾、字段不一致一律整个拒收（返回 nil，绝不部分应用）。
    static func validate(_ payload: Data, expectedWidth: Int, expectedHeight: Int) -> RawTileFrameView? {
        guard expectedWidth > 0, expectedHeight > 0 else { return nil }
        guard payload.count >= RawTileLayout.headerBytes else { return nil }
        // 重定基：payload 可能是非 0 起点的切片；readUInt16BE 按绝对索引读，
        // 新建 Data 保证 startIndex == 0（字节引用共享，无拷贝）。
        let d = Data(payload)
        let tileSize = Int(d.readUInt16BE(0))
        let tileCount = Int(d.readUInt16BE(2))
        guard tileSize == RawTileLayout.tileSize else { return nil }
        guard tileCount > 0 else { return nil }
        let maxForStream = RawTileLayout.maxTiles(forWidth: expectedWidth, height: expectedHeight)
        guard tileCount <= min(RawTileLayout.maxTilesPerChunk, maxForStream) else { return nil }
        guard d.count == RawTileLayout.payloadLength(tileCount: tileCount) else { return nil }
        let txMax = RawTileLayout.tilesAcross(expectedWidth)
        let tyMax = RawTileLayout.tilesAcross(expectedHeight)
        var coords: [RawTileCoord] = []
        coords.reserveCapacity(tileCount)
        for i in 0..<tileCount {
            let off = RawTileLayout.headerBytes + i * RawTileLayout.coordBytes
            let tx = Int(d.readUInt16BE(off))
            let ty = Int(d.readUInt16BE(off + 2))
            guard tx < txMax, ty < tyMax else { return nil }
            coords.append(RawTileCoord(tx: tx, ty: ty))
        }
        return RawTileFrameView(pixelsOffset: RawTileLayout.headerBytes + tileCount * RawTileLayout.coordBytes,
                                coords: coords, payload: d)
    }

    /// 打包辅助（测试与单端工具用）：按线格式拼一个载荷。生产 GPU 路在
    /// GpuDirtyTileDiffer 的环形 MTLBuffer 里直接写同一布局，不经此函数。
    /// 每块必须给满 16384 字节（边缘块的越界区由调用者自行填 0）。
    static func pack(_ tiles: [(tx: Int, ty: Int, bgra: [UInt8])]) -> Data {
        var d = Data(capacity: RawTileLayout.payloadLength(tileCount: tiles.count))
        d.appendUInt16BE(UInt16(RawTileLayout.tileSize))
        d.appendUInt16BE(UInt16(clamping: tiles.count))
        for t in tiles {
            d.appendUInt16BE(UInt16(clamping: t.tx))
            d.appendUInt16BE(UInt16(clamping: t.ty))
        }
        for t in tiles {
            precondition(t.bgra.count == RawTileLayout.tileByteCount,
                         "raw tile (\(t.tx),\(t.ty)) must carry \(RawTileLayout.tileByteCount) bytes")
            d.append(contentsOf: t.bgra)
        }
        return d
    }
}
