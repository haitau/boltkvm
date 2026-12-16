import Foundation
import CoreMedia
import CoreVideo

/// gpu-raw 帧通路（T4）：首帧 ProRes 锚定、GPU 脏块 diff/分片发送、
/// overflow/ringBusy 回退 ProRes 422、会话拆解。从 Server.swift 拆出，与
/// Server+Hybrid.swift 对称；hevc/prores/hybrid 会话不经过这里。
///
/// 防漏块不变量（T6/T7 最终语义）：`prevTex`（differ 的 GPU 基线）只在两种
/// 情况下推进——(1) 首帧/重锚定或 `.overflow`/`.ringBusy` 回退的 ProRes 整帧
/// **真的进了 sendQueue**（`GpuRawEncodeBox` 由 `onEncoded` 回报；被 sendCap/
/// sendByteCap 拥塞丢弃或 VT 失败都不算），此时 `seedBaseline(本帧)`/置
/// `gpuRawHasBaseline = true`；(2) 一帧裸块的**全部分片**都成功入队
/// `sendQueue`，此时 `commitBaseline()`。任何一条分片被 `closed`/`sendByteCap`
/// 拥塞丢弃时置 `gpuRawHasBaseline = false`，下一帧改走 ProRes 整帧重锚定
/// （不再保留旧基线累积重发，避免 6K 高动态下流量雪球）；客户端裸块队列
/// 溢出时也会经 300 ms 限流的 `requestKeyframe` 让基线失效触发同样的整帧
/// 重锚定。
///
/// 为什么整帧也要这层门禁（2026-12-15 6K 实测教训）：`encodeWithVideoToolbox`
/// 返回 true 只表示 VT 接受了这一帧，真正入队发生在异步 `onEncoded` 回调，
/// 那里还有 `pending > sendCap || queuedBytes > sendByteCap` 的拥塞丢弃。
/// 只按 VT 返回值推进基线 → 被丢弃的整幅永远到不了客户端，后续裸块只补
/// 新变化 → 画面永久混着旧窗与新窗（用户截图为证）。
///
/// 额外收益：等 `onEncoded` 回报保证整帧的 sendQueue 入队完成先于后续裸块
/// 分片，避免慢编码时裸块先发、旧整帧后发盖掉新内容。
extension Server {
    // MARK: gpu-raw frame path

    /// 一次整帧编码的投递结果信箱（信号量 + admitted）。同会话 inFlight=1，
    /// 任一时刻最多一个未决信箱。
    final class GpuRawEncodeBox {
        let semaphore = DispatchSemaphore(value: 0)
        var admitted = false
    }

    /// 登记信箱并等待 onEncoded 回报。超时按未投递处理（基线不推进）。
    func encodeGpuRawProResFrameAndWait(_ pb: CVPixelBuffer, pts: CMTime) -> Bool {
        let key = Int64(pts.value)
        let box = GpuRawEncodeBox()
        lock.lock(); gpuRawEncodeBoxes[key] = box; lock.unlock()
        guard encodeWithVideoToolbox(pb: pb, pts: pts) else {
            lock.lock(); gpuRawEncodeBoxes.removeValue(forKey: key); lock.unlock()
            return false
        }
        // ProRes 6K 编码实测 5–8ms；250ms 留足 -O2 之外的构建余量，同时避免
        // VT 异常时把采集队列永久卡住。
        if box.semaphore.wait(timeout: .now() + .milliseconds(250)) == .timedOut {
            lock.lock(); gpuRawEncodeBoxes.removeValue(forKey: key); lock.unlock()
            log("gpu-raw: ProRes frame admission timed out; baseline held")
            return false
        }
        return box.admitted
    }

    /// onEncoded 侧回报（任意线程；只在 codec 为 gpu-raw 时被调用）。
    func completeGpuRawEncodeAdmission(ptsValue: Int64, admitted: Bool) {
        lock.lock()
        var box = gpuRawEncodeBoxes.removeValue(forKey: ptsValue)
        if box == nil, ptsValue == 0, gpuRawEncodeBoxes.count == 1,
           let onlyKey = gpuRawEncodeBoxes.keys.first {
            // VT 失败/丢帧时 sampleBuffer 的 pts 不可用（pts.value == 0）：
            // inFlight=1 保证只有唯一未决信箱，按它结案，别让采集线程干等超时。
            // 仅 pts==0 才允许兜底：若 F1 超时移除后 F2 已注册（唯一存留），
            // F1 迟到的非 0 pts 回调也兜底就会错用 F2 的信箱结案——admitted
            // 值错配，基线可指向客户端没收到过的帧。此时按 unknown-pts 处理
            // （直接返回，F2 等自己的回报或超时）。
            box = gpuRawEncodeBoxes.removeValue(forKey: onlyKey)
        }
        lock.unlock()
        if let box {
            box.admitted = admitted
            box.semaphore.signal()
        }
    }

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
        // T5(P1)+T6：只有整帧**真的进了 sendQueue** 才 seed 基线——VT 接受
        // 还不够，onEncoded 里的拥塞丢弃同样意味着客户端没收到；失败则下
        // 一帧重试。
        // 与 handleCommand(.requestKeyframe) 的清零写统一受 lock 保护。
        lock.lock(); let hasBaseline = gpuRawHasBaseline; lock.unlock()
        if !hasBaseline {
            if encodeGpuRawProResFrameAndWait(pb, pts: pts) {
                lock.lock(); gpuRawProResFrames += 1; lock.unlock()
                if differ.seedBaseline(pixelBuffer: pb) {
                    lock.lock(); gpuRawHasBaseline = true; lock.unlock()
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
            if encodeGpuRawProResFrameAndWait(pb, pts: pts) {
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
                lock.lock(); displayUpdates += 1; lock.unlock()
                differ.commitBaseline()
            } else {
                // 拥塞丢弃：不再保留旧基线让后续帧重发累积脏块——6K 真机实测
                // 这条路径会在拥塞下把流量放大到数 Gbps（4.5M 块 dropped /
                // 6.3Gbps attempted，脏块集合逐帧累积）。任务书允许的替代：
                // 置 gpuRawHasBaseline=false，下一帧走整帧 ProRes 锚定（经
                // T6 投递门禁，被丢弃则不推进）以最小代价重同步。
                lock.lock()
                rawTilesDropped += tileCount
                gpuRawHasBaseline = false
                lock.unlock()
                log("gpu-raw: send queue congested, tile chunks dropped; re-anchoring on next frame")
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
        // 唤醒还在等 onEncoded 的采集线程（按未投递结案），清空信箱。
        let boxes = Array(gpuRawEncodeBoxes.values)
        gpuRawEncodeBoxes.removeAll()
        lock.unlock()
        for b in boxes { b.semaphore.signal() }
        return d
    }
}
