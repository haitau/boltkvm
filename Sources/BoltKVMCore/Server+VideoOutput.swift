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
            sendQueue.async { [weak self] in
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
            if let feed = feedTimes.removeValue(forKey: Int64(pts.value)) {
                latencySum += Double(now - feed.host) / 1e6
                latencyCount += 1
                micros = feed.wall
            }
            // T9 hybrid: an HEVC frame on the wire means lossy pixels the
            // static-quiet Lossless Refine must later wash away. Same locked
            // section as the admission logic — the state machine is cheap.
            if codec.usesTiles && !codec.usesGpuDiffTiles {
                dirtyState.noteEncodedVideoFrame(nowNanos: now)
            }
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
                    // Any dropped HEVC frame leaves a hole until the
                    // next IDR (~1 s of artefacts), so ask for one
                    // whether or not the dropped frame was a keyframe.
                    if codec == .hevc { forceKeyframe = true }
                } else {
                    let header = PacketHeader(type: .frame, flags: isKey ? 1 : 0,
                                              ptsMicros: micros, payloadLength: UInt32(length))
                    sendQueue.async { [weak self] in
                        guard let self else { return }
                        do {
                            // T4: header and payload are sealed and written
                            // as-is — no header+payload concatenation, no
                            // dropFirst copy on the frame path.
                            try self.connection.send(header: header, payload: data)
                            self.lock.lock(); self.sent += 1; self.pending -= 1; self.queuedBytes -= length; self.lock.unlock()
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
        if codec.usesGpuRawTiles || codec.usesGpuDiffTiles {
            // gpu-raw / auto-hybrid-prores：把「整帧到底有没有真的进 sendQueue」回报给锚定/回退
            // 路径（被拥塞丢弃、closed、VT 失败都算没投递）。放在 inFlight
            // 归还之后：等待方醒来时并发许可已空闲，下一帧不会无故撞 wait 超时。
            completeGpuRawEncodeAdmission(ptsValue: Int64(pts.value), admitted: gpuFrameAdmitted)
        }

        if encoded > 0 && encoded % 120 == 0 {
            reportLine()
        }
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

    func reportLine() {
        lock.lock()
        let c = captured, e = encoded, s = sent, d = dropped, b = bytes, k = keyframes
        let du = displayUpdates
        let t = tilesSent, td = tilesDropped, tb = tilesBytes
        let rts = rawTilesSent, rtd = rawTilesDropped, rtb = rawTilesBytes, rpf = gpuRawProResFrames
        let lat = latencyCount > 0 ? latencySum / Double(latencyCount) : 0
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - startTime) / 1e9
        let aProRes = autoHybridProResFrames, aAnchor = autoHybridAnchorFrames
        let aNoChange = autoHybridNoChangeFrames
        let aFrame = frameLedger.nextFrameID &- 1, aBaseline = frameLedger.baselineID
        let aFallbackCounts = autoHybridFallbackCounts
        let aFallbackSuppressed = autoHybridSuppressedFallbackLogs
        let modeLine: String
        if codec.usesGpuDiffTiles {
            modeLine = " auto-hybrid-prores"
        } else if codec.usesTiles {
            modeLine = dirtyState.mode == .tiles ? " tiles" : " video"
        } else if codec.usesGpuRawTiles {
            modeLine = " gpu-raw"
        } else {
            modeLine = ""
        }
        lock.unlock()
        let fps = elapsed > 0 ? Double(du) / elapsed : 0
        let mbps = elapsed > 0 ? Double(b) * 8 / elapsed / 1e6 : 0
        let audioLine = audioEnabled ? String(format: " audio=%d pkts/%.1fMbps", audioPackets, elapsed > 0 ? Double(audioBytes) * 8 / elapsed / 1e6 : 0) : ""
        let tileLine = codec.usesTiles
            ? String(format: " tiles=%d sent/%d dropped/%.1fMbps", t, td, elapsed > 0 ? Double(tb) * 8 / elapsed / 1e6 : 0)
            : ""
        // gpu-raw: raw tiles carry the update volume, ProRes frames are only
        // the anchor/fallback, so the two lines stay separate.
        let rawLine = codec.usesGpuRawTiles
            ? String(format: " rawTiles=%d sent/%d dropped/%.1fMbps proresFallback=%d", rts, rtd, elapsed > 0 ? Double(rtb) * 8 / elapsed / 1e6 : 0, rpf)
            : ""
        let autoLine = codec.usesGpuDiffTiles
            ? String(format: " autoProRes=%d anchor=%d noChange=%d frames=%d baseline=%d", aProRes, aAnchor, aNoChange, aFrame, aBaseline)
            : ""
        // P2-3b：逐 reason 回退计数 + 被限频压掉的日志条数，夜间长验据此
        // 判断回退震荡是否真实发生。
        let autoFallbackLine = codec.usesGpuDiffTiles
            ? " " + AutoHybridPolicy.fallbackStatsLine(counts: aFallbackCounts)
              + " autoFallbackSuppressed=\(aFallbackSuppressed)"
            : ""
        log(String(format: "stats captured=%d encoded=%d sent=%d dropped=%d key=%d fps=%.1f bitrate=%.1fMbps encLat=%.2fms%@%@%@%@%@", c, e, s, d, k, fps, mbps, lat, tileLine, rawLine, autoLine, autoFallbackLine, modeLine) + audioLine)
        // T6b: the same numbers onto the control plane, same cadence — no
        // separate timer, so the stream never pays for the control feed.
        onStats?(fps, mbps, lat)
        // A virtual display that came up "asleep" gets ~1-2 fps from
        // ScreenCaptureKit no matter what the remote is doing, which looks like
        // "app 自动降帧" but is a capture-side state. Say which state it is in.
        if fps < 10, let id = preferredDisplayID, id != 0 {
            let asleep = CGDisplayIsAsleep(id) != 0
            let active = CGDisplayIsActive(id) != 0
            log("capture throttle: display=\(id) active=\(active) asleep=\(asleep) frames=\(c)")
            if asleep { wakeDisplay() }
        }
        if lat > 12 { log("WARNING: encode latency \(String(format: "%.1f", lat))ms exceeds 12ms budget") }
        if e > 0 && Double(d) / Double(e + d) > 0.01 { log("WARNING: drop ratio exceeds 1%") }
    }
}
