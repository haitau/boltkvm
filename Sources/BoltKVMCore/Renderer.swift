import Foundation
import AppKit
import Metal
import MetalKit
import CoreVideo

final class DisplayModeSwitcher {
    private let displayID = CGMainDisplayID()
    private var original: CGDisplayMode?

    func switchTo4K1x() -> Bool {
        original = CGDisplayCopyDisplayMode(displayID)
        guard let modes = CGDisplayCopyAllDisplayModes(displayID, nil) as? [CGDisplayMode] else { return false }
        let candidates = modes.filter {
            $0.pixelWidth == 3840 && $0.pixelHeight == 2160 &&
            $0.width == 3840 && $0.height == 2160 &&
            $0.refreshRate >= 59.0
        }
        guard let mode = candidates.first else {
            log("no 1x 3840x2160@60 mode found; modes=\(modes.count)")
            for m in modes where m.pixelWidth == 3840 {
                log("  mode pixel=\(m.pixelWidth)x\(m.pixelHeight) logical=\(m.width)x\(m.height) \(m.refreshRate)Hz")
            }
            return false
        }
        for attempt in 1...3 {
            let st = CGDisplaySetDisplayMode(displayID, mode, nil)
            if st == .success {
                log("switch display mode -> \(mode.width)x\(mode.height) 1x: ok (attempt \(attempt))")
                return true
            }
            log("switch display mode attempt \(attempt) failed: \(st.rawValue)")
            usleep(300_000)
        }
        log("switch display mode failed; continuing at current mode")
        return false
    }

    func restore() {
        guard let original else { return }
        let st = CGDisplaySetDisplayMode(displayID, original, nil)
        log("restore display mode: \(st == .success ? "ok" : "failed \(st.rawValue)")")
    }
}

struct ColorParams {
    var fullRange: Float
    var tenBit: Float
}

/// Must match `struct ViewParams` in the shader source (one float2).
struct ViewParams {
    var scale: SIMD2<Float>
}

/// gpu-raw（T3）：`PacketType.rawTileFrame` 裸块的 GPU 上传器。
///
/// 为什么必须走 GPU blit 而不是 `baseTexture.replace(region:)`：与 ProRes
/// 回退整帧同帧到达时，CPU replace 立即写进纹理，而同一 command buffer 里
/// 稍后才执行的整帧渲染 pass 会把它整张盖掉——hybrid LZ4 路因此被迫拆两帧
/// 串行（已由 `TilePatchBlitUploader` 一并改成 GPU blit）。GPU blit 则是一个
/// 普通编码器：在同一 command buffer 里排在视频 pass 之后、呈屏 pass 之前
/// 编码，GPU 按编码顺序执行，裸块严格落在整帧之上、compositor 采样之前，
/// 单帧完成，无需串行拆帧。
///
/// staging 池：`.storageModeShared` 的 `MTLBuffer`，CPU memcpy 写入、GPU
/// blit 读出。取用发生在 draw() 的主线程，归还发生在 command buffer 的
/// 完成回调（GPU 线程），空闲集合必须加锁；`inFlight=2` 意味着同一时刻
/// 最多 2 个 command buffer（也就 2 个 staging）在飞，归还前复用会覆写
/// 仍在执行的 blit 的源数据。独立于 Renderer（自带锁）是为了让单测可以
/// 不经 MTKView/NSWindow 直接驱动本类型（2026-12-07 panic 红线）。
final class RawTileBlitUploader {
    private let device: MTLDevice
    /// 供调用方/单测造 command buffer；生产路径 Renderer 传自己的队列。
    let queue: MTLCommandQueue
    private let poolLock = NSLock()
    private var freeUploads: [MTLBuffer] = []
    private var loggedAllocFailure = false
    /// 故障注入缝（仅测试用，生产恒 false）：置 true 后 acquire 恒失败，
    /// 驱动 T5(P1) 的 apply 返回 false 回归用例。
    var testForceStagingFailure = false

    init(device: MTLDevice, queue: MTLCommandQueue) {
        self.device = device
        self.queue = queue
    }

    /// 取一个 ≥minBytes 的空闲 staging；没有可复用的就按需扩容（起步即
    /// 单个满分片 255×16384 字节，常规单帧提交不再增长）。
    private func acquire(_ minBytes: Int) -> MTLBuffer? {
        if testForceStagingFailure { return nil }
        poolLock.lock()
        if let idx = freeUploads.firstIndex(where: { $0.length >= minBytes }) {
            let buf = freeUploads.remove(at: idx)
            poolLock.unlock()
            return buf
        }
        poolLock.unlock()
        let length = max(minBytes, RawTileLayout.maxTilesPerChunk * RawTileLayout.tileByteCount)
        guard let buf = device.makeBuffer(length: length, options: .storageModeShared) else {
            if !loggedAllocFailure {
                loggedAllocFailure = true
                log("render: raw tile staging buffer (\(length) bytes) allocation failed; raw frames dropped")
            }
            return nil
        }
        return buf
    }

    /// 归还进空闲池（command buffer 完成回调，GPU 线程）。空闲集合超过 3
    /// 个只留最大的 3 个：在飞 staging 至多 2 个（inFlight=2），批量尖峰
    /// 长出来的内存随尖峰退去还给系统。
    private func recycle(_ buf: MTLBuffer) {
        poolLock.lock()
        freeUploads.append(buf)
        if freeUploads.count > 3 {
            freeUploads.sort { $0.length > $1.length }
            freeUploads.removeLast(freeUploads.count - 3)
        }
        poolLock.unlock()
    }

    /// 把一个校验过的裸块帧编排进 `cmd`：CPU memcpy 把各块 16384 字节连续
    /// 写入 staging（本路径唯一一次 CPU 拷贝），然后逐块 blit 进 `base`。
    /// 必须在视频 pass 的渲染编码器 `endEncoding()` 之后、呈屏编码器之前
    /// 调用——编码顺序即 GPU 执行顺序。每块的拷贝范围由
    /// `RawTileCodec.clampedTileSize`（按 base 纹理实际宽高）裁剪，边缘块
    /// 只拷有效区域，绝不越界写。返回 false 表示本帧无法编排（staging
    /// 分配或 blit 编码器创建失败），调用方按丢帧处理。
    func apply(frame: RawTileFrameView, to base: MTLTexture, cmd: MTLCommandBuffer) -> Bool {
        guard frame.tileCount > 0 else { return true }
        guard let upload = acquire(frame.tileCount * RawTileLayout.tileByteCount) else { return false }
        // 整块照抄（含边缘块的 0 填充）：blit 的 sourceBytesPerImage 固定
        // 16384、sourceSize 用 clamped 尺寸，越界区根本不会被拷进纹理。
        let staging = upload.contents()
        for i in 0..<frame.tileCount {
            frame.withTilePixels(i) { raw in
                guard let src = raw.baseAddress else { return }
                memcpy(staging.advanced(by: i * RawTileLayout.tileByteCount), src, raw.count)
            }
        }
        guard let blit = cmd.makeBlitCommandEncoder() else {
            recycle(upload)   // 尚无 GPU 工作引用它，立即可复用
            return false
        }
        for (i, coord) in frame.coords.enumerated() {
            // validate 已按流尺寸拒过越界坐标；这里以纹理尺寸再裁一次是
            // 纵深防御（纹理与流尺寸不一致时也不越界）。
            let clamp = RawTileCodec.clampedTileSize(tx: coord.tx, ty: coord.ty,
                                                     width: base.width, height: base.height)
            guard clamp.width > 0, clamp.height > 0 else { continue }
            blit.copy(from: upload,
                      sourceOffset: i * RawTileLayout.tileByteCount,
                      sourceBytesPerRow: RawTileLayout.tileRowBytes,
                      sourceBytesPerImage: RawTileLayout.tileByteCount,
                      sourceSize: MTLSize(width: clamp.width, height: clamp.height, depth: 1),
                      to: base,
                      destinationSlice: 0,
                      destinationLevel: 0,
                      destinationOrigin: MTLOrigin(x: coord.tx * RawTileLayout.tileSize,
                                                   y: coord.ty * RawTileLayout.tileSize,
                                                   z: 0))
        }
        blit.endEncoding()
        // 归还挂在完成回调上：GPU 还在读它的时候（最多 inFlight=2 个在飞
        // command buffer），下一个 draw 绝不能复写同一块 staging。
        cmd.addCompletedHandler { [weak self, upload] _ in
            self?.recycle(upload)
        }
        return true
    }
}

/// hybrid LZ4 tileFrame 贴片的 GPU 上传器（2026-12-18 审计 P1）。
///
/// 与 `RawTileBlitUploader` 同为 staging 池 + 逐块 buffer→texture blit，但
/// 贴片矩形是任意脏区：`bytesPerRow = w*4`，不保证 256 字节行对齐。staging
/// 中每个矩形的起点与每一行都按 256 字节对齐，再用 `sourceBytesPerRow` 的
/// 对齐行宽把每块有效像素 blit 进 `base`。CPU 只写 staging buffer，`base`
/// 只由 GPU 命令写；这样在途整帧（`inFlight` 最多 2 个 command buffer）不再
/// 与主线程的 `replace(region:)` 并发读写同一张纹理，贴片也无需再拆两帧。
final class TilePatchBlitUploader {
    private let device: MTLDevice
    private let poolLock = NSLock()
    private var freeUploads: [MTLBuffer] = []
    private var loggedAllocFailure = false
    /// 故障注入缝（仅测试用）：置 true 后 acquire 恒失败。
    var testForceStagingFailure = false

    /// buffer→texture blit 的行跨度/贴片起点对齐（macOS 保守取 256 字节）。
    static let alignment = 256

    /// 一个合法贴片在 staging 中的布局。
    struct Placement: Equatable {
        let patchIndex: Int
        let rect: DirtyRect
        let stagingOffset: Int
        let rowBytes: Int
        let imageBytes: Int
    }

    init(device: MTLDevice) {
        self.device = device
    }

    private static func alignUp(_ value: Int, to alignment: Int) -> Int {
        ((value + alignment - 1) / alignment) * alignment
    }

    /// 纯布局函数（可无 Metal 设备单测）：过滤越界/长度不符的贴片（与旧
    /// replace 路径的 `continue` 语义一致），把每个有效贴片排进 staging，
    /// 起点与行宽按 256 字节对齐。返回布局与 staging 总字节数。
    static func plan(patches: [TilePatch], textureWidth: Int, textureHeight: Int)
        -> (placements: [Placement], totalBytes: Int) {
        var placements: [Placement] = []
        var cursor = 0
        for (index, patch) in patches.enumerated() {
            let r = patch.rect
            guard r.width > 0, r.height > 0,
                  r.x >= 0, r.y >= 0,
                  r.right <= textureWidth, r.bottom <= textureHeight,
                  patch.bgra.count == r.area * TileFrameLayout.bytesPerPixel else { continue }
            let rowBytes = alignUp(patch.bytesPerRow, to: alignment)
            let offset = alignUp(cursor, to: alignment)
            let imageBytes = rowBytes * r.height
            placements.append(Placement(patchIndex: index, rect: r, stagingOffset: offset,
                                        rowBytes: rowBytes, imageBytes: imageBytes))
            cursor = offset + imageBytes
        }
        return (placements, cursor)
    }

    /// 取一个 ≥minBytes 的空闲 staging；没有可复用的就按需分配。
    private func acquire(_ minBytes: Int) -> MTLBuffer? {
        if testForceStagingFailure { return nil }
        poolLock.lock()
        if let idx = freeUploads.firstIndex(where: { $0.length >= minBytes }) {
            let buf = freeUploads.remove(at: idx)
            poolLock.unlock()
            return buf
        }
        poolLock.unlock()
        let length = max(minBytes, 1 << 20)
        guard let buf = device.makeBuffer(length: length, options: .storageModeShared) else {
            if !loggedAllocFailure {
                loggedAllocFailure = true
                log("render: tile patch staging buffer (\(length) bytes) allocation failed; tiles requeued")
            }
            return nil
        }
        return buf
    }

    /// 归还进空闲池（command buffer 完成回调，GPU 线程）。与 raw 上传器同
    /// 策略：在飞 staging 至多 2 个（inFlight=2），空闲最多留 3 个。
    private func recycle(_ buf: MTLBuffer) {
        poolLock.lock()
        freeUploads.append(buf)
        if freeUploads.count > 3 {
            freeUploads.sort { $0.length > $1.length }
            freeUploads.removeLast(freeUploads.count - 3)
        }
        poolLock.unlock()
    }

    /// 把一批已经解码的贴片编进 `cmd`：CPU 仅把各贴片逐行写进 staging，
    /// 随后用 blit 编码器（必须排在视频 pass 之后、呈屏之前）拷进 `base`。
    /// 返回 false 表示 staging 分配或 blit 编码器创建失败、本批一个字节都
    /// 未编码，调用方需把该批退回队头并泵一次重试。
    func apply(patches: [TilePatch], to base: MTLTexture, cmd: MTLCommandBuffer) -> Bool {
        let plan = Self.plan(patches: patches, textureWidth: base.width, textureHeight: base.height)
        guard !plan.placements.isEmpty else { return true }
        guard let upload = acquire(plan.totalBytes) else { return false }
        let staging = upload.contents()
        for placement in plan.placements {
            let patch = patches[placement.patchIndex]
            patch.bgra.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                guard let src = raw.baseAddress else { return }
                let dst = staging.advanced(by: placement.stagingOffset)
                let srcRowBytes = patch.bytesPerRow
                for row in 0..<placement.rect.height {
                    memcpy(dst.advanced(by: row * placement.rowBytes),
                           src.advanced(by: row * srcRowBytes), srcRowBytes)
                }
            }
        }
        guard let blit = cmd.makeBlitCommandEncoder() else {
            recycle(upload)
            return false
        }
        for placement in plan.placements {
            blit.copy(from: upload,
                      sourceOffset: placement.stagingOffset,
                      sourceBytesPerRow: placement.rowBytes,
                      sourceBytesPerImage: placement.imageBytes,
                      sourceSize: MTLSize(width: placement.rect.width,
                                          height: placement.rect.height, depth: 1),
                      to: base,
                      destinationSlice: 0,
                      destinationLevel: 0,
                      destinationOrigin: MTLOrigin(x: placement.rect.x,
                                                   y: placement.rect.y, z: 0))
        }
        blit.endEncoding()
        // staging 归还要等 GPU 完成：inFlight=2 意味着下一个 draw 可能在
        // 本 command buffer 还在执行时就来取 buffer，提前复用会覆写 blit 源。
        cmd.addCompletedHandler { [weak self, upload] _ in
            self?.recycle(upload)
        }
        return true
    }
}

final class Renderer: NSObject, MTKViewDelegate {
    let view: MTKView
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    /// T9 hybrid: pass-through pipeline for presenting the persistent texture.
    private let copyPipeline: MTLRenderPipelineState
    /// Aspect ratio of the picture currently on screen; the input map needs it to
    /// know where the letterbox bars are.
    private var pictureAspect: CGFloat = 0
    private var textureCache: CVMetalTextureCache?
    private let lock = NSLock()
    private var latest: CVPixelBuffer?
    private var latestCaptureMicros: Int64 = 0
    private var drawScheduled = false
    /// Set when draw() had to give a tile batch back because both drawable
    /// permits were busy; the executing command buffer's completion handler
    /// clears it and pumps the redraw. Rescheduling straight from the busy
    /// branch would spin the main thread until a permit frees.
    private var redrawOnComplete = false

    // MARK: T9 hybrid persistent texture
    //
    // One BGRA texture at the negotiated stream size. Lossless tile patches
    // are GPU-blitted into it; decoded video frames are rendered into it
    // (YCbCr→BGRA offscreen pass) so both paths feed the same target and a
    // mode switch is just "which pass runs this frame" — no flicker. 10-bit
    // stays an interface: swap the pixel format below when a 10-bit tile
    // variant lands (e.g. .bgr10a2Unorm).
    private var baseTexture: MTLTexture?
    private var baseWidth = 0
    private var baseHeight = 0
    /// hybrid / auto-hybrid-prores 贴片队列：条目是「一个 tileFrame 载荷解出的
    /// patch 批次 + 本地采集时间戳」（与裸块队列对齐），draw() 时按在途整帧
    /// 分区后再拍平应用。
    private var pendingTiles: [(patches: [TilePatch], micros: Int64)] = []
    /// 队列当前积压字节（各 patch 的 BGRA 总量）；append/trim/draw 都要维护。
    private var pendingTileBytes = 0
    /// T3 gpu-raw：与 `pendingTiles` 完全隔离的裸块队列（协商 codec 互斥，
    /// 两条队列不会同时非空；hybrid444/hybridProRes 路径不读不写这里）。
    /// 元素是零拷贝载荷视图，draw() 时才 memcpy 进 staging buffer。
    private var pendingRawTiles: [(frame: RawTileFrameView, micros: Int64)] = []
    private var pendingRawTileBytes = 0
    /// 裸块队列的帧数/字节上限：GPU blit/呈屏阻塞或整帧解码慢时 delta 会
    /// 无限堆积。超限丢弃最旧批次时区域会缺块，必须请求服务端整帧重锚定。
    static let maxPendingRawFrames = 32
    static let maxPendingRawBytes = 32 << 20
    /// 队列溢出时回调（包循环线程）。VideoDecoder 接线为限速的
    /// requestKeyframe 上行；服务端收到后废除基线/切回整帧重锚定。
    var onRawTileOverflow: (() -> Void)?
    /// hybrid / auto-hybrid-prores 贴片队列溢出回调：丢弃最旧批次时通知
    /// VideoDecoder 经 300 ms 限流请求服务端整帧重锚定，防止无 refineTimer
    /// 的 auto-hybrid-prores 出现永久缺块。
    var onTileOverflow: (() -> Void)?
    /// hybrid / auto-hybrid-prores 贴片队列的批次/字节上限（与裸块同值）：
    /// GPU/主线程停顿时 tileFrame 批次同样会无限堆积。超限按到达序丢最旧
    /// 批次，并经 `onTileOverflow` 限流触发整帧重锚定。
    static let maxPendingTileFrames = 32
    static let maxPendingTileBytes = 32 << 20
    /// 贴片队列溢出丢弃的 patch 总数；reportWindow 按窗口增量输出。
    private var pendingTilesDropped = 0
    private var reportedTilesDropped = 0
    /// T7（2026-12-15 6K 真机残影）：已送进 VideoToolbox、尚未回调落屏的整帧
    /// 采集时间。迟到的 ProRes 整帧会整幅覆盖 baseTexture——如果更晚的裸块
    /// 先到了并落屏，就会永久丢失（服务端基线已推进，不会再发）。裸块只有
    /// 在没有任何更早的整帧还在解码时才允许落屏；落网后由完成回调/失败路径
    /// 清掉并泵一次 draw。
    private var pendingVideoDecodes: [(serverPtsMicros: Int64, captureLocalMicros: Int64)] = []
    /// T3 gpu-raw：GPU blit 上传器（staging 池 + 逐块 blit）。
    private let rawUploader: RawTileBlitUploader
    /// LZ4 tileFrame 贴片的 GPU blit 上传器（staging 池 + 逐块 blit）。
    private let tileUploader: TilePatchBlitUploader

    /// Creates (or recreates) the persistent texture for a hybrid444 session.
    /// Wired by VideoDecoder.configure when the format packet says hybrid.
    func setHybridStream(width: Int, height: Int) {
        guard width > 0, height > 0, width <= 16384, height <= 16384 else { return }
        lock.lock()
        if baseTexture != nil, baseWidth == width, baseHeight == height {
            // Same size: the existing texture (and anything queued for it) is
            // still valid; a repeated format packet must not disrupt it.
            lock.unlock()
            return
        }
        lock.unlock()
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
                                                            width: width, height: height,
                                                            mipmapped: false)
        desc.usage = [.shaderRead, .renderTarget]
        desc.storageMode = device.hasUnifiedMemory ? .shared : .managed
        guard let tex = device.makeTexture(descriptor: desc) else {
            log("render: hybrid stream texture \(width)x\(height) creation failed; tiles will be dropped")
            return
        }
        lock.lock()
        baseTexture = tex
        baseWidth = width
        baseHeight = height
        pendingTiles.removeAll(keepingCapacity: true)
        pendingTileBytes = 0
        // 新纹理内容未知：旧裸块不得落屏（gpu-raw 与 hybrid 共用本入口）。
        pendingRawTiles.removeAll(keepingCapacity: true)
        pendingRawTileBytes = 0
        pendingVideoDecodes.removeAll(keepingCapacity: true)
        lock.unlock()
        log("render: hybrid persistent texture \(width)x\(height) bgra8Unorm storage=\(desc.storageMode == .managed ? "managed" : "shared")")
    }

    /// Leaves hybrid mode (a hevc/prores format packet replaced it): back to
    /// the pre-T9 direct CVPixelBuffer path.
    func clearHybridStream() {
        lock.lock()
        baseTexture = nil
        baseWidth = 0
        baseHeight = 0
        pendingTiles.removeAll(keepingCapacity: true)
        pendingTileBytes = 0
        // 纹理没了：gpu-raw 裸块也无处可落，一并清掉。
        pendingRawTiles.removeAll(keepingCapacity: true)
        pendingRawTileBytes = 0
        pendingVideoDecodes.removeAll(keepingCapacity: true)
        lock.unlock()
    }

    /// T7：整帧进入 VT 解码队列时登记（VideoDecoder.decode 调用）。键用
    /// 服务端 pts（与 VT 回调同一值），排序用换算后的本地采集戳。
    func videoFrameDecodeStarted(serverPtsMicros: Int64, captureLocalMicros: Int64) {
        lock.lock()
        pendingVideoDecodes.append((serverPtsMicros: serverPtsMicros,
                                    captureLocalMicros: captureLocalMicros))
        lock.unlock()
    }

    /// T7：整帧解码失败/被丢弃时撤销登记（成功路径由 submit 撤销），并泵
    /// 一次 draw 把等待中的裸块或贴片放行。
    func videoFrameDecodeFinished(serverPtsMicros: Int64) {
        lock.lock()
        pendingVideoDecodes.removeAll { $0.serverPtsMicros == serverPtsMicros }
        let schedule = !useDisplayLink && !drawScheduled && (!pendingRawTiles.isEmpty || !pendingTiles.isEmpty)
        if schedule { drawScheduled = true }
        lock.unlock()
        if schedule { scheduleDraw() }
    }

    /// Queue decoded tile patches and pump a draw. Runs on the packet loop
    /// thread; the patches are applied inside draw() on the main thread.
    func submitTiles(_ patches: [TilePatch], captureLocalMicros: Int64) {
        guard !patches.isEmpty else { return }
        lock.lock()
        pendingTiles.append((patches: patches, micros: captureLocalMicros))
        pendingTileBytes += patches.reduce(0) { $0 + $1.bgra.count }
        let overflowed = trimPendingTilesLocked()
        let schedule = !useDisplayLink && !drawScheduled
        if schedule { drawScheduled = true }
        lock.unlock()
        if overflowed { notifyTileOverflow() }
        guard schedule else { return }
        scheduleDraw()
    }

    /// T3 gpu-raw：把一个校验过的 rawTileFrame 视图排队并泵一次 draw。跑在
    /// 包循环线程；像素在 draw() 的主线程里 memcpy 进 staging 再 blit。与
    /// `submitTiles`（hybrid444/hybridProRes 的 LZ4 路径）完全隔离：协商
    /// codec 互斥，两条队列不会同时非空，排序判定也互不读取对方的采集戳。
    func submitRawTiles(_ frame: RawTileFrameView, captureLocalMicros: Int64) {
        lock.lock()
        pendingRawTiles.append((frame: frame, micros: captureLocalMicros))
        pendingRawTileBytes += frame.payload.count
        let overflowed = trimRawTileQueueLocked()
        let schedule = !useDisplayLink && !drawScheduled
        if schedule { drawScheduled = true }
        lock.unlock()
        if overflowed { notifyRawTileOverflow() }
        guard schedule else { return }
        scheduleDraw()
    }

    /// 队列裁剪纯函数：按到达顺序丢弃最旧条目，直到同时满足帧数与字节
    /// 上限。返回应丢弃的条数；供 `trimRawTileQueueLocked` 与单测共用。
    static func trimRawTileQueue(payloadBytes: [Int], maxFrames: Int, maxBytes: Int) -> Int {
        var count = payloadBytes.count
        var bytes = payloadBytes.reduce(0, +)
        var drop = 0
        while drop < count, (count - drop > maxFrames || bytes > maxBytes) {
            bytes -= payloadBytes[drop]
            drop += 1
        }
        return min(drop, count)
    }

    /// Must hold lock. Drops oldest entries over the frame/byte caps and returns
    /// true when anything had to be dropped (caller requests a re-anchor).
    private func trimRawTileQueueLocked() -> Bool {
        let drop = Self.trimRawTileQueue(payloadBytes: pendingRawTiles.map { $0.frame.payload.count },
                                         maxFrames: Self.maxPendingRawFrames,
                                         maxBytes: Self.maxPendingRawBytes)
        guard drop > 0 else { return false }
        for entry in pendingRawTiles.prefix(drop) {
            pendingRawTileBytes -= entry.frame.payload.count
        }
        pendingRawTiles.removeFirst(drop)
        return true
    }

    /// 队列裁剪纯函数（hybrid 贴片队列）：复用 `trimRawTileQueue` 的语义，
    /// 条目是「一个 tileFrame 批次」（字节数计各 patch 的 BGRA 总量），按
    /// 到达顺序丢最旧批次直到同时满足批次与字节上限。供
    /// `trimPendingTilesLocked` 与单测共用（Renderer 不可在单测实例化——
    /// MTKView 红线——与裸块路径同为纯函数缝）。
    static func trimPendingTiles(_ batches: [[TilePatch]], maxFrames: Int,
                                 maxBytes: Int) -> [[TilePatch]] {
        let drop = trimRawTileQueue(payloadBytes: batches.map { $0.reduce(0) { $0 + $1.bgra.count } },
                                    maxFrames: maxFrames, maxBytes: maxBytes)
        guard drop > 0 else { return batches }
        return Array(batches.dropFirst(drop))
    }

    /// Must hold lock. Drops oldest tile batches over the batch/byte caps
    /// (mirror of `trimRawTileQueueLocked`) and accumulates the observable
    /// drop counter. Returns true when anything had to be dropped (caller
    /// requests a rate-limited re-anchor).
    @discardableResult
    private func trimPendingTilesLocked() -> Bool {
        let drop = Self.trimRawTileQueue(
            payloadBytes: pendingTiles.map { $0.patches.reduce(0) { $0 + $1.bgra.count } },
            maxFrames: Self.maxPendingTileFrames,
            maxBytes: Self.maxPendingTileBytes
        )
        guard drop > 0 else { return false }
        for entry in pendingTiles.prefix(drop) {
            pendingTilesDropped += entry.patches.count
            pendingTileBytes -= entry.patches.reduce(0) { $0 + $1.bgra.count }
        }
        pendingTiles.removeFirst(drop)
        return true
    }

    private func notifyRawTileOverflow() {
        onRawTileOverflow?()
    }

    private func notifyTileOverflow() {
        onTileOverflow?()
    }

    /// GPU time per presented frame (submit → command buffer completion), in ms.
    private var drawTimes: [Double] = []
    private let useDisplayLink: Bool
    /// Decode-completion time of the buffer currently queued, so the report can
    /// separate "decode" from "waiting for a drawable / submit".
    private var pendingDecodedMicros: Int64 = 0
    private var presentGaps: [Double] = []
    private var submitWait: [Double] = []
    /// Deliberately one fewer permit than drawables: the semaphore must never
    /// use up the last free drawable, or `currentDrawable` blocks the main
    /// thread for a refresh (measured up to 1 s) instead of dropping a frame.
    private let inFlight = DispatchSemaphore(value: 2)
    private var latencies: [Double] = []
    private var loggedTexture = false
    private var frames = 0
    private var firstAt: UInt64 = 0
    // Rolling window, reset by reportWindow() so a long run yields a time
    // series (fps/P95 drift) instead of a single number at exit.
    private var winFrames = 0
    private var winLatencies: [Double] = []
    private var winStart: UInt64 = 0
    // GUI SLO is flat: 50 ms capture→present (decode has its own 33 ms target).
    // There used to be per-frame-size tiers; they existed only to keep a single
    // 33 ms target reachable and went away when the two paths got separate
    // numbers. 2026-10-23: GUI P95 is 33.2 ms with the draw pump.
    static let budgetMs: Double = 50
    private var sloWindows = 0
    private var sloHits = 0
    private var tierBreaches = 0

    init(device: MTLDevice) throws {
        self.device = device
        winStart = DispatchTime.now().uptimeNanoseconds
        guard let q = device.makeCommandQueue() else { throw NSError(domain: "render", code: 1) }
        queue = q
        rawUploader = RawTileBlitUploader(device: device, queue: q)
        tileUploader = TilePatchBlitUploader(device: device)
        view = MTKView(frame: .zero, device: device)
        view.colorPixelFormat = .bgra8Unorm
        view.framebufferOnly = true
        // Two ways to get a frame on screen. The display link (isPaused=false)
        // ticks at 60 Hz, so a frame that arrives just after a tick waits up to
        // 16.7 ms for the next one (8.3 ms on average). That wait is most of the
        // gap between decode P95 and capture→present P95. Pumping the draw from
        // `submit` removes it; the compositor still syncs to the display, so the
        // picture cannot tear. BOLTKVM_DISPLAY_LINK=1 restores the old pacing.
        useDisplayLink = (ProcessInfo.processInfo.environment["BOLTKVM_DISPLAY_LINK"] ?? "0") == "1"
        view.isPaused = !useDisplayLink
        view.enableSetNeedsDisplay = false
        // Experiment knobs for the 51 fps present ceiling; defaults keep the
        // shipping behaviour (no vsync, 60 fps cap, system drawable count).
        let env = ProcessInfo.processInfo.environment
        let preferred = Int(env["BOLTKVM_PREFERRED_FPS"] ?? "") ?? 60
        view.preferredFramesPerSecond = preferred
        // Syncing to the display refresh is what keeps presentation at 60 fps.
        // Turning it off (the old default) let the compositor coalesce frames:
        // measured 48.8 fps vs 59.5 fps, and the extra queueing also pushed
        // P95 up. Keep it on; BOLTKVM_DISPLAY_SYNC=0 restores the old behaviour.
        let sync = (env["BOLTKVM_DISPLAY_SYNC"] ?? "1") != "0"
        (view.layer as? CAMetalLayer)?.displaySyncEnabled = sync
        // Last-resort timeout instead of an indefinite block if every drawable
        // is somehow taken.
        (view.layer as? CAMetalLayer)?.allowsNextDrawableTimeout = true
        if let n = Int(env["BOLTKVM_DRAWABLES"] ?? ""), n > 0 {
            (view.layer as? CAMetalLayer)?.maximumDrawableCount = n
        }
        view.presentsWithTransaction = false

        let src = """
        #include <metal_stdlib>
        using namespace metal;
        struct VOut { float4 pos [[position]]; float2 uv; };
        struct ViewParams { float2 scale; };
        vertex VOut vmain(uint vid [[vertex_id]], constant ViewParams &vp [[buffer(0)]]) {
            // A 4-vertex triangle strip, not the usual oversized single triangle:
            // scaling that triangle about the origin drags its hypotenuse
            // (x + y = 2) to (x + y = 2 * scale), which cuts a black wedge out of
            // the top-right corner whenever the picture is letterboxed.
            float2 p[4] = { float2(-1.0, -1.0), float2(1.0, -1.0),
                            float2(-1.0, 1.0), float2(1.0, 1.0) };
            // Scale keeps the picture at its own aspect ratio and leaves black
            // bars instead of stretching it to fill the window.
            float2 q = p[vid] * vp.scale;
            VOut o;
            o.pos = float4(q, 0.0, 1.0);
            o.uv = (q + 1.0) * 0.5;
            o.uv.y = 1.0 - o.uv.y;
            return o;
        }
        struct ColorParams { float fullRange; float tenBit; };
        fragment float4 fmain(VOut in [[stage_in]],
                              texture2d<float> yTex [[texture(0)]],
                              texture2d<float> cTex [[texture(1)]],
                              constant ColorParams &p [[buffer(0)]]) {
            constexpr sampler s(address::clamp_to_edge, filter::linear);
            float y = yTex.sample(s, in.uv).r;
            float2 c = cTex.sample(s, in.uv).rg;
            float yy, cb, cr;
            // Video-range YCbCr needs *both* ranges expanded: luma 16..235 and
            // chroma 16..240 around 128. Scaling only luma (what this used to
            // do) leaves chroma 12% compressed, so every colour comes back
            // duller — pure red lands at (231,6,7) instead of (255,0,0), which
            // is exactly the "色彩不如直连屏" report.
            if (p.tenBit > 0.5) {
                float y10 = y * 1023.0;
                float2 c10 = c * 1023.0;
                if (p.fullRange > 0.5) {
                    yy = y10 / 1023.0;
                    cb = c10.x / 1023.0 - 0.5;
                    cr = c10.y / 1023.0 - 0.5;
                } else {
                    yy = (y10 - 64.0) / (940.0 - 64.0);
                    cb = (c10.x - 512.0) / (960.0 - 64.0);
                    cr = (c10.y - 512.0) / (960.0 - 64.0);
                }
            } else if (p.fullRange > 0.5) {
                yy = y;
                cb = c.x - 0.5;
                cr = c.y - 0.5;
            } else {
                yy = (y - 16.0/255.0) * (255.0/219.0);
                cb = (c.x - 128.0/255.0) * (255.0/224.0);
                cr = (c.y - 128.0/255.0) * (255.0/224.0);
            }
            float r = yy + 1.5748 * cr;
            float g = yy - 0.1873 * cb - 0.4681 * cr;
            float b = yy + 1.8556 * cb;
            return float4(r, g, b, 1.0);
        }
        // T9 hybrid: pass-through presenter for the persistent BGRA texture.
        // Sampling a BGRA8Unorm texture yields float4(r,g,b,a) with standard
        // semantics, so this is a plain copy into the drawable.
        fragment float4 fcopy(VOut in [[stage_in]],
                              texture2d<float> tex [[texture(0)]]) {
            constexpr sampler s(address::clamp_to_edge, filter::linear);
            return tex.sample(s, in.uv);
        }
        """
        let lib = try device.makeLibrary(source: src, options: nil)
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = lib.makeFunction(name: "vmain")
        desc.fragmentFunction = lib.makeFunction(name: "fmain")
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm
        pipeline = try device.makeRenderPipelineState(descriptor: desc)
        // Same vertex shader, no colour maths: draws the persistent texture.
        let copyDesc = MTLRenderPipelineDescriptor()
        copyDesc.vertexFunction = lib.makeFunction(name: "vmain")
        copyDesc.fragmentFunction = lib.makeFunction(name: "fcopy")
        copyDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
        copyPipeline = try device.makeRenderPipelineState(descriptor: copyDesc)
        super.init()
        view.delegate = self
        // The shader outputs whatever primaries the stream carries; the layer
        // tag tells the compositor how to colour-match it. Standard is sRGB,
        // wide is Display P3 — same YCbCr matrix, different primaries.
        (view.layer as? CAMetalLayer)?.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        CVMetalTextureCacheCreate(nil, nil, device, nil, &textureCache)
    }

    /// Set by the stream's format packet: which primaries the shader's output
    /// is in. Changing this does not touch the maths, only the tagging.
    private var colorMode = ColorMode.standard

    func setColorMode(_ mode: ColorMode) {
        guard mode != colorMode else { return }
        colorMode = mode
        let name = mode == .wide ? CGColorSpace.displayP3 : CGColorSpace.sRGB
        (view.layer as? CAMetalLayer)?.colorspace = CGColorSpace(name: name)
        log("render colour: \(mode == .wide ? "Display P3" : "sRGB")")
    }

    func attach(to window: NSWindow) {
        view.frame = window.contentView?.bounds ?? .zero
        view.autoresizingMask = [.width, .height]
        window.contentView = view
    }

    var imageAspect: CGFloat {
        lock.lock(); defer { lock.unlock() }
        return pictureAspect
    }

    func submit(_ pb: CVPixelBuffer, captureLocalMicros: Int64,
                decodedLocalMicros: Int64 = 0) {
        lock.lock()
        pendingVideoDecodes.removeAll { $0.captureLocalMicros == captureLocalMicros }
        latest = pb
        latestCaptureMicros = captureLocalMicros
        pendingDecodedMicros = decodedLocalMicros
        let schedule = !useDisplayLink && !drawScheduled
        if schedule { drawScheduled = true }
        lock.unlock()
        guard schedule else { return }
        scheduleDraw()
    }

    /// `submit`/`submitTiles` run on the VT callback / packet-loop thread;
    /// MTKView only wants main.
    private func scheduleDraw() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock(); self.drawScheduled = false; self.lock.unlock()
            self.view.draw()
        }
    }

    /// Puts popped tile batches back at the head of `pendingTiles` under the
    /// lock: original patch order and per-batch timestamps kept (a concurrent
    /// `submitTiles` appends behind them). Callers: the draw() failure
    /// early-exits — a dropped batch is a permanently stale region in
    /// `baseTexture`, unlike a dropped video frame which the next frame
    /// replaces — and the hybrid serial order, where the patches wait out the
    /// video pass of the same picture (see `hybridPassOrder`).
    private func requeueTiles(_ entries: [(patches: [TilePatch], micros: Int64)]) {
        guard !entries.isEmpty else { return }
        lock.lock()
        // 重排的批次是弹队时刻的旧内容（并发的 submitTiles 追加在它后面），
        // 插回队头即保持到达序；超限时 trim 丢队头也确实丢的是最旧批次。
        pendingTiles = entries + pendingTiles
        pendingTileBytes += entries.reduce(0) { $0 + $1.patches.reduce(0) { $0 + $1.bgra.count } }
        let overflowed = trimPendingTilesLocked()
        lock.unlock()
        if overflowed { notifyTileOverflow() }
    }

    /// Puts a popped raw-tile batch back at the head of `pendingRawTiles`
    /// under the lock (same contract as `requeueTiles`): the draw() early
    /// exits for a busy permit or a missing drawable must not lose blocks —
    /// a dropped raw batch leaves that region stale until the same tile is
    /// sent again. Never called for the stale-batch drop (`.videoOnly`),
    /// which is deliberate: a newer full frame has already replaced the
    /// picture.
    private func requeueRawTiles(_ entries: [(frame: RawTileFrameView, micros: Int64)]) {
        guard !entries.isEmpty else { return }
        lock.lock()
        pendingRawTiles = entries + pendingRawTiles
        pendingRawTileBytes += entries.reduce(0) { $0 + $1.frame.payload.count }
        let overflowed = trimRawTileQueueLocked()
        lock.unlock()
        if overflowed { notifyRawTileOverflow() }
    }

    /// Completion-handler hook: pumps the redraw that a busy-`inFlight` draw
    /// deferred. Runs on the command buffer's completion thread; scheduleDraw
    /// hops to main from there.
    private func pumpDeferredRedraw() {
        lock.lock()
        let needed = redrawOnComplete
        redrawOnComplete = false
        lock.unlock()
        if needed { scheduleDraw() }
    }

    func draw(in view: MTKView) {
        lock.lock()
        let pb = latest
        // T7（2026-12-15 6K 真机残影）：整帧 ProRes/HEVC 会整幅覆盖 baseTexture。
        // 若整帧还在 VT 解码途中，比它新的裸块或 LZ4 贴片先落屏，迟到的整帧
        // 就会把它们盖掉，而服务端 GPU 基线已推进不会再补发——永久残影/混帧。
        // 因此对 pendingTiles 与 pendingRawTiles 施加同等分区护栏：
        //  - 存在比块更新的在途整帧（frame.micros > tile.micros）→ 已过时丢弃；
        //  - 存在更旧/同帧在途整帧（<= tile.micros）→ 留在队列等整帧落屏；
        //  - 无在途整帧 → 立即落屏。
        let pendingVideo = pendingVideoDecodes.map(\.captureLocalMicros)
        let tilePartition = Self.partitionTiles(pendingTiles, pendingVideoMicros: pendingVideo)
        pendingTiles = tilePartition.held
        let tileEntries = tilePartition.ready
        let tiles = tileEntries.flatMap(\.patches)
        let tileMicros = tileEntries.map(\.micros).max() ?? 0
        pendingTileBytes = pendingTiles.reduce(0) { $0 + $1.patches.reduce(0) { $0 + $1.bgra.count } }
        let partition = Self.partitionRawTiles(pendingRawTiles, pendingVideoMicros: pendingVideo)
        pendingRawTiles = partition.held
        let rawEntries = partition.ready
        let rawFrames = rawEntries.map(\.frame)
        let rawMicros = rawEntries.map(\.micros).max() ?? 0
        pendingRawTileBytes = pendingRawTiles.reduce(0) { $0 + $1.frame.payload.count }
        guard pb != nil || !tiles.isEmpty || !rawFrames.isEmpty else { lock.unlock(); return }
        // A video frame and tile patches can be pending together; the video
        // frame is the later picture, so it wins the latency accounting (the
        // hybrid pass order below makes the same call for the pixels).
        let captureMicros = pb != nil ? latestCaptureMicros : (tiles.isEmpty ? rawMicros : tileMicros)
        // Clear on read: a tiles-only draw must not charge the previous video
        // frame's decode time to this batch's presentGap/submitWait metrics.
        let decodedMicros = pendingDecodedMicros
        pendingDecodedMicros = 0
        latest = nil
        let base = baseTexture
        lock.unlock()
        let drawStartedMicros = Int64(Date().timeIntervalSince1970 * 1_000_000)

        guard inFlight.wait(timeout: .now()) == .success else {
            // Both drawable permits are busy. Give the tiles back and let the
            // executing command buffer's completion handler pump the redraw —
            // rescheduling here would spin the main thread until a permit
            // frees. A dropped video frame self-heals on the next one; a
            // dropped patch batch would leave that region of `baseTexture`
            // stale until the same tile is decoded again.
            requeueTiles(tileEntries)
            requeueRawTiles(rawEntries)
            lock.lock(); redrawOnComplete = true; lock.unlock()
            return
        }
        guard let drawable = view.currentDrawable,
              let rpd = view.currentRenderPassDescriptor,
              let cache = textureCache,
              let cmd = queue.makeCommandBuffer() else {
            inFlight.signal()
            // The permit is back on the table, so a direct reschedule is safe
            // here (draw() re-runs only after this call returns to main).
            if !tileEntries.isEmpty || !rawFrames.isEmpty {
                requeueTiles(tileEntries)
                requeueRawTiles(rawEntries)
                scheduleDraw()
            }
            return
        }

        // T9 hybrid: patches + video frames land in the persistent texture,
        // then it is presented. The pre-T9 path below is untouched. T3
        // gpu-raw rides the same texture through GPU blit (see drawHybrid).
        if let base {
            drawHybrid(base: base, tileEntries: tileEntries, pb: pb,
                       rawEntries: rawEntries, rawMicros: rawMicros,
                       view: view, cmd: cmd,
                       drawable: drawable, captureMicros: captureMicros,
                       tileMicros: tileMicros, decodedMicros: decodedMicros,
                       drawStartedMicros: drawStartedMicros)
            return
        }

        guard let pb,
              let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else {
            inFlight.signal()
            return
        }
        guard CVPixelBufferGetPlaneCount(pb) >= 2 else {
            log("render: non-planar pixel buffer format \(CVPixelBufferGetPixelFormatType(pb))")
            enc.endEncoding()
            cmd.present(drawable)
            cmd.addCompletedHandler { [inFlight, weak self] _ in
                inFlight.signal()
                self?.pumpDeferredRedraw()
            }
            cmd.commit()
            return
        }
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        let cw = CVPixelBufferGetWidthOfPlane(pb, 1)
        let ch = CVPixelBufferGetHeightOfPlane(pb, 1)
        let fmt = CVPixelBufferGetPixelFormatType(pb)
        let is10 = fmt == kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange || fmt == kCVPixelFormatType_422YpCbCr10BiPlanarFullRange
        let isFull = fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange || fmt == kCVPixelFormatType_422YpCbCr8BiPlanarFullRange || fmt == kCVPixelFormatType_422YpCbCr10BiPlanarFullRange
        var yRef: CVMetalTexture?
        var cRef: CVMetalTexture?
        let yStatus = CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, is10 ? .r16Unorm : .r8Unorm, w, h, 0, &yRef)
        let cStatus = CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, is10 ? .rg16Unorm : .rg8Unorm, cw, ch, 1, &cRef)
        if !loggedTexture {
            loggedTexture = true
            log("render texture fmt=0x\(String(fmt, radix: 16)) is10=\(is10) planes=\(CVPixelBufferGetPlaneCount(pb)) ioSurface=\(CVPixelBufferGetIOSurface(pb) != nil) yStatus=\(yStatus) cStatus=\(cStatus) size=\(w)x\(h) chroma=\(cw)x\(ch)")
        }
        guard let yRef, let cRef,
              let yTex = CVMetalTextureGetTexture(yRef),
              let cTex = CVMetalTextureGetTexture(cRef) else {
            enc.endEncoding()
            cmd.present(drawable)
            cmd.addCompletedHandler { [inFlight, weak self] _ in
                inFlight.signal()
                self?.pumpDeferredRedraw()
            }
            cmd.commit()
            return
        }

        let viewAspect = Float(view.drawableSize.width / max(1, view.drawableSize.height))
        let imgAspect = Float(w) / Float(max(1, h))
        var viewParams = ViewParams(scale: SIMD2<Float>(1, 1))
        if viewAspect > imgAspect {
            viewParams.scale.x = imgAspect / viewAspect
        } else {
            viewParams.scale.y = viewAspect / imgAspect
        }
        lock.lock(); pictureAspect = CGFloat(imgAspect); lock.unlock()

        var params = ColorParams(fullRange: isFull ? 1.0 : 0.0, tenBit: is10 ? 1.0 : 0.0)
        enc.setRenderPipelineState(pipeline)
        enc.setVertexBytes(&viewParams, length: MemoryLayout<ViewParams>.size, index: 0)
        enc.setFragmentTexture(yTex, index: 0)
        enc.setFragmentTexture(cTex, index: 1)
        enc.setFragmentBytes(&params, length: MemoryLayout<ColorParams>.size, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        enc.endEncoding()
        cmd.present(drawable)
        // Retain the decoded CVPixelBuffer and the CVMetalTexture wrappers until
        // the GPU has finished sampling them. Without this the local refs die at
        // the end of draw(): the pixel buffer goes back to VideoToolbox's pool
        // and can be overwritten while fmain is still reading its planes.
        cmd.addCompletedHandler { [inFlight, weak self, pb, yRef, cRef] _ in
            if let self {
                let ms = Double(Int64(Date().timeIntervalSince1970 * 1_000_000) - drawStartedMicros) / 1000
                self.lock.lock()
                self.drawTimes.append(ms)
                if self.drawTimes.count > 20_000 { self.drawTimes.removeFirst(self.drawTimes.count - 20_000) }
                self.lock.unlock()
            }
            inFlight.signal()
            self?.pumpDeferredRedraw()
        }
        cmd.commit()
        recordFrameMetrics(captureMicros: captureMicros, decodedMicros: decodedMicros,
                           drawStartedMicros: drawStartedMicros)
    }

    /// Which passes a hybrid draw runs, decided from the two capture
    /// timestamps (server wall clock at capture; `nil` = that path has no
    /// frame in this draw). Pure; pinned by DirtyRectCodecTests. Tile patches
    /// ride the same GPU blit mechanism as gpu-raw's raw tiles, so a video
    /// frame and newer patches land on the same presented frame.
    enum HybridPassOrder: Equatable {
        /// A decoded frame and tile patches are both pending and the patches
        /// are not older than the frame — the common refine case. ONE command
        /// buffer runs the video pass, then the tile blit, then the present
        /// pass; GPU executes encoders in encoding order, so the patches land
        /// on top of that very frame and reach the screen in the same present.
        case videoThenTileBlit
        /// The frame is strictly newer than every pending patch (just
        /// switched back to the video path): the full-screen pass below
        /// semantically replaces the picture, so the stale patches are
        /// dropped, not requeued.
        case videoOnly
        /// Patches only this draw: tile blit + present.
        case tileBlitOnly
    }

    static func hybridPassOrder(captureMicros: Int64?, tileMicros: Int64?) -> HybridPassOrder {
        switch (captureMicros, tileMicros) {
        case (let c?, let t?):
            // Equal timestamps still count the patch as "not older": the blit
            // is encoded after the video pass, so applying both is exactly
            // right (no requeue dance needed).
            return t >= c ? .videoThenTileBlit : .videoOnly
        case (_?, nil):
            return .videoOnly
        case (nil, _):
            return .tileBlitOnly
        }
    }

    /// Which passes a gpu-raw draw runs — the GPU-blit sibling of
    /// `hybridPassOrder`, decided from the same pair of capture timestamps
    /// (server wall clock at capture; `nil` = that path has no frame in this
    /// draw). Pure; pinned by RawTileRendererTests.
    enum HybridRawPassOrder: Equatable {
        /// A ProRes fallback frame and raw tiles are both pending and the
        /// tiles are not older than the frame: ONE command buffer runs the
        /// video pass (YCbCr→BGRA into baseTexture), then — after that
        /// encoder ends — the raw-tile blit, then the present pass. GPU
        /// executes a command buffer's encoders in encoding order, so the
        /// blit lands on top of the frame and reaches the screen in the same
        /// present. This is why the blit replaces a CPU `replace(region:)`:
        /// a CPU write cannot order against an encoded pass, while the blit
        /// runs in the same command buffer. `hybridPassOrder` now uses the
        /// same GPU blit for LZ4 tile patches.
        case videoThenRawBlit
        /// The ProRes frame is strictly newer than every pending raw tile (the
        /// dirty area blew the tile budget and the server fell back to a full
        /// frame): the full-screen pass semantically replaces the picture, so
        /// the stale tiles are dropped, not requeued.
        case videoOnly
        /// Raw tiles only this draw: blit + present.
        case rawBlitOnly
    }

    /// T7（2026-12-15 6K 真机残影）纯函数：按在途整帧（VT 解码中，尚未落屏）
    /// 的采集时间划分待落屏裸块批次：
    ///  - 存在比裸块更新的在途整帧（v > raw）→ 裸块已被更新整帧覆盖，丢弃；
    ///  - 存在更旧或同刻的在途整帧（v <= raw）→ 裸块等待该整帧落屏后按
    ///    videoThenRawBlit 顺序叠加，留在 held；
    ///  - 无在途整帧 → 立即可落屏（ready）。
    static func partitionRawTiles(
        _ entries: [(frame: RawTileFrameView, micros: Int64)],
        pendingVideoMicros: [Int64]
    ) -> (ready: [(frame: RawTileFrameView, micros: Int64)],
          held: [(frame: RawTileFrameView, micros: Int64)]) {
        guard !pendingVideoMicros.isEmpty else { return (entries, []) }
        var ready: [(frame: RawTileFrameView, micros: Int64)] = []
        var held: [(frame: RawTileFrameView, micros: Int64)] = []
        for e in entries {
            if pendingVideoMicros.contains(where: { $0 > e.micros }) { continue }
            if pendingVideoMicros.contains(where: { $0 <= e.micros }) { held.append(e) }
            else { ready.append(e) }
        }
        return (ready, held)
    }

    /// 与 `partitionRawTiles` 同构的 LZ4 贴片分区纯函数（护栏覆盖
    /// `auto-hybrid-prores` 与 `hybrid*`）：存在更新在途整帧则丢弃过期贴片，
    /// 存在更旧/同刻在途整帧则暂缓，避免迟到的 ProRes 整帧整幅覆写新贴片。
    static func partitionTiles(
        _ entries: [(patches: [TilePatch], micros: Int64)],
        pendingVideoMicros: [Int64]
    ) -> (ready: [(patches: [TilePatch], micros: Int64)],
          held: [(patches: [TilePatch], micros: Int64)]) {
        guard !pendingVideoMicros.isEmpty else { return (entries, []) }
        var ready: [(patches: [TilePatch], micros: Int64)] = []
        var held: [(patches: [TilePatch], micros: Int64)] = []
        for e in entries {
            if pendingVideoMicros.contains(where: { $0 > e.micros }) { continue }
            if pendingVideoMicros.contains(where: { $0 <= e.micros }) { held.append(e) }
            else { ready.append(e) }
        }
        return (ready, held)
    }

    static func hybridRawPassOrder(captureMicros: Int64?, rawMicros: Int64?) -> HybridRawPassOrder {
        switch (captureMicros, rawMicros) {
        case (let c?, let t?):
            // Equal timestamps still count the tiles as "not older": the blit
            // is encoded after the video pass, so applying both in one buffer
            // is exactly right (no requeue dance needed).
            return t >= c ? .videoThenRawBlit : .videoOnly
        case (_?, nil):
            return .videoOnly
        case (nil, _):
            return .rawBlitOnly
        }
    }

    /// T9 hybrid draw, passes selected by `hybridPassOrder` / `hybridRawPassOrder`:
    /// 1) the latest decoded video frame is rendered into the persistent texture
    /// (YCbCr→BGRA offscreen pass), 2) lossless LZ4 tile patches are GPU-blitted
    /// after the video encoder ends, 3) pending gpu-raw frames are GPU-blitted
    /// (T3; codec-exclusive with tiles, same placement), 4) the texture is
    /// presented. Video and patches (or raw tiles) share one command buffer and
    /// one present. Both sub-modes feed one target, so a switch is seamless.
    private func drawHybrid(base: MTLTexture, tileEntries: [(patches: [TilePatch], micros: Int64)], pb: CVPixelBuffer?,
                            rawEntries: [(frame: RawTileFrameView, micros: Int64)], rawMicros: Int64,
                            view: MTKView, cmd: MTLCommandBuffer, drawable: any MTLDrawable,
                            captureMicros: Int64, tileMicros: Int64,
                            decodedMicros: Int64, drawStartedMicros: Int64) {
        let tiles = tileEntries.flatMap(\.patches)
        let order = Self.hybridPassOrder(captureMicros: pb != nil ? captureMicros : nil,
                                         tileMicros: tiles.isEmpty ? nil : tileMicros)
        // P1：pb 来自 VideoToolbox 的像素缓冲池，CVMetalTexture 只是包着它
        // 底层 IOSurface 的包装视图。命令提交后若本函数立刻释放 pb/yRef/cRef，
        // 库可以在 GPU 的 fmain 还在采样色度平面时把缓冲复写——画面会出现
        // 高饱和洋红/绿色块。所有完成回调都显式捕获这三个引用，GPU 完成后
        // 才允许释放。
        var yRef: CVMetalTexture?
        var cRef: CVMetalTexture?
        // 1. Latest decoded video frame → same texture. Full-coverage quad
        // (scale 1), same colour-conversion shader as the legacy path.
        if let pb {
            if CVPixelBufferGetPlaneCount(pb) >= 2, let cache = textureCache {
                let w = CVPixelBufferGetWidth(pb)
                let h = CVPixelBufferGetHeight(pb)
                let cw = CVPixelBufferGetWidthOfPlane(pb, 1)
                let ch = CVPixelBufferGetHeightOfPlane(pb, 1)
                let fmt = CVPixelBufferGetPixelFormatType(pb)
                let is10 = fmt == kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange || fmt == kCVPixelFormatType_422YpCbCr10BiPlanarFullRange
                let isFull = fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange || fmt == kCVPixelFormatType_422YpCbCr8BiPlanarFullRange || fmt == kCVPixelFormatType_422YpCbCr10BiPlanarFullRange
                CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, is10 ? .r16Unorm : .r8Unorm, w, h, 0, &yRef)
                CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, is10 ? .rg16Unorm : .rg8Unorm, cw, ch, 1, &cRef)
                if let yTex = yRef.flatMap(CVMetalTextureGetTexture),
                   let cTex = cRef.flatMap(CVMetalTextureGetTexture) {
                    let off = MTLRenderPassDescriptor()
                    off.colorAttachments[0].texture = base
                    off.colorAttachments[0].loadAction = .dontCare
                    off.colorAttachments[0].storeAction = .store
                    if let enc = cmd.makeRenderCommandEncoder(descriptor: off) {
                        var full = ViewParams(scale: SIMD2<Float>(1, 1))
                        var params = ColorParams(fullRange: isFull ? 1.0 : 0.0, tenBit: is10 ? 1.0 : 0.0)
                        enc.setRenderPipelineState(pipeline)
                        enc.setVertexBytes(&full, length: MemoryLayout<ViewParams>.size, index: 0)
                        enc.setFragmentTexture(yTex, index: 0)
                        enc.setFragmentTexture(cTex, index: 1)
                        enc.setFragmentBytes(&params, length: MemoryLayout<ColorParams>.size, index: 0)
                        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                        enc.endEncoding()
                    }
                } else {
                    log("render: hybrid video upload skipped (texture cache miss)")
                }
            } else {
                log("render: hybrid non-planar pixel buffer \(CVPixelBufferGetPixelFormatType(pb)) skipped")
            }
        }
        // 2. Lossless LZ4 tile patches → the same texture via GPU blit. The
        // blit is encoded after the video pass and before the present pass, so
        // GPU order is video → patch → present within ONE command buffer.
        // CPU only writes the staging buffer; it never writes `base` while an
        // earlier command buffer (inFlight up to 2) may still be reading it.
        // `.videoOnly` means the frame is strictly newer: stale patches drop.
        if order != .videoOnly, !tiles.isEmpty {
            if !tileUploader.apply(patches: tiles, to: base, cmd: cmd) {
                // staging 分配/编码器创建失败：绝不静默丢块。整批退回队头，
                // 置 redrawOnComplete 让本命令的完成回调泵一次重试。
                requeueTiles(tileEntries)
                lock.lock(); redrawOnComplete = true; lock.unlock()
                // fall through: present whatever `base` already holds.
            }
        }
        // 3 gpu-raw 裸块（T3）：GPU blit 排在视频 pass 编码器之后、呈屏
        // 编码器之前。同一 command buffer 的编码器按编码顺序在 GPU 上执行，
        // 裸块因此严格叠在同一帧的 ProRes 整帧之上、compositor 采样之前——
        // 单帧完成。
        if !rawEntries.isEmpty {
            let rawOrder = Self.hybridRawPassOrder(captureMicros: pb != nil ? captureMicros : nil,
                                                   rawMicros: rawEntries.map(\.micros).max() ?? rawMicros)
            switch rawOrder {
            case .videoOnly:
                break   // 回退整帧严格更新：旧裸块语义上已被覆盖，直接丢弃
            case .videoThenRawBlit, .rawBlitOnly:
                for (idx, entry) in rawEntries.enumerated() {
                    guard rawUploader.apply(frame: entry.frame, to: base, cmd: cmd) else {
                        // T5(P1)：staging 分配/编码器创建失败时绝不静默丢块。
                        // 把本帧及后续未应用帧放回队列头（已应用帧已编进本
                        // command buffer，不受影响），置 redrawOnComplete 让
                        // 完成回调泵一次重试。
                        requeueRawTiles(Array(rawEntries[idx...]))
                        lock.lock(); redrawOnComplete = true; lock.unlock()
                        break
                    }
                }
            }
        }
        // 4. Present the persistent texture at the stream's aspect ratio.
        let viewAspect = Float(view.drawableSize.width / max(1, view.drawableSize.height))
        let imgAspect = Float(base.width) / Float(max(1, base.height))
        var viewParams = ViewParams(scale: SIMD2<Float>(1, 1))
        if viewAspect > imgAspect {
            viewParams.scale.x = imgAspect / viewAspect
        } else {
            viewParams.scale.y = viewAspect / imgAspect
        }
        lock.lock(); pictureAspect = CGFloat(imgAspect); lock.unlock()
        guard let rpd = view.currentRenderPassDescriptor,
              let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else {
            cmd.present(drawable)
            cmd.addCompletedHandler { [inFlight, weak self, pb, yRef, cRef] _ in
                inFlight.signal()
                self?.pumpDeferredRedraw()
            }
            cmd.commit()
            return
        }
        enc.setRenderPipelineState(copyPipeline)
        enc.setVertexBytes(&viewParams, length: MemoryLayout<ViewParams>.size, index: 0)
        enc.setFragmentTexture(base, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        enc.endEncoding()
        cmd.present(drawable)
        cmd.addCompletedHandler { [inFlight, weak self, pb, yRef, cRef] _ in
            if let self {
                let ms = Double(Int64(Date().timeIntervalSince1970 * 1_000_000) - drawStartedMicros) / 1000
                self.lock.lock()
                self.drawTimes.append(ms)
                if self.drawTimes.count > 20_000 { self.drawTimes.removeFirst(self.drawTimes.count - 20_000) }
                self.lock.unlock()
            }
            inFlight.signal()
            self?.pumpDeferredRedraw()
        }
        cmd.commit()
        recordFrameMetrics(captureMicros: captureMicros, decodedMicros: decodedMicros,
                           drawStartedMicros: drawStartedMicros)
    }

    /// Shared capture→present bookkeeping (both draw paths). Runs after the
    /// command buffer is committed.
    private func recordFrameMetrics(captureMicros: Int64, decodedMicros: Int64, drawStartedMicros: Int64) {
        let nowMicros = Int64(Date().timeIntervalSince1970 * 1_000_000)
        let latency = Double(nowMicros - captureMicros) / 1000.0
        lock.lock()
        if captureMicros > 0 && latency > 0 && latency < 10_000 {
            latencies.append(latency)
            winLatencies.append(latency)
            // Lifetime buffers are sorted on the main thread in report(): keep
            // them bounded so a session left open for hours does not grow (and
            // does not stall the UI when it finally reports).
            if latencies.count > 20_000 { latencies.removeFirst(latencies.count - 20_000) }
            if winLatencies.count > 20_000 { winLatencies.removeFirst(winLatencies.count - 20_000) }
        }
        if decodedMicros > 0 {
            let gap = Double(nowMicros - decodedMicros) / 1000.0
            let wait = Double(drawStartedMicros - decodedMicros) / 1000.0
            if gap >= 0 && gap < 1_000 {
                presentGaps.append(gap)
                if presentGaps.count > 20_000 { presentGaps.removeFirst(presentGaps.count - 20_000) }
            }
            if wait >= 0 && wait < 1_000 {
                submitWait.append(wait)
                if submitWait.count > 20_000 { submitWait.removeFirst(submitWait.count - 20_000) }
            }
        }
        frames += 1
        winFrames += 1
        if firstAt == 0 { firstAt = DispatchTime.now().uptimeNanoseconds }
        lock.unlock()
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func report() {
        // Copy under the lock: draw() keeps appending from the render thread,
        // and reading the array outside the lock raced with it.
        lock.lock()
        let f = frames, first = firstAt
        let sorted = latencies.sorted()
        let budget = Self.budgetMs
        let tileDrops = pendingTilesDropped
        lock.unlock()
        let e = first > 0 ? Double(DispatchTime.now().uptimeNanoseconds - first) / 1e9 : 0
        let p50 = sorted.isEmpty ? 0 : sorted[sorted.count / 2]
        let p95 = sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int((Double(sorted.count) * 0.95).rounded(.up)) - 1)]
        let maxv = sorted.last ?? 0
        log(String(format: "render frames=%d elapsed=%.2fs fps=%.1f drawable=%.0fx%.0f latency p50=%.1fms p95=%.1fms max=%.1fms",
                   f, e, e > 0 ? Double(f) / e : 0,
                   view.drawableSize.width, view.drawableSize.height, p50, p95, maxv))
        logSplit()
        log(String(format: "SLO windows hit=%d/%d (%.0f%%) budget=%.0fms tierBreaches=%d",
                   sloHits, sloWindows,
                   sloWindows > 0 ? Double(sloHits) / Double(sloWindows) * 100 : 0,
                   budget, tierBreaches))
        if p95 > budget { log("WARNING: capture→present P95 \(String(format: "%.1f", p95))ms exceeds tier budget \(String(format: "%.0f", budget))ms") }
        if tileDrops > 0 {
            log("render tiles dropped=\(tileDrops) patches (pendingTile queue overflow)")
        }
    }

    /// decode→submit gap and its queueing part; called by both the 60 s window
    /// line and the exit report so the split shows up in normal logs.
    private func logSplit() {
        lock.lock()
        let gaps = presentGaps.sorted()
        let waits = submitWait.sorted()
        presentGaps.removeAll(keepingCapacity: true)
        submitWait.removeAll(keepingCapacity: true)
        lock.unlock()
        guard !gaps.isEmpty else { return }
        let g95 = gaps[min(gaps.count - 1, Int((Double(gaps.count) * 0.95).rounded(.up)) - 1)]
        let w95 = waits.isEmpty ? 0 : waits[min(waits.count - 1, Int((Double(waits.count) * 0.95).rounded(.up)) - 1)]
        log(String(format: "render split decode→submit p95=%.1fms (queue wait p95=%.1fms) pumped=%@",
                   g95, w95, useDisplayLink ? "no" : "yes"))
    }

    /// Per-interval line for long runs: each call covers the frames drawn since
    /// the previous call, so drift shows up as a series of 60s windows.
    func reportWindow() {
        lock.lock()
        let now = DispatchTime.now().uptimeNanoseconds
        let start = winStart == 0 ? now : winStart
        let f = winFrames
        let sorted = winLatencies.sorted()
        let draws = drawTimes.sorted()
        drawTimes.removeAll(keepingCapacity: true)
        winFrames = 0
        winLatencies.removeAll(keepingCapacity: true)
        winStart = now
        let total = frames
        let tileDrops = pendingTilesDropped - reportedTilesDropped
        reportedTilesDropped = pendingTilesDropped
        lock.unlock()

        let budget = Self.budgetMs
        let e = Double(now - start) / 1e9
        let p50 = sorted.isEmpty ? 0 : sorted[sorted.count / 2]
        let p95 = sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int((Double(sorted.count) * 0.95).rounded(.up)) - 1)]
        let maxv = sorted.last ?? 0
        logSplit()
        let d50 = draws.isEmpty ? 0 : draws[draws.count / 2]
        let d95 = draws.isEmpty ? 0 : draws[min(draws.count - 1, Int((Double(draws.count) * 0.95).rounded(.up)) - 1)]
        log(String(format: "render.win elapsed=%.1fs frames=%d total=%d fps=%.1f drawable=%.0fx%.0f p50=%.1fms p95=%.1fms max=%.1fms gpu p50=%.1fms p95=%.1fms budget=%.0fms",
                   e, f, total, e > 0 ? Double(f) / e : 0,
                   view.drawableSize.width, view.drawableSize.height, p50, p95, maxv, d50, d95, budget))
        lock.lock()
        if sorted.count > 0 {
            sloWindows += 1
            if p95 <= budget { sloHits += 1 }
            if p95 > budget { tierBreaches += 1 }
        }
        lock.unlock()
        if sorted.count > 0 && p95 > budget {
            log("WARNING: window P95 \(String(format: "%.1f", p95))ms exceeds the \(String(format: "%.0f", budget))ms GUI SLO")
        }
        if f == 0 {
            log("WARNING: window drew 0 frames (display asleep, occluded, or decoder stalled)")
        }
        if tileDrops > 0 {
            log("render.tiles dropped=\(tileDrops) patches (pendingTile queue overflow)")
        }
    }
}

final class RenderSession: NSObject, NSApplicationDelegate {
    static let shared = RenderSession()
    private var window: NSWindow?
    private(set) var renderer: Renderer?
    private var modeSwitcher = DisplayModeSwitcher()
    private var switchedMode = false
    var decoder: VideoDecoder?
    private(set) var inputCapture: InputCapture?
    private var statsTimer: DispatchSourceTimer?
    private var activity: NSObjectProtocol?

    func stopInput() {
        inputCapture?.stop()
        inputCapture = nil
    }

    func restartInput(transport: SessionTransport, audioSelected: Bool = false) {
        stopInput()
        startInput(transport: transport, audioSelected: audioSelected)
    }

    func startInput(transport: SessionTransport, audioSelected: Bool = false) {
        guard inputCapture == nil else { return }
        let cap = InputCapture(transport: transport, audioSelected: audioSelected)
        if cap.start() {
            inputCapture = cap
        } else {
            log("input: not started")
        }
    }

    func start(switchMode: Bool) {
        guard let device = MTLCreateSystemDefaultDevice() else { fatalError("no Metal device") }
        // The server and pattern modes already assert this; the render client did
        // not, so macOS was free to sleep the display mid-run, which stalls
        // MTKView and silently zeroes the render leg of a long test.
        // 仅 CLI 无人值守长跑使用，勿与 GUI 客户端会话统一。
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleDisplaySleepDisabled, .latencyCritical],
            reason: "boltkvm client render"
        )
        do {
            let r = try Renderer(device: device)
            renderer = r
            let screen = NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 3840, height: 2160)
            let w = NSWindow(contentRect: screen, styleMask: [.borderless], backing: .buffered, defer: false)
            w.isOpaque = true
            w.backgroundColor = .black
            w.level = .screenSaver
            w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
            r.attach(to: w)
            window = w
            NSApplication.shared.presentationOptions = [.hideDock, .hideMenuBar]
            w.orderFrontRegardless()
            w.makeKeyAndOrderFront(nil)
            NSApplication.shared.activate(ignoringOtherApps: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                NSApplication.shared.activate(ignoringOtherApps: true)
                w.orderFrontRegardless()
            }
            if switchMode {
                switchedMode = modeSwitcher.switchTo4K1x()
                w.setFrame(NSScreen.main?.frame ?? screen, display: true)
            }
            r.view.needsDisplay = true
            w.displayIfNeeded()
            let mode = CGDisplayCopyDisplayMode(CGMainDisplayID())
            let env = ProcessInfo.processInfo.environment
            let syncEffective = (env["BOLTKVM_DISPLAY_SYNC"] ?? "1") != "0"
            log("render window ready drawable=\(r.view.drawableSize.width)x\(r.view.drawableSize.height) switched=\(switchedMode) display=\(mode?.width ?? 0)x\(mode?.height ?? 0)@\(mode?.refreshRate ?? 0)Hz pref=\(env["BOLTKVM_PREFERRED_FPS"] ?? "60") sync=\(syncEffective ? 1 : 0)")
            // 60s cadence: one line per minute makes an 8h run a readable
            // series (fps/P95 drift, input liveness) instead of a single tail.
            let t = DispatchSource.makeTimerSource(queue: .main)
            t.schedule(deadline: .now() + 60, repeating: 60)
            t.setEventHandler { [weak self] in
                guard let self else { return }
                self.renderer?.reportWindow()
                if let cap = self.inputCapture {
                    log("input.win sent=\(cap.sentEvents) tapDisabled=\(cap.tapDisabledCount)")
                } else {
                    log("input.win active=0")
                }
            }
            t.resume()
            statsTimer = t
        } catch {
            log("renderer init failed: \(error)")
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        statsTimer?.cancel()
        statsTimer = nil
        inputCapture?.stop()
        if switchedMode { modeSwitcher.restore() }
        renderer?.report()
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
    }
}
