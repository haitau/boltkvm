import Foundation
import CoreMedia
import CoreVideo

/// gpu-raw 帧通路（T4）：首帧 ProRes 锚定、GPU 脏块 diff/分片发送、
/// overflow/ringBusy 回退 ProRes 422、会话拆解。从 Server.swift 拆出，与
/// Server+Hybrid.swift 对称；hevc/prores/hybrid 会话不经过这里。
///
/// 防漏块不变量（lead 裁定）：`prevTex`（differ 的 GPU 基线）只在两种情况
/// 下推进——(1) `.overflow`/`.ringBusy` 回退了 ProRes 整帧（整幅覆盖，基线
/// 必须跟上）；(2) 一帧裸块的**全部分片**都成功入队 `sendQueue`。任何一条
/// 分片被 `closed`/`sendByteCap` 拥塞丢弃时基线原地不动，下一帧 diff 会对
/// 着旧基线重新检出同一批脏块并重发——代价是重复发送，绝不永久花屏。
extension Server {
    // MARK: gpu-raw frame path

    /// SCStream 屏幕帧的 gpu-raw 入口（capture 队列线程调用；Server.stream
    /// 已做 feedTimes 打点与 captured 计数）。
    func handleGpuRawFrame(pb: CVPixelBuffer, pts: CMTime) {
        // 首帧惰性创建 differ（Metal 设备 + 4 槽环形 MTLBuffer）。
        if gpuRawDiffer == nil {
            gpuRawDiffer = GpuDirtyTileDiffer(width: captureWidth, height: captureHeight)
            if gpuRawDiffer == nil {
                // 无 Metal（理论路径）：整场会话留在 ProRes 整帧路。
                log("gpu-raw: Metal differ unavailable; staying on ProRes frames")
                lock.lock(); gpuRawProResFrames += 1; lock.unlock()
                encodeWithVideoToolbox(pb: pb, pts: pts)
                return
            }
        }
        guard let differ = gpuRawDiffer else { return }

        // 首帧锚定：先发一帧 ProRes 整帧打底（客户端 baseTexture 有整幅
        // 内容，后续裸块才不会贴在黑底上），同时把 GPU 基线指向本帧。
        // T5(P1)：只有 ProRes 真正投递进编码器才 seed 基线——encode 被
        // inFlight 拥塞/session 缺席丢弃时本帧从未到达客户端，基线指向它
        // 会让静态画面永久卡在旧内容；锚定失败则下一帧重试。
        if !gpuRawHasBaseline {
            if encodeWithVideoToolbox(pb: pb, pts: pts) {
                lock.lock(); gpuRawProResFrames += 1; lock.unlock()
                if differ.seedBaseline(pixelBuffer: pb) {
                    gpuRawHasBaseline = true
                }
            }
            return
        }

        let result = differ.diff(pixelBuffer: pb)
        switch result {
        case .noChange:
            // 0 字节发送：本帧的 feedTimes 条目没有 VT 回调来取，这里消费。
            lock.lock()
            feedTimes.removeValue(forKey: Int64(pts.value))
            lock.unlock()
            return
        case .overflow, .ringBusy:
            // 脏区超预算 / 环形槽被在途分片占满：回退 ProRes 422 整帧，仅当
            // 帧真正投递进编码器时把基线**直接 seed 到本帧**（整幅覆盖，
            // prevTex 不跟上下一帧还会溢出）。T5(P1) 两条红线：
            // 1) 不用 commitBaseline()——.ringBusy 下 diff 在抢槽阶段就返回，
            //    pendingPB 还停在更早的帧，commit 会把旧帧刷进 prevTex，
            //    基线与客户端刚收到的 ProRes 帧错位；
            // 2) encode 被丢弃时基线原地不动（画面从未到达客户端），
            //    下一帧 diff 对旧基线重试，绝不永久花屏。
            if encodeWithVideoToolbox(pb: pb, pts: pts) {
                lock.lock(); gpuRawProResFrames += 1; lock.unlock()
                differ.seedBaseline(pixelBuffer: pb)
            }
            return
        case .tiles(let lease, let tileCount, _, _):
            // 先排空在途异步 ProRes（防乱序覆盖）：VT 编码是异步回调，裸块
            // 分片若插队到在途 ProRes 帧之前，旧有损像素会盖掉新裸块。仅
            // wait 成功才配对 signal()；超时绝不 signal（防 semaphore 许可
            // 计数从 1 膨胀到 2），丢弃本帧裸块且不推进 prevTex——下一帧
            // diff 自动重发这批脏块。
            guard inFlight.wait(timeout: .now() + 0.05) == .success else {
                lock.lock(); rawTilesDropped += tileCount; lock.unlock()
                log("gpu-raw: in-flight ProRes drain timed out; holding baseline for re-diff")
                return
            }
            inFlight.signal()
            // 与 tile 路相同的时延口径：采集时戳做 ptsMicros，本帧的
            // feedTimes 条目由本路消费（不再有 VT 回调来取它）。
            var micros = Int64(Date().timeIntervalSince1970 * 1_000_000)
            lock.lock()
            if let feed = feedTimes.removeValue(forKey: Int64(pts.value)) {
                latencySum += Double(DispatchTime.now().uptimeNanoseconds - feed.host) / 1e6
                latencyCount += 1
                micros = feed.wall
            }
            lock.unlock()
            let chunks = lease.makeChunkPayloads(maxTilesPerChunk: RawTileLayout.maxTilesPerChunk)
            let enqueued = enqueueRawTileChunks(chunks, ptsMicros: micros)
            if enqueued == chunks.count {
                // 全部分片入队成功：基线推进到本帧。Data 的 deallocator 在
                // 分片发完释放时归还环形槽。
                differ.commitBaseline()
            } else {
                // 拥塞丢弃：基线不动，下一帧 diff 重发同一批脏块。
                lock.lock(); rawTilesDropped += tileCount; lock.unlock()
                log("gpu-raw: send queue congested, tile chunks dropped; baseline held for re-diff")
            }
        }
    }

    /// 裸块分片入队（closed / sendByteCap 门禁与 frame/tile 路一致）。返回
    /// 成功入队的分片数；分片 Data 由环形槽的 MTLBuffer 零拷贝切片而来，
    /// `send(header:payload:)` 同步消费字节（sendLock 下写 socket / QUIC
    /// 引用计数持有），释放时经 ticket 归还槽位。
    private func enqueueRawTileChunks(_ chunks: [Data], ptsMicros: Int64) -> Int {
        var enqueued = 0
        for chunk in chunks {
            let length = chunk.count
            lock.lock()
            if closed {
                lock.unlock()
                return enqueued
            }
            if queuedBytes + length > sendByteCap {
                lock.unlock()
                continue
            }
            queuedBytes += length
            lock.unlock()
            let header = PacketHeader(type: .rawTileFrame, flags: 0, ptsMicros: ptsMicros,
                                      payloadLength: UInt32(length))
            sendQueue.async { [weak self] in
                guard let self else { return }
                do {
                    try self.connection.send(header: header, payload: chunk)
                    let tiles = (length - RawTileLayout.headerBytes)
                        / (RawTileLayout.coordBytes + RawTileLayout.tileByteCount)
                    self.lock.lock()
                    self.sent += 1
                    self.rawTilesSent += tiles
                    self.rawTilesBytes += length
                    self.bytes += length
                    self.queuedBytes -= length
                    self.lock.unlock()
                } catch {
                    self.lock.lock()
                    self.queuedBytes -= length
                    self.closed = true
                    self.lock.unlock()
                    self.signalDisconnect()
                }
            }
            enqueued += 1
        }
        return enqueued
    }

    /// stop() 的 gpu-raw 拆解：同步取走 differ（含 4 槽环形 MTLBuffer 与
    /// GPU 纹理）引用，调用方在锁外释放；基线标志复位，防会话对象被复用
    /// 时误以为已锚定。
    func takeGpuRawTeardownState() -> GpuDirtyTileDiffer? {
        lock.lock()
        let d = gpuRawDiffer
        gpuRawDiffer = nil
        gpuRawHasBaseline = false
        lock.unlock()
        return d
    }
}
