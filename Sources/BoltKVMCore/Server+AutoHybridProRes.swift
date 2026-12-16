import Foundation
import CoreMedia
import CoreVideo

/// auto-hybrid-prores（审计原型，opt-in）：服务端用 `GpuDirtyTileDiffer` 的
/// Metal 精确差分检出 64×64 脏块（不依赖 SCK 脏矩形附件），把脏块坐标合并
/// 成矩形后经 `DirtyRectEncoder` 做 LZ4 压缩，复用现有 `tileFrame`（type 17）
/// 线格式发送；当脏区占比/压缩字节/编码耗时/发送队列压力超过预算时动态回退
/// ProRes 422 整帧。客户端侧复用 hybridProRes 的混合贴片+ProRes 解码路径
/// （format codec = autoHybridProRes，usesTiles 且 ProRes 子编码）。
///
/// 基线与投递不变量（沿用 gpu-raw T6/T7）：
/// - 整帧（首帧锚定/重锚定/回退）必须经 `onEncoded` 确认真正入队 sendQueue
///   才 `seedBaseline(本帧)` 并推进 `baselineID`；
/// - 一帧 LZ4 脏块分片**原子**入队：先一次性检查 `closed` 与
///   `queuedBytes + totalBytes <= sendByteCap`，全部分片入队成功后才
///   `commitBaseline()`；否则分片不计入、基线保持旧帧（下一帧重试），
///   若入队前队列已满则清基线让下一帧改走 ProRes 整帧重锚定；
/// - 统一帧账本 `frameLedger` 记录每帧 `frameID`/`baselineID`/kind/capturePTS/
///   admission 状态，统计行输出 autoProRes/anchor/noChange/frame/baseline。
/// - tiles 前先排空在途异步 ProRes（P1-2，与 gpu-raw 同款守卫）：`inFlight
///   .wait(50ms)` 仅 `.success` 才配对 `signal()`；超时绝不 signal（防
///   semaphore 许可 1→2 膨胀），丢弃本帧脏块、不动基线，下一帧 diff 重发。
/// - 回退震荡治理（P2-3）：仅脏区占比/LZ4 耗时软超的帧需连续第 2 帧仍超
///   预算才回退（differ 硬顶放宽到 2× 软预算作余量，软预算由 decide 滞回
///   执行）；字节预算放不下与队列压力仍单帧即回退；逐 reason 回退计数进
///   统计行，同 reason 回退日志限频 2s。
extension Server {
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

        /// P2-3c 滞回后的决策纯函数：输入本帧指标 + 此前软超连续帧数，输出
        /// 动作与原因。字节预算放不下（compressedBytes 超预算）与队列压力
        /// （queuedBytes 挤掉本帧）是硬条件，单帧即回退；仅脏区占比或仅
        /// LZ4 耗时超预算是软条件，需连续第 2 帧仍超才回退，单帧放行 tiles
        /// 并把 streak +1 交回调用方保存。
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

        /// P2-3b：逐 reason 回退计数 → 统计行 `autoFallback=` 段。固定四桶
        /// （pct/bytes/lz4/queue）总是输出便于 grep 稳定解析；ring/empty/
        /// encfail 及未知 reason 非零时按序附加在尾部。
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
        /// 把 GPU 检出的 64×64 脏块坐标扩成像素矩形并裁到流尺寸，再合并相邻/
        /// 重叠矩形（合并可能多带少量未变像素，无损且减少块数）。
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
        lock.lock()
        let frameID = frameLedger.beginFrame()
        lock.unlock()
        let capturePTS = Int64(pts.value)

        if autoHybridDifferUnavailable {
            // 无 Metal：整场会话退回普通 ProRes 整帧（无差分/回退决策）。
            let ok = encodeWithVideoToolbox(pb: pb, pts: pts)
            ledgerComplete(frameID: frameID, kind: .proresFrame, capturePTSMicros: capturePTS,
                           admission: ok ? .admitted : .dropped, advanceBaseline: ok)
            return
        }
        if autoHybridDiffer == nil {
            // P2-3c：differ 只挡 2× 软预算的硬顶（给「单帧软超仍走 tiles」
            // 留余量），真正的软预算由 decide() 以 2 帧连续计数执行。环形槽
            // 内存上限随硬顶翻倍（4K 约 +33 MB、6K 约 +100 MB，opt-in 原型
            // 可接受；字节预算与队列压力仍硬性挡住大脏区）。
            autoHybridDiffer = GpuDirtyTileDiffer(width: captureWidth, height: captureHeight,
                                                  maxDirtyPct: min(100, autoHybridMaxDirtyPct * 2))
            if autoHybridDiffer == nil {
                autoHybridDifferUnavailable = true
                log("auto-hybrid-prores: Metal differ unavailable; staying on ProRes frames")
                let ok = encodeWithVideoToolbox(pb: pb, pts: pts)
                ledgerComplete(frameID: frameID, kind: .proresFrame, capturePTSMicros: capturePTS,
                               admission: ok ? .admitted : .dropped, advanceBaseline: ok)
                return
            }
        }
        guard let differ = autoHybridDiffer else { return }

        // 与 Server+Session 里 requestKeyframe 的清零写在同一把锁下读取，
        // 避免采集线程与命令线程的数据竞争。
        lock.lock(); let hasBaseline = autoHybridHasBaseline; lock.unlock()
        if !hasBaseline {
            // 锚定帧不走 tiles 决策：软超连续计数作废（P2-3c）。
            lock.lock(); autoHybridSoftOvershootStreak = 0; lock.unlock()
            if encodeGpuRawProResFrameAndWait(pb, pts: pts) {
                lock.lock(); autoHybridProResFrames += 1; autoHybridAnchorFrames += 1; lock.unlock()
                if differ.seedBaseline(pixelBuffer: pb) {
                    lock.lock(); autoHybridHasBaseline = true; lock.unlock()
                    ledgerComplete(frameID: frameID, kind: .proresFrame, capturePTSMicros: capturePTS,
                                   admission: .admitted, advanceBaseline: true)
                } else {
                    ledgerComplete(frameID: frameID, kind: .proresFrame, capturePTSMicros: capturePTS,
                                   admission: .dropped, advanceBaseline: false)
                }
            } else {
                ledgerComplete(frameID: frameID, kind: .proresFrame, capturePTSMicros: capturePTS,
                               admission: .dropped, advanceBaseline: false)
            }
            return
        }

        let result = differ.diff(pixelBuffer: pb)
        switch result {
        case .noChange:
            lock.lock()
            // 0 字节帧没有 VT 回调来取 feedTimes 条目，这里必须自己消费，
            // 否则静态画面 60 fps 会无限累积延迟采样。
            feedTimes.removeValue(forKey: Int64(pts.value))
            autoHybridNoChangeFrames += 1
            autoHybridLastFallbackReason = nil
            frameLedger.complete(frameID: frameID, kind: .noChange, capturePTSMicros: capturePTS,
                                 admission: .noChange, advanceBaseline: false)
            lock.unlock()
        case .overflow(let dirtyCount):
            let total = RawTileLayout.maxTiles(forWidth: captureWidth, height: captureHeight)
            let pct = total > 0 ? Double(dirtyCount) * 100.0 / Double(total) : 0
            let hardCapPct = min(100, autoHybridMaxDirtyPct * 2)
            noteAutoHybridFallback(key: "overflow",
                                   detail: String(format: "dirty %.1f%% (%d tiles) exceeds %.0f%% differ hard cap",
                                                  pct, dirtyCount, Double(hardCapPct)))
            fallbackAutoHybridToProRes(pb: pb, pts: pts, differ: differ,
                                       frameID: frameID, capturePTSMicros: capturePTS)
        case .ringBusy:
            noteAutoHybridFallback(key: "ring-busy", detail: "differ ring busy")
            fallbackAutoHybridToProRes(pb: pb, pts: pts, differ: differ,
                                       frameID: frameID, capturePTSMicros: capturePTS)
        case .tiles(let lease, let tileCount, _, _):
            // P1-2：先排空在途异步 ProRes（防乱序覆盖），完全照抄 gpu-raw 的
            // 守卫语义：仅 wait 成功才配对 signal()；超时绝不 signal（防
            // semaphore 许可 1→2 膨胀），丢弃本帧脏块且不动基线（不
            // commitBaseline、不改 autoHybridHasBaseline）——下一帧 diff 对
            // 旧基线自动重发这批脏块。
            guard inFlight.wait(timeout: .now() + 0.05) == .success else {
                lock.lock()
                tilesDropped += tileCount
                // 本帧没有 VT 回调来取 feedTimes 条目（与 noChange 同理），
                // 这里取走防泄漏，但不记延迟采样。
                feedTimes.removeValue(forKey: Int64(pts.value))
                frameLedger.complete(frameID: frameID, kind: .lz4Tiles,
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
                payloads = dirtyEncoder.encode(pixelBuffer: pb, rects: rects,
                                               mergeRects: false,
                                               maxChunkBytes: Self.maxTileChunkBytes) ?? []
            }
            let lz4Micros = Int((DispatchTime.now().uptimeNanoseconds - started) / 1000)
            let totalBytes = payloads.reduce(0) { $0 + $1.count }

            var micros = Int64(Date().timeIntervalSince1970 * 1_000_000)
            lock.lock()
            let queued = queuedBytes
            let cap = sendByteCap
            let maxBytes = autoHybridMaxCompressedBytes
            let maxLZ4 = autoHybridMaxLZ4Micros
            let streak = autoHybridSoftOvershootStreak
            lock.unlock()

            // P2-3c：占比软预算与 differ 硬顶解耦——differ 只挡 2× 硬顶，
            // 真正的软预算在这里以「连续第 2 帧仍超才回退」执行。
            let maxTiles = GpuRawBudget.maxRawTiles(width: captureWidth, height: captureHeight,
                                                    pct: autoHybridMaxDirtyPct)
            let decision = AutoHybridPolicy.decide(
                dirtyTiles: tileCount, maxDirtyTiles: maxTiles,
                compressedBytes: totalBytes, lz4EncodeMicros: lz4Micros,
                queuedBytes: queued, sendByteCap: cap,
                maxCompressedBytes: maxBytes, maxLZ4Micros: maxLZ4,
                softOvershootStreak: streak)
            switch decision {
            case .tiles(let newStreak):
                // 只有确定走脏块路才消费 feedTimes：回退 ProRes 时该帧的
                // 延迟采样必须由 onEncoded 取走，否则 encLat 永久丢失。
                lock.lock()
                if let feed = feedTimes.removeValue(forKey: Int64(pts.value)) {
                    latencySum += Double(DispatchTime.now().uptimeNanoseconds - feed.host) / 1e6
                    latencyCount += 1
                    micros = feed.wall
                }
                lock.unlock()
                if enqueueAutoTileChunks(payloads, tileCount: tileCount, ptsMicros: micros) {
                    lock.lock()
                    displayUpdates += 1
                    autoHybridLastFallbackReason = nil
                    autoHybridSoftOvershootStreak = newStreak
                    frameLedger.complete(frameID: frameID, kind: .lz4Tiles,
                                         capturePTSMicros: capturePTS,
                                         admission: .admitted, advanceBaseline: true)
                    lock.unlock()
                    differ.commitBaseline()
                } else {
                    lock.lock()
                    tilesDropped += max(1, payloads.count)
                    autoHybridHasBaseline = false
                    autoHybridSoftOvershootStreak = 0
                    frameLedger.complete(frameID: frameID, kind: .lz4Tiles,
                                         capturePTSMicros: capturePTS,
                                         admission: .dropped, advanceBaseline: false)
                    lock.unlock()
                    log("auto-hybrid-prores: tile enqueue congested; re-anchoring on next frame")
                }
            case .proResFallback(let reason):
                noteAutoHybridFallback(
                    key: reason,
                    detail: "\(reason) tiles=\(tileCount) bytes=\(totalBytes) lz4=\(lz4Micros)us")
                fallbackAutoHybridToProRes(pb: pb, pts: pts, differ: differ,
                                           frameID: frameID, capturePTSMicros: capturePTS)
            }
        }
    }

    /// 回退/锚定 ProRes 整帧：仅在 onEncoded 确认真正入队 sendQueue 后 seed
    /// 基线并推进 baselineID；被拥塞丢弃则基线不动、下一帧重试。
    private func fallbackAutoHybridToProRes(pb: CVPixelBuffer, pts: CMTime,
                                            differ: GpuDirtyTileDiffer,
                                            frameID: UInt64, capturePTSMicros: Int64) {
        if encodeGpuRawProResFrameAndWait(pb, pts: pts) {
            lock.lock(); autoHybridProResFrames += 1; lock.unlock()
            if differ.seedBaseline(pixelBuffer: pb) {
                lock.lock(); autoHybridHasBaseline = true; lock.unlock()
                ledgerComplete(frameID: frameID, kind: .proresFrame,
                               capturePTSMicros: capturePTSMicros,
                               admission: .admitted, advanceBaseline: true)
            } else {
                ledgerComplete(frameID: frameID, kind: .proresFrame,
                               capturePTSMicros: capturePTSMicros,
                               admission: .dropped, advanceBaseline: false)
            }
        } else {
            ledgerComplete(frameID: frameID, kind: .proresFrame,
                           capturePTSMicros: capturePTSMicros,
                           admission: .dropped, advanceBaseline: false)
        }
    }

    /// 一帧 LZ4 脏块分片原子入队：全部分片共享同一 ptsMicros、可被客户端
    /// 按 pts 去重；先整体检查容量再一次性预留 queuedBytes，避免部分入队
    /// 造成客户端缺块而服务端基线已推进。
    func enqueueAutoTileChunks(_ payloads: [Data], tileCount: Int, ptsMicros: Int64) -> Bool {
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
            sendQueue.async { [weak self] in
                guard let self else { return }
                do {
                    try self.connection.send(header: header, payload: payload)
                    self.lock.lock()
                    self.sent += 1
                    self.tilesSent += 1
                    self.tilesBytes += length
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
        }
        return true
    }

    private func ledgerComplete(frameID: UInt64, kind: FrameKind, capturePTSMicros: Int64,
                                admission: FrameAdmission, advanceBaseline: Bool) {
        lock.lock()
        frameLedger.complete(frameID: frameID, kind: kind, capturePTSMicros: capturePTSMicros,
                             admission: admission, advanceBaseline: advanceBaseline)
        lock.unlock()
    }

    /// P2-3a/b：回退按 reason 累加计数；同一 reason 仅在「reason 变化」或
    /// 「距上次该 reason 日志 ≥2s」时打日志，其余只累加 suppressed 计数。
    /// 回退发生即清零软超连续计数（P2-3c：streak 在回退/锚定时作废）。
    func noteAutoHybridFallback(key: String, detail: String) {
        lock.lock()
        autoHybridFallbackCounts[key, default: 0] += 1
        autoHybridSoftOvershootStreak = 0
        let now = DispatchTime.now().uptimeNanoseconds
        let changed = autoHybridLastFallbackReason != key
        let lastLog = autoHybridLastFallbackLogTimes[key]
        let shouldLog = changed || lastLog == nil
            || now &- lastLog! >= AutoHybridPolicy.fallbackLogIntervalNanos
        if shouldLog {
            autoHybridLastFallbackLogTimes[key] = now
        } else {
            autoHybridSuppressedFallbackLogs += 1
        }
        autoHybridLastFallbackReason = key
        lock.unlock()
        if shouldLog { log("auto-hybrid-prores: fallback to ProRes (\(detail))") }
    }

    /// stop() 的 auto-hybrid-prores 拆解：释放差分管线与基线状态。
    func takeAutoHybridTeardownState() -> GpuDirtyTileDiffer? {
        lock.lock()
        let d = autoHybridDiffer
        autoHybridDiffer = nil
        autoHybridHasBaseline = false
        autoHybridDifferUnavailable = false
        autoHybridLastFallbackReason = nil
        autoHybridSoftOvershootStreak = 0
        autoHybridFallbackCounts.removeAll()
        autoHybridLastFallbackLogTimes.removeAll()
        autoHybridSuppressedFallbackLogs = 0
        lock.unlock()
        return d
    }
}
