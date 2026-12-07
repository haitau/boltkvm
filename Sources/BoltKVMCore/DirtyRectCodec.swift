import Foundation
import CoreVideo
import Compression

// MARK: - Dirty-rect codec (T9)
//
// Lossless 4:4:4 direct path: ScreenCaptureKit hands us the frame's dirty
// rects (macOS 27: buffer-pixel coordinates, attachments array, see the T8
// spike report), we merge/align them, LZ4-compress the packed BGRA rows of
// each rect and ship the result as `PacketType.tileFrame`. Everything here is
// decoupled from SCStream on purpose: the encoder's input is "a CVPixelBuffer
// plus a list of rects", so the unit tests can drive it with programmatically
// created buffers and never touch a real capture, a virtual display or a
// display-mode switch (2026-12-07 panic red line).

/// One patch region in capture-buffer pixel space (origin top-left, exactly
/// the coordinate space ScreenCaptureKit reported in the T8 measurements —
/// the rects already carry buffer pixels, no display scaling involved).
struct DirtyRect: Equatable, Hashable {
    var x: Int
    var y: Int
    var width: Int
    var height: Int

    static let empty = DirtyRect(x: 0, y: 0, width: 0, height: 0)

    var isEmpty: Bool { width <= 0 || height <= 0 }
    var area: Int { isEmpty ? 0 : width * height }
    var right: Int { x + width }
    var bottom: Int { y + height }

    /// Clip against `bounds`; nil when the rect lies entirely outside.
    func clamped(to bounds: DirtyRect) -> DirtyRect? {
        let x0 = max(x, bounds.x)
        let y0 = max(y, bounds.y)
        let x1 = min(right, bounds.right)
        let y1 = min(bottom, bounds.bottom)
        guard x1 > x0, y1 > y0 else { return nil }
        return DirtyRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }

    /// Expand outward onto the 8×8 grid (the compressor and the client-side
    /// `replace(region:)` both like 8-aligned rows; expansion only ever adds
    /// unchanged pixels, never loses any).
    func aligned8() -> DirtyRect {
        let x0 = (x / 8) * 8
        let y0 = (y / 8) * 8
        let x1 = ((right + 7) / 8) * 8
        let y1 = ((bottom + 7) / 8) * 8
        return DirtyRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }

    /// Overlapping rects merge, and so do rects sharing an edge (相邻).
    /// Corner-only contact (diagonal) does not merge: the union would drag in
    /// a quadrant neither rect touched.
    func mergeable(with o: DirtyRect) -> Bool {
        let xTouch = x <= o.right && o.x <= right
        let yTouch = y <= o.bottom && o.y <= bottom
        let xStrict = x < o.right && o.x < right
        let yStrict = y < o.bottom && o.y < bottom
        return xTouch && yTouch && (xStrict || yStrict)
    }

    func union(_ o: DirtyRect) -> DirtyRect {
        let x0 = min(x, o.x), y0 = min(y, o.y)
        let x1 = max(right, o.right), y1 = max(bottom, o.bottom)
        return DirtyRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }
}

enum DirtyRectMerger {
    /// Out-of-bounds protection (越界防护): rects are clipped to `bounds`,
    /// empties and fully-outside rects dropped, then every survivor expands
    /// to its 8×8 footprint (re-clipped, so a rect at the edge cannot grow
    /// past the buffer).
    static func normalize(_ rects: [DirtyRect], bounds: DirtyRect) -> [DirtyRect] {
        var out: [DirtyRect] = []
        out.reserveCapacity(rects.count)
        for r in rects {
            guard let c = r.clamped(to: bounds) else { continue }
            let a = c.aligned8().clamped(to: bounds) ?? c
            if !a.isEmpty { out.append(a) }
        }
        return out
    }

    /// Merge overlapping/adjacent rects until a fixpoint. Output is sorted by
    /// (y, x) so the wire order is deterministic for identical input.
    static func merge(_ rects: [DirtyRect], bounds: DirtyRect) -> [DirtyRect] {
        var work = normalize(rects, bounds: bounds)
        var changed = true
        while changed {
            changed = false
            work.sort { ($0.y, $0.x) < ($1.y, $1.x) }
            for i in work.indices {
                var j = work.index(after: i)
                while j < work.endIndex {
                    if work[i].mergeable(with: work[j]) {
                        work[i] = work[i].union(work[j])
                        work.remove(at: j)
                        changed = true
                    } else {
                        j = work.index(after: j)
                    }
                }
            }
        }
        return work.sorted { ($0.y, $0.x) < ($1.y, $1.x) }
    }

    /// Share of the buffer the (merged) rects cover — the number the
    /// adaptive mode state machine decides on.
    static func dirtyFraction(_ rects: [DirtyRect], bounds: DirtyRect) -> Double {
        let total = bounds.area
        guard total > 0 else { return 0 }
        return Double(rects.reduce(0) { $0 + $1.area }) / Double(total)
    }

    /// Full-frame refresh split into horizontal bands (used by the server's
    /// Lossless Refine): bands keep the encoder's scratch memory bounded and
    /// let the caller chunk big refreshes into several tileFrame packets.
    /// Bands already touch, so the caller must skip merging (`mergeRects:
    /// false`) or they would fuse back into one giant rect.
    static func fullFrameBands(width: Int, height: Int, bandHeight: Int = 256) -> [DirtyRect] {
        guard width > 0, height > 0, bandHeight > 0 else { return [] }
        var bands: [DirtyRect] = []
        var y = 0
        while y < height {
            let h = min(bandHeight, height - y)
            bands.append(DirtyRect(x: 0, y: y, width: width, height: h))
            y += h
        }
        return bands
    }
}

// MARK: - LZ4 (Compression framework)

/// Thin LZ4 raw-block wrappers. macOS 26/27 removed the Compression.framework
/// bundle; `import Compression` auto-links libcompression (T8 spike,
/// docs/reports/2026-12-07-m3-spikes.md).
enum DirtyRectLZ4 {
    /// Worst-case LZ4 output is bounded by roughly srcSize + srcSize/255 + 16
    /// per block; a quarter of headroom plus 256 covers every block layout
    /// libcompression emits, including fully incompressible input.
    static func capacity(for sourceLength: Int) -> Int {
        sourceLength + sourceLength / 4 + 256
    }

    /// Compress `source` into `dst` (grown as needed); returns the compressed
    /// byte count, nil when libcompression reports failure.
    static func compress(_ source: UnsafeRawBufferPointer, dst: inout [UInt8]) -> Int? {
        guard !source.isEmpty else { return nil }
        let cap = capacity(for: source.count)
        if dst.count < cap { dst = [UInt8](repeating: 0, count: cap) }
        let n = dst.withUnsafeMutableBytes { raw -> Int in
            guard let dstBase = raw.bindMemory(to: UInt8.self).baseAddress,
                  let srcBase = source.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compression_encode_buffer(dstBase, cap, srcBase, source.count, nil, COMPRESSION_LZ4)
        }
        guard n > 0 else { return nil }
        return n
    }

    /// Inverse of `compress`; returns exactly `rawLen` bytes or nil on any
    /// mismatch (corrupt input must fail closed, never produce short data).
    static func decompress(_ source: ArraySlice<UInt8>, rawLen: Int) -> [UInt8]? {
        guard rawLen > 0 else { return source.isEmpty ? [] : nil }
        var out = [UInt8](repeating: 0, count: rawLen)
        let n = out.withUnsafeMutableBytes { raw -> Int in
            guard let dst = raw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return source.withContiguousStorageIfAvailable { src in
                guard let srcBase = src.baseAddress, !src.isEmpty else { return 0 }
                return compression_decode_buffer(dst, rawLen, srcBase, src.count, nil, COMPRESSION_LZ4)
            } ?? 0
        }
        guard n == rawLen else { return nil }
        return out
    }
}

// MARK: - tileFrame wire format
//
// tileFrame payload (all integers UInt32 big-endian):
//   rectCount(4)
//   rectCount × { x(4) y(4) w(4) h(4) rawLen(4) compLen(4) compLen bytes }
//
// Each rect's `rawLen` bytes are the rect's BGRA rows packed tightly
// (bytesPerRow = w*4, top row first); `compLen` bytes are one LZ4 raw block
// of them. The decoder validates every field before applying anything: any
// inconsistency rejects the whole payload (no partial patching).

enum TileFrameLayout {
    static let rectCountBytes = 4
    static let rectHeaderBytes = 24
    static let bytesPerPixel = 4      // BGRA8 (10-bit is a reserved future variant)
    static let maxRectCount = 1024    // decoder-side cap: real frames carry < 20
}

/// One decoded patch: raw BGRA rows packed at `rect.width * 4`.
struct TilePatch: Equatable {
    let rect: DirtyRect
    let bgra: [UInt8]
    var bytesPerRow: Int { rect.width * TileFrameLayout.bytesPerPixel }
}

enum DirtyRectCodec {
    /// Encode the dirty rects of one BGRA8 buffer into one or more tileFrame
    /// payloads. Rows are packed out of the source using `bytesPerRow`, so a
    /// padded stride is honoured without touching the padding bytes. With
    /// `mergeRects: false` the rects are used as-is (already normalized by
    /// the caller — the Lossless Refine bands rely on that). A rect whose
    /// compressed form alone exceeds `maxChunkBytes` still gets its own
    /// payload (a rect is never split across payloads).
    /// Returns [] when nothing survives normalization.
    static func encode(width: Int, height: Int,
                       base: UnsafeRawBufferPointer, bytesPerRow: Int,
                       rects: [DirtyRect], mergeRects: Bool = true,
                       maxChunkBytes: Int = 8 << 20,
                       scratch: inout [UInt8], compressed: inout [UInt8]) -> [Data] {
        let bounds = DirtyRect(x: 0, y: 0, width: width, height: height)
        let work = mergeRects ? DirtyRectMerger.merge(rects, bounds: bounds)
                              : DirtyRectMerger.normalize(rects, bounds: bounds)
        guard !work.isEmpty else { return [] }
        guard width > 0, height > 0, bytesPerRow >= width * TileFrameLayout.bytesPerPixel else { return [] }

        // Phase 1: one encoded entry per rect (header + LZ4 bytes).
        var entries: [Data] = []
        entries.reserveCapacity(work.count)
        for rect in work {
            let packedLen = rect.area * TileFrameLayout.bytesPerPixel
            if scratch.count < packedLen { scratch = [UInt8](repeating: 0, count: packedLen) }
            // Pack the rect's rows tightly (one memcpy per row of just the
            // dirty area; the stride padding is never read).
            let rowBytes = rect.width * TileFrameLayout.bytesPerPixel
            scratch.withUnsafeMutableBytes { raw in
                guard let dstBase = raw.baseAddress else { return }
                var row = 0
                while row < rect.height {
                    let srcOffset = (rect.y + row) * bytesPerRow + rect.x * TileFrameLayout.bytesPerPixel
                    let dstOffset = row * rowBytes
                    base.copyBytes(to: UnsafeMutableRawBufferPointer(start: dstBase.advanced(by: dstOffset), count: rowBytes),
                                   from: srcOffset..<(srcOffset + rowBytes))
                    row += 1
                }
            }
            let compLen = scratch.withUnsafeBytes { raw -> Int? in
                DirtyRectLZ4.compress(UnsafeRawBufferPointer(rebasing: raw.prefix(packedLen)), dst: &compressed)
            }
            guard let compLen, compLen > 0 else { return [] }
            var entry = Data(capacity: TileFrameLayout.rectHeaderBytes + compLen)
            entry.appendUInt32BE(UInt32(rect.x))
            entry.appendUInt32BE(UInt32(rect.y))
            entry.appendUInt32BE(UInt32(rect.width))
            entry.appendUInt32BE(UInt32(rect.height))
            entry.appendUInt32BE(UInt32(packedLen))
            entry.appendUInt32BE(UInt32(compLen))
            compressed.withUnsafeBytes { raw in
                entry.append(contentsOf: UnsafeRawBufferPointer(rebasing: raw.prefix(compLen)))
            }
            entries.append(entry)
        }

        // Phase 2: group entries into payloads of at most `maxChunkBytes`
        // (plus the 4-byte rectCount). Each payload is an independent, valid
        // tileFrame payload the decoder can apply on its own.
        var chunks: [Data] = []
        var current: [Data] = []
        var currentBytes = 0
        func flush() {
            guard !current.isEmpty else { return }
            var payload = Data(capacity: TileFrameLayout.rectCountBytes + currentBytes)
            payload.appendUInt32BE(UInt32(current.count))
            for e in current { payload.append(e) }
            chunks.append(payload)
            current.removeAll(keepingCapacity: true)
            currentBytes = 0
        }
        for entry in entries {
            if !current.isEmpty, currentBytes + entry.count > maxChunkBytes { flush() }
            current.append(entry)
            currentBytes += entry.count
        }
        flush()
        return chunks
    }

    /// Convenience wrapper that allocates its own scratch (tests, one-off use).
    static func encode(width: Int, height: Int,
                       base: UnsafeRawBufferPointer, bytesPerRow: Int,
                       rects: [DirtyRect], mergeRects: Bool = true,
                       maxChunkBytes: Int = 8 << 20) -> [Data] {
        var scratch: [UInt8] = []
        var compressed: [UInt8] = []
        return encode(width: width, height: height, base: base, bytesPerRow: bytesPerRow,
                      rects: rects, mergeRects: mergeRects, maxChunkBytes: maxChunkBytes,
                      scratch: &scratch, compressed: &compressed)
    }

    /// Decode a tileFrame payload. Fails closed: any bad field, any rect that
    /// does not fit `expectedWidth/Height`, any LZ4 length mismatch rejects
    /// the entire payload.
    static func decode(_ payload: Data, expectedWidth: Int, expectedHeight: Int) -> [TilePatch]? {
        let bytes = [UInt8](payload)
        guard bytes.count >= TileFrameLayout.rectCountBytes else { return nil }
        let rectCount = Int(readUInt32BE(bytes, 0))
        guard rectCount >= 0, rectCount <= TileFrameLayout.maxRectCount else { return nil }
        guard expectedWidth > 0, expectedHeight > 0 else { return nil }
        let bounds = DirtyRect(x: 0, y: 0, width: expectedWidth, height: expectedHeight)
        var offset = TileFrameLayout.rectCountBytes
        var patches: [TilePatch] = []
        patches.reserveCapacity(rectCount)
        for _ in 0..<rectCount {
            guard offset + TileFrameLayout.rectHeaderBytes <= bytes.count else { return nil }
            let x = Int(readUInt32BE(bytes, offset))
            let y = Int(readUInt32BE(bytes, offset + 4))
            let w = Int(readUInt32BE(bytes, offset + 8))
            let h = Int(readUInt32BE(bytes, offset + 12))
            let rawLen = Int(readUInt32BE(bytes, offset + 16))
            let compLen = Int(readUInt32BE(bytes, offset + 20))
            offset += TileFrameLayout.rectHeaderBytes
            let rect = DirtyRect(x: x, y: y, width: w, height: h)
            // 越界防护：the encoder's coordinate space is the negotiated stream
            // size; anything outside is a corrupt/forged payload, not a patch.
            guard !rect.isEmpty, rect.clamped(to: bounds) == rect else { return nil }
            guard rawLen == w * h * TileFrameLayout.bytesPerPixel else { return nil }
            guard offset + compLen <= bytes.count else { return nil }
            guard let raw = DirtyRectLZ4.decompress(bytes[offset..<(offset + compLen)], rawLen: rawLen) else { return nil }
            offset += compLen
            patches.append(TilePatch(rect: rect, bgra: raw))
        }
        guard offset == bytes.count else { return nil }  // trailing garbage → reject
        return patches
    }

    /// Big-endian UInt32 reader over a plain byte array (the Data helpers in
    /// Protocol.swift do not extend [UInt8]).
    private static func readUInt32BE(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        (UInt32(bytes[offset]) << 24) | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8) | UInt32(bytes[offset + 3])
    }
}

/// Reusable encoder with persistent scratch buffers (avoids a per-frame
/// allocation of the dirty-area packing buffer).
final class DirtyRectEncoder {
    private var scratch: [UInt8] = []
    private var compressed: [UInt8] = []

    /// nil unless the buffer really is BGRA8 and lockable — the caller then
    /// falls back to the video path instead of sending garbage.
    func encode(pixelBuffer: CVPixelBuffer, rects: [DirtyRect], mergeRects: Bool = true,
                maxChunkBytes: Int = 8 << 20) -> [Data]? {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else { return nil }
        guard CVPixelBufferGetPlaneCount(pixelBuffer) == 0 else { return nil }
        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        let stride = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let raw = UnsafeRawBufferPointer(start: base.assumingMemoryBound(to: UInt8.self),
                                         count: stride * h)
        return DirtyRectCodec.encode(width: w, height: h, base: raw, bytesPerRow: stride,
                                     rects: rects, mergeRects: mergeRects,
                                     maxChunkBytes: maxChunkBytes,
                                     scratch: &scratch, compressed: &compressed)
    }
}

// MARK: - ScreenCaptureKit attachment reader (macOS 27)
//
// T8 platform facts (docs/reports/2026-12-07-m3-spikes.md): the frame
// attachment keys were renamed to `SCStreamUpdateFrame*`, CMGetAttachment
// does NOT see them — the sample attachments array must be read directly —
// and the rect payloads are `{X, Y, Width, Height}` dictionaries.

enum DirtyRectsAttachment {
    /// New spelling first (macOS 27, T8-verified), then the pre-rename and
    /// short spellings so the reader also works where the SDK still ships
    /// the old keys. Lookup order matters only when several keys exist.
    static let keys: [String] = [
        "SCStreamUpdateFrameDirtyRect",
        "SCStreamFrameInfoDirtyRects",
        "DirtyRects",
    ]

    static func rects(fromSampleAttachments attachments: [[CFString: Any]]?) -> [DirtyRect] {
        guard let first = attachments?.first else { return [] }
        return rects(fromAttachment: first)
    }

    static func rects(fromAttachment dict: [CFString: Any]) -> [DirtyRect] {
        for key in keys {
            if let value = dict[key as CFString] { return rects(fromValue: value) }
        }
        return []
    }

    /// Accepts both observed shapes: the macOS 27 array of `{X, Y, Width,
    /// Height}` dictionaries and the legacy NSValue-CGRect array.
    static func rects(fromValue value: Any?) -> [DirtyRect] {
        guard let list = value as? [Any] else { return [] }
        var out: [DirtyRect] = []
        out.reserveCapacity(min(list.count, 64))
        for item in list.prefix(256) {
            if let dict = item as? [CFString: Any] {
                guard let x = number(dict["X" as CFString]),
                      let y = number(dict["Y" as CFString]),
                      let w = number(dict["Width" as CFString]),
                      let h = number(dict["Height" as CFString]),
                      x.isFinite, y.isFinite, w.isFinite, h.isFinite,
                      w > 0, h > 0 else { continue }
                let x0 = Int(x.rounded(.down))
                let y0 = Int(y.rounded(.down))
                let x1 = Int((x + w).rounded(.up))
                let y1 = Int((y + h).rounded(.up))
                if x1 > x0, y1 > y0 {
                    out.append(DirtyRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0))
                }
            } else if let v = item as? NSValue, String(cString: v.objCType).hasPrefix("{CGRect") {
                // macOS: CGRect == NSRect; the geometry accessor is rectValue.
                let r = v.rectValue
                guard r.width > 0, r.height > 0,
                      r.origin.x.isFinite, r.origin.y.isFinite,
                      r.size.width.isFinite, r.size.height.isFinite else { continue }
                let x0 = Int(r.origin.x.rounded(.down))
                let y0 = Int(r.origin.y.rounded(.down))
                let x1 = Int((r.origin.x + r.size.width).rounded(.up))
                let y1 = Int((r.origin.y + r.size.height).rounded(.up))
                if x1 > x0, y1 > y0 {
                    out.append(DirtyRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0))
                }
            }
        }
        return out
    }

    /// NSNumber/CFNumber covers what CoreMedia hands over (it boxes scalars
    /// as NSNumber); the typed extra cases are belt-and-braces for bridges.
    static func number(_ any: Any?) -> Double? {
        switch any {
        case let n as NSNumber: return n.doubleValue
        case let d as Double: return d
        case let i as Int: return Double(i)
        case let f as Float: return Double(f)
        case let cg as CGFloat: return Double(cg)
        default: return nil
        }
    }
}

// MARK: - Adaptive mode state machine (T8-calibrated)
//
// Lead ruling on top of the task book: the 35% initial threshold was rejected
// by the T8 data (typing oscillated around it — p50 29.4%, p95 58.6%). The
// shipped parameters are: enter tiles below 15% dirty sustained 0.5 s, exit
// to video immediately above 30%, and a lossless refine once the picture has
// been quiet for 200 ms after lossy (HEVC) output.

/// Adaptive dual-mode decision, extracted pure so the unit tests drive it
/// with synthetic timestamps and never touch a capture.
struct DirtyAreaModeStateMachine {
    enum Mode: Equatable {
        /// HEVC Low-Latency video path (lossy, full frames).
        case video
        /// Lossless dirty-rect direct path (tileFrame packets).
        case tiles
    }

    /// What the caller should do with the frame that produced the decision.
    enum Transition: Equatable {
        case none
        /// Switched to tile mode this frame: encode its dirty rects losslessly.
        case enterTiles
        /// Switched back to video this frame: encode via HEVC and force a
        /// keyframe so the client re-anchors after the lossless tiles.
        case exitToVideo
    }

    struct Params: Equatable {
        /// Enter tile mode below this dirty-area share (T8: 15%; configurable
        /// via BOLTKVM_DIRTYRECT_ENTER_PCT).
        var enterThreshold: Double = 0.15
        /// Exit immediately above this share (lead ruling: 30%).
        var exitThreshold: Double = 0.30
        /// The enter threshold must hold this long before switching (0.5 s).
        var enterHoldNanos: UInt64 = 500_000_000
        /// Quiet time after lossy output that triggers a Lossless Refine.
        var refineQuietNanos: UInt64 = 200_000_000

        static func fromEnvironment(_ env: [String: String] = ProcessInfo.processInfo.environment) -> Params {
            func number(_ key: String) -> Double? { env[key].flatMap { Double($0) } }
            func percent(_ key: String, _ def: Double) -> Double {
                guard let raw = number(key), raw.isFinite else { return def }
                return min(max(raw / 100, 0), 1)
            }
            func millis(_ key: String, _ def: UInt64) -> UInt64 {
                guard let raw = number(key), raw.isFinite, raw >= 0 else { return def }
                return UInt64(raw * 1_000_000)
            }
            return Params(enterThreshold: percent("BOLTKVM_DIRTYRECT_ENTER_PCT", 0.15),
                          exitThreshold: percent("BOLTKVM_DIRTYRECT_EXIT_PCT", 0.30),
                          enterHoldNanos: millis("BOLTKVM_DIRTYRECT_HOLD_MS", 500_000_000),
                          refineQuietNanos: millis("BOLTKVM_DIRTYRECT_REFINE_MS", 200_000_000))
        }
    }

    let params: Params
    private(set) var mode: Mode = .video
    /// Set whenever a lossy (HEVC) frame was produced; cleared once a full
    /// lossless refresh went out. In tile mode the output is lossless, so no
    /// refine is owed.
    private(set) var needsLosslessRefine = false
    private var belowSince: UInt64?
    private var lastFrameAt: UInt64 = 0

    init(params: Params = .fromEnvironment()) { self.params = params }

    /// Feed one frame's merged dirty-area fraction. Timestamps are uptime
    /// nanos supplied by the caller (monotonic, injectable in tests).
    mutating func observe(dirtyFraction: Double, nowNanos: UInt64) -> Transition {
        lastFrameAt = nowNanos
        switch mode {
        case .video:
            if dirtyFraction < params.enterThreshold {
                if belowSince == nil { belowSince = nowNanos }
                if nowNanos - (belowSince ?? nowNanos) >= params.enterHoldNanos {
                    mode = .tiles
                    belowSince = nil
                    return .enterTiles
                }
            } else {
                belowSince = nil
            }
            return .none
        case .tiles:
            // Immediate exit above the exit threshold (lead ruling: > 30%
            // never lingers on the tile path — full-screen motion is cheaper
            // and better-looking as HEVC).
            if dirtyFraction > params.exitThreshold {
                mode = .video
                belowSince = nil
                return .exitToVideo
            }
            return .none
        }
    }

    /// Call after an HEVC frame went out: it may have introduced lossy
    /// artefacts that a later static picture must wash away.
    mutating func noteEncodedVideoFrame(nowNanos: UInt64) {
        lastFrameAt = max(lastFrameAt, nowNanos)
        needsLosslessRefine = true
    }

    /// True exactly when a Lossless Refine is due right now: lossy output
    /// happened since the last refresh, we are on the video path (tile output
    /// is lossless), and the picture has been quiet for
    /// `refineQuietNanos`. Does not clear the flag — `noteRefineSent` does,
    /// so a failed send retries on the next tick.
    mutating func refineDue(nowNanos: UInt64) -> Bool {
        guard mode == .video, needsLosslessRefine else { return false }
        guard lastFrameAt != 0 else { return false }
        guard nowNanos >= lastFrameAt else { return false }
        return nowNanos - lastFrameAt >= params.refineQuietNanos
    }

    mutating func noteRefineSent() { needsLosslessRefine = false }
}

/// Wire-compatibility contract (lead ruling): `PacketType.tileFrame` may only
/// be produced by a session negotiated as `hybrid444` through the format
/// packet's codec field. Sessions running `hevc` or `prores422` must keep
/// emitting exactly the packets they emitted before T9 — byte for byte — so
/// old clients never see a tileFrame at all. The server checks this before
/// every tile send; the client mirrors it by dropping tileFrames until a
/// hybrid444 format packet configured its decoder.
enum DirtyRectPathGuard {
    static func tileEmissionAllowed(negotiatedCodec: VideoCodec) -> Bool {
        negotiatedCodec == .hybrid444
    }
}
