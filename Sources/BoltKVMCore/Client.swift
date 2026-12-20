import Foundation
import CoreMedia
import CoreVideo
import VideoToolbox

private func decoderOutputCallback(
    decompressionOutputRefCon: UnsafeMutableRawPointer?,
    sourceFrameRefCon: UnsafeMutableRawPointer?,
    status: OSStatus,
    infoFlags: VTDecodeInfoFlags,
    imageBuffer: CVBuffer?,
    presentationTimeStamp: CMTime,
    duration: CMTime
) {
    guard let refcon = decompressionOutputRefCon else { return }
    let d = Unmanaged<VideoDecoder>.fromOpaque(refcon).takeUnretainedValue()
    d.handleDecoded(status: status, flags: infoFlags, imageBuffer: imageBuffer, pts: presentationTimeStamp)
}

/// Rate-limited client→server IDR request decision, extracted for tests: on a
/// congested stream the drop path can fire dozens of times per second, and one
/// request per interval is enough to re-anchor the stream.
struct KeyframeRequestPolicy {
    private var lastRequestAt: UInt64 = 0
    private let minIntervalNanos: UInt64

    init(minIntervalNanos: UInt64 = 300_000_000) {
        self.minIntervalNanos = minIntervalNanos
    }

    /// True when a frame lost at `now` should trigger a request. `needsKeyframes`
    /// is false for ProRes (frame-independent drops need no re-anchor).
    mutating func shouldRequest(now: UInt64, needsKeyframes: Bool) -> Bool {
        guard needsKeyframes else { return false }
        if lastRequestAt != 0, now - lastRequestAt < minIntervalNanos { return false }
        lastRequestAt = now
        return true
    }
}

final class VideoDecoder {
    private var session: VTDecompressionSession?
    private var format: CMFormatDescription?
    private let lock = NSLock()

    var renderer: Renderer? {
        didSet {
            renderer?.onRawTileOverflow = { [weak self] in self?.noteRawTileOverflow() }
            renderer?.onTileOverflow = { [weak self] in self?.noteRawTileOverflow() }
        }
    }
    private var serverToLocalOffsetMicros: Int64 = 0
    private var clockSyncRTTms: Double = .infinity
    private var warnedClock = false
    var latencies: [Double] = []
    var recvLatencies: [Double] = []
    var decoded = 0
    var dropped = 0
    var lastDecodeLatencyMs: Double = 0
    /// Frames handed to VideoToolbox but not yet delivered back. Its queue is
    /// unbounded: when decode is slower than the stream, frames pile up and the
    /// picture falls seconds behind instead of dropping. Cap it at 2.
    private var inFlight = 0
    var firstPacketAt: UInt64 = 0
    var lastDecodedAt: UInt64 = 0
    private var loggedPixelFormat = false
    /// True when a lost frame needs a server-side re-anchor:
    ///  - HEVC: a lost P frame breaks the reference chain until the next IDR;
    ///  - hybrid/gpu-raw (ProRes sub-codec): the whole frame is the persistent
    ///    `baseTexture` anchor. Dropping it lets later lossless patches land
    ///    on a stale base — the server's differ baseline has already advanced,
    ///    so only a fresh full frame can repair it.
    /// A plain ProRes frame is independent, so dropping one costs nothing.
    private var needsKeyframes = false
    private var keyframeRequests = KeyframeRequestPolicy()
    /// T9: true once a format packet negotiated `VideoCodec.hybrid444`. Until
    /// then tileFrame packets are dropped: the wire contract only allows them
    /// on hybrid sessions, and the stream size needed to validate their rects
    /// comes from exactly that format packet.
    private var hybridActive = false
    private var hybridWidth = 0
    private var hybridHeight = 0
    /// Patches/blocks handed to the renderer since the last report; internal
    /// (not private) so tests can pin the accept path without a Renderer.
    var tilesApplied = 0
    /// T3 gpu-raw: 与 `hybridActive` 平行的独立开关（LZ4 tileFrame 的门禁不
    /// 受它影响）。rawTileFrame 只在协商了 `VideoCodec.gpuRawTile` 的会话放
    /// 行；`rawTileWidth/Height` 记录该 format 包的流尺寸，供
    /// `RawTileCodec.validate` 校验坐标与块数（非 gpu-raw 的 configure 路径
    /// 把这三个值关掉，hybrid444/hybridProRes 行为不变）。
    private var rawTileActive = false
    private var rawTileWidth = 0
    private var rawTileHeight = 0
    /// Wired by SessionPump to send the `requestKeyframe` command to the server.
    var onRequestKeyframe: (() -> Void)?
    /// Debug-only (R-2, 2026-12-04): when set, every Nth frame is dropped
    /// before decode — exactly like a queue-full drop — so the client→server
    /// keyframe-request path can be exercised on real hardware without a weak
    /// link. Inert unless `BOLTKVM_CLIENT_DROP_EVERY_N` is set.
    private static let debugDropEveryN: Int = {
        guard let raw = ProcessInfo.processInfo.environment["BOLTKVM_CLIENT_DROP_EVERY_N"],
              let n = Int(raw), n > 0 else { return 0 }
        return n
    }()
    private var framesSeen = 0

    /// Server wall-clock micros → local wall-clock micros. The one shared
    /// conversion for both frame paths (`handleDecoded` for video frames,
    /// `handleTileFrame` for tile patches); before T6 the tile path passed the
    /// raw server wall clock through, biasing every tile latency metric by the
    /// full clock offset. Pure; unit-tested.
    static func applyClockOffset(_ micros: Int64, offset: Int64) -> Int64 {
        micros - offset
    }

    func setClockOffset(_ offset: Int64, rttMs: Double) {
        lock.lock()
        // A congested sample (RTT in seconds) says nothing about the clocks: it
        // measured a full queue, not the path. Keep the best RTT seen and only
        // let comparable samples move the offset.
        if rttMs <= clockSyncRTTms + 2 {
            clockSyncRTTms = min(clockSyncRTTms, rttMs)
            serverToLocalOffsetMicros = offset
        }
        let settled = clockSyncRTTms
        lock.unlock()
        if settled > 50 && !warnedClock {
            warnedClock = true
            log("time sync RTT \(String(format: "%.1f", settled))ms is high; latency metrics suppressed until a stable sample")
        }
    }

    func configure(_ f: StreamFormat) throws {
        guard (1...16384).contains(f.width), (1...16384).contains(f.height) else {
            throw NSError(domain: "boltkvm", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "bad stream size \(f.width)x\(f.height)"])
        }
        lock.lock()
        needsKeyframes = f.codec.videoSubCodecIsHEVC
            || f.codec.usesTiles
            || f.codec.usesGpuRawTiles
        keyframeRequests = KeyframeRequestPolicy()
        lock.unlock()
        var fmt: CMFormatDescription?
        if f.codec == .hevc {
            fmt = try Self.makeHEVCFormatDescription(from: f.parameterSets)
            format = fmt
            lock.lock()
            hybridActive = false
            rawTileActive = false
            lock.unlock()
            renderer?.clearHybridStream()
        } else if f.codec == .hybrid444 {
            // T9: the hybrid session carries HEVC Low-Latency video frames
            // AND lossless tileFrame patches. The format packet's parameter
            // sets configure the video sub-decoder; the tile patches go to
            // the renderer's persistent texture (no VideoToolbox involved).
            fmt = try Self.makeHEVCFormatDescription(from: f.parameterSets)
            format = fmt
            lock.lock()
            hybridActive = true
            hybridWidth = f.width
            hybridHeight = f.height
            rawTileActive = false
            lock.unlock()
            renderer?.setHybridStream(width: f.width, height: f.height)
        } else {
            // ProRes 422 / hybridProRes / gpuRawTile all ride the ProRes 422
            // video sub-codec (`videoSubCodecIsProRes`), so the VT setup below
            // is shared. gpuRawTile (T3) additionally arms rawTileFrame and
            // reuses the same persistent baseTexture via setHybridStream, so
            // raw blits and fallback ProRes frames land in one target.
            let isHybridProRes = f.codec == .hybridProRes || f.codec.usesGpuDiffTiles
            let isGpuRawTile = f.codec.usesGpuRawTiles
            lock.lock()
            hybridActive = isHybridProRes
            rawTileActive = isGpuRawTile
            if isHybridProRes {
                hybridWidth = f.width
                hybridHeight = f.height
            }
            if isGpuRawTile {
                rawTileWidth = f.width
                rawTileHeight = f.height
            }
            lock.unlock()
            if isHybridProRes || isGpuRawTile {
                renderer?.setHybridStream(width: f.width, height: f.height)
            } else {
                renderer?.clearHybridStream()
            }
            let st = CMVideoFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                codecType: kCMVideoCodecType_AppleProRes422,
                width: Int32(f.width),
                height: Int32(f.height),
                extensions: nil,
                formatDescriptionOut: &fmt
            )
            guard st == noErr, let fmt else {
                throw NSError(domain: "boltkvm", code: Int(st), userInfo: [NSLocalizedDescriptionKey: "prores format desc \(st)"])
            }
            format = fmt
        }

        if let old = session {
            VTDecompressionSessionInvalidate(old)
            session = nil
        }
        // ProRes 422 is 10-bit on the wire regardless of the requested colour
        // mode, so decode into 10-bit even for standard: asking for an 8-bit
        // buffer here would throw the extra bits away right after decoding.
        let pixelFormat: OSType = f.codec.videoSubCodecIsProRes
            ? kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
            : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: pixelFormat,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        let spec: [CFString: Any] = [
            kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true,
        ]
        var refcon = Unmanaged.passUnretained(self).toOpaque()
        var record = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: decoderOutputCallback,
            decompressionOutputRefCon: refcon
        )
        // ProRes hardware *decode* engines are also Pro-tier-only (M1 Pro and
        // later Pro-class chips). Probe with a hardware-required session before
        // the real one so a base-tier Mac learns immediately — in its own log,
        // not as unexplained slowness — that it will be software-decoding.
        if f.codec.videoSubCodecIsProRes {
            var probeSession: VTDecompressionSession?
            var probeSpec: [CFString: Any] = spec
            probeSpec[kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder] = true
            let pst = VTDecompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                formatDescription: fmt!,
                decoderSpecification: probeSpec as CFDictionary,
                imageBufferAttributes: attrs as CFDictionary,
                outputCallback: &record,
                decompressionSessionOut: &probeSession
            )
            if pst == noErr, let probe = probeSession {
                VTDecompressionSessionInvalidate(probe)
                log("decoder: hardware ProRes decoder confirmed")
            } else {
                log("warning: no hardware ProRes decoder on this Mac; software decode may not sustain 60 fps at high resolution — ask the server to use --codec hevc")
            }
        }
        var s: VTDecompressionSession?
        let ds = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: fmt!,
            decoderSpecification: spec as CFDictionary,
            imageBufferAttributes: attrs as CFDictionary,
            outputCallback: &record,
            decompressionSessionOut: &s
        )
        guard ds == noErr, let s else {
            throw NSError(domain: "boltkvm", code: Int(ds), userInfo: [NSLocalizedDescriptionKey: "VTDecompressionSessionCreate \(ds)"])
        }
        VTSessionSetProperty(s, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        session = s
        log("decoder ready \(f.width)x\(f.height) codec=\(f.codec) params=\(f.parameterSets.count)")
    }

    /// HEVC parameter sets → CMFormatDescription. Shared by the `.hevc` and
    /// `.hybrid444` configure paths. The parameter sets are copied into
    /// buffers we own: the pointers from `Data.withUnsafeBytes` are only
    /// valid inside that closure, and an empty parameter set would hand
    /// VideoToolbox a nil base address.
    static func makeHEVCFormatDescription(from parameterSets: [Data]) throws -> CMFormatDescription {
        let keep = parameterSets.filter { !$0.isEmpty }
        guard !keep.isEmpty else {
            throw NSError(domain: "boltkvm", code: -2,
                          userInfo: [NSLocalizedDescriptionKey: "no HEVC parameter sets"])
        }
        var pointers: [UnsafePointer<UInt8>] = []
        var sizes: [Int] = []
        var buffers: [UnsafeMutablePointer<UInt8>] = []
        defer { buffers.forEach { $0.deallocate() } }
        for ps in keep {
            let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: max(1, ps.count))
            ps.copyBytes(to: buf, count: ps.count)
            buffers.append(buf)
            pointers.append(UnsafePointer(buf))
            sizes.append(ps.count)
        }
        var fmt: CMFormatDescription?
        let st: OSStatus = pointers.withUnsafeBufferPointer { pbuf in
            sizes.withUnsafeBufferPointer { sbuf in
                CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: pointers.count,
                    parameterSetPointers: pbuf.baseAddress!,
                    parameterSetSizes: sbuf.baseAddress!,
                    nalUnitHeaderLength: 4,
                    extensions: nil,
                    formatDescriptionOut: &fmt
                )
            }
        }
        guard st == noErr, let fmt else {
            throw NSError(domain: "boltkvm", code: Int(st), userInfo: [NSLocalizedDescriptionKey: "format desc \(st)"])
        }
        return fmt
    }

    /// T9: `PacketType.tileFrame` dispatch (hybrid444 sessions only). Decodes
    /// the LZ4 patches fail-closed and hands them to the renderer's persistent
    /// texture. A tileFrame that arrives before its hybrid444 format packet is
    /// dropped — without configure() there is no negotiated stream size to
    /// validate the rects against, which is exactly what keeps a forged or
    /// out-of-band tile from touching the screen.
    func handleTileFrame(payload: Data, ptsMicros: Int64) {
        lock.lock()
        let hybrid = hybridActive
        let w = hybridWidth
        let h = hybridHeight
        lock.unlock()
        guard hybrid, let renderer else { return }
        // Same unlocked offset read as handleDecoded — no locking change here.
        let offset = serverToLocalOffsetMicros
        guard let patches = DirtyRectCodec.decode(payload, expectedWidth: w, expectedHeight: h) else {
            lock.lock(); dropped += 1; lock.unlock()
            return
        }
        lock.lock(); tilesApplied += patches.count; lock.unlock()
        FrameTrace.shared.record("client", "recv", pts: ptsMicros, [
            "recv_ms": Double(Int64(Date().timeIntervalSince1970 * 1_000_000) - (ptsMicros - offset)) / 1000.0,
            "offset_us": offset, "tiles": patches.count,
        ])
        renderer.submitTiles(patches, captureLocalMicros: Self.applyClockOffset(ptsMicros, offset: offset))
    }

    /// T3: `PacketType.rawTileFrame` dispatch (gpuRawTile sessions only). The
    /// same fail-closed contract as `handleTileFrame`: a raw frame that
    /// arrives before a gpuRawTile format packet — or on any other negotiated
    /// codec — never reaches the renderer, because without that format packet
    /// there is no stream size to validate tile coords against (a forged or
    /// out-of-band tile would otherwise be able to write anywhere in
    /// baseTexture). Malformed payloads count as `dropped` exactly like a
    /// failed LZ4 decode.
    func handleRawTileFrame(payload: Data, ptsMicros: Int64) {
        lock.lock()
        let active = rawTileActive
        let w = rawTileWidth
        let h = rawTileHeight
        lock.unlock()
        guard active else { return }
        // Same unlocked offset read as handleTileFrame — no locking change here.
        let offset = serverToLocalOffsetMicros
        // Fail-closed: any length/coord/size mismatch rejects the WHOLE frame
        // (no partial tile application — a half-applied frame would leave the
        // screen torn with no way to know which tiles arrived).
        guard let frame = RawTileCodec.validate(payload, expectedWidth: w, expectedHeight: h) else {
            lock.lock(); dropped += 1; lock.unlock()
            return
        }
        lock.lock(); tilesApplied += frame.tileCount; lock.unlock()
        FrameTrace.shared.record("client", "recv", pts: ptsMicros, [
            "recv_ms": Double(Int64(Date().timeIntervalSince1970 * 1_000_000) - (ptsMicros - offset)) / 1000.0,
            "offset_us": offset, "tiles": frame.tileCount,
        ])
        renderer?.submitRawTiles(frame,
                                 captureLocalMicros: Self.applyClockOffset(ptsMicros, offset: offset))
    }

    /// Drop-path hook: decode queue full or decode failure. For HEVC the
    /// server must force a keyframe or the picture stays corrupted until the
    /// next IDR; rate-limited so a congested stream cannot flood the link.
    private func noteFrameLost() {
        lock.lock()
        let allowed = keyframeRequests.shouldRequest(
            now: DispatchTime.now().uptimeNanoseconds, needsKeyframes: needsKeyframes)
        lock.unlock()
        guard allowed else { return }
        onRequestKeyframe?()
    }

    /// gpu-raw 裸块队列溢出：Renderer 丢弃最旧帧会造成缺块，必须请求服务端
    /// 整帧重锚定。显式传入 true，与整帧丢失共用同一个 300 ms 限速器。
    func noteRawTileOverflow(now: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        lock.lock()
        let allowed = keyframeRequests.shouldRequest(now: now, needsKeyframes: true)
        lock.unlock()
        guard allowed else { return }
        onRequestKeyframe?()
    }

    /// Keeps one frame's decrypted bytes alive for as long as VideoToolbox may
    /// still be reading them (T4 zero-copy path). The CMBlockBuffer references
    /// this box through the custom block source's refCon; CoreMedia calls
    /// `FreeBlock` exactly once when the block buffer is disposed (guaranteed
    /// whenever a memory block was supplied), and the block buffer is retained
    /// by the sample buffer that `VTDecompressionSessionDecodeFrame` holds
    /// until the frame's output callback has been delivered. The box is
    /// therefore released strictly after the last read — never while VT is
    /// still decoding, which is what makes wrapping the frame in place safe.
    ///
    /// T2 内存治理：`NSData.bytes` 标注了 `NS_RETURNS_INNER_POINTER`，Swift/ObjC
    /// 互操作每次读取都会执行 `objc_retainAutorelease(bytes)`，在无内层
    /// `autoreleasepool` 的长循环工作线程里会把每一帧 4–6 MiB `__NSSwiftData`
    /// 永久滞留至断连（实测 64s 泄漏 18.3 GB）。改用 `CFDataGetBytePtr`
    /// 直接取只读指针（无 autorelease 语义），同时由 `FrameBytes` 强持有 `CFData`
    /// 直至 `FreeBlock` 回调释放。
    internal final class FrameBytes {
        let bytes: CFData
        init(_ data: Data) {
            bytes = (data as NSData) as CFData
        }
        /// Valid for the box's whole lifetime (`CFDataGetBytePtr` does not move
        /// and never autoreleases the backing `__NSSwiftData`).
        var pointer: UnsafeMutableRawPointer? {
            let len = CFDataGetLength(bytes)
            guard len > 0, let ptr = CFDataGetBytePtr(bytes) else { return nil }
            return UnsafeMutableRawPointer(mutating: ptr)
        }
    }

    func decode(_ data: Data, ptsMicros: Int64) {
        autoreleasepool {
            decodeInPool(data, ptsMicros: ptsMicros)
        }
    }

    private func decodeInPool(_ data: Data, ptsMicros: Int64) {
        guard let session, let format else { return }
        lock.lock()
        let queued = inFlight
        lock.unlock()
        if queued >= 2 {
            lock.lock(); dropped += 1; lock.unlock()
            noteFrameLost()
            return
        }
        if Self.debugDropEveryN > 0 {
            lock.lock()
            framesSeen += 1
            let inject = framesSeen % Self.debugDropEveryN == 0
            lock.unlock()
            if inject {
                lock.lock(); dropped += 1; lock.unlock()
                noteFrameLost()
                return
            }
        }
        let offset = serverToLocalOffsetMicros
        lock.lock(); let syncRTT = clockSyncRTTms; lock.unlock()
        if syncRTT < 50 {
            let recvLatency = Double(Int64(Date().timeIntervalSince1970 * 1_000_000) - (ptsMicros - offset)) / 1000.0
            if recvLatency > 0 && recvLatency < 10_000 {
                lock.lock(); recvLatencies.append(recvLatency); lock.unlock()
            }
            FrameTrace.shared.record("client", "recv", pts: ptsMicros, [
                "recv_ms": recvLatency, "offset_us": offset,
            ])
        }
        // T4 zero-copy: hand VideoToolbox the decrypted bytes in place instead
        // of CMBlockBufferReplaceDataBytes-copying the whole frame (one less
        // full-frame copy per received frame). Ownership: `passRetained` hands
        // the box to the block source; if creation fails, FreeBlock never runs
        // and the explicit release below keeps the balance. On success the
        // block buffer owns it and releases it in FreeBlock at disposal — see
        // FrameBytes for why that is always after VT finished with the bytes.
        let box = FrameBytes(data)
        let boxRef = Unmanaged.passRetained(box)
        var source = CMBlockBufferCustomBlockSource()
        source.FreeBlock = { refcon, _, _ in
            guard let refcon else { return }
            Unmanaged<FrameBytes>.fromOpaque(refcon).release()
        }
        source.refCon = boxRef.toOpaque()
        var bb: CMBlockBuffer?
        let bst = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: box.pointer, blockLength: data.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: &source,
            offsetToData: 0, dataLength: data.count, flags: 0, blockBufferOut: &bb
        )
        guard bst == noErr, let bb else {
            boxRef.release()   // FreeBlock will not run; undo the passRetained
            return
        }
        let pts = CMTime(value: CMTimeValue(ptsMicros), timescale: 1_000_000)
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 60),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )
        var sampleSize = data.count
        var sbuf: CMSampleBuffer?
        let sst = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: bb, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize, sampleBufferOut: &sbuf
        )
        guard sst == noErr, let sbuf else { return }
        if firstPacketAt == 0 { firstPacketAt = DispatchTime.now().uptimeNanoseconds }
        let flags = VTDecodeFrameFlags(rawValue: 1) // EnableAsynchronousDecompression
        lock.lock(); inFlight += 1; lock.unlock()
        // T7：登记在途整帧，直到 handleDecoded 回调 submit 或失败才注销。
        // 渲染器据此暂缓比该整帧更新的裸块——否则先落的裸块会被迟到整帧
        // 整幅盖掉且服务端基线已推进不再补发（6K 真机永久残影）。
        renderer?.videoFrameDecodeStarted(serverPtsMicros: ptsMicros,
                                          captureLocalMicros: Self.applyClockOffset(ptsMicros, offset: offset))
        let dst = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sbuf, flags: flags, frameRefcon: nil, infoFlagsOut: nil)
        if dst != noErr {
            renderer?.videoFrameDecodeFinished(serverPtsMicros: ptsMicros)
            lock.lock(); inFlight = max(0, inFlight - 1); dropped += 1; lock.unlock()
            noteFrameLost()
        }
    }

    func handleDecoded(status: OSStatus, flags: VTDecodeInfoFlags, imageBuffer: CVBuffer?, pts: CMTime) {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock(); inFlight = max(0, inFlight - 1); lock.unlock()
        let offset = serverToLocalOffsetMicros
        lock.lock()
        let syncRTT = clockSyncRTTms
        var lost = false
        if status == noErr, let imageBuffer {
            if !loggedPixelFormat {
                loggedPixelFormat = true
                let f = CVPixelBufferGetPixelFormatType(imageBuffer)
                let chars = [24,16,8,0].map { String(UnicodeScalar(UInt8((f >> UInt32($0)) & 0xff))) }.joined()
                log("decoded pixel format 0x\(String(f, radix: 16)) '\(chars)' planes=\(CVPixelBufferGetPlaneCount(imageBuffer))")
            }
            decoded += 1
            lastDecodedAt = now
            let serverMicros = Int64(CMTimeGetSeconds(pts) * 1_000_000)
            if serverMicros > 0 {
                let localMicros = Int64(Date().timeIntervalSince1970 * 1_000_000)
                let latency = Double(localMicros - (serverMicros - offset)) / 1000.0
                if syncRTT < 50 && latency > 0 && latency < 10_000 { latencies.append(latency) }
                FrameTrace.shared.record("client", "decoded", pts: serverMicros, ["decode_ms": latency])
            }
            let captureLocal = Self.applyClockOffset(serverMicros, offset: offset)
            let decodedLocal = Int64(Date().timeIntervalSince1970 * 1_000_000)
            renderer?.submit(imageBuffer, captureLocalMicros: captureLocal,
                             decodedLocalMicros: decodedLocal)
        } else {
            dropped += 1
            lost = true
        }
        let serverPtsExact = Int64(CMTimeConvertScale(pts, timescale: 1_000_000,
                                                      method: .roundHalfAwayFromZero).value)
        lock.unlock()
        // T7：无论成功还是失败，整帧解码的回调都已到，注销在途登记并放行
        // 等待中的裸块（成功路径 submit 已把整帧排进本轮 draw）。
        renderer?.videoFrameDecodeFinished(serverPtsMicros: serverPtsExact)
        if lost { noteFrameLost() }
    }

    var elapsed: Double {
        guard firstPacketAt != 0, lastDecodedAt != 0 else { return 0 }
        return Double(lastDecodedAt - firstPacketAt) / 1e9
    }

    func report() {
        // Snapshot under the same lock the decode path appends with: sorting a
        // shared Array while another thread appends to it can trap, and these
        // arrays grow for the whole session (60 fps → 216k entries per hour).
        lock.lock()
        let d = decoded, dr = dropped
        let e = elapsed
        let sorted = latencies.sorted()
        let rsorted = recvLatencies.sorted()
        latencies.removeAll(keepingCapacity: true)
        recvLatencies.removeAll(keepingCapacity: true)
        lock.unlock()
        let fps = e > 0 ? Double(d) / e : 0
        let p50 = sorted.isEmpty ? 0 : sorted[sorted.count / 2]
        let p95 = sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int((Double(sorted.count) * 0.95).rounded(.up)) - 1)]
        let maxv = sorted.last ?? 0
        let rp50 = rsorted.isEmpty ? 0 : rsorted[rsorted.count / 2]
        let rp95 = rsorted.isEmpty ? 0 : rsorted[min(rsorted.count - 1, Int((Double(rsorted.count) * 0.95).rounded(.up)) - 1)]
        lock.lock(); let tiles = tilesApplied; lock.unlock()
        let tileLine = tiles > 0 ? String(format: " tiles=%d applied", tiles) : ""
        log(String(format: "decode decoded=%d failed=%d elapsed=%.3fs fps=%.1f recv p50=%.1fms p95=%.1fms decodeLatency p50=%.1fms p95=%.1fms max=%.1fms%@", d, dr, e, fps, rp50, rp95, p50, p95, maxv, tileLine))
        if p95 > 33 { log("WARNING: decode latency P95 \(String(format: "%.1f", p95))ms exceeds 33ms budget") }
        if dr > 0 { log("WARNING: \(dr) decode failures") }
    }
}
