import Foundation
import CoreMedia
import CoreVideo
import CoreGraphics
import CoreImage
import ImageIO
import UniformTypeIdentifiers
import ScreenCaptureKit
import VideoToolbox
import AVFoundation
import Darwin
import IOKit.pwr_mgt


/// VT 输出回调与统计：编码完成回调（零拷贝取帧、format 包序保证、拥塞丢帧）、
/// HEVC 参数集提取、周期统计行。从 Server.swift 拆出（硬伤 1 大文件拆分，纯搬移）。
extension Server {

    /// （internal：主类文件的 VT 回调闭包经 refcon 调到这里；同文件外不可见即可，
    /// 但 extension 跨文件时 private 会收窄为文件域，故不设 private。）
    func onEncoded(status: OSStatus, flags: VTEncodeInfoFlags, sampleBuffer: CMSampleBuffer?) {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        if flags.contains(.frameDropped) { dropped += 1 }
        let sbuf = sampleBuffer
        let ok = sbuf != nil && status == noErr
        if ok { encoded += 1; displayUpdates += 1 }
        lock.unlock()

        // T4: everything between the two critical sections below reads only
        // the sample buffer VideoToolbox handed us — no Server state. The
        // frame copy (CMBlockBufferCopyDataBytes) and the parameter-set probe
        // are the slowest calls on this path (hundreds of microseconds for a
        // 200 KB ProRes frame); holding Server.lock across them also stalled
        // the capture and input threads that share it, so they now run
        // unlocked. `inFlight` is still signalled exactly once per callback on
        // every path (T1's permit-leak fix stays intact — there are no early
        // returns here).
        var sets: [Data] = []
        // nil = this frame carried no format description; no format packet is
        // considered for it (same as the old `if let fmt` gate).
        var formatKeyCandidate: String?
        var length = 0
        var data = Data()
        var dataOK = false
        var isKey = false
        var pts = CMTime.invalid
        if ok, let sbuf {
            if let fmt = CMSampleBufferGetFormatDescription(sbuf) {
                if codec.videoSubCodecIsHEVC { sets = Self.extractParameterSets(fmt) ?? [] }
                formatKeyCandidate = codec.videoSubCodecIsProRes
                    ? "prores"
                    : sets.map { $0.map { String(format: "%02x", $0) }.joined() }.joined(separator: "|")
            }
            if let dataBuffer = CMSampleBufferGetDataBuffer(sbuf) {
                length = CMBlockBufferGetDataLength(dataBuffer)
                if length == 0 {
                    data = Data()
                    dataOK = true
                } else {
                    // T1 zero-copy: when VideoToolbox hands us a contiguous
                    // compressed CMBlockBuffer, wrap its pointer directly and
                    // keep `dataBuffer` alive via Data's custom deallocator
                    // until `sendQueue` finishes transmitting it. Non-contiguous
                    // buffers fall back to CMBlockBufferCopyDataBytes.
                    var ptr: UnsafeMutablePointer<CChar>?
                    var lenAtOffset = 0
                    if CMBlockBufferIsRangeContiguous(dataBuffer, atOffset: 0, length: length),
                       CMBlockBufferGetDataPointer(dataBuffer, atOffset: 0,
                                                   lengthAtOffsetOut: &lenAtOffset,
                                                   totalLengthOut: nil,
                                                   dataPointerOut: &ptr) == noErr,
                       lenAtOffset >= length, let ptr {
                        data = Data(bytesNoCopy: UnsafeMutableRawPointer(ptr),
                                    count: length,
                                    deallocator: .custom { _, _ in
                                        _ = dataBuffer
                                    })
                        dataOK = true
                    } else {
                        var copy = Data(count: length)
                        let copyStatus = copy.withUnsafeMutableBytes { raw -> OSStatus in
                            guard let base = raw.baseAddress else { return -1 }
                            return CMBlockBufferCopyDataBytes(dataBuffer, atOffset: 0, dataLength: length, destination: base)
                        }
                        if copyStatus == noErr {
                            data = copy
                            dataOK = true
                        }
                    }
                }
            }
            let attachments = CMSampleBufferGetSampleAttachmentsArray(sbuf, createIfNecessary: false) as? [[CFString: Any]]
            let notSync = attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false
            isKey = !notSync
            pts = CMSampleBufferGetPresentationTimeStamp(sbuf)
        }

        // Second critical section: statistics, queue admission and the format
        // key check-and-set — all shared state, all cheap. The sendQueue
        // enqueues deliberately stay inside: the queue is serial, so enqueueing
        // under the lock preserves the exact format-before-frame packet order
        // the pre-T4 code had (dispatching after unlock could let a new format
        // packet overtake an in-flight frame of the previous format). The
        // actual socket writes run on the queue, outside this lock.
        lock.lock()
        var gpuFrameAdmitted = false
        if ok, let candidate = formatKeyCandidate,
           (codec.videoSubCodecIsHEVC && !sets.isEmpty) || codec.videoSubCodecIsProRes,
           candidate != formatKey {
            formatKey = candidate
            // hybrid444 rides the same packet: the codec field IS the tile
            // negotiation — a client that decodes it must expect type-17
            // tiles; an old client fails the decode and the session was never
            // started as hybrid in the first place.
            let f = StreamFormat(width: captureWidth, height: captureHeight, codec: codec,
                              parameterSets: sets, color: colorMode)
            enqueueSend { [weak self] in
                guard let self else { return }
                do {
                    try self.connection.send(packet(type: .format, payload: f.encode()))
                    log("sent format \(self.captureWidth)x\(self.captureHeight) params=\(sets.count)")
                } catch {
                    self.lock.lock(); self.closed = true; self.lock.unlock()
                    self.signalDisconnect()
                }
            }
        }
        if dataOK {
            var micros = Int64(Date().timeIntervalSince1970 * 1_000_000)
            var traceEncodeMs = -1.0
            if let feed = feedTimes.removeValue(forKey: Int64(pts.value)) {
                traceEncodeMs = Double(now - feed.host) / 1e6
                recordEncodeLatencyLocked(ms: traceEncodeMs, at: now)
                micros = feed.wall
            }
            FrameTrace.shared.record("server", "encoded", pts: micros, [
                "encode_ms": traceEncodeMs, "bytes": length, "key": isKey,
            ])
            // Notify active strategy (e.g. SCDirtyRectHybridPipeline arms the
            // static-quiet Lossless Refine after lossy video output).
            videoPipeline.onVideoFrameEncodedLocked(nowNanos: now)
            bytes += length
            if isKey { keyframes += 1 }
            if closed {
                dropped += 1
            } else {
                pending += 1
                queuedBytes += length
                if pending > sendCap || queuedBytes > sendByteCap {
                    // Congested: drop this frame instead of letting the
                    // send queue grow. ProRes frames are independent;
                    // HEVC keyframes come every 60 frames, so dropping
                    // one costs ~1 s of artefacts and we ask the encoder
                    // for a fresh keyframe right away.
                    pending -= 1
                    queuedBytes -= length
                    dropped += 1
                    FrameTrace.shared.record("server", "dropped", pts: micros, [
                        "reason": "queue", "bytes": length,
                    ])
                    // Any dropped HEVC frame leaves a hole until the
                    // next IDR (~1 s of artefacts), so ask for one
                    // whether or not the dropped frame was a keyframe.
                    if codec.videoSubCodecIsHEVC { forceKeyframe = true }
                } else {
                    let header = PacketHeader(type: .frame, flags: isKey ? 1 : 0,
                                              ptsMicros: micros, payloadLength: UInt32(length))
                    let traceEnqueueAt = DispatchTime.now().uptimeNanoseconds
                    enqueueSend { [weak self] in
                        guard let self else { return }
                        let sendStarted = DispatchTime.now().uptimeNanoseconds
                        do {
                            // T4: header and payload are sealed and written
                            // as-is — no header+payload concatenation, no
                            // dropFirst copy on the frame path.
                            try self.connection.send(header: header, payload: data)
                            let sentAt = DispatchTime.now().uptimeNanoseconds
                            self.lock.lock()
                            self.recordSendDurationLocked(ms: Double(sentAt - sendStarted) / 1e6, at: sentAt)
                            self.sent += 1; self.pending -= 1; self.queuedBytes -= length
                            self.lock.unlock()
                            FrameTrace.shared.record("server", "sent", pts: Int64(header.ptsMicros), [
                                "qwait_ms": Double(sendStarted - traceEnqueueAt) / 1e6,
                                "send_ms": Double(sentAt - sendStarted) / 1e6,
                                "bytes": length,
                            ])
                        } catch {
                            self.lock.lock(); self.pending -= 1; self.queuedBytes -= length; self.closed = true; self.lock.unlock()
                            self.signalDisconnect()
                        }
                    }
                    gpuFrameAdmitted = true
                }
            }
        }
        lock.unlock()
        inFlight.signal()
        // Notify GPU-baseline strategies whether the anchor/fallback ProRes
        // frame actually entered `sendQueue` (runs after `inFlight.signal()`).
        videoPipeline.completeVideoEncodeAdmission(ptsValue: Int64(pts.value), admitted: gpuFrameAdmitted, on: self)
    }

    private static func extractParameterSets(_ fmt: CMFormatDescription) -> [Data]? {
        var count = 0
        var probePtr: UnsafePointer<UInt8>?
        var probeSize = 0
        let first = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
            fmt, parameterSetIndex: 0,
            parameterSetPointerOut: &probePtr, parameterSetSizeOut: &probeSize,
            parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil
        )
        guard first == noErr, count > 0 else { return nil }
        var sets: [Data] = []
        for i in 0..<count {
            var ptr: UnsafePointer<UInt8>?
            var size = 0
            let st = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                fmt, parameterSetIndex: i,
                parameterSetPointerOut: &ptr, parameterSetSizeOut: &size,
                parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
            )
            if st == noErr, let ptr { sets.append(Data(bytes: ptr, count: size)) }
        }
        return sets.isEmpty ? nil : sets
    }

    /// Record one capture→encode latency sample (called under `Server.lock`).
    func recordEncodeLatencyLocked(ms: Double, at now: UInt64) {
        latencySum += ms
        latencyCount += 1
        encodeLatencySamples.append(LatencySample(at: now, ms: ms))
        if encodeLatencySamples.count > 4096 {
            encodeLatencySamples.removeFirst(encodeLatencySamples.count - 4096)
        }
    }

    /// Queue-wait samples are capped separately: tile sessions can enqueue many
    /// chunks per frame, and the ring is only for the percentile read-out.
    func recordSendQueueWaitLocked(ms: Double, at now: UInt64) {
        sendQueueWaitSamples.append(LatencySample(at: now, ms: ms))
        if sendQueueWaitSamples.count > 8192 {
            sendQueueWaitSamples.removeFirst(sendQueueWaitSamples.count - 8192)
        }
    }

    func recordSendDurationLocked(ms: Double, at now: UInt64) {
        sendDurationSamples.append(LatencySample(at: now, ms: ms))
        if sendDurationSamples.count > 8192 {
            sendDurationSamples.removeFirst(sendDurationSamples.count - 8192)
        }
    }

    /// Wrap one sendQueue.async so the time a packet spends waiting behind
    /// earlier sends is observable (`queue wait`), while keeping the serial
    /// sendQueue ordering the protocol depends on.
    func enqueueSend(_ work: @escaping () -> Void) {
        let enqueuedAt = DispatchTime.now().uptimeNanoseconds
        sendQueue.async { [weak self] in
            if let self {
                let startedAt = DispatchTime.now().uptimeNanoseconds
                self.lock.lock()
                self.recordSendQueueWaitLocked(ms: Double(startedAt - enqueuedAt) / 1e6, at: startedAt)
                self.lock.unlock()
            }
            work()
        }
    }

    /// 2 s rolling report timer. The old reportLine triggers stay for tests and
    /// for the session-end report; in a running session the timer is the
    /// canonical cadence (independent of encode count / idle screens).
    func startStatsTimer() {
        let t = DispatchSource.makeTimerSource(queue: sendQueue)
        t.schedule(deadline: .now() + 2, repeating: 2, leeway: .milliseconds(50))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock(); let gone = self.closed; self.lock.unlock()
            if !gone { self.reportLine() }
        }
        t.resume()
        statsTimer = t
    }

    func reportLine() {
        // reportLine can be reached from the encode callback, the capture
        // callback, the timer and the session-end path. Serialise them: the
        // rolling history is a plain struct mutated below.
        reportLock.lock()
        defer { reportLock.unlock() }

        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        let c = captured, e = encoded, s = sent, d = dropped, b = bytes, k = keyframes
        let du = displayUpdates
        let lat = latencyCount > 0 ? latencySum / Double(latencyCount) : 0
        let elapsed = Double(now - startTime) / 1e9
        let aPkts = audioPackets, aBytes = audioBytes
        let pipeSnapshot = videoPipeline.snapshotStatsLocked()
        let encSamples = encodeLatencySamples
        let qWaitSamples = sendQueueWaitSamples
        let sendSamples = sendDurationSamples
        let inFlightNow = inFlight.inFlight
        let inFlightBudget = inFlight.budget
        let queueDepth = pending
        let queueBytesNow = queuedBytes
        lock.unlock()

        var point = ServerStatsPoint(at: now)
        point.captured = c; point.encoded = e; point.sent = s; point.dropped = d
        point.bytes = b; point.displayUpdates = du; point.keyframes = k
        point.audioPackets = aPkts; point.audioBytes = aBytes
        let short = statsWindows.shortDelta(current: point)
        let long = statsWindows.windowDelta(60_000_000_000, current: point)
        statsWindows.record(point)

        let enc2 = LatencySummary.summarize(encSamples, now: now, windowNanos: 2_000_000_000)
        let enc60 = LatencySummary.summarize(encSamples, now: now, windowNanos: 60_000_000_000)
        let qw2 = LatencySummary.summarize(qWaitSamples, now: now, windowNanos: 2_000_000_000)
        let qw60 = LatencySummary.summarize(qWaitSamples, now: now, windowNanos: 60_000_000_000)
        let sd2 = LatencySummary.summarize(sendSamples, now: now, windowNanos: 2_000_000_000)
        let sd60 = LatencySummary.summarize(sendSamples, now: now, windowNanos: 60_000_000_000)

        let fps = elapsed > 0 ? Double(du) / elapsed : 0
        let mbps = elapsed > 0 ? Double(b) * 8 / elapsed / 1e6 : 0
        let audioLine = audioEnabled ? String(format: " audio=%d pkts/%.1fMbps", aPkts, elapsed > 0 ? Double(aBytes) * 8 / elapsed / 1e6 : 0) : ""
        let pipeStats = videoPipeline.formatStats(snapshot: pipeSnapshot, elapsed: elapsed)
        // Legacy line: cumulative session values (kept for existing log parsers
        // and the long-run reports' history). The stats.win lines / JSONL below
        // are the rolling view and should be used for new analysis.
        log(String(format: "stats captured=%d encoded=%d sent=%d dropped=%d key=%d fps=%.1f bitrate=%.1fMbps encLat=%.2fms%@%@", c, e, s, d, k, fps, mbps, lat, pipeStats.detail, pipeStats.modeSuffix) + audioLine)
        // T6b: the same numbers onto the control plane. Use the short window
        // when available so the GUI HUD reflects recent state, not a long-run
        // average; a fresh instance still reports zeros.
        if short.spanSeconds > 0 {
            onStats?(short.fps, short.mbps, enc2.count > 0 ? enc2.avg : 0)
        } else {
            onStats?(fps, mbps, lat)
        }

        func windowLine(_ label: String, _ delta: ServerStatsDelta,
                        _ enc: LatencySummary, _ qw: LatencySummary, _ sd: LatencySummary) -> String {
            String(format: "stats.win win=%@ span=%.2fs fps=%.1f mbps=%.1f encLat p50=%.2f p95=%.2f p99=%.2f max=%.2f n=%d queue=%d inFlight=%d/%d qwait p50=%.2f p95=%.2f n=%d send p50=%.2f p95=%.2f n=%d dropped=%d",
                   label, delta.spanSeconds, delta.fps, delta.mbps,
                   enc.p50, enc.p95, enc.p99, enc.max, enc.count,
                   queueDepth, inFlightNow, inFlightBudget,
                   qw.p50, qw.p95, qw.count, sd.p50, sd.p95, sd.count, delta.dropped)
        }
        log(windowLine("2s", short, enc2, qw2, sd2))
        if long.spanSeconds > 0 { log(windowLine("60s", long, enc60, qw60, sd60)) }

        if let path = statsJSONPath {
            let wall = Date().timeIntervalSince1970
            func row(_ win: Int, _ delta: ServerStatsDelta,
                     _ enc: LatencySummary, _ qw: LatencySummary, _ sd: LatencySummary) -> [String: Any] {
                [
                    "t": wall, "win_s": win, "span_s": delta.spanSeconds,
                    "captured": delta.captured, "encoded": delta.encoded,
                    "sent": delta.sent, "dropped": delta.dropped,
                    "keyframes": delta.keyframes, "bytes": delta.bytes,
                    "display_updates": delta.displayUpdates,
                    "fps": delta.fps, "mbps": delta.mbps,
                    "enc_n": enc.count, "enc_p50_ms": enc.p50, "enc_p95_ms": enc.p95,
                    "enc_p99_ms": enc.p99, "enc_avg_ms": enc.avg, "enc_max_ms": enc.max,
                    "queue_depth": queueDepth, "queue_bytes": queueBytesNow,
                    "in_flight": inFlightNow, "in_flight_budget": inFlightBudget,
                    "send_cap": sendCap,
                    "qwait_n": qw.count, "qwait_p50_ms": qw.p50, "qwait_p95_ms": qw.p95,
                    "send_n": sd.count, "send_p50_ms": sd.p50, "send_p95_ms": sd.p95,
                    "audio_packets": delta.audioPackets, "audio_bytes": delta.audioBytes,
                ]
            }
            appendStatsJSONRow(row(2, short, enc2, qw2, sd2), to: path)
            appendStatsJSONRow(row(60, long, enc60, qw60, sd60), to: path)
        }

        // A virtual display that came up "asleep" gets ~1-2 fps from
        // ScreenCaptureKit no matter what the remote is doing, which looks like
        // "app 自动降帧" but is a capture-side state. Say which state it is in.
        let alertFps = short.spanSeconds > 0 ? short.fps : fps
        if alertFps < 10, let id = preferredDisplayID, id != 0 {
            let asleep = CGDisplayIsAsleep(id) != 0
            let active = CGDisplayIsActive(id) != 0
            log("capture throttle: display=\(id) active=\(active) asleep=\(asleep) frames=\(c)")
            if asleep { wakeDisplay() }
        }
        if lat > 12 { log("WARNING: encode latency \(String(format: "%.1f", lat))ms exceeds 12ms budget") }
        // auto-hybrid 的 `encoded` 只计 ProRes 整帧，不能当丢帧比例分母；
        // 用短窗的 displayUpdates（tile 成功入队 + 整帧编码成功）并只看短窗，
        // 避免启动 4 丢后累计比例永久 >1%（2026-12-20 8h 长跑 14401 行误报）。
        if dropRatioExceedsOnePercent(dropped: short.dropped, updates: short.displayUpdates) {
            log("WARNING: drop ratio exceeds 1%")
        }
    }
}

/// One JSON object per line; a 2 s and a 60 s row per report tick. Simple
/// append (open/seek-end/write/close) — a report every 2 s does not need a
/// persistent handle, and this stays safe if the file is rotated by a soak
/// script between ticks.
private func appendStatsJSONRow(_ object: [String: Any], to path: String) {
    guard JSONSerialization.isValidJSONObject(object),
          let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return }
    let fm = FileManager.default
    if !fm.fileExists(atPath: path) { _ = fm.createFile(atPath: path, contents: nil) }
    guard let handle = FileHandle(forWritingAtPath: path) else { return }
    defer { try? handle.close() }
    _ = try? handle.seekToEnd()
    try? handle.write(contentsOf: data)
    try? handle.write(contentsOf: Data([0x0a]))
}
