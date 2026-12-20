import Foundation
import CoreMedia
import CoreVideo

/// gpu-raw 帧通路（T4）：首帧 ProRes 锚定、GPU 脏块 diff/分片发送、
/// overflow/ringBusy 回退 ProRes 422、会话拆解。
/// 状态收敛在 `GpuRawPipeline`（`VideoEncodingPipeline.swift`），
/// 本扩展只保留需要 `Server` 发送队列/锁的帧处理逻辑。
extension Server {
    var gpuRawPipeline: GpuRawPipeline? {
        videoPipeline as? GpuRawPipeline
    }

    private var activeAdmissionGate: GpuProResAdmissionGate? {
        if let p = gpuRawPipeline { return p.admissionGate }
        if let p = autoHybridPipeline { return p.admissionGate }
        return nil
    }

    // MARK: gpu-raw frame path

    /// 登记信箱并等待 onEncoded 回报。超时按未投递处理（基线不推进）。
    func encodeGpuRawProResFrameAndWait(_ pb: CVPixelBuffer, pts: CMTime) -> Bool {
        guard let gate = activeAdmissionGate else {
            return encodeWithVideoToolbox(pb: pb, pts: pts)
        }
        let prefix = codec == .autoHybridProRes ? "auto-hybrid-prores" : "gpu-raw"
        return gate.encodeAndWait(pb, pts: pts, on: self, logPrefix: prefix)
    }

    /// onEncoded 侧回报（任意线程）。
    func completeGpuRawEncodeAdmission(ptsValue: Int64, admitted: Bool) {
        activeAdmissionGate?.completeAdmission(ptsValue: ptsValue, admitted: admitted, on: self)
    }

    /// SCStream 屏幕帧的 gpu-raw 入口（capture 队列线程调用；Server.stream
    /// 已做 feedTimes 打点与 captured 计数）。
    func handleGpuRawFrame(pb: CVPixelBuffer, pts: CMTime) {
        guard let pipe = gpuRawPipeline else { return }
        // 首帧惰性创建 differ（Metal 设备 + 4 槽环形 MTLBuffer）。
        if pipe.differ == nil {
            pipe.differ = GpuDirtyTileDiffer(width: captureWidth, height: captureHeight)
            if pipe.differ == nil {
                // 无 Metal（理论路径）：整场会话留在 ProRes 整帧路。
                log("gpu-raw: Metal differ unavailable; staying on ProRes frames")
                lock.lock(); pipe.proResFrames += 1; lock.unlock()
                encodeWithVideoToolbox(pb: pb, pts: pts)
                return
            }
        }
        guard let differ = pipe.differ else { return }

        // 首帧锚定：先发一帧 ProRes 整帧打底（客户端 baseTexture 有整幅
        // 内容，后续裸块才不会贴在黑底上），同时把 GPU 基线指向本帧。
        lock.lock(); let hasBaseline = pipe.hasBaseline; lock.unlock()
        if !hasBaseline {
            if encodeGpuRawProResFrameAndWait(pb, pts: pts) {
                lock.lock(); pipe.proResFrames += 1; lock.unlock()
                if differ.seedBaseline(pixelBuffer: pb) {
                    lock.lock(); pipe.hasBaseline = true; lock.unlock()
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
            if encodeGpuRawProResFrameAndWait(pb, pts: pts) {
                lock.lock(); pipe.proResFrames += 1; lock.unlock()
                differ.seedBaseline(pixelBuffer: pb)
            }
            return
        case .tiles(let lease, let tileCount, _, _):
            guard inFlight.wait(timeout: .now() + 0.05) == .success else {
                lock.lock()
                pipe.rawTilesDropped += tileCount
                feedTimes.removeValue(forKey: Int64(pts.value))
                lock.unlock()
                log("gpu-raw: in-flight ProRes drain timed out; holding baseline for re-diff")
                return
            }
            inFlight.signal()
            var micros = Int64(Date().timeIntervalSince1970 * 1_000_000)
            lock.lock()
            if let feed = feedTimes.removeValue(forKey: Int64(pts.value)) {
                let t = DispatchTime.now().uptimeNanoseconds
                recordEncodeLatencyLocked(ms: Double(t - feed.host) / 1e6, at: t)
                micros = feed.wall
            }
            lock.unlock()
            let chunks = lease.makeChunkPayloads(maxTilesPerChunk: RawTileLayout.maxTilesPerChunk)
            let enqueued = enqueueRawTileChunks(chunks, ptsMicros: micros, pipe: pipe)
            if enqueued == chunks.count {
                lock.lock(); displayUpdates += 1; lock.unlock()
                differ.commitBaseline()
            } else {
                lock.lock()
                pipe.rawTilesDropped += tileCount
                pipe.hasBaseline = false
                lock.unlock()
                log("gpu-raw: send queue congested, tile chunks dropped; re-anchoring on next frame")
            }
        }
    }

    private func enqueueRawTileChunks(_ chunks: [Data], ptsMicros: Int64, pipe: GpuRawPipeline) -> Int {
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
            let traceEnqueueAt = DispatchTime.now().uptimeNanoseconds
            enqueueSend { [weak self] in
                guard let self else { return }
                let sendStarted = DispatchTime.now().uptimeNanoseconds
                do {
                    try self.connection.send(header: header, payload: chunk)
                    let sentAt = DispatchTime.now().uptimeNanoseconds
                    let tiles = (length - RawTileLayout.headerBytes)
                        / (RawTileLayout.coordBytes + RawTileLayout.tileByteCount)
                    self.lock.lock()
                    self.recordSendDurationLocked(ms: Double(sentAt - sendStarted) / 1e6, at: sentAt)
                    self.sent += 1
                    pipe.rawTilesSent += tiles
                    pipe.rawTilesBytes += length
                    self.bytes += length
                    self.queuedBytes -= length
                    self.lock.unlock()
                    FrameTrace.shared.record("server", "tile_sent", pts: Int64(header.ptsMicros), [
                        "kind": "raw",
                        "qwait_ms": Double(sendStarted - traceEnqueueAt) / 1e6,
                        "send_ms": Double(sentAt - sendStarted) / 1e6,
                        "bytes": length,
                    ])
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
        guard let pipe = gpuRawPipeline else { return nil }
        lock.lock()
        let d = pipe.differ
        pipe.differ = nil
        pipe.hasBaseline = false
        let boxes = pipe.admissionGate.drainAllLocked()
        lock.unlock()
        for b in boxes { b.semaphore.signal() }
        return d
    }
}
