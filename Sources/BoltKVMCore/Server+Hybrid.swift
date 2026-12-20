import Foundation
import CoreMedia
import CoreVideo

/// T9 hybrid 4:4:4 帧通路：脏矩形状态机驱动的无损 tile 编码/发送、
/// 静态画面后的 Lossless Refine 定时器、hybrid 拆解状态。
/// 状态收敛在 `SCDirtyRectHybridPipeline`（`VideoEncodingPipeline.swift`），
/// 本扩展只保留需要 `Server` 发送队列/锁的帧处理逻辑。
extension Server {
    var hybridPipeline: SCDirtyRectHybridPipeline? {
        videoPipeline as? SCDirtyRectHybridPipeline
    }

    // MARK: T9 hybrid frame path

    /// 50 ms tick: send a full-frame Lossless Refine once the picture has
    /// been quiet long enough after lossy (HEVC) output. Encoding runs off
    /// the capture queue; the send re-checks the frame generation so a frame
    /// that arrived meanwhile cannot be regressed by stale tile bytes.
    func startRefineTimer() {
        guard let pipe = hybridPipeline else { return }
        let q = DispatchQueue(label: "boltkvm.refine", qos: .utility)
        pipe.refineTimerQueue = q
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 0.2, repeating: 0.05)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            self.pumpLosslessRefine()
        }
        t.resume()
        pipe.refineTimer = t
    }

    private func pumpLosslessRefine() {
        guard !isDisconnected, let pipe = hybridPipeline else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        guard !closed,
              !pipe.refineInFlight,
              DirtyRectPathGuard.tileEmissionAllowed(negotiatedCodec: codec),
              pipe.dirtyState.refineDue(nowNanos: now),
              let pb = pipe.lastPixelBuffer else {
            lock.unlock()
            return
        }
        pipe.refineInFlight = true
        let generation = pipe.frameGeneration
        lock.unlock()

        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            // Full-frame refresh, split into bands: bounded scratch memory and
            // chunked payloads (one rect is never split across payloads).
            let bands = DirtyRectMerger.fullFrameBands(width: self.captureWidth, height: self.captureHeight)
            let payloads = pipe.refineEncoder.encode(pixelBuffer: pb, rects: bands,
                                                     mergeRects: false,
                                                     maxChunkBytes: Self.maxTileChunkBytes)
            var chunks: [(payload: Data, bytes: Int)] = []
            if let payloads, !payloads.isEmpty {
                for p in payloads where p.count <= Self.maxTileChunkBytes + TileFrameLayout.rectCountBytes {
                    chunks.append((p, p.count))
                }
            }
            self.lock.lock()
            // A capture frame since the decision means fresher content is on
            // its way; sending the older pixels now would visibly regress it.
            let stale = pipe.frameGeneration != generation
            if stale || chunks.isEmpty || self.closed {
                pipe.refineInFlight = false
                self.lock.unlock()
                if chunks.isEmpty && !stale {
                    self.lock.lock(); pipe.tilesDropped += 1; self.lock.unlock()
                    log("refine: encode failed; retrying on the next quiet tick")
                }
                return
            }
            self.lock.unlock()
            self.sendTileChunks(chunks, ptsMicros: Int64(Date().timeIntervalSince1970 * 1_000_000),
                                pipe: pipe)
            self.lock.lock()
            pipe.refineInFlight = false
            pipe.dirtyState.noteRefineSent()
            self.lock.unlock()
            log("refine: full-frame lossless refresh sent (\(chunks.count) tile packets)")
        }
    }

    /// Sends pre-encoded tileFrame payloads through the shared send queue with
    /// the same closed/queue-byte guards the frame path uses. Callers must
    /// NOT hold `lock` (the queue admission below takes it).
    func sendTileChunks(_ chunks: [(payload: Data, bytes: Int)], ptsMicros: Int64,
                        pipe: SCDirtyRectHybridPipeline) {
        guard !chunks.isEmpty else { return }
        var enqueued = 0
        for chunk in chunks {
            let length = chunk.payload.count
            lock.lock()
            if closed {
                pipe.tilesDropped += 1
                lock.unlock()
                break
            }
            if queuedBytes + length > sendByteCap {
                pipe.tilesDropped += 1
                lock.unlock()
                continue
            }
            queuedBytes += length
            enqueued += 1
            lock.unlock()
            let header = PacketHeader(type: .tileFrame, flags: 0, ptsMicros: ptsMicros,
                                      payloadLength: UInt32(length))
            let traceEnqueueAt = DispatchTime.now().uptimeNanoseconds
            enqueueSend { [weak self] in
                guard let self else { return }
                let sendStarted = DispatchTime.now().uptimeNanoseconds
                do {
                    try self.connection.send(header: header, payload: chunk.payload)
                    let sentAt = DispatchTime.now().uptimeNanoseconds
                    self.lock.lock()
                    self.recordSendDurationLocked(ms: Double(sentAt - sendStarted) / 1e6, at: sentAt)
                    self.sent += 1
                    pipe.tilesSent += 1
                    pipe.tilesBytes += length
                    self.bytes += length
                    self.queuedBytes -= length
                    self.lock.unlock()
                    FrameTrace.shared.record("server", "tile_sent", pts: Int64(header.ptsMicros), [
                        "kind": "lz4",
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
        }
        // 队列满时所有分片都被丢弃，客户端没有收到任何画面，不能虚增 FPS。
        if enqueued > 0 {
            lock.lock(); displayUpdates += 1; lock.unlock()
        }
    }

    /// T9: hybrid teardown state (refine timer + retained frame), taken out
    /// synchronously for the same reason as takeClientAudioState. The caller
    /// releases the returned buffer outside every lock — an in-flight refine
    /// encode holds its own strong reference, so the buffer outlives it.
    func takeHybridTeardownState() -> (timer: DispatchSourceTimer?, buffer: CVPixelBuffer?) {
        guard let pipe = hybridPipeline else { return (nil, nil) }
        lock.lock()
        defer { lock.unlock() }
        let t = pipe.refineTimer
        pipe.refineTimer = nil
        pipe.refineTimerQueue = nil
        let pb = pipe.lastPixelBuffer
        pipe.lastPixelBuffer = nil
        pipe.dirtyState = DirtyAreaModeStateMachine()
        pipe.refineInFlight = false
        return (t, pb)
    }

    /// attachments — T8 measured the SCStreamUpdateFrame* keys and that the
    /// coordinates are already capture-buffer pixels), run the adaptive
    /// state machine, then either send lossless tiles or hand the frame to
    /// HEVC Low-Latency.
    func handleHybridFrame(_ sbuf: CMSampleBuffer, pb: CVPixelBuffer, pts: CMTime) {
        guard let pipe = hybridPipeline else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        // Keep the latest frame alive for the Lossless Refine (capture goes
        // quiet when the picture is static; the refine re-reads these pixels
        // later). Swift's CF bridging retains `pb` on assignment and releases
        // the previous buffer, which may drop the pool's last reference — that
        // runs outside the critical section by construction (plain assignment).
        let previous = pipe.lastPixelBuffer
        lock.lock()
        pipe.lastPixelBuffer = pb
        pipe.frameGeneration += 1
        lock.unlock()
        _ = previous  // released here, outside the lock

        let rawRects = DirtyRectsAttachment.rects(
            fromSampleAttachments: CMSampleBufferGetSampleAttachmentsArray(sbuf, createIfNecessary: false) as? [[CFString: Any]])

        lock.lock()
        let bounds = DirtyRect(x: 0, y: 0, width: captureWidth, height: captureHeight)
        lock.unlock()
        let merged = DirtyRectMerger.merge(rawRects, bounds: bounds)
        lock.lock()
        let transition = pipe.dirtyState.observe(
            dirtyFraction: DirtyRectMerger.dirtyFraction(merged, bounds: bounds), nowNanos: now)
        let mode = pipe.dirtyState.mode
        lock.unlock()
        switch transition {
        case .enterTiles:
            log("hybrid: dirty area below threshold sustained \(pipe.dirtyState.params.enterHoldNanos / 1_000_000)ms; switching to lossless tiles")
        case .exitToVideo:
            log("hybrid: dirty area above exit threshold; back to HEVC low-latency (keyframe forced)")
            // The client's HEVC reference chain must re-anchor after a tile
            // stretch: the very first video-mode frame is an IDR.
            lock.lock(); forceKeyframe = true; lock.unlock()
        case .none:
            break
        }

        if mode == .tiles {
            sendDirtyRectTiles(rawRects: rawRects, merged: merged, pb: pb, pts: pts, pipe: pipe)
        } else {
            encodeWithVideoToolbox(pb: pb, pts: pts)
            // HEVC output is lossy; when the picture quiets down the refine
            // timer owes the client a lossless refresh.
            lock.lock()
            pipe.dirtyState.noteEncodedVideoFrame(nowNanos: DispatchTime.now().uptimeNanoseconds)
            lock.unlock()
        }
    }

    /// Drain the single encoder permit before emitting tiles. A timed-out wait did
    /// not acquire anything and therefore must not be paired with signal().
    /// Extracted so the timeout branch can be regression-tested without SCK.
    func drainEncoderBeforeTileSend() -> Bool {
        guard inFlight.wait(timeout: .now() + 0.05) == .success else { return false }
        inFlight.signal()
        return true
    }

    /// Tile sub-path of a hybrid session: encode the frame's merged dirty
    /// rects losslessly and ship them as tileFrame packets; a frame with no
    /// dirty rects sends nothing. Falls back to the video encoder if the tile
    /// encode fails.
    private func sendDirtyRectTiles(rawRects: [DirtyRect], merged: [DirtyRect],
                                    pb: CVPixelBuffer, pts: CMTime,
                                    pipe: SCDirtyRectHybridPipeline) {
        // Wire-order guard: an HEVC frame encoded just before the state
        // machine settled on tiles may still be inside VideoToolbox. Drain it
        // so lossy pixels encoded BEFORE this tile frame cannot land on the
        // wire AFTER it (stale lossy content over fresh lossless content).
        // Capped at one low-latency encode; if it never surfaces, the next
        // exit keyframe/refine repairs.
        _ = drainEncoderBeforeTileSend()
        // Same latency bookkeeping as the frame path (feedTimes stamped at
        // capture; the entry is ours to consume — no VT output will look it
        // up). The capture wall stamp becomes the packet's ptsMicros so the
        // client's recv-latency metrics work for tiles too.
        var micros = Int64(Date().timeIntervalSince1970 * 1_000_000)
        lock.lock()
        if let feed = feedTimes.removeValue(forKey: Int64(pts.value)) {
            let t = DispatchTime.now().uptimeNanoseconds
            recordEncodeLatencyLocked(ms: Double(t - feed.host) / 1e6, at: t)
            micros = feed.wall
        }
        // Belt-and-braces: a session that is not hybrid444 must never emit
        // type 17, no matter what call path reaches here.
        let drainOK = DirtyRectPathGuard.tileEmissionAllowed(negotiatedCodec: codec)
        lock.unlock()
        guard drainOK, !merged.isEmpty else { return }

        guard let payloads = pipe.dirtyEncoder.encode(pixelBuffer: pb, rects: rawRects) else {
            lock.lock(); pipe.tilesDropped += 1; lock.unlock()
            encodeWithVideoToolbox(pb: pb, pts: pts)
            lock.lock()
            pipe.dirtyState.noteEncodedVideoFrame(nowNanos: DispatchTime.now().uptimeNanoseconds)
            lock.unlock()
            return
        }
        sendTileChunks(payloads.map { ($0, $0.count) }, ptsMicros: micros, pipe: pipe)
    }
}
