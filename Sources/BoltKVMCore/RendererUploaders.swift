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
