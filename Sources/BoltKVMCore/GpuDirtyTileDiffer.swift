import CoreVideo
import Foundation
import Metal

// MARK: - GPU 脏块 differ（gpu-raw T2）
//
// `GpuDirtyTileDiffer` 是服务端 `--codec gpu-raw` 的差分引擎：用 Metal
// compute shader 把当前 `CVPixelBuffer`（BGRA，IOSurface 零拷贝纹理）与内部
// 基线纹理 `prevTex` 逐像素对比，检出 64×64 脏块后**不经压缩**按 T1 线格式
// 直接写进 4 槽 `.storageModeShared` 环形 `MTLBuffer`，CPU 侧零拷贝切成
// `rawTileFrame` 载荷。脏块数超过预算（`maxRawTiles`）时返回 `.overflow`，
// 由调用方回退 ProRes 422 整帧。
//
// 槽内布局（容量布局，shader 直写寻址）：
//
//   槽 = numChunks × chunkStrideBytes
//   chunkStrideBytes = 4 + 255×(4 + 16384) = 4,178,944（16 对齐）
//   第 s 个脏块：chunk = s/255，pos = s%255
//     坐标 (tx,ty)（大端 UInt16×2）→ chunkBase + 4 + pos*4
//     像素 16384B                     → chunkBase + 4 + 255*4 + pos*16384
//
// 满块 chunk（255 块）本身就是合法线格式；不满的 chunk 由 GPU 完成后 CPU
// 把像素区左移 4×(255-n) 字节压紧一次（每 diff 至多一次，槽此时由 CPU 独
// 占），此后 `makeChunkPayloads` 是纯切片、幂等、可重发。计数器是独立的
// 16 字节 shared buffer，每次 dispatch 前 CPU 清零。

/// 环形槽与 chunk 段的容量几何（纯函数，单测钉住）。
enum GpuRawRingLayout {
    /// 环形槽数。
    static let slotCount = 4
    /// 计数器 buffer 字节数（只用到 4 字节，留余量）。
    static let counterBytes = 16

    /// 单个 chunk 段容量：头 + 满块坐标区 + 满块像素区。
    static var chunkStrideBytes: Int {
        RawTileLayout.headerBytes
            + RawTileLayout.maxTilesPerChunk * RawTileLayout.coordBytes
            + RawTileLayout.maxTilesPerChunk * RawTileLayout.tileByteCount
    }

    /// 覆盖 maxTiles 个槽位需要的 chunk 段数（容量永远 ≥ maxTiles）。
    static func chunkCount(forMaxTiles maxTiles: Int) -> Int {
        max(1, (maxTiles + RawTileLayout.maxTilesPerChunk - 1) / RawTileLayout.maxTilesPerChunk)
    }

    /// 单槽字节数。
    static func slotBytes(forMaxTiles maxTiles: Int) -> Int {
        chunkCount(forMaxTiles: maxTiles) * chunkStrideBytes
    }
}

/// 脏区预算（BOLTKVM_GPU_RAW_MAX_PCT，默认 35，clamp 到 1...100）。
enum GpuRawBudget {
    static let defaultPct = 35
    static let envKey = "BOLTKVM_GPU_RAW_MAX_PCT"

    static func clampPct(_ v: Int) -> Int {
        min(max(v, 1), 100)
    }

    /// 读环境变量并 clamp；缺失/非整数/越界按上/下限或默认处理。
    static func pct(fromEnvironment env: [String: String] = ProcessInfo.processInfo.environment) -> Int {
        guard let raw = env[envKey]?.trimmingCharacters(in: .whitespaces), !raw.isEmpty,
              let v = Int(raw, radix: 10) else { return defaultPct }
        return clampPct(v)
    }

    /// `max(1, totalTiles * pct / 100)`（Double 截断，与任务书一致）。
    static func maxRawTiles(width: Int, height: Int, pct: Int) -> Int {
        let total = RawTileLayout.maxTiles(forWidth: width, height: height)
        return max(1, Int(Double(total) * Double(clampPct(pct)) / 100.0))
    }
}

/// `diff(pixelBuffer:)` 的结果。
enum GpuTileDiffResult {
    /// 与基线逐像素一致（dirtyCount == 0）。
    case noChange
    /// 检出脏块：载荷在租约槽里，`lease.makeChunkPayloads()` 取分片。
    case tiles(lease: GpuRingLease, tileCount: Int, width: Int, height: Int)
    /// 脏块数超过 `maxRawTiles`，调用方回退 ProRes 整帧（携带真实脏块数；
    /// Metal 内部错误也 fail-closed 走这里，dirtyCount == 0 且已打日志）。
    case overflow(dirtyCount: Int)
    /// 4 个槽全部被在途租约占满（非阻塞，本轮未做任何 GPU 工作）。
    case ringBusy
}

/// 引用计数票：lease 与所有分片 `Data` 全部释放后 deinit，槽自动归还。
final class GpuSlotTicket {
    fileprivate weak var differ: GpuDirtyTileDiffer?
    fileprivate let slot: Int

    fileprivate init(differ: GpuDirtyTileDiffer, slot: Int) {
        self.differ = differ
        self.slot = slot
    }

    deinit {
        // differ 已释放则槽没有意义；否则走加锁的归还路径。
        differ?.releaseSlot(slot)
    }
}

/// 一个槽的使用权：持有即占槽；`makeChunkPayloads()` 出来的每个分片 `Data`
/// 的 deallocator 也捕获同一张票，因此"lease + 全部分片"都释放后槽才归还。
final class GpuRingLease {
    /// 槽编号（0..<GpuRawRingLayout.slotCount）。
    let slot: Int
    /// 本帧脏块总数（== 各 chunk 块数之和）。
    let tileCount: Int
    let width: Int
    let height: Int
    /// 槽 buffer 的 CPU 地址（chunk 0 起点）。
    private let slotBase: UnsafeMutableRawPointer
    /// 每个 chunk 段的真实块数（尾部可为 0，但非零段连续在前）。
    private let chunkCounts: [Int]
    private let ticket: GpuSlotTicket

    fileprivate init(slot: Int, tileCount: Int, width: Int, height: Int,
                     slotBase: UnsafeMutableRawPointer, chunkCounts: [Int], ticket: GpuSlotTicket) {
        self.slot = slot
        self.tileCount = tileCount
        self.width = width
        self.height = height
        self.slotBase = slotBase
        self.chunkCounts = chunkCounts
        self.ticket = ticket
    }

    /// 当前槽内所有脏块坐标（按 GPU 写入顺序；auto-hybrid-prores 用它建 LZ4
    /// 脏矩形）。只在租约持有期间调用；槽内容在 `waitUntilCompleted` 后 CPU
    /// 可见，坐标是 shader 写的大端 UInt16 对。
    func tileCoords() -> [RawTileCoord] {
        var out: [RawTileCoord] = []
        out.reserveCapacity(tileCount)
        for (chunk, count) in chunkCounts.enumerated() where count > 0 {
            let coordBase = slotBase + chunk * GpuRawRingLayout.chunkStrideBytes + RawTileLayout.headerBytes
            for i in 0..<count {
                let p = coordBase + i * RawTileLayout.coordBytes
                let b0 = p.load(fromByteOffset: 0, as: UInt8.self)
                let b1 = p.load(fromByteOffset: 1, as: UInt8.self)
                let b2 = p.load(fromByteOffset: 2, as: UInt8.self)
                let b3 = p.load(fromByteOffset: 3, as: UInt8.self)
                out.append(RawTileCoord(tx: (Int(b0) << 8) | Int(b1),
                                        ty: (Int(b2) << 8) | Int(b3)))
            }
        }
        return out
    }

    /// 生成分片载荷。`maxTilesPerChunk == 255`（默认）是零拷贝路径：diff 结束
    /// 时各段已被压紧成合法线格式，这里只做 `Data(bytesNoCopy:)` 切片，幂等
    /// 且可重发。其它值走拷贝路径重新分块（语义正确但每字节过一次 CPU）。
    func makeChunkPayloads(maxTilesPerChunk: Int = RawTileLayout.maxTilesPerChunk) -> [Data] {
        precondition(maxTilesPerChunk >= 1 && maxTilesPerChunk <= RawTileLayout.maxTilesPerChunk,
                     "maxTilesPerChunk must be in 1...\(RawTileLayout.maxTilesPerChunk)")
        if maxTilesPerChunk == RawTileLayout.maxTilesPerChunk {
            var out: [Data] = []
            out.reserveCapacity(chunkCounts.count)
            for (chunk, count) in chunkCounts.enumerated() where count > 0 {
                let p = slotBase + chunk * GpuRawRingLayout.chunkStrideBytes
                let len = RawTileLayout.payloadLength(tileCount: count)
                let ticket = self.ticket
                out.append(Data(bytesNoCopy: p, count: len, deallocator: .custom { _, _ in
                    _ = ticket   // 分片存活期间锚住槽
                }))
            }
            return out
        }

        // 拷贝路径：段已被压紧成合法线格式（每段 count 块），按 m 块重新分片。
        // 各正数 count 是连续前缀（0 只出现在尾部），前缀和即可定位全局块。
        var starts: [Int] = []
        starts.reserveCapacity(chunkCounts.count)
        var acc = 0
        for count in chunkCounts {
            starts.append(acc)
            acc += count
        }
        var out: [Data] = []
        var cursor = 0
        while cursor < tileCount {
            let n = min(maxTilesPerChunk, tileCount - cursor)
            var d = Data(count: RawTileLayout.payloadLength(tileCount: n))
            d.withUnsafeMutableBytes { dst in
                let base = dst.baseAddress!
                base.storeBytes(of: UInt16(RawTileLayout.tileSize).bigEndian, as: UInt16.self)
                base.storeBytes(of: UInt16(n).bigEndian, toByteOffset: 2, as: UInt16.self)
                var chunk = 0
                while chunk < chunkCounts.count && starts[chunk] + chunkCounts[chunk] <= cursor {
                    chunk += 1
                }
                var local = cursor - starts[chunk]
                var done = 0
                while done < n {
                    let count = chunkCounts[chunk]
                    let take = min(n - done, count - local)
                    let seg = slotBase + chunk * GpuRawRingLayout.chunkStrideBytes
                    memcpy(base + RawTileLayout.headerBytes + done * RawTileLayout.coordBytes,
                           seg + RawTileLayout.headerBytes + local * RawTileLayout.coordBytes,
                           take * RawTileLayout.coordBytes)
                    let segPixels = seg + RawTileLayout.payloadLength(tileCount: count) - count * RawTileLayout.tileByteCount
                    let dstPixels = base + RawTileLayout.headerBytes + n * RawTileLayout.coordBytes
                    memcpy(dstPixels + done * RawTileLayout.tileByteCount,
                           segPixels + local * RawTileLayout.tileByteCount,
                           take * RawTileLayout.tileByteCount)
                    done += take
                    local += take
                    if local == count {
                        chunk += 1
                        local = 0
                    }
                }
            }
            out.append(d)
            cursor += n
        }
        return out
    }
}

/// `GpuDirtyTileDiffer` 的 GPU 端（MSL，运行时字符串编译）。
private let gpuDiffShaderSource = """
#include <metal_stdlib>
using namespace metal;

// 每个线程组处理一个 64×64 BGRA 块；组内 tpg.x×tpg.y 线程均分块内像素，
// 线程 (gx,gy) 扫描 [gx*span,(gx+1)*span)×[gy*span,(gy+1)*span)，span=64/tpg。
// 线程组形状由 host 侧 dispatch 决定（8×8 或 16×16），shader 自适应。
struct DiffParams {
    uint streamWidth;
    uint streamHeight;
    uint maxRawTiles;
    uint chunkCapacityTiles;   // 线格式满块容量 255
    uint chunkStrideBytes;     // 4,178,944
};

kernel void diffAndPackTiles(texture2d<float, access::read> curTex  [[texture(0)]],
                             texture2d<float, access::read> prevTex [[texture(1)]],
                             device uchar* chunks       [[buffer(0)]],
                             device atomic_uint* counter [[buffer(1)]],
                             constant DiffParams& p     [[buffer(2)]],
                             uint2 tpgPos [[thread_position_in_threadgroup]],
                             uint2 tpg    [[threads_per_threadgroup]],
                             uint2 tile   [[threadgroup_position_in_grid]])
{
    constexpr uint kTile = 64;
    const uint span = kTile / max(tpg.x, tpg.y);

    threadgroup atomic_uint tileDirty;
    threadgroup uint claimedSlot;

    if (tpgPos.x == 0 && tpgPos.y == 0) {
        atomic_store_explicit(&tileDirty, 0u, memory_order_relaxed);
        claimedSlot = 0xFFFFFFFFu;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    const uint baseX = tile.x * kTile + tpgPos.x * span;
    const uint baseY = tile.y * kTile + tpgPos.y * span;

    // 判脏：越界像素跳过。bgra8Unorm 的 read() 按 RGBA 归一化返回 float4；
    // 8 位 UNORM→float 是单射，按位重解释比较与逐字节比较等价（无需容忍误差）。
    bool dirty = false;
    for (uint ly = 0; ly < span && !dirty; ++ly) {
        for (uint lx = 0; lx < span; ++lx) {
            const uint x = baseX + lx;
            const uint y = baseY + ly;
            if (x < p.streamWidth && y < p.streamHeight &&
                any(as_type<uint4>(curTex.read(uint2(x, y))) != as_type<uint4>(prevTex.read(uint2(x, y))))) {
                dirty = true;
                break;
            }
        }
    }
    if (dirty) {
        atomic_fetch_add_explicit(&tileDirty, 1u, memory_order_relaxed);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // 只有 (0,0) 抢槽并写坐标（含大端头两字节），其余线程经 shared 拿槽号。
    if (tpgPos.x == 0 && tpgPos.y == 0) {
        if (atomic_load_explicit(&tileDirty, memory_order_relaxed) != 0u) {
            const uint s = atomic_fetch_add_explicit(counter, 1u, memory_order_relaxed);
            if (s < p.maxRawTiles) {
                claimedSlot = s;
                const uint chunk = s / p.chunkCapacityTiles;
                const uint pos = s % p.chunkCapacityTiles;
                device uchar* seg = chunks + uint64_t(chunk) * uint64_t(p.chunkStrideBytes);
                device uchar* coord = seg + 4 + pos * 4;
                coord[0] = uchar((tile.x >> 8) & 0xFFu);
                coord[1] = uchar(tile.x & 0xFFu);
                coord[2] = uchar((tile.y >> 8) & 0xFFu);
                coord[3] = uchar(tile.y & 0xFFu);
            }
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // 拷贝：全部线程参与写自己那 span×span 像素；越界像素写 0。
    if (claimedSlot != 0xFFFFFFFFu) {
        const uint chunk = claimedSlot / p.chunkCapacityTiles;
        const uint pos = claimedSlot % p.chunkCapacityTiles;
        device uchar* seg = chunks + uint64_t(chunk) * uint64_t(p.chunkStrideBytes);
        device uchar4* px = (device uchar4*)(seg + 4 + p.chunkCapacityTiles * 4 + uint64_t(pos) * 16384u);
        for (uint ly = 0; ly < span; ++ly) {
            const uint y = tile.y * kTile + tpgPos.y * span + ly;
            const uint row = (tpgPos.y * span + ly) * kTile + tpgPos.x * span;
            for (uint lx = 0; lx < span; ++lx) {
                const uint x = tile.x * kTile + tpgPos.x * span + lx;
                // T5(P2)：单次 read 后再打包——此前对同一 (x, y) 调了 4 次
                // curTex.read 只为取 .z/.y/.x/.w，全靠编译器 CSE 兜底。
                // RGBA float4 → 内存字节序 BGRA（bgra8Unorm），四舍五入保证往返无损。
                if (x < p.streamWidth && y < p.streamHeight) {
                    const float4 c = curTex.read(uint2(x, y));
                    px[row + lx] = uchar4(uchar(round(c.z * 255.0f)),
                                          uchar(round(c.y * 255.0f)),
                                          uchar(round(c.x * 255.0f)),
                                          uchar(round(c.w * 255.0f)));
                } else {
                    px[row + lx] = uchar4(0, 0, 0, 0);
                }
            }
        }
    }
}
"""

/// compute 线程组形状：8×8 线程每线程 8×8 像素，或 16×16 线程每线程 4×4。
/// gputest 实测两者择优，默认值即胜者（见 gputest 输出与 T2 汇报）。
enum GpuDiffThreadgroupShape {
    case t8x8
    case t16x16

    var threadsPerGroup: MTLSize {
        switch self {
        case .t8x8: return MTLSize(width: 8, height: 8, depth: 1)
        case .t16x16: return MTLSize(width: 16, height: 16, depth: 1)
        }
    }

    var label: String {
        switch self {
        case .t8x8: return "8x8x64px"
        case .t16x16: return "16x16x16px"
        }
    }
}

/// GPU 脏块差分器。采集侧从单一队列串行调用 `diff` / `commitBaseline` /
/// `seedBaseline`；内部再加 `NSLock`，gputest / 单测并发交错也安全。
final class GpuDirtyTileDiffer {
    let width: Int
    let height: Int
    /// 脏区预算（块数）。
    let maxRawTiles: Int
    let threadgroupShape: GpuDiffThreadgroupShape

    /// 当前默认 Metal 设备名（gputest 打印用）。
    static var metalDeviceName: String {
        MTLCreateSystemDefaultDevice()?.name ?? "none"
    }

    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private var textureCache: CVMetalTextureCache
    /// 基线纹理（上一确认帧），GPU 私有。
    private let prevTex: MTLTexture
    /// 4 槽环形输出池。
    private let slotBuffers: [MTLBuffer]
    private let counterBuffer: MTLBuffer
    private var slotInUse: [Bool]
    private let lock = NSLock()
    private var hasBaseline = false
    /// 上次实际执行过 GPU 对比的那一帧（含零拷贝纹理引用），commitBaseline 的来源。
    private var pendingPB: CVPixelBuffer?
    private var pendingTex: CVMetalTexture?

    init?(width: Int, height: Int,
          maxDirtyPct: Int? = nil,
          threadgroupShape: GpuDiffThreadgroupShape = .t16x16) {
        precondition(width >= 1 && height >= 1, "stream size must be positive")
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else { return nil }
        do {
            pipeline = try Self.compilePipeline(device: device)
        } catch {
            log("gpu-raw: diffAndPackTiles compile failed: \(error)")
            return nil
        }
        var cache: CVMetalTextureCache?
        let cacheStatus = CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
        guard cacheStatus == kCVReturnSuccess, let cache else {
            log("gpu-raw: CVMetalTextureCacheCreate failed (0x\(String(cacheStatus, radix: 16)))")
            return nil
        }
        let desc = MTLTextureDescriptor()
        desc.textureType = .type2D
        desc.pixelFormat = .bgra8Unorm
        desc.width = width
        desc.height = height
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .private
        guard let prev = device.makeTexture(descriptor: desc) else {
            log("gpu-raw: prevTex allocation failed (\(width)x\(height))")
            return nil
        }
        self.device = device
        self.queue = queue
        self.textureCache = cache
        self.prevTex = prev
        self.width = width
        self.height = height
        self.maxRawTiles = GpuRawBudget.maxRawTiles(width: width, height: height,
                                                    pct: maxDirtyPct ?? GpuRawBudget.pct())
        self.threadgroupShape = threadgroupShape
        let slotBytes = GpuRawRingLayout.slotBytes(forMaxTiles: maxRawTiles)
        var buffers: [MTLBuffer] = []
        for _ in 0..<GpuRawRingLayout.slotCount {
            guard let b = device.makeBuffer(length: slotBytes, options: .storageModeShared) else {
                log("gpu-raw: slot buffer allocation failed (\(slotBytes) bytes)")
                return nil
            }
            buffers.append(b)
        }
        guard let counter = device.makeBuffer(length: GpuRawRingLayout.counterBytes, options: .storageModeShared) else {
            log("gpu-raw: counter buffer allocation failed")
            return nil
        }
        self.slotBuffers = buffers
        self.counterBuffer = counter
        self.slotInUse = Array(repeating: false, count: GpuRawRingLayout.slotCount)
    }

    deinit {
        pendingPB = nil
        pendingTex = nil
    }

    private static func compilePipeline(device: MTLDevice) throws -> MTLComputePipelineState {
        // makeLibrary 返回非 Optional 的 any MTLLibrary（失败即 throw）。
        let library = try device.makeLibrary(source: gpuDiffShaderSource, options: nil)
        guard let fn = library.makeFunction(name: "diffAndPackTiles") else {
            throw NSError(domain: "GpuDirtyTileDiffer", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "makeFunction(diffAndPackTiles) returned nil"])
        }
        return try device.makeComputePipelineState(function: fn)
    }

    // MARK: - 公开操作（单一采集队列串行调用）

    /// 用整帧建立基线（首帧 / 尺寸变化 / 强制重同步）。成功即 `hasBaseline`。
    @discardableResult
    func seedBaseline(pixelBuffer: CVPixelBuffer) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return blitToBaseline(pixelBuffer: pixelBuffer)
    }

    /// 把"上次 diff 的那帧"提交为基线。与发送入队成功解耦：`.ringBusy` / 拥塞
    /// 丢帧路径不调用它，漏掉的脏块由下一帧 diff 自动补上。
    func commitBaseline() {
        lock.lock()
        defer { lock.unlock() }
        guard let pb = pendingPB else { return }
        _ = blitToBaseline(pixelBuffer: pb)
    }

    /// 当前帧 vs 基线。GPU 全流程 + `waitUntilCompleted` 同步完成才返回。
    func diff(pixelBuffer: CVPixelBuffer) -> GpuTileDiffResult {
        lock.lock()
        defer { lock.unlock() }
        guard hasBaseline else {
            // 无基线自动 seed：首帧视作无变化，下一帧起正常差分。
            _ = blitToBaseline(pixelBuffer: pixelBuffer)
            return .noChange
        }
        guard CVPixelBufferGetWidth(pixelBuffer) == width,
              CVPixelBufferGetHeight(pixelBuffer) == height else {
            log("gpu-raw: pixelBuffer size mismatch (\(CVPixelBufferGetWidth(pixelBuffer))x\(CVPixelBufferGetHeight(pixelBuffer)) != \(width)x\(height))")
            return .overflow(dirtyCount: 0)
        }
        guard let slot = tryAcquireSlot() else { return .ringBusy }
        guard let curTex = makeTexture(from: pixelBuffer) else {
            releaseSlotAssumingLocked(slot)
            return .overflow(dirtyCount: 0)
        }
        guard let cmdBuf = queue.makeCommandBuffer(),
              let enc = cmdBuf.makeComputeCommandEncoder() else {
            releaseSlotAssumingLocked(slot)
            log("gpu-raw: diff encode failed (Metal resource shortage)")
            return .overflow(dirtyCount: 0)
        }
        var params = DiffShaderParams(streamWidth: UInt32(width), streamHeight: UInt32(height),
                                      maxRawTiles: UInt32(maxRawTiles),
                                      chunkCapacityTiles: UInt32(RawTileLayout.maxTilesPerChunk),
                                      chunkStrideBytes: UInt32(GpuRawRingLayout.chunkStrideBytes))
        memset(counterBuffer.contents(), 0, GpuRawRingLayout.counterBytes)
        enc.setComputePipelineState(pipeline)
        enc.setTexture(curTex.texture, index: 0)
        enc.setTexture(prevTex, index: 1)
        enc.setBuffer(slotBuffers[slot], offset: 0, index: 0)
        enc.setBuffer(counterBuffer, offset: 0, index: 1)
        enc.setBytes(&params, length: MemoryLayout<DiffShaderParams>.stride, index: 2)
        enc.dispatchThreadgroups(MTLSize(width: RawTileLayout.tilesAcross(width),
                                         height: RawTileLayout.tilesAcross(height), depth: 1),
                                 threadsPerThreadgroup: threadgroupShape.threadsPerGroup)
        enc.endEncoding()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()
        if let err = cmdBuf.error {
            releaseSlotAssumingLocked(slot)
            log("gpu-raw: diff GPU error: \(err)")
            return .overflow(dirtyCount: 0)
        }

        // 上次 diff 的那帧：本帧已完整对比过，可以成为下一个 commitBaseline 目标。
        // `pendingPB` 是强引用（CVPixelBuffer 是 CF 类型，ARC 管理），即使调用方
        // 在 commit 前释放了自己那份引用，pending 仍握有有效像素。
        pendingPB = pixelBuffer
        pendingTex = curTex.cvTexture

        let dirtyCount = counterBuffer.contents().load(as: UInt32.self)
        if dirtyCount == 0 {
            releaseSlotAssumingLocked(slot)
            return .noChange
        }
        if Int(dirtyCount) > maxRawTiles {
            releaseSlotAssumingLocked(slot)
            return .overflow(dirtyCount: Int(dirtyCount))
        }

        // CPU 独占槽：写各段真实 tileCount 头，压紧不满段的像素区。
        let slotBase = slotBuffers[slot].contents()
        let numChunks = GpuRawRingLayout.chunkCount(forMaxTiles: maxRawTiles)
        var chunkCounts: [Int] = []
        chunkCounts.reserveCapacity(numChunks)
        let capacity = RawTileLayout.maxTilesPerChunk
        let stride = GpuRawRingLayout.chunkStrideBytes
        for c in 0..<numChunks {
            let n = min(max(Int(dirtyCount) - c * capacity, 0), capacity)
            chunkCounts.append(n)
            guard n > 0 else { continue }
            let seg = slotBase + c * stride
            seg.storeBytes(of: UInt16(RawTileLayout.tileSize).bigEndian, as: UInt16.self)
            seg.storeBytes(of: UInt16(n).bigEndian, toByteOffset: 2, as: UInt16.self)
            if n < capacity {
                // 容量布局像素区起点 = 4 + 255*4；线格式起点 = 4 + n*4；左移压紧。
                let src = seg + RawTileLayout.headerBytes + capacity * RawTileLayout.coordBytes
                memmove(seg + RawTileLayout.payloadLength(tileCount: n) - n * RawTileLayout.tileByteCount,
                        src, n * RawTileLayout.tileByteCount)
            }
        }
        let ticket = GpuSlotTicket(differ: self, slot: slot)
        let lease = GpuRingLease(slot: slot, tileCount: Int(dirtyCount), width: width, height: height,
                                 slotBase: slotBase, chunkCounts: chunkCounts, ticket: ticket)
        return .tiles(lease: lease, tileCount: Int(dirtyCount), width: width, height: height)
    }

    // MARK: - 内部（须持锁）

    private struct DiffShaderParams {
        var streamWidth: UInt32
        var streamHeight: UInt32
        var maxRawTiles: UInt32
        var chunkCapacityTiles: UInt32
        var chunkStrideBytes: UInt32
    }

    /// 整帧 blit 进 prevTex 并记录为 pending；成功置 hasBaseline。
    private func blitToBaseline(pixelBuffer: CVPixelBuffer) -> Bool {
        guard CVPixelBufferGetWidth(pixelBuffer) == width,
              CVPixelBufferGetHeight(pixelBuffer) == height else {
            log("gpu-raw: baseline pixelBuffer size mismatch")
            return false
        }
        guard let tex = makeTexture(from: pixelBuffer),
              let cmdBuf = queue.makeCommandBuffer(),
              let enc = cmdBuf.makeBlitCommandEncoder() else {
            log("gpu-raw: baseline blit encode failed")
            return false
        }
        enc.copy(from: tex.texture, sourceSlice: 0, sourceLevel: 0,
                 sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                 sourceSize: MTLSize(width: width, height: height, depth: 1),
                 to: prevTex, destinationSlice: 0, destinationLevel: 0,
                 destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        enc.endEncoding()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()
        if let err = cmdBuf.error {
            log("gpu-raw: baseline blit GPU error: \(err)")
            return false
        }
        pendingPB = pixelBuffer
        pendingTex = tex.cvTexture
        hasBaseline = true
        return true
    }

    /// CVPixelBuffer → IOSurface 零拷贝 BGRA 纹理（plane 0）+ 取出的 MTLTexture。
    private func makeTexture(from pb: CVPixelBuffer) -> (cvTexture: CVMetalTexture, texture: MTLTexture)? {
        var tex: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(nil, textureCache, pb, nil,
                                                               .bgra8Unorm, width, height, 0, &tex)
        guard status == kCVReturnSuccess, let tex, let mtl = CVMetalTextureGetTexture(tex) else {
            log("gpu-raw: CVMetalTextureCacheCreateTextureFromImage failed (0x\(String(status, radix: 16)))")
            return nil
        }
        return (tex, mtl)
    }

    private func tryAcquireSlot() -> Int? {
        for s in 0..<slotInUse.count where !slotInUse[s] {
            slotInUse[s] = true
            return s
        }
        return nil
    }

    /// 槽归还（ticket deinit 调用，自行加锁）。
    fileprivate func releaseSlot(_ slot: Int) {
        lock.lock()
        releaseSlotAssumingLocked(slot)
        lock.unlock()
    }

    private func releaseSlotAssumingLocked(_ slot: Int) {
        slotInUse[slot] = false
    }
}

// MARK: - gputest / 单测共用工具（确定性图案、脏块选择、逐字节校验）

/// 纯 CPU 侧的测试支撑：不依赖窗口/MTKView，只建 IOSurface 像素 buffer。
enum GpuRawTileTestSupport {
    /// 建一个 Metal 兼容、IOSurface 后备的 32BGRA CVPixelBuffer。
    static func makeBGRAByteBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        var desc: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:],
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
                                         desc as CFDictionary, &pb)
        desc.removeAll()
        return status == kCVReturnSuccess ? pb : nil
    }

    /// 确定性 BGRA 图案：4 字节都随 (x, y, seed) 变化，保证相邻帧可区分。
    static func fillPattern(_ pb: CVPixelBuffer, seed: UInt32) {
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        let base = CVPixelBufferGetBaseAddress(pb)
        let stride = CVPixelBufferGetBytesPerRow(pb)
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        for y in 0..<h {
            let row = base!.advanced(by: y * stride).assumingMemoryBound(to: UInt32.self)
            for x in 0..<w {
                let v = pixel32(x: UInt32(x), y: UInt32(y), seed: seed)
                row[x] = v
            }
        }
    }

    static func pixel32(x: UInt32, y: UInt32, seed: UInt32) -> UInt32 {
        var h = seed &+ 0x9E3779B9 &+ x &* 0x85EBCA6B &+ y &* 0xC2B2AE35
        h ^= h >> 15
        h = h &* 0x2545F491
        h ^= h >> 13
        return h
    }

    /// LCG 种子（Fisher-Yates 用）。
    private static func lcg(_ state: inout UInt32) -> UInt32 {
        state = state &* 1664525 &+ 1013904223
        return state
    }

    /// 确定性选出 count 个块（Fisher-Yates 打乱格点后取前 count 个）。
    static func selectTiles(width: Int, height: Int, count: Int, seed: UInt32) -> [RawTileCoord] {
        let txMax = RawTileLayout.tilesAcross(width)
        let tyMax = RawTileLayout.tilesAcross(height)
        var order = (0..<(txMax * tyMax)).map { RawTileCoord(tx: $0 % txMax, ty: $0 / txMax) }
        var state = seed
        for i in stride(from: order.count - 1, to: 0, by: -1) {
            let j = Int(lcg(&state) % UInt32(i + 1))
            order.swapAt(i, j)
        }
        return Array(order.prefix(count))
    }

    /// 把给定块改成另一图案（整块重写，块内任一像素都与基线不同）。
    static func dirtyTiles(_ pb: CVPixelBuffer, tiles: [RawTileCoord], seed: UInt32) {
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return }
        let stride = CVPixelBufferGetBytesPerRow(pb)
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        let t = RawTileLayout.tileSize
        for tile in tiles {
            let x0 = tile.tx * t
            let y0 = tile.ty * t
            let xEnd = min(x0 + t, w)
            let yEnd = min(y0 + t, h)
            for y in y0..<yEnd {
                let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt32.self)
                for x in x0..<xEnd {
                    row[x] = pixel32(x: UInt32(x), y: UInt32(y), seed: seed)
                }
            }
        }
    }

    /// 拷贝 src 的像素到 dst（同尺寸；行宽可能不同，逐行 memcpy）。
    static func copyPixels(from src: CVPixelBuffer, to dst: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(src, .readOnly)
        CVPixelBufferLockBaseAddress(dst, [])
        defer {
            CVPixelBufferUnlockBaseAddress(dst, [])
            CVPixelBufferUnlockBaseAddress(src, .readOnly)
        }
        guard let srcBase = CVPixelBufferGetBaseAddress(src),
              let dstBase = CVPixelBufferGetBaseAddress(dst) else { return }
        let srcStride = CVPixelBufferGetBytesPerRow(src)
        let dstStride = CVPixelBufferGetBytesPerRow(dst)
        let rowBytes = CVPixelBufferGetWidth(src) * RawTileLayout.bytesPerPixel
        for y in 0..<CVPixelBufferGetHeight(src) {
            memcpy(dstBase.advanced(by: y * dstStride), srcBase.advanced(by: y * srcStride), rowBytes)
        }
    }

    /// 逐字节校验：validate 每个分片、块坐标集合 == 预期、块内像素与源
    /// CVPixelBuffer 一致、边缘块越界区为 0。返回 nil 表示全部通过。
    static func verifyPayloads(_ payloads: [Data], expectedCoords: Set<RawTileCoord>,
                               source: CVPixelBuffer, width: Int, height: Int) -> String? {
        var seen = Set<RawTileCoord>()
        var total = 0
        for (i, payload) in payloads.enumerated() {
            guard let view = RawTileCodec.validate(payload, expectedWidth: width, expectedHeight: height) else {
                return "chunk \(i) failed RawTileCodec.validate"
            }
            total += view.tileCount
            for (j, coord) in view.coords.enumerated() {
                if !seen.insert(coord).inserted { return "chunk \(i) duplicate tile \(coord.tx),\(coord.ty)" }
                if coord.tx >= RawTileLayout.tilesAcross(width)
                    || coord.ty >= RawTileLayout.tilesAcross(height) {
                    return "chunk \(i) tile \(coord.tx),\(coord.ty) outside grid"
                }
                if let err = verifyTilePixels(view, index: j, coord: coord, source: source,
                                              width: width, height: height) {
                    return "chunk \(i) tile \(coord.tx),\(coord.ty): \(err)"
                }
            }
        }
        if total != expectedCoords.count { return "tile count \(total) != expected \(expectedCoords.count)" }
        if seen != expectedCoords { return "tile coord set mismatch (missing \(expectedCoords.subtracting(seen).count))" }
        return nil
    }

    private static func verifyTilePixels(_ view: RawTileFrameView, index: Int, coord: RawTileCoord,
                                         source: CVPixelBuffer, width: Int, height: Int) -> String? {
        CVPixelBufferLockBaseAddress(source, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(source, .readOnly) }
        guard let srcBase = CVPixelBufferGetBaseAddress(source) else { return "no base address" }
        let srcStride = CVPixelBufferGetBytesPerRow(source)
        let t = RawTileLayout.tileSize
        let tileRow = RawTileLayout.tileRowBytes
        let validH = min(t, height - coord.ty * t)
        let zeroFrom = min(t, width - coord.tx * t) * RawTileLayout.bytesPerPixel
        var failure: String?
        view.withTilePixels(index) { raw in
            guard let bytes = raw.baseAddress else { return }
            for y in 0..<t {
                let row = bytes + y * tileRow
                let paddingIsZero = Self.isAllZero(row + zeroFrom, tileRow - zeroFrom)
                if y >= validH {
                    if !paddingIsZero { failure = "row \(y) below stream is not zero" }
                    if failure != nil { return }
                    continue
                }
                let srcRow = srcBase + (coord.ty * t + y) * srcStride + coord.tx * t * RawTileLayout.bytesPerPixel
                if memcmp(row, srcRow, zeroFrom) != 0 {
                    failure = "row \(y) pixels differ from source"
                    return
                }
                if !paddingIsZero {
                    failure = "row \(y) right padding not zero"
                    return
                }
            }
        }
        return failure
    }

    /// 逐字节判零（不分配集合/迭代器，避开对 UnsafeRawBufferPointer 高阶调用的编译器问题）。
    static func isAllZero(_ p: UnsafeRawPointer, _ count: Int) -> Bool {
        guard count > 0 else { return true }
        let b = p.assumingMemoryBound(to: UInt8.self)
        var i = 0
        while i < count {
            if b[i] != 0 { return false }
            i += 1
        }
        return true
    }
}
