import Foundation
import CoreMedia
import CoreVideo

/// auto-hybrid-prores（默认编码，ADR-0007）：服务端用 `GpuDirtyTileDiffer` 的
/// Metal 精确差分检出 64×64 脏块，合并矩形后经 `DirtyRectEncoder` 做 LZ4 压缩
/// 并复用 `tileFrame`（type 17）发送；当脏区占比/压缩字节/编码耗时/发送队列压力
/// 超过预算时动态回退 ProRes 422 整帧。
/// 状态收敛在 `AutoHybridProResPipeline`（`VideoEncodingPipeline.swift`），
/// 本扩展只保留调度策略与需要 `Server` 发送队列/锁的帧通路。
extension Server {
    var autoHybridPipeline: AutoHybridProResPipeline? {
        videoPipeline as? AutoHybridProResPipeline
    }

    // MARK: 调度策略（纯函数，单测钉住）

    /// 调度策略参数与决策。默认值可用环境变量覆盖：
    /// `BOLTKVM_AUTO_TILE_MAX_PCT`（默认 20，clamp 1...100）、
    /// `BOLTKVM_AUTO_TILE_MAX_BYTES`（默认 1 MiB）、
    /// `BOLTKVM_AUTO_LZ4_MAX_MS`（默认 8 ms）。
    enum AutoHybridPolicy {
        static let maxPctEnvKey = "BOLTKVM_AUTO_TILE_MAX_PCT"
        static let maxBytesEnvKey = "BOLTKVM_AUTO_TILE_MAX_BYTES"
        static let maxLZ4MsEnvKey = "BOLTKVM_AUTO_LZ4_MAX_MS"
        static let defaultMaxDirtyPct = 20
        static let defaultMaxCompressedBytes = 1 << 20
        static let defaultMaxLZ4Micros = 8_000

        enum Decision: Equatable {
            /// 走脏块路；`newSoftStreak` 是调用方须保存的软超连续帧计数
            /// （P2-3c：本帧软超被放行时 +1，无软超清零）。
            case tiles(newSoftStreak: Int)
            case proResFallback(reason: String)
        }

        /// P2-3a：同一 reason 的回退日志最小间隔（reason 变化不受此限）。
        static let fallbackLogIntervalNanos: UInt64 = 2_000_000_000

        static func maxDirtyPct(fromEnvironment env: [String: String] = ProcessInfo.processInfo.environment) -> Int {
            guard let raw = env[maxPctEnvKey]?.trimmingCharacters(in: .whitespaces), !raw.isEmpty,
                  let v = Int(raw, radix: 10) else { return defaultMaxDirtyPct }
            return min(max(v, 1), 100)
        }

        static func maxCompressedBytes(fromEnvironment env: [String: String] = ProcessInfo.processInfo.environment) -> Int {
            guard let raw = env[maxBytesEnvKey]?.trimmingCharacters(in: .whitespaces), !raw.isEmpty,
                  let v = Int(raw, radix: 10) else { return defaultMaxCompressedBytes }
            return max(1, v)
        }

        static func maxLZ4Micros(fromEnvironment env: [String: String] = ProcessInfo.processInfo.environment) -> Int {
            guard let raw = env[maxLZ4MsEnvKey]?.trimmingCharacters(in: .whitespaces), !raw.isEmpty,
                  let v = Int(raw, radix: 10) else { return defaultMaxLZ4Micros }
            return max(0, v) * 1000
        }

        static func decide(dirtyTiles: Int, maxDirtyTiles: Int,
                           compressedBytes: Int, lz4EncodeMicros: Int,
                           queuedBytes: Int, sendByteCap: Int,
                           maxCompressedBytes: Int, maxLZ4Micros: Int,
                           softOvershootStreak: Int) -> Decision {
            if dirtyTiles <= 0 { return .proResFallback(reason: "empty") }
            if compressedBytes <= 0 { return .proResFallback(reason: "encode-failed") }
            if compressedBytes > maxCompressedBytes {
                return .proResFallback(reason: "byte-budget")
            }
            if queuedBytes + compressedBytes > sendByteCap {
                return .proResFallback(reason: "queue-pressure")
            }
            let pctOver = dirtyTiles > maxDirtyTiles
            let lz4Over = lz4EncodeMicros > maxLZ4Micros
            if pctOver || lz4Over {
                if softOvershootStreak + 1 >= 2 {
                    return .proResFallback(reason: pctOver ? "pct" : "encode-time")
                }
                return .tiles(newSoftStreak: softOvershootStreak + 1)
            }
            return .tiles(newSoftStreak: 0)
        }

        static func fallbackStatsLine(counts: [String: Int]) -> String {
            var buckets: [String: Int] = ["pct": 0, "bytes": 0, "lz4": 0, "queue": 0]
            for (reason, n) in counts {
                let key: String
                switch reason {
                case "overflow", "pct": key = "pct"
                case "byte-budget": key = "bytes"
                case "encode-time": key = "lz4"
                case "queue-pressure": key = "queue"
                case "ring-busy": key = "ring"
                case "empty": key = "empty"
                case "encode-failed": key = "encfail"
                default: key = reason
                }
                buckets[key, default: 0] += n
            }
            var parts = ["pct", "bytes", "lz4", "queue"].map { "\($0):\(buckets[$0] ?? 0)" }
            let known = ["pct", "bytes", "lz4", "queue", "ring", "empty", "encfail"]
            for key in ["ring", "empty", "encfail"] {
                if let n = buckets[key], n > 0 { parts.append("\(key):\(n)") }
            }
            for (key, n) in buckets.sorted(by: { $0.key < $1.key }) where !known.contains(key) {
                parts.append("\(key):\(n)")
            }
            return "autoFallback=" + parts.joined(separator: ",")
        }
    }

    // MARK: 脏块坐标 → 合并矩形

    enum AutoHybridTileGeometry {
        static func rects(for coords: [RawTileCoord], width: Int, height: Int) -> [DirtyRect] {
            guard width > 0, height > 0, !coords.isEmpty else { return [] }
            let raw = coords.map { c in
                DirtyRect(x: c.tx * RawTileLayout.tileSize,
                          y: c.ty * RawTileLayout.tileSize,
                          width: RawTileLayout.tileSize,
                          height: RawTileLayout.tileSize)
            }
            return DirtyRectMerger.merge(raw, bounds: DirtyRect(x: 0, y: 0, width: width, height: height))
        }
    }

    // MARK: 帧通路

    /// SCStream 屏幕帧的 auto-hybrid-prores 入口（capture 队列线程调用）。
    func handleAutoHybridProResFrame(pb: CVPixelBuffer, pts: CMTime) {
        guard let pipe = autoHybridPipeline else { return }
        lock.lock()
        let frameID = pipe.frameLedger.beginFrame()
        lock.unlock()
        let capturePTS = Int64(pts.value)

        if pipe.differUnavailable {
            let ok = encodeWithVideoToolbox(pb: pb, pts: pts)
            ledgerComplete(pipe: pipe, frameID: frameID, kind: .proresFrame,
                           capturePTSMicros: capturePTS,
                           admission: ok ? .admitted : .dropped, advanceBaseline: ok)
            return
        }
        if pipe.differ == nil {
            pipe.differ = GpuDirtyTileDiffer(width: captureWidth, height: captureHeight,
                                             maxDirtyPct: min(100, pipe.maxDirtyPct * 2))
            if pipe.differ == nil {
                pipe.differUnavailable = true
                log("auto-hybrid-prores: Metal differ unavailable; staying on ProRes frames")
                let ok = encodeWithVideoToolbox(pb: pb, pts: pts)
                ledgerComplete(pipe: pipe, frameID: frameID, kind: .proresFrame,
                               capturePTSMicros: capturePTS,
                               admission: ok ? .admitted : .dropped, advanceBaseline: ok)
                return
            }
        }
        guard let differ = pipe.differ else { return }

        lock.lock(); let hasBaseline = pipe.hasBaseline; lock.unlock()
        if !hasBaseline {
            lock.lock(); pipe.softOvershootStreak = 0; lock.unlock()
            if encodeGpuRawProResFrameAndWait(pb, pts: pts) {
                lock.lock(); pipe.proResFrames += 1; pipe.anchorFrames += 1; lock.unlock()
                if differ.seedBaseline(pixelBuffer: pb) {
                    lock.lock(); pipe.hasBaseline = true; lock.unlock()
                    ledgerComplete(pipe: pipe, frameID: frameID, kind: .proresFrame,
                                   capturePTSMicros: capturePTS,
                                   admission: .admitted, advanceBaseline: true)
                } else {
                    ledgerComplete(pipe: pipe, frameID: frameID, kind: .proresFrame,
                                   capturePTSMicros: capturePTS,
                                   admission: .dropped, advanceBaseline: false)
                }
            } else {
                ledgerComplete(pipe: pipe, frameID: frameID, kind: .proresFrame,
                               capturePTSMicros: capturePTS,
                               admission: .dropped, advanceBaseline: false)
            }
            return
        }

        let result = differ.diff(pixelBuffer: pb)
        switch result {
        case .noChange:
            lock.lock()
            feedTimes.removeValue(forKey: Int64(pts.value))
            pipe.noChangeFrames += 1
            pipe.lastFallbackReason = nil
            pipe.frameLedger.complete(frameID: frameID, kind: .noChange, capturePTSMicros: capturePTS,
                                      admission: .noChange, advanceBaseline: false)
            lock.unlock()
        case .overflow(let dirtyCount):
            let total = RawTileLayout.maxTiles(forWidth: captureWidth, height: captureHeight)
            let pct = total > 0 ? Double(dirtyCount) * 100.0 / Double(total) : 0
            let hardCapPct = min(100, pipe.maxDirtyPct * 2)
            noteAutoHybridFallback(key: "overflow",
                                   detail: String(format: "dirty %.1f%% (%d tiles) exceeds %.0f%% differ hard cap",
                                                  pct, dirtyCount, Double(hardCapPct)))
            fallbackAutoHybridToProRes(pipe: pipe, pb: pb, pts: pts, differ: differ,
                                       frameID: frameID, capturePTSMicros: capturePTS)
        case .ringBusy:
            noteAutoHybridFallback(key: "ring-busy", detail: "differ ring busy")
            fallbackAutoHybridToProRes(pipe: pipe, pb: pb, pts: pts, differ: differ,
                                       frameID: frameID, capturePTSMicros: capturePTS)
        case .tiles(let lease, let tileCount, _, _):
            guard inFlight.wait(timeout: .now() + 0.05) == .success else {
                lock.lock()
                pipe.tilesDropped += tileCount
                feedTimes.removeValue(forKey: Int64(pts.value))
                pipe.frameLedger.complete(frameID: frameID, kind: .lz4Tiles,
                                          capturePTSMicros: capturePTS,
                                          admission: .dropped, advanceBaseline: false)
                lock.unlock()
                log("auto-hybrid-prores: in-flight ProRes drain timed out; holding baseline for re-diff")
                return
            }
            inFlight.signal()
            let coords = lease.tileCoords()
            let rects = AutoHybridTileGeometry.rects(for: coords, width: captureWidth, height: captureHeight)
            let started = DispatchTime.now().uptimeNanoseconds
            let payloads: [Data]
            if rects.isEmpty {
                payloads = []
            } else {
                payloads = pipe.dirtyEncoder.encode(pixelBuffer: pb, rects: rects,
                                                    mergeRects: false,
                                                    maxChunkBytes: Self.maxTileChunkBytes) ?? []
            }
            let lz4Micros = Int((DispatchTime.now().uptimeNanoseconds - started) / 1000)
            let totalBytes = payloads.reduce(0) { $0 + $1.count }

            var micros = Int64(Date().timeIntervalSince1970 * 1_000_000)
            lock.lock()
            let queued = queuedBytes
            let cap = sendByteCap
            let maxBytes = pipe.maxCompressedBytes
            let maxLZ4 = pipe.maxLZ4Micros
            let streak = pipe.softOvershootStreak
            lock.unlock()

            let maxTiles = GpuRawBudget.maxRawTiles(width: captureWidth, height: captureHeight,
                                                    pct: pipe.maxDirtyPct)
            let decision = AutoHybridPolicy.decide(
                dirtyTiles: tileCount, maxDirtyTiles: maxTiles,
                compressedBytes: totalBytes, lz4EncodeMicros: lz4Micros,
                queuedBytes: queued, sendByteCap: cap,
                maxCompressedBytes: maxBytes, maxLZ4Micros: maxLZ4,
                softOvershootStreak: streak)
            switch decision {
            case .tiles(let newStreak):
                lock.lock()
                if let feed = feedTimes.removeValue(forKey: Int64(pts.value)) {
                    let t = DispatchTime.now().uptimeNanoseconds
                    recordEncodeLatencyLocked(ms: Double(t - feed.host) / 1e6, at: t)
                    micros = feed.wall
                }
                lock.unlock()
                if enqueueAutoTileChunks(payloads, tileCount: tileCount, ptsMicros: micros, pipe: pipe) {
                    lock.lock()
                    displayUpdates += 1
                    pipe.lastFallbackReason = nil
                    pipe.softOvershootStreak = newStreak
                    pipe.frameLedger.complete(frameID: frameID, kind: .lz4Tiles,
                                              capturePTSMicros: capturePTS,
                                              admission: .admitted, advanceBaseline: true)
                    lock.unlock()
                    differ.commitBaseline()
                } else {
                    lock.lock()
                    pipe.tilesDropped += max(1, payloads.count)
                    pipe.hasBaseline = false
                    pipe.softOvershootStreak = 0
                    pipe.frameLedger.complete(frameID: frameID, kind: .lz4Tiles,
                                              capturePTSMicros: capturePTS,
                                              admission: .dropped, advanceBaseline: false)
                    lock.unlock()
                    log("auto-hybrid-prores: tile enqueue congested; re-anchoring on next frame")
                }
            case .proResFallback(let reason):
                noteAutoHybridFallback(
                    key: reason,
                    detail: "\(reason) tiles=\(tileCount) bytes=\(totalBytes) lz4=\(lz4Micros)us")
                fallbackAutoHybridToProRes(pipe: pipe, pb: pb, pts: pts, differ: differ,
                                           frameID: frameID, capturePTSMicros: capturePTS)
            }
        }
    }

    private func fallbackAutoHybridToProRes(pipe: AutoHybridProResPipeline,
                                            pb: CVPixelBuffer, pts: CMTime,
                                            differ: GpuDirtyTileDiffer,
                                            frameID: UInt64, capturePTSMicros: Int64) {
        if encodeGpuRawProResFrameAndWait(pb, pts: pts) {
            lock.lock(); pipe.proResFrames += 1; lock.unlock()
            if differ.seedBaseline(pixelBuffer: pb) {
                lock.lock(); pipe.hasBaseline = true; lock.unlock()
                ledgerComplete(pipe: pipe, frameID: frameID, kind: .proresFrame,
                               capturePTSMicros: capturePTSMicros,
                               admission: .admitted, advanceBaseline: true)
            } else {
                ledgerComplete(pipe: pipe, frameID: frameID, kind: .proresFrame,
                               capturePTSMicros: capturePTSMicros,
                               admission: .dropped, advanceBaseline: false)
            }
        } else {
            ledgerComplete(pipe: pipe, frameID: frameID, kind: .proresFrame,
                           capturePTSMicros: capturePTSMicros,
                           admission: .dropped, advanceBaseline: false)
        }
    }

    /// 一帧 LZ4 脏块分片原子入队：全部分片共享同一 ptsMicros、可被客户端
    /// 按 pts 去重；先整体检查容量再一次性预留 queuedBytes，避免部分入队
    /// 造成客户端缺块而服务端基线已推进。
    func enqueueAutoTileChunks(_ payloads: [Data], tileCount: Int, ptsMicros: Int64,
                               pipe: AutoHybridProResPipeline) -> Bool {
        guard !payloads.isEmpty else { return false }
        let total = payloads.reduce(0) { $0 + $1.count }
        lock.lock()
        if closed || queuedBytes + total > sendByteCap {
            lock.unlock()
            return false
        }
        queuedBytes += total
        lock.unlock()
        for payload in payloads {
            let length = payload.count
            let header = PacketHeader(type: .tileFrame, flags: 0, ptsMicros: ptsMicros,
                                      payloadLength: UInt32(length))
            let traceEnqueueAt = DispatchTime.now().uptimeNanoseconds
            enqueueSend { [weak self] in
                guard let self else { return }
                let sendStarted = DispatchTime.now().uptimeNanoseconds
                do {
                    try self.connection.send(header: header, payload: payload)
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
        return true
    }

    private func ledgerComplete(pipe: AutoHybridProResPipeline,
                                frameID: UInt64, kind: FrameKind, capturePTSMicros: Int64,
                                admission: FrameAdmission, advanceBaseline: Bool) {
        lock.lock()
        pipe.frameLedger.complete(frameID: frameID, kind: kind, capturePTSMicros: capturePTSMicros,
                                  admission: admission, advanceBaseline: advanceBaseline)
        lock.unlock()
    }

    func noteAutoHybridFallback(key: String, detail: String) {
        guard let pipe = autoHybridPipeline else { return }
        lock.lock()
        pipe.fallbackCounts[key, default: 0] += 1
        pipe.softOvershootStreak = 0
        let now = DispatchTime.now().uptimeNanoseconds
        let changed = pipe.lastFallbackReason != key
        let lastLog = pipe.lastFallbackLogTimes[key]
        let shouldLog = changed || lastLog == nil
            || now &- lastLog! >= AutoHybridPolicy.fallbackLogIntervalNanos
        if shouldLog {
            pipe.lastFallbackLogTimes[key] = now
        } else {
            pipe.suppressedFallbackLogs += 1
        }
        pipe.lastFallbackReason = key
        lock.unlock()
        if shouldLog { log("auto-hybrid-prores: fallback to ProRes (\(detail))") }
    }

    /// stop() 的 auto-hybrid-prores 拆解：释放差分管线与基线状态。
    func takeAutoHybridTeardownState() -> GpuDirtyTileDiffer? {
        guard let pipe = autoHybridPipeline else { return nil }
        lock.lock()
        let d = pipe.differ
        pipe.differ = nil
        pipe.hasBaseline = false
        pipe.differUnavailable = false
        pipe.lastFallbackReason = nil
        pipe.softOvershootStreak = 0
        pipe.fallbackCounts.removeAll()
        pipe.lastFallbackLogTimes.removeAll()
        pipe.suppressedFallbackLogs = 0
        let boxes = pipe.admissionGate.drainAllLocked()
        lock.unlock()
        for b in boxes { b.semaphore.signal() }
        return d
    }
}
