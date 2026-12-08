import Foundation
import CoreVideo
import Compression

// MARK: - Dirty-rect codec (T9)
//
// Lossless 4:4:4 直连路径：拿帧的脏矩形（macOS 27 为 buffer 像素坐标、随
// sample attachments 下发，见 docs/reports/2026-12-07-m3-spikes.md），合并对齐
// 后对每块的 BGRA 行做 LZ4，以 `PacketType.tileFrame` 发出。编码器输入刻意
// 解耦为「一个 CVPixelBuffer + 一组矩形」，单测用程序化 buffer 驱动，不碰真实
// 采集/虚拟屏/显示模式切换（2026-12-07 panic 红线）。

/// 一块补丁区域（capture-buffer 像素空间，原点左上，与 ScreenCaptureKit 上报
/// 的一致——rect 自带 buffer 像素，无显示缩放）。
struct DirtyRect: Equatable, Hashable {
    var x: Int
    var y: Int
    var width: Int
    var height: Int

    static let empty = DirtyRect(x: 0, y: 0, width: 0, height: 0)
    var isEmpty: Bool { width <= 0 || height <= 0 }
    var area: Int { isEmpty ? 0 : width * height }
    var right: Int { x + width }
    var bottom: Int { y + height }

    /// 裁到 bounds 内；整体在外返回 nil。
    func clamped(to bounds: DirtyRect) -> DirtyRect? {
        let x0 = max(x, bounds.x), y0 = max(y, bounds.y)
        let x1 = min(right, bounds.right), y1 = min(bottom, bounds.bottom)
        guard x1 > x0, y1 > y0 else { return nil }
        return DirtyRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }

    /// 外扩到 8×8 网格（压缩器与客户端 replace(region:) 都喜欢 8 对齐的行；
    /// 只会多加未变像素，不丢像素），调用方需再 clamp 防出界。
    func aligned8() -> DirtyRect {
        let x0 = (x / 8) * 8, y0 = (y / 8) * 8
        return DirtyRect(x: x0, y: y0, width: ((right + 7) / 8) * 8 - x0, height: ((bottom + 7) / 8) * 8 - y0)
    }

    /// 重叠或共边合并；对角相接不合并（并集会拖进两块都没碰过的象限）。
    func mergeable(with o: DirtyRect) -> Bool {
        let xTouch = x <= o.right && o.x <= right, yTouch = y <= o.bottom && o.y <= bottom
        let xStrict = x < o.right && o.x < right, yStrict = y < o.bottom && o.y < bottom
        return xTouch && yTouch && (xStrict || yStrict)
    }

    func union(_ o: DirtyRect) -> DirtyRect {
        DirtyRect(x: min(x, o.x), y: min(y, o.y),
                  width: max(right, o.right) - min(x, o.x), height: max(bottom, o.bottom) - min(y, o.y))
    }
}

enum DirtyRectMerger {
    /// 越界防护：先裁进 bounds（整体在外/空块丢弃），幸存者外扩 8×8 后再裁
    /// 一次（贴边矩形不会长出 buffer）。
    static func normalize(_ rects: [DirtyRect], bounds: DirtyRect) -> [DirtyRect] {
        var out: [DirtyRect] = []
        out.reserveCapacity(rects.count)
        for r in rects {
            guard let c = r.clamped(to: bounds) else { continue }
            let a = c.aligned8().clamped(to: bounds) ?? c
            if !a.isEmpty { out.append(a) }
        }
        return out
    }

    /// 合并重叠/相邻矩形至不动点。输出按 (y, x) 排序——相同输入线序确定。
    static func merge(_ rects: [DirtyRect], bounds: DirtyRect) -> [DirtyRect] {
        var work = normalize(rects, bounds: bounds)
        var changed = true
        while changed {
            changed = false
            work.sort { ($0.y, $0.x) < ($1.y, $1.x) }
            for i in work.indices {
                var j = work.index(after: i)
                while j < work.endIndex {
                    if work[i].mergeable(with: work[j]) {
                        work[i] = work[i].union(work[j])
                        work.remove(at: j)
                        changed = true
                    } else {
                        j = work.index(after: j)
                    }
                }
            }
        }
        return work.sorted { ($0.y, $0.x) < ($1.y, $1.x) }
    }

    /// 合并后矩形覆盖 buffer 的占比——adaptive 模式状态机据它决策。
    static func dirtyFraction(_ rects: [DirtyRect], bounds: DirtyRect) -> Double {
        let total = bounds.area
        guard total > 0 else { return 0 }
        return Double(rects.reduce(0) { $0 + $1.area }) / Double(total)
    }

    /// 全帧刷新切横带（Lossless Refine 用）：带让编码 scratch 有界、调用方可
    /// 拆成多个 tileFrame。带与带相接，调用方必须跳过合并（mergeRects: false）。
    static func fullFrameBands(width: Int, height: Int, bandHeight: Int = 256) -> [DirtyRect] {
        guard width > 0, height > 0, bandHeight > 0 else { return [] }
        var bands: [DirtyRect] = []
        var y = 0
        while y < height {
            let h = min(bandHeight, height - y)
            bands.append(DirtyRect(x: 0, y: y, width: width, height: h))
            y += h
        }
        return bands
    }
}

// MARK: - LZ4（Compression framework）

/// LZ4 raw-block 薄封装。macOS 26/27 移除了 Compression.framework 的 bundle；
/// `import Compression` 自动链 libcompression（T8 探针实测口径）。
enum DirtyRectLZ4 {
    /// LZ4 最坏输出 ≈ srcSize + srcSize/255 + 16；1/4 余量 + 256 覆盖全部块布局
    /// （含完全不可压输入）。
    static func capacity(for sourceLength: Int) -> Int {
        sourceLength + sourceLength / 4 + 256
    }

    /// 压缩 `source` 到 dst（按需扩容）；返回压缩字节数，libcompression 报失败
    /// 返回 nil。
    static func compress(_ source: UnsafeRawBufferPointer, dst: inout [UInt8]) -> Int? {
        guard !source.isEmpty else { return nil }
        let cap = capacity(for: source.count)
        if dst.count < cap { dst = [UInt8](repeating: 0, count: cap) }
        let n = dst.withUnsafeMutableBytes { raw -> Int in
            guard let dstBase = raw.bindMemory(to: UInt8.self).baseAddress,
                  let srcBase = source.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compression_encode_buffer(dstBase, cap, srcBase, source.count, nil, COMPRESSION_LZ4)
        }
        return n > 0 ? n : nil
    }

    /// compress 的逆运算：恰好返回 rawLen 字节，任何不符返回 nil（坏输入必须
    /// fail closed，绝不产出短数据）。
    static func decompress(_ source: ArraySlice<UInt8>, rawLen: Int) -> [UInt8]? {
        guard rawLen > 0 else { return source.isEmpty ? [] : nil }
        var out = [UInt8](repeating: 0, count: rawLen)
        let n = out.withUnsafeMutableBytes { raw -> Int in
            guard let dst = raw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return source.withContiguousStorageIfAvailable { src in
                guard let srcBase = src.baseAddress, !src.isEmpty else { return 0 }
                return compression_decode_buffer(dst, rawLen, srcBase, src.count, nil, COMPRESSION_LZ4)
            } ?? 0
        }
        return n == rawLen ? out : nil
    }

    /// Data 变体（tileFrame 解码用，Data 切片安全）；ArraySlice 版供测试与
    /// 字节数组使用。
    static func decompress(_ source: Data, rawLen: Int) -> [UInt8]? {
        guard rawLen > 0 else { return source.isEmpty ? [] : nil }
        var out = [UInt8](repeating: 0, count: rawLen)
        let n = out.withUnsafeMutableBytes { raw -> Int in
            guard let dst = raw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return source.withUnsafeBytes { src in
                guard let srcBase = src.baseAddress, !src.isEmpty else { return 0 }
                return compression_decode_buffer(dst, rawLen, srcBase, src.count, nil, COMPRESSION_LZ4)
            }
        }
        return n == rawLen ? out : nil
    }
}

// MARK: - tileFrame wire format
//
// tileFrame 载荷（全部 UInt32 大端）：rectCount(4) +
// rectCount × { x(4) y(4) w(4) h(4) rawLen(4) compLen(4) compLen bytes }。
// 每块 rawLen 字节是该矩形紧排的 BGRA 行（bytesPerRow = w*4，首行在前），
// compLen 字节是它们的单个 LZ4 raw block。解码端逐字段校验，任何不一致整个
// 载荷拒收（绝不部分应用）。

enum TileFrameLayout {
    static let rectCountBytes = 4
    static let rectHeaderBytes = 24
    static let bytesPerPixel = 4      // BGRA8（10-bit 是预留的未来变体）
    static let maxRectCount = 1024    // 解码侧上限：真实帧 < 20 块
}

/// 一块解码出的补丁：raw BGRA 行按 rect.width * 4 紧排。
struct TilePatch: Equatable {
    let rect: DirtyRect
    let bgra: [UInt8]
    var bytesPerRow: Int { rect.width * TileFrameLayout.bytesPerPixel }
}

enum DirtyRectCodec {
    /// 把一个 BGRA8 buffer 的脏矩形编成一个或多个 tileFrame 载荷。行打包按
    /// bytesPerRow 走，stride padding 不进线。mergeRects: false 时矩形原样使用
    /// （Lossless Refine 的带已由调用方归一）。单个矩形压缩后超 maxChunkBytes
    /// 也独占一个载荷（矩形绝不跨载荷拆分）。无可编码内容返回 []。
    static func encode(width: Int, height: Int,
                       base: UnsafeRawBufferPointer, bytesPerRow: Int,
                       rects: [DirtyRect], mergeRects: Bool = true,
                       maxChunkBytes: Int = 8 << 20,
                       scratch: inout [UInt8], compressed: inout [UInt8]) -> [Data] {
        let bounds = DirtyRect(x: 0, y: 0, width: width, height: height)
        let work = mergeRects ? DirtyRectMerger.merge(rects, bounds: bounds)
                              : DirtyRectMerger.normalize(rects, bounds: bounds)
        guard !work.isEmpty, width > 0, height > 0,
              bytesPerRow >= width * TileFrameLayout.bytesPerPixel else { return [] }

        // Phase 1：每矩形一条编码条目（24B 头 + LZ4 块）；逐行 memcpy 只读脏区。
        var entries: [Data] = []
        entries.reserveCapacity(work.count)
        for rect in work {
            let packedLen = rect.area * TileFrameLayout.bytesPerPixel
            if scratch.count < packedLen { scratch = [UInt8](repeating: 0, count: packedLen) }
            let rowBytes = rect.width * TileFrameLayout.bytesPerPixel
            scratch.withUnsafeMutableBytes { raw in
                guard let dst = raw.baseAddress else { return }
                for row in 0..<rect.height {
                    let src = (rect.y + row) * bytesPerRow + rect.x * TileFrameLayout.bytesPerPixel
                    base.copyBytes(to: UnsafeMutableRawBufferPointer(start: dst.advanced(by: row * rowBytes), count: rowBytes),
                                   from: src..<(src + rowBytes))
                }
            }
            guard let compLen = scratch.withUnsafeBytes({ raw -> Int? in
                DirtyRectLZ4.compress(UnsafeRawBufferPointer(rebasing: raw.prefix(packedLen)), dst: &compressed)
            }), compLen > 0 else { return [] }
            var entry = Data(capacity: TileFrameLayout.rectHeaderBytes + compLen)
            for v in [rect.x, rect.y, rect.width, rect.height, packedLen, compLen] {
                entry.appendUInt32BE(UInt32(v))
            }
            compressed.withUnsafeBytes {
                entry.append(contentsOf: UnsafeRawBufferPointer(rebasing: $0.prefix(compLen)))
            }
            entries.append(entry)
        }

        // Phase 2：按 maxChunkBytes 组包（加 4B rectCount）；每个载荷都是解码端
        // 可以独立应用的合法 tileFrame 载荷。
        var chunks: [Data] = [], current: [Data] = [], currentBytes = 0
        func flush() {
            guard !current.isEmpty else { return }
            var payload = Data(capacity: TileFrameLayout.rectCountBytes + currentBytes)
            payload.appendUInt32BE(UInt32(current.count))
            for e in current { payload.append(e) }
            chunks.append(payload)
            current.removeAll(keepingCapacity: true)
            currentBytes = 0
        }
        for entry in entries {
            if !current.isEmpty, currentBytes + entry.count > maxChunkBytes { flush() }
            current.append(entry)
            currentBytes += entry.count
        }
        flush()
        return chunks
    }

    /// 便捷封装：自配 scratch（测试与一次性使用）。
    static func encode(width: Int, height: Int,
                       base: UnsafeRawBufferPointer, bytesPerRow: Int,
                       rects: [DirtyRect], mergeRects: Bool = true,
                       maxChunkBytes: Int = 8 << 20) -> [Data] {
        var scratch: [UInt8] = [], compressed: [UInt8] = []
        return encode(width: width, height: height, base: base, bytesPerRow: bytesPerRow,
                      rects: rects, mergeRects: mergeRects, maxChunkBytes: maxChunkBytes,
                      scratch: &scratch, compressed: &compressed)
    }

    /// 解码 tileFrame。fail closed：任何坏字段、任何越出 expectedWidth/Height 的
    /// 矩形（坐标空间是协商的流尺寸，越界即伪造/损坏载荷）、任何 LZ4 长度不符
    /// 都拒绝整个载荷。
    static func decode(_ payload: Data, expectedWidth: Int, expectedHeight: Int) -> [TilePatch]? {
        let d = Data(payload)   // 重定基：payload 可能是切片；readUInt*BE 按绝对索引
        guard d.count >= TileFrameLayout.rectCountBytes,
              Int(d.readUInt32BE(0)) <= TileFrameLayout.maxRectCount,
              expectedWidth > 0, expectedHeight > 0 else { return nil }
        let rectCount = Int(d.readUInt32BE(0))
        let bounds = DirtyRect(x: 0, y: 0, width: expectedWidth, height: expectedHeight)
        var offset = TileFrameLayout.rectCountBytes
        var patches: [TilePatch] = []
        patches.reserveCapacity(rectCount)
        for _ in 0..<rectCount {
            guard offset + TileFrameLayout.rectHeaderBytes <= d.count else { return nil }
            let rect = DirtyRect(x: Int(d.readUInt32BE(offset)), y: Int(d.readUInt32BE(offset + 4)),
                                 width: Int(d.readUInt32BE(offset + 8)), height: Int(d.readUInt32BE(offset + 12)))
            let rawLen = Int(d.readUInt32BE(offset + 16))
            let compLen = Int(d.readUInt32BE(offset + 20))
            offset += TileFrameLayout.rectHeaderBytes
            guard !rect.isEmpty, rect.clamped(to: bounds) == rect,
                  rawLen == rect.area * TileFrameLayout.bytesPerPixel,
                  offset + compLen <= d.count,
                  let raw = DirtyRectLZ4.decompress(d[offset..<(offset + compLen)], rawLen: rawLen) else { return nil }
            offset += compLen
            patches.append(TilePatch(rect: rect, bgra: raw))
        }
        guard offset == d.count else { return nil }   // 尾随垃圾 → 拒收
        return patches
    }
}

/// 可复用编码器：持久 scratch，避免每帧为脏区打包重新分配。
final class DirtyRectEncoder {
    private var scratch: [UInt8] = []
    private var compressed: [UInt8] = []

    /// 非 BGRA8 或锁不上 base address 时返回 nil——调用方回退视频路，不发垃圾。
    func encode(pixelBuffer: CVPixelBuffer, rects: [DirtyRect], mergeRects: Bool = true,
                maxChunkBytes: Int = 8 << 20) -> [Data]? {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferGetPlaneCount(pixelBuffer) == 0,
              CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess,
              let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        let stride = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let raw = UnsafeRawBufferPointer(start: base.assumingMemoryBound(to: UInt8.self), count: stride * h)
        return DirtyRectCodec.encode(width: w, height: h, base: raw, bytesPerRow: stride,
                                     rects: rects, mergeRects: mergeRects, maxChunkBytes: maxChunkBytes,
                                     scratch: &scratch, compressed: &compressed)
    }
}

// MARK: - ScreenCaptureKit attachment reader（macOS 27）
//
// T8 平台事实（docs/reports/2026-12-07-m3-spikes.md）：帧 attachment 键改名
// SCStreamUpdateFrame*，CMGetAttachment 看不到它们——必须直接读 sample
// attachments 数组，rect 载荷是 {X, Y, Width, Height} 字典。

enum DirtyRectsAttachment {
    /// macOS 27 新拼写优先，其后是改名前与短拼写（旧 SDK 也能读）。
    static let keys: [String] = [
        "SCStreamUpdateFrameDirtyRect",
        "SCStreamFrameInfoDirtyRects",
        "DirtyRects",
    ]

    static func rects(fromSampleAttachments attachments: [[CFString: Any]]?) -> [DirtyRect] {
        guard let first = attachments?.first else { return [] }
        return rects(fromAttachment: first)
    }

    static func rects(fromAttachment dict: [CFString: Any]) -> [DirtyRect] {
        for key in keys {
            if let value = dict[key as CFString] { return rects(fromValue: value) }
        }
        return []
    }

    /// 接受两种实测形态：macOS 27 的 {X, Y, Width, Height} 字典数组与旧版
    /// NSValue-CGRect 数组。原点向下取整、远边向上取整——不丢像素。
    static func rects(fromValue value: Any?) -> [DirtyRect] {
        guard let list = value as? [Any] else { return [] }
        var out: [DirtyRect] = []
        func push(_ x: Double, _ y: Double, _ w: Double, _ h: Double) {
            guard x.isFinite, y.isFinite, w.isFinite, h.isFinite, w > 0, h > 0 else { return }
            let x0 = Int(x.rounded(.down)), y0 = Int(y.rounded(.down))
            let x1 = Int((x + w).rounded(.up)), y1 = Int((y + h).rounded(.up))
            if x1 > x0, y1 > y0 { out.append(DirtyRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)) }
        }
        for item in list.prefix(256) {
            if let dict = item as? [CFString: Any] {
                push(number(dict["X" as CFString]) ?? .nan, number(dict["Y" as CFString]) ?? .nan,
                     number(dict["Width" as CFString]) ?? .nan, number(dict["Height" as CFString]) ?? .nan)
            } else if let v = item as? NSValue, String(cString: v.objCType).hasPrefix("{CGRect") {
                let r = v.rectValue    // macOS: CGRect == NSRect，几何访问器是 rectValue
                push(r.origin.x, r.origin.y, r.size.width, r.size.height)
            }
        }
        return out
    }

    /// NSNumber 覆盖 CoreMedia 装箱的全部标量（Double/Int/CGFloat…）。
    static func number(_ any: Any?) -> Double? { (any as? NSNumber)?.doubleValue }
}

// MARK: - Adaptive mode state machine（T8 校准，lead 裁定）
//
// 35% 初版阈值被 T8 数据否决（打字在它附近振荡：p50 29.4%、p95 58.6%）。
// 落地参数：脏区 <15% 持续 0.5 s 进 tiles，>30% 立即回 video，有损（HEVC）
// 输出后静默 200 ms 触发一次 lossless refine。

/// 双模决策（抽成纯结构体，单测用合成时间戳驱动，不碰采集）。
struct DirtyAreaModeStateMachine {
    enum Mode: Equatable {
        case video    /// HEVC 低延迟视频路（有损、整帧）
        case tiles    /// 无损脏矩形直连（tileFrame）
    }

    /// 调用方对产生决策的这一帧该做什么。
    enum Transition: Equatable {
        case none
        case enterTiles   /// 本帧切进 tiles：把它的脏矩形无损编码
        case exitToVideo  /// 切回 video：HEVC 编码并强制关键帧，客户端重新锚定
    }

    struct Params: Equatable {
        /// 可用 BOLTKVM_DIRTYRECT_{ENTER_PCT,EXIT_PCT,HOLD_MS,REFINE_MS} 覆写；
        /// 默认 = T8 校准值。
        var enterThreshold: Double = 0.15
        var exitThreshold: Double = 0.30
        var enterHoldNanos: UInt64 = 500_000_000
        var refineQuietNanos: UInt64 = 200_000_000

        static func fromEnvironment(_ env: [String: String] = ProcessInfo.processInfo.environment) -> Params {
            func num(_ key: String) -> Double? { env[key].flatMap { Double($0) } }
            func percent(_ key: String, _ def: Double) -> Double {
                guard let raw = num(key), raw.isFinite else { return def }
                return min(max(raw / 100, 0), 1)
            }
            func millis(_ key: String, _ def: UInt64) -> UInt64 {
                guard let raw = num(key), raw.isFinite, raw >= 0 else { return def }
                return UInt64(raw * 1_000_000)
            }
            return Params(enterThreshold: percent("BOLTKVM_DIRTYRECT_ENTER_PCT", 0.15),
                          exitThreshold: percent("BOLTKVM_DIRTYRECT_EXIT_PCT", 0.30),
                          enterHoldNanos: millis("BOLTKVM_DIRTYRECT_HOLD_MS", 500_000_000),
                          refineQuietNanos: millis("BOLTKVM_DIRTYRECT_REFINE_MS", 200_000_000))
        }
    }

    let params: Params
    private(set) var mode: Mode = .video
    /// 有损（HEVC）帧出门即置位；整幅无损刷新发出后清除。tiles 输出无损，不欠。
    private(set) var needsLosslessRefine = false
    private var belowSince: UInt64?
    private var lastFrameAt: UInt64 = 0

    init(params: Params = .fromEnvironment()) { self.params = params }

    /// 喂一帧合并后的脏区占比；时间戳由调用方注入（单调、可测）。
    mutating func observe(dirtyFraction: Double, nowNanos: UInt64) -> Transition {
        lastFrameAt = nowNanos
        switch mode {
        case .video:
            if dirtyFraction < params.enterThreshold {
                if belowSince == nil { belowSince = nowNanos }
                if nowNanos - (belowSince ?? nowNanos) >= params.enterHoldNanos {
                    mode = .tiles
                    belowSince = nil
                    return .enterTiles
                }
            } else {
                belowSince = nil    // 高于阈值重置保持计时（瞬时帧不切换）
            }
            return .none
        case .tiles:
            // > exit 阈值立即切回：无保持、无防抖（全屏运动 HEVC 更省更好看）。
            if dirtyFraction > params.exitThreshold {
                mode = .video
                belowSince = nil
                return .exitToVideo
            }
            return .none
        }
    }

    /// HEVC 帧出门记一笔：可能引入的有损伪影要靠后续静止画面的 refine 冲掉。
    mutating func noteEncodedVideoFrame(nowNanos: UInt64) {
        lastFrameAt = max(lastFrameAt, nowNanos)
        needsLosslessRefine = true
    }

    /// Lossless Refine 是否到期：有损输出过、当前在 video 路（tiles 输出无损）、
    /// 画面静默 ≥ refineQuietNanos。不清 flag——发送失败下个 tick 重试。
    mutating func refineDue(nowNanos: UInt64) -> Bool {
        guard mode == .video, needsLosslessRefine, lastFrameAt != 0, nowNanos >= lastFrameAt else { return false }
        return nowNanos - lastFrameAt >= params.refineQuietNanos
    }

    mutating func noteRefineSent() { needsLosslessRefine = false }
}

/// 线兼容契约（lead 裁定）：`PacketType.tileFrame` 只允许发给协商为 hybrid444
/// 的会话；hevc/prores422 会话必须逐字节保持 T9 之前的发包形状，老客户端根本
/// 不会见到 tileFrame。服务端每次发 tiles 前检查；客户端同样按 format 包落地
/// 的 codec 决定是否丢弃 tileFrame。
enum DirtyRectPathGuard {
    static func tileEmissionAllowed(negotiatedCodec: VideoCodec) -> Bool {
        negotiatedCodec == .hybrid444
    }
}
