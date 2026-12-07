// dirtyrect-probe.swift
//
// T8 ScreenCaptureKit dirty-rect + LZ4 probe (M3 10x upgrade groundwork).
// Captures the largest display (built-in virtual screen / main display on the
// test Macs) as BGRA via SCStreamConfiguration, reads SCStreamFrameInfo.dirtyRects
// per frame, and measures for three typical scenarios (IDE typing, scrolling,
// fullscreen-video-like animation), N frames each:
//   - dirty-area ratio of each frame
//   - LZ4 (Compression framework, COMPRESSION_LZ4) full-frame compress time + size
//   - LZ4 dirty-rect compress time + size (rects row-packed before compressing)
//   - optional ProRes 422 (VideoToolbox hardware) per-frame latency + size for the
//     same frames, as the in-repo baseline for latency/bandwidth comparison
// The goal is calibrating the auto dirty-rect switching threshold (initial 35%).
//
// Scenarios: the probe samples the screen; screen activity must exist. Either run
// it with --drive (the probe opens its own windows: typing text, auto-scrolling
// text, and an animating "video" pane) or create the activity manually during the
// run and pass --scenario to label it.
//
// Screen Recording TCC is required. From a context without it the probe exits
// (3) before touching ScreenCaptureKit; authorize in System Settings >
// Privacy & Security > Screen & System Audio Recording, then relaunch.
//
// Build: Compression auto-links via `import Compression` (module -> libcompression).
// On macOS 26/27 SDKs there is no Compression.framework left to pass to -framework,
// so do NOT add `-framework Compression`:
//   swiftc -O tools/dirtyrect-probe.swift -framework ScreenCaptureKit -o /tmp/dirtyrect-probe
// (older SDKs that still ship Compression.framework also accept `-framework Compression`)
// Run:
//   /tmp/dirtyrect-probe                      # all 3 scenarios, 300 frames each
//   /tmp/dirtyrect-probe --scenario scroll    # one scenario, manual activity
//   /tmp/dirtyrect-probe --drive --prores     # self-driven windows + ProRes baseline
// Flags: --scenario typing|scroll|video|all  --frames N  --width W --height H
//        --display <id>  --drive  --prores

import Foundation
import CoreMedia
import CoreVideo
import ScreenCaptureKit
import Compression
import AppKit
import VideoToolbox

// MARK: - Config

enum Scenario: String {
    case typing, scroll, video
}

struct ProbeConfig {
    var scenarios: [Scenario] = [.typing, .scroll, .video]
    var frames = 300
    var width = 1920
    var height = 1080
    var displayID: CGDirectDisplayID?
    var drive = false
    var prores = false
}

// MARK: - Percentiles & formatting

func pct(_ xs: [Double], _ p: Double) -> Double {
    guard !xs.isEmpty else { return 0 }
    let s = xs.sorted()
    return s[max(0, min(s.count - 1, Int((p / 100.0) * Double(s.count - 1))))]
}

func mean(_ xs: [Double]) -> Double {
    xs.isEmpty ? 0 : xs.reduce(0, +) / Double(xs.count)
}

func fmtKB(_ bytes: Double) -> String {
    bytes >= 1_048_576.0 ? String(format: "%.2f MB", bytes / 1_048_576.0) : String(format: "%.1f KB", bytes / 1024.0)
}

// MARK: - LZ4 helpers (Compression framework, COMPRESSION_LZ4)

func lz4MaxSize(_ n: Int) -> Int { n + n / 255 + 64 }

func lz4CompressRows(base: UnsafeRawPointer, bytesPerRow: Int, x: Int, y: Int, w: Int, h: Int,
                     scratch: UnsafeMutablePointer<UInt8>, dst: UnsafeMutablePointer<UInt8>) -> (ms: Double, bytes: Int) {
    // Pack the rect's rows into a contiguous scratch block, then LZ4 the block.
    let rowBytes = w * 4
    let t0 = DispatchTime.now().uptimeNanoseconds
    for row in 0..<h {
        let src = base + (y + row) * bytesPerRow + x * 4
        memcpy(scratch + row * rowBytes, src, rowBytes)
    }
    let n = compression_encode_buffer(dst, lz4MaxSize(rowBytes * h),
                                      scratch, rowBytes * h,
                                      nil, COMPRESSION_LZ4)
    let ms = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
    return (ms, max(0, n))
}

// MARK: - ProRes 422 baseline encoder (optional)

final class ProResEncoder {
    private var session: VTCompressionSession?
    private let lock = NSLock()
    private var feedTimes: [Int64: UInt64] = [:]
    private(set) var count = 0
    private(set) var bytesTotal = 0
    private(set) var latenciesMs: [Double] = []
    private(set) var bytesList: [Int] = []
    private var frameCounter: Int64 = 0

    init(width: Int, height: Int) throws {
        var s: VTCompressionSession?
        let spec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true,
        ]
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_AppleProRes422,
            encoderSpecification: spec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: { refcon, _, status, _, sampleBuffer in
                let enc = Unmanaged<ProResEncoder>.fromOpaque(refcon!).takeUnretainedValue()
                enc.onEncoded(status: status, sampleBuffer: sampleBuffer)
            },
            refcon: Unmanaged.passUnretained(self).toOpaque(),
            compressionSessionOut: &s)
        guard status == noErr, let s else {
            throw NSError(domain: "dirtyrect-probe", code: Int(status),
                          userInfo: [NSLocalizedDescriptionKey: "ProRes session create failed: \(status)"])
        }
        session = s
        _ = VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue as CFTypeRef)
        _ = VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: 60 as CFTypeRef)
    }

    func encode(_ pixelBuffer: CVPixelBuffer) {
        guard let session else { return }
        lock.lock()
        frameCounter += 1
        let ptsValue = frameCounter
        feedTimes[ptsValue] = DispatchTime.now().uptimeNanoseconds
        lock.unlock()
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: pixelBuffer,
            presentationTimeStamp: CMTime(value: CMTimeValue(ptsValue), timescale: 600),
            duration: CMTime(value: 1, timescale: 60),
            frameProperties: nil, sourceFrameRefcon: nil, infoFlagsOut: nil)
        if status != noErr {
            lock.lock()
            _ = feedTimes.removeValue(forKey: ptsValue)
            lock.unlock()
        }
    }

    private func onEncoded(status: OSStatus, sampleBuffer: CMSampleBuffer?) {
        let now = DispatchTime.now().uptimeNanoseconds
        guard status == noErr, let sbuf = sampleBuffer else { return }
        let length = CMSampleBufferGetDataBuffer(sbuf).map { CMBlockBufferGetDataLength($0) } ?? 0
        let pts = CMSampleBufferGetPresentationTimeStamp(sbuf)
        lock.lock()
        if let feed = feedTimes.removeValue(forKey: Int64(pts.value)) {
            count += 1
            bytesTotal += length
            bytesList.append(length)
            latenciesMs.append(Double(now - feed) / 1e6)
        }
        lock.unlock()
    }

    func finish() {
        if let session {
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(session)
        }
        session = nil
    }
}

// MARK: - Per-scenario statistics

final class ScenarioStats {
    var ratios: [Double] = []
    var lz4FullMs: [Double] = []
    var lz4FullBytes: [Int] = []
    var lz4DirtyMs: [Double] = []
    var lz4DirtyBytes: [Int] = []
    var proresMs: [Double] = []
    var proresBytes: [Int] = []
    var zeroDirtyFrames = 0
    var attachmentMissingFrames = 0
    var beyondBoundsRects = 0
    var received = 0
    var incompleteSkipped = 0
}

// MARK: - Frame attachments
//
// macOS 27 attaches stream frame info as dictionary entries under the new
// SCStreamUpdateFrame* key names, and CMGetAttachment does not surface them;
// read the per-sample attachments dict directly. Older keys/channels kept as
// fallbacks for cross-version robustness. Measured on macOS 27.2: dirtyRects
// arrive in capture-buffer pixel space (display resolution and the buffer/display
// scale are attached separately as SCStreamUpdateFrameDisplayResolution /
// SCStreamUpdateFrameContentScale).

func frameAttachment(_ sb: CMSampleBuffer, _ keys: [String]) -> Any? {
    if let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]],
       let dict = arr.first {
        for key in keys {
            if let v = dict[key as CFString] { return v }
        }
    }
    for key in keys {
        if let v = CMGetAttachment(sb, key: key as CFString, attachmentModeOut: nil) { return v }
    }
    return nil
}

func frameStatus(_ sb: CMSampleBuffer) -> Int? {
    guard let v = frameAttachment(sb, [SCStreamFrameInfo.status.rawValue, "SCStreamUpdateFrameStatus", "SCFrameStatus"]) else { return nil }
    return (v as? NSNumber)?.intValue
}

func frameDirtyRects(_ sb: CMSampleBuffer) -> (rects: [CGRect], present: Bool) {
    guard let v = frameAttachment(sb, [SCStreamFrameInfo.dirtyRects.rawValue, "SCStreamUpdateFrameDirtyRect", "DirtyRects"]) else {
        return ([], false)
    }
    guard let list = v as? [Any] else { return ([], true) }
    let rects = list.compactMap { item -> CGRect? in
        if let val = item as? NSValue { return val.rectValue }
        guard let d = item as? NSDictionary else { return nil }
        func num(_ k: String) -> Double { (d[k] as? NSNumber)?.doubleValue ?? 0 }
        return CGRect(x: num("X"), y: num("Y"), width: num("Width"), height: num("Height"))
    }
    return (rects, true)
}

// MARK: - Frame sink

final class FrameSink: NSObject, SCStreamOutput {
    let stats: ScenarioStats
    let prores: ProResEncoder?

    init(stats: ScenarioStats, prores: ProResEncoder?) {
        self.stats = stats
        self.prores = prores
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid, let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        // Skip incomplete/idle frames: dirtyRects of those are not meaningful.
        if let statusRaw = frameStatus(sampleBuffer), statusRaw != SCFrameStatus.complete.rawValue {
            stats.incompleteSkipped += 1
            return
        }

        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return }
        let bufW = CVPixelBufferGetWidth(pb)
        let bufH = CVPixelBufferGetHeight(pb)
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        let bufArea = Double(bufW * bufH)

        let (rawRects, rectsPresent) = frameDirtyRects(sampleBuffer)
        if !rectsPresent { stats.attachmentMissingFrames += 1 }

        // Rects are in buffer pixel space; clamp anything out of bounds (anomaly).
        var dirtyPixels = 0.0
        var rectWork: [(x: Int, y: Int, w: Int, h: Int)] = []
        for r in rawRects {
            if r.maxX > Double(bufW) + 1 || r.maxY > Double(bufH) + 1 { stats.beyondBoundsRects += 1 }
            let clipped = r.intersection(CGRect(x: 0, y: 0, width: bufW, height: bufH))
            if clipped.isEmpty { continue }
            let x = max(0, Int(clipped.minX)), y = max(0, Int(clipped.minY))
            let w = min(bufW - x, Int(clipped.width.rounded(.up)))
            let h = min(bufH - y, Int(clipped.height.rounded(.up)))
            guard w > 0, h > 0 else { continue }
            dirtyPixels += Double(w * h)
            rectWork.append((x, y, w, h))
        }

        // LZ4 full frame (row padding included, constant per stream geometry).
        let srcSize = bpr * bufH
        let t0 = DispatchTime.now().uptimeNanoseconds
        var fullDst: [UInt8] = .init(repeating: 0, count: lz4MaxSize(srcSize))
        let fullN = fullDst.withUnsafeMutableBytes { dstPtr -> Int in
            compression_encode_buffer(dstPtr.baseAddress!.assumingMemoryBound(to: UInt8.self),
                                      lz4MaxSize(srcSize),
                                      base.assumingMemoryBound(to: UInt8.self), srcSize,
                                      nil, COMPRESSION_LZ4)
        }
        let fullMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6

        // LZ4 dirty rects (row-packed).
        let maxRectArea = rectWork.map { $0.w * $0.h }.max() ?? 0
        var scratch: [UInt8] = .init(repeating: 0, count: max(1, maxRectArea * 4))
        var dst: [UInt8] = .init(repeating: 0, count: lz4MaxSize(max(1, maxRectArea * 4)))
        var dirtyMs = 0.0
        var dirtyBytes = 0
        if !rectWork.isEmpty {
            scratch.withUnsafeMutableBytes { scratchPtr in
                dst.withUnsafeMutableBytes { dstPtr in
                    for r in rectWork {
                        let res = lz4CompressRows(base: base, bytesPerRow: bpr, x: r.x, y: r.y,
                                                  w: r.w, h: r.h,
                                                  scratch: scratchPtr.baseAddress!.assumingMemoryBound(to: UInt8.self),
                                                  dst: dstPtr.baseAddress!.assumingMemoryBound(to: UInt8.self))
                        dirtyMs += res.ms
                        dirtyBytes += res.bytes
                    }
                }
            }
        }

        if let enc = prores {
            enc.encode(pb)
        }

        stats.received += 1
        if rectWork.isEmpty { stats.zeroDirtyFrames += 1 }
        stats.ratios.append(dirtyPixels / bufArea)
        stats.lz4FullMs.append(fullMs)
        stats.lz4FullBytes.append(max(0, fullN))
        stats.lz4DirtyMs.append(dirtyMs)
        stats.lz4DirtyBytes.append(dirtyBytes)
    }
}

// MARK: - Capture one scenario

func pickDisplay(cfg: ProbeConfig, content: SCShareableContent) -> (SCDisplay, Int, Int) {
    if let id = cfg.displayID, let d = content.displays.first(where: { $0.displayID == id }) {
        return (d, pixelSize(d).w, pixelSize(d).h)
    }
    let best = content.displays.max { pixelSize($0).w * pixelSize($0).h < pixelSize($1).w * pixelSize($1).h }
    guard let d = best else { fatalError("no capture-able display") }
    let p = pixelSize(d)
    return (d, p.w, p.h)
}

func pixelSize(_ d: SCDisplay) -> (w: Int, h: Int) {
    let mode = CGDisplayCopyDisplayMode(d.displayID)
    return (mode?.pixelWidth ?? d.width, mode?.pixelHeight ?? d.height)
}

func refreshRate(_ d: SCDisplay) -> Double {
    CGDisplayCopyDisplayMode(d.displayID)?.refreshRate ?? 0
}

func runScenario(_ sc: Scenario, cfg: ProbeConfig, display: SCDisplay, displayPixel: (w: Int, h: Int)) async throws {
    print(String(format: "== scenario=%@ frames=%d buffer=%dx%d display=%u (%dx%d@%.0fHz) ==",
                 sc.rawValue, cfg.frames, cfg.width, cfg.height, display.displayID,
                 displayPixel.w, displayPixel.h, refreshRate(display)))
    let stats = ScenarioStats()
    let prores = try cfg.prores ? ProResEncoder(width: cfg.width, height: cfg.height) : nil
    let sink = FrameSink(stats: stats, prores: prores)

    let filter = SCContentFilter(display: display, excludingWindows: [])
    let streamCfg = SCStreamConfiguration()
    streamCfg.width = cfg.width
    streamCfg.height = cfg.height
    streamCfg.pixelFormat = kCVPixelFormatType_32BGRA
    streamCfg.minimumFrameInterval = CMTime(value: 1, timescale: 60)
    streamCfg.queueDepth = 3
    streamCfg.showsCursor = true
    streamCfg.capturesAudio = false

    let stream = SCStream(filter: filter, configuration: streamCfg, delegate: nil)
    try stream.addStreamOutput(sink, type: .screen, sampleHandlerQueue: DispatchQueue(label: "dirtyrect-probe", qos: .userInteractive))
    try await stream.startCapture()

    let deadlineNs = DispatchTime.now().uptimeNanoseconds + UInt64((Double(cfg.frames) / 15.0 + 15.0) * 1e9)
    while stats.received < cfg.frames, DispatchTime.now().uptimeNanoseconds < deadlineNs {
        try await Task.sleep(nanoseconds: 100_000_000)
    }
    try await stream.stopCapture()
    prores?.finish()
    stats.proresMs = prores?.latenciesMs ?? []
    stats.proresBytes = prores?.bytesList ?? []

    guard stats.received > 0 else {
        print("ERROR: received 0 complete frames (permission OK but no frames; is the display alive?)")
        exit(6)
    }
    report(sc: sc, cfg: cfg, stats: stats, seconds: Double(cfg.frames) / 60.0)
}

func report(sc: Scenario, cfg: ProbeConfig, stats: ScenarioStats, seconds: Double) {
    let ratiosPct = stats.ratios.map { $0 * 100 }
    let fullBytes = stats.lz4FullBytes.map(Double.init)
    let dirtyBytes = stats.lz4DirtyBytes.map(Double.init)
    let n = stats.received
    print("received=\(n)/\(cfg.frames) (skipped incomplete=\(stats.incompleteSkipped)) dirtyRectsAttached=\(n - stats.attachmentMissingFrames)/\(n) rectsBeyondBounds=\(stats.beyondBoundsRects)")
    let dirtyLine2 = String(format: "dirtyRatio%%: mean=%.3f p50=%.3f p95=%.3f max=%.3f zeroDirty=%d/%d",
                            mean(ratiosPct), pct(ratiosPct, 50), pct(ratiosPct, 95), ratiosPct.max() ?? 0,
                            stats.zeroDirtyFrames, n)
    print(dirtyLine2)
    let fullRatio = mean(fullBytes) / Double(max(1, cfg.width * cfg.height * 4)) * 100
    let fullLine = String(format: "timeMs mean=%.2f p95=%.2f max=%.2f | outBytes mean=%@ ratio=%.1f%%",
                          mean(stats.lz4FullMs), pct(stats.lz4FullMs, 95),
                          stats.lz4FullMs.max() ?? 0, fmtKB(mean(fullBytes)), fullRatio)
    print("lz4-full: \(fullLine)")
    let share = mean(fullBytes) > 0 ? mean(dirtyBytes) / mean(fullBytes) * 100 : 0
    let dirtyLine = String(format: "timeMs mean=%.3f p95=%.3f max=%.3f | outBytes mean=%@ (%.1f%% of full-frame LZ4 bytes)",
                           mean(stats.lz4DirtyMs), pct(stats.lz4DirtyMs, 95),
                           stats.lz4DirtyMs.max() ?? 0, fmtKB(mean(dirtyBytes)), share)
    print("lz4-dirty: \(dirtyLine)")
    if cfg.prores {
        let lat = stats.proresMs
        let bytes = stats.proresBytes.map(Double.init)
        print(String(format: "prores422: n=%d latencyMs mean=%.2f p95=%.2f max=%.2f | frameBytes mean=%@ -> %.3f Gbps@60fps",
                     lat.count, mean(lat), pct(lat, 95), lat.max() ?? 0,
                     fmtKB(mean(bytes)), mean(bytes) * 8 * 60 / 1e9))
    }
    print("")
}

// MARK: - Self-driven activity windows (AppKit, --drive)

@MainActor
final class ActivityDriver {
    private var window: NSWindow?
    private var timer: Timer?
    private(set) var scenario: Scenario = .typing
    private var tick = 0
    private var textView: NSTextView?
    private var animView: AnimView?

    func start(_ sc: Scenario, on screenFrame: NSRect) {
        scenario = sc
        tick = 0
        let frame = NSRect(x: screenFrame.minX + 60, y: screenFrame.minY + 60,
                           width: min(1280, screenFrame.width * 0.6),
                           height: min(800, screenFrame.height * 0.6))
        let win = NSWindow(contentRect: frame,
                           styleMask: [.titled, .closable],
                           backing: .buffered, defer: false)
        win.title = "dirtyrect-probe: \(sc.rawValue)"
        win.makeKeyAndOrderFront(nil)
        window = win

        switch sc {
        case .typing:
            let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: frame.width, height: frame.height))
            tv.isEditable = false
            tv.font = NSFont.monospacedSystemFont(ofSize: 14, weight: .regular)
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: frame.width, height: frame.height))
            scroll.documentView = tv
            win.contentView = scroll
            textView = tv
            timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.typeTick() }
            }
        case .scroll:
            let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: frame.width, height: frame.height))
            tv.isEditable = false
            tv.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
            tv.textStorage?.setAttributedString(fakeLog(lines: 3000))
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: frame.width, height: frame.height))
            scroll.documentView = tv
            win.contentView = scroll
            textView = tv
            timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.scrollTick() }
            }
        case .video:
            let av = AnimView(frame: NSRect(x: 0, y: 0, width: frame.width, height: frame.height))
            win.contentView = av
            animView = av
            timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.animView?.needsDisplay = true }
            }
        }
        NSApplication.shared.activate(ignoringOtherApps: false)
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        window?.orderOut(nil)
        window = nil
        textView = nil
        animView = nil
    }

    private func typeTick() {
        tick += 1
        guard let tv = textView else { return }
        let line = "fn handle_frame(frame_\(tick)) { submit(frame); } // caret ▊\n"
        tv.textStorage?.append(NSAttributedString(string: line))
        if tv.string.count > 40_000 { tv.string = "" }
    }

    private func scrollTick() {
        tick += 2
        guard let tv = textView else { return }
        tv.scrollRangeToVisible(NSRange(location: tick * 12, length: 400))
    }

    private func fakeLog(lines: Int) -> NSAttributedString {
        var s = ""
        for i in 0..<lines {
            s += String(format: "%05d 2026-12-07T17:%02d:%02d INFO  worker=%d processed batch in %.3fms\n",
                        i, i / 60 % 60, i % 60, i % 8, Double(i % 97) / 10.0)
        }
        return NSAttributedString(string: s)
    }
}

final class AnimView: NSView {
    private var t: Double = 0
    override func draw(_ dirtyRect: NSRect) {
        t += 0.02
        let w = bounds.width, h = bounds.height
        // Moving gradient background (resembles a video pan).
        NSGradient(starting: NSColor(hue: CGFloat(t.truncatingRemainder(dividingBy: 1.0)), saturation: 0.6, brightness: 0.9, alpha: 1),
                   ending: NSColor(hue: CGFloat((t + 0.3).truncatingRemainder(dividingBy: 1.0)), saturation: 0.6, brightness: 0.5, alpha: 1))?
            .draw(in: bounds, angle: -60 + CGFloat(30 * sin(t)))
        // Bouncing bright block (resembles moving video content).
        let bx = w / 2 + (w / 3) * CGFloat(sin(t * 1.7))
        let by = h / 2 + (h / 3) * CGFloat(cos(t * 1.3))
        NSColor.white.withAlphaComponent(0.85).setFill()
        NSBezierPath(roundedRect: NSRect(x: bx - 90, y: by - 60, width: 180, height: 120), xRadius: 12, yRadius: 12).fill()
        // Scrolling字幕 strip.
        NSColor.black.withAlphaComponent(0.6).setFill()
        let stripY = h * 0.1
        NSBezierPath(rect: NSRect(x: 0, y: stripY, width: w, height: 46)).fill()
        ("SUBTITLE LINE \(Int(t * 30)) — video-like full-frame motion" as NSString)
            .draw(at: NSPoint(x: w - CGFloat((t * 220).truncatingRemainder(dividingBy: w + 600)), y: stripY + 14),
                  withAttributes: [.foregroundColor: NSColor.white, .font: NSFont.monospacedSystemFont(ofSize: 16, weight: .bold)])
    }
}

// MARK: - Main

func parseArgs(_ a: [String]) -> ProbeConfig {
    var cfg = ProbeConfig()
    var i = 1
    while i < a.count {
        switch a[i] {
        case "--scenario":
            i += 1
            if a[i] == "all" {
                cfg.scenarios = [.typing, .scroll, .video]
            } else {
                cfg.scenarios = [Scenario(rawValue: a[i]) ?? .typing]
            }
        case "--frames": i += 1; cfg.frames = Int(a[i]) ?? cfg.frames
        case "--width": i += 1; cfg.width = Int(a[i]) ?? cfg.width
        case "--height": i += 1; cfg.height = Int(a[i]) ?? cfg.height
        case "--display": i += 1; if let v = UInt32(a[i]) { cfg.displayID = CGDirectDisplayID(v) }
        case "--drive": cfg.drive = true
        case "--prores": cfg.prores = true
        default:
            print("unknown arg \(a[i])")
            exit(64)
        }
        i += 1
    }
    return cfg
}

func probeAll(_ cfg: ProbeConfig) async {
    do {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let (display, dw, dh) = pickDisplay(cfg: cfg, content: content)
        print("capture target: display \(display.displayID) pixels=\(dw)x\(dh) buffer=\(cfg.width)x\(cfg.height) BGRA")
        for sc in cfg.scenarios {
            if cfg.drive {
                await MainActor.run {
                    let screenFrame = NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 1512, height: 982)
                    driver.start(sc, on: screenFrame)
                }
            }
            try await runScenario(sc, cfg: cfg, display: display, displayPixel: (dw, dh))
            if cfg.drive {
                await MainActor.run { driver.stop() }
            }
        }
        print("== aggregate ==")
        print("scenarios=\(cfg.scenarios.map { $0.rawValue }.joined(separator: ",")) frames/scenario=\(cfg.frames)")
        print("switch-threshold calibration input: compare per-scenario dirtyRatio p95 against the 35% initial threshold;")
        print("see docs/reports/2026-12-07-m3-spikes.md for the conclusion table.")
        exit(0)
    } catch {
        print("ERROR: \(error)")
        exit(2)
    }
}

let cfg = parseArgs(CommandLine.arguments)

// TCC preflight: fail fast and honestly instead of hanging in ScreenCaptureKit.
guard CGPreflightScreenCaptureAccess() else {
    print("TCC: 本进程没有屏幕录制权限，探针拒绝启动（不采集、不编造数据）。")
    print("授权步骤：系统设置 → 隐私与安全性 → 屏幕与系统音频录制 → 添加并启用运行本探针的 App（终端/iTerm 等），然后完全退出并重启该 App 再复跑。")
    print("授权后建议从有权限的 GUI 终端运行（TCC 按 app bundle 记账，/tmp 裸二进制继承宿主终端的授权）。")
    exit(3)
}

var driver = ActivityDriver()

if cfg.drive {
    // Drive the capture in the background; the main thread runs the AppKit loop
    // so the activity windows keep rendering.
    let t = Task { await probeAll(cfg) }
    NSApplication.shared.setActivationPolicy(.accessory)
    NSApp.run()
    _ = t
} else {
    print("note: sampling screen as-is — create the scenario activity manually during the run (or pass --drive).")
    await probeAll(cfg)
}
