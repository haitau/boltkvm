import XCTest
import CoreVideo
import CoreGraphics
import CoreMedia
import VideoToolbox
@testable import BoltKVMCore

/// T9 dirty-rect codec: rect merging/alignment, LZ4 lossless round-trip,
/// tileFrame wire guards, the adaptive dual-mode state machine, and the
/// compatibility contract (hevc/prores sessions must never emit tileFrame).
/// T6 adds the hybrid render pass order (Renderer.hybridPassOrder) and the
/// shared tile/video clock-offset conversion (VideoDecoder.applyClockOffset,
/// driven end-to-end through handleDecoded). Everything here runs on
/// programmatic CVPixelBuffers and plain structs — no SCStream, no virtual
/// display, no display-mode switches, no Metal window/MTKView (the
/// 2026-12-07 panic red line).
final class DirtyRectCodecTests: XCTestCase {

    // MARK: wire constants / negotiation

    func testWireConstants() {
        XCTAssertEqual(PacketType.tileFrame.rawValue, 17)
        XCTAssertEqual(VideoCodec.hybrid444.rawValue, 3)
        XCTAssertEqual(VideoCodec.hybridProRes.rawValue, 4)
        XCTAssertEqual(VideoCodec.hevc.rawValue, 1)
        XCTAssertEqual(VideoCodec.prores422.rawValue, 2)
        // Header roundtrip keeps type 17 intact.
        let p = packet(type: .tileFrame, flags: 0, ptsMicros: 42, payload: Data([0x01]))
        guard let h = PacketHeader.decode(p.prefix(HEADER_SIZE)) else { return XCTFail("header decode") }
        XCTAssertEqual(h.type, .tileFrame)
        XCTAssertEqual(h.ptsMicros, 42)
    }

    func testHybridFormatRoundTripAndOldClientRejection() {
        let sets = [Data([0x40, 0x01, 0x0c]), Data([0x42, 0x01, 0x01])]
        let f = StreamFormat(width: 1920, height: 1080, codec: .hybrid444, parameterSets: sets)
        guard let d = StreamFormat.decode(f.encode()) else { return XCTFail("hybrid format decode") }
        XCTAssertEqual(d.codec, .hybrid444)
        XCTAssertEqual(d.parameterSets, sets)
        XCTAssertEqual(d.width, 1920)
        // hybridProRes carries no HEVC parameter sets (ProRes sub-codec).
        let hp = StreamFormat(width: 3008, height: 1692, codec: .hybridProRes, parameterSets: [])
        guard let dhp = StreamFormat.decode(hp.encode()) else { return XCTFail("hybridProRes format decode") }
        XCTAssertEqual(dhp.codec, .hybridProRes)
        XCTAssertTrue(dhp.parameterSets.isEmpty)
        // A client predating hybrid444 fails VideoCodec(rawValue:) and the
        // whole format packet is rejected — that is the negotiation failure
        // mode, and why tileFrame must only ride negotiated sessions.
        XCTAssertNil(VideoCodec(rawValue: 99))
        // ProRES format packets still decode with an empty set list.
        let prores = StreamFormat(width: 100, height: 100, codec: .prores422, parameterSets: [])
        guard let d2 = StreamFormat.decode(prores.encode()) else { return XCTFail("prores decode") }
        XCTAssertEqual(d2.codec, .prores422)
        XCTAssertTrue(d2.parameterSets.isEmpty)
    }

    /// 兼容契约：tileFrame 只允许发给协商了 hybrid444 / hybridProRes 的会话。
    func testTileEmissionGuard() {
        XCTAssertTrue(DirtyRectPathGuard.tileEmissionAllowed(negotiatedCodec: .hybrid444))
        XCTAssertTrue(DirtyRectPathGuard.tileEmissionAllowed(negotiatedCodec: .hybridProRes))
        XCTAssertFalse(DirtyRectPathGuard.tileEmissionAllowed(negotiatedCodec: .hevc))
        XCTAssertFalse(DirtyRectPathGuard.tileEmissionAllowed(negotiatedCodec: .prores422))
    }

    // MARK: rect merging / alignment / bounds

    let bounds64 = DirtyRect(x: 0, y: 0, width: 64, height: 64)

    func testMergeOverlappingRects() {
        let merged = DirtyRectMerger.merge(
            [DirtyRect(x: 8, y: 8, width: 16, height: 16),
             DirtyRect(x: 16, y: 16, width: 16, height: 16)],
            bounds: bounds64)
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged[0].x, 8)
        XCTAssertEqual(merged[0].y, 8)
        // Alignment expands outward to the 8-grid: union (8,8)-(32,32) is
        // already aligned.
        XCTAssertEqual(merged[0].width, 24)
        XCTAssertEqual(merged[0].height, 24)
    }

    func testMergeAdjacentEdgeRects() {
        let merged = DirtyRectMerger.merge(
            [DirtyRect(x: 8, y: 0, width: 8, height: 8),
             DirtyRect(x: 16, y: 0, width: 8, height: 8)],
            bounds: bounds64)
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged[0].width, 16)
    }

    func testDiagonalTouchingRectsDoNotMerge() {
        // Corner-only contact: the union would drag in a quadrant neither
        // rect touched, so the rule keeps them apart.
        let merged = DirtyRectMerger.merge(
            [DirtyRect(x: 0, y: 0, width: 8, height: 8),
             DirtyRect(x: 8, y: 8, width: 8, height: 8)],
            bounds: bounds64)
        XCTAssertEqual(merged.count, 2)
    }

    func testDisjointRectsPreservedAndSorted() {
        let merged = DirtyRectMerger.merge(
            [DirtyRect(x: 32, y: 0, width: 8, height: 8),
             DirtyRect(x: 0, y: 16, width: 8, height: 8),
             DirtyRect(x: 0, y: 0, width: 8, height: 8)],
            bounds: bounds64)
        XCTAssertEqual(merged.count, 3)
        XCTAssertEqual(merged.map { "\($0.x),\($0.y)" }, ["0,0", "32,0", "0,16"],
                       "wire order must be deterministic (y, x)")
    }

    func testAlign8ExpandsOutward() {
        let aligned = DirtyRect(x: 3, y: 5, width: 10, height: 9).aligned8()
        XCTAssertEqual(aligned, DirtyRect(x: 0, y: 0, width: 16, height: 16))
    }

    func testOutOfBoundsRectsClampedOrDropped() {
        // Fully outside → dropped.
        var merged = DirtyRectMerger.merge(
            [DirtyRect(x: 70, y: 70, width: 8, height: 8)], bounds: bounds64)
        XCTAssertTrue(merged.isEmpty)
        // Partially outside → clipped to bounds after alignment.
        merged = DirtyRectMerger.merge(
            [DirtyRect(x: 60, y: 60, width: 20, height: 20)], bounds: bounds64)
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged[0], DirtyRect(x: 56, y: 56, width: 8, height: 8))
        // Negative origin → clamped, then aligned outward (0..5 → 0..8).
        merged = DirtyRectMerger.merge(
            [DirtyRect(x: -5, y: -5, width: 10, height: 10)], bounds: bounds64)
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged[0], DirtyRect(x: 0, y: 0, width: 8, height: 8))
        // Empty rect → dropped.
        merged = DirtyRectMerger.merge([DirtyRect.empty], bounds: bounds64)
        XCTAssertTrue(merged.isEmpty)
    }

    func testDirtyFraction() {
        let f = DirtyRectMerger.dirtyFraction(
            [DirtyRect(x: 0, y: 0, width: 32, height: 64)], bounds: bounds64)
        XCTAssertEqual(f, 0.5, accuracy: 1e-12)
        XCTAssertEqual(DirtyRectMerger.dirtyFraction([], bounds: bounds64), 0)
        // Degenerate bounds never divide by zero.
        XCTAssertEqual(DirtyRectMerger.dirtyFraction(
            [DirtyRect(x: 0, y: 0, width: 8, height: 8)],
            bounds: DirtyRect(x: 0, y: 0, width: 0, height: 0)), 0)
    }

    func testFullFrameBands() {
        let bands = DirtyRectMerger.fullFrameBands(width: 100, height: 1000, bandHeight: 256)
        XCTAssertEqual(bands.count, 4)
        XCTAssertEqual(bands.reduce(0) { $0 + $1.area }, 100 * 1000)
        XCTAssertTrue(bands.allSatisfy { $0.height <= 256 && $0.x == 0 })
        XCTAssertEqual(bands.last?.height, 1000 - 3 * 256)
    }

    // MARK: LZ4

    func testLZ4RoundTripByteExact() throws {
        var rng: UInt64 = 0x9E3779B97F4A7C15
        var random = [UInt8]()
        for _ in 0..<100_000 {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            random.append(UInt8(truncatingIfNeeded: rng >> 33))
        }
        var scratch: [UInt8] = []
        let compressed = random.withUnsafeBytes { raw -> Int? in
            DirtyRectLZ4.compress(raw, dst: &scratch)
        }
        let n = try XCTUnwrap(compressed)
        // This synthetic stream is near-incompressible; LZ4 may expand it
        // slightly. Pin the worst-case bound instead of "must shrink".
        XCTAssertLessThanOrEqual(n, DirtyRectLZ4.capacity(for: random.count))
        let back = DirtyRectLZ4.decompress(Data(scratch[0..<n]), rawLen: random.count)
        XCTAssertEqual(back, random, "LZ4 round-trip must be byte-exact (SSIM 1.0 groundwork)")

        var repetitive = [UInt8](repeating: 0xAB, count: 50_000)
        repetitive.append(contentsOf: repeatElement(0x5A, count: 10_000))
        let cn = try XCTUnwrap(repetitive.withUnsafeBytes { raw -> Int? in
            DirtyRectLZ4.compress(raw, dst: &scratch)
        })
        let rn = DirtyRectLZ4.decompress(Data(scratch[0..<cn]), rawLen: repetitive.count)
        XCTAssertEqual(rn, repetitive)
        XCTAssertLessThan(cn, repetitive.count / 4)
    }

    func testLZ4RejectsCorruptInput() throws {
        // A decompress whose output cannot fill rawLen must fail closed.
        let good = Data([0x01, 0x02, 0x03, 0x04]).withUnsafeBytes { raw -> Int? in
            var dst: [UInt8] = []
            DirtyRectLZ4.compress(raw, dst: &dst)
            return dst.isEmpty ? nil : dst.count
        }
        if let n = good, n > 0 {
            var tampered = Data([0xFF, 0xFF, 0xFF])
            tampered.append(Data(repeating: 0x00, count: n))
            XCTAssertNil(DirtyRectLZ4.decompress(Data(tampered), rawLen: 1_000))
        }
    }

    // MARK: encoder / decoder round-trip

    /// Deterministic pattern fill so a lost or duplicated byte is visible.
    private func fillPattern(_ pb: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return }
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        let stride = CVPixelBufferGetBytesPerRow(pb)
        let raw = UnsafeMutableRawBufferPointer(start: base, count: stride * h)
        for y in 0..<h {
            for x in 0..<w {
                for c in 0..<4 {
                    raw[(y * stride) + x * 4 + c] = UInt8((x * 7 + y * 13 + c * 41) & 0xFF)
                }
            }
        }
    }

    private func makeBuffer(width: Int, height: Int, pixelFormat: OSType = kCVPixelFormatType_32BGRA) -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let st = CVPixelBufferCreate(kCFAllocatorDefault, width, height, pixelFormat, nil, &pb)
        precondition(st == kCVReturnSuccess, "CVPixelBufferCreate \(st)")
        return pb!
    }

    private func expectedRows(from pb: CVPixelBuffer, rect: DirtyRect) -> [UInt8] {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return [] }
        let stride = CVPixelBufferGetBytesPerRow(pb)
        let raw = UnsafeRawBufferPointer(start: base, count: stride * CVPixelBufferGetHeight(pb))
        var out: [UInt8] = []
        let rowBytes = rect.width * 4
        for row in 0..<rect.height {
            let start = (rect.y + row) * stride + rect.x * 4
            out.append(contentsOf: raw[start..<(start + rowBytes)])
        }
        return out
    }

    func testCVPixelBufferRoundTripByteExact() throws {
        let pb = makeBuffer(width: 128, height: 96)
        fillPattern(pb)
        let encoder = DirtyRectEncoder()
        let rawRects = [
            DirtyRect(x: 4, y: 4, width: 10, height: 12),
            DirtyRect(x: 60, y: 30, width: 40, height: 20),
            DirtyRect(x: 100, y: 80, width: 24, height: 12),
        ]
        let payloads = try XCTUnwrap(encoder.encode(pixelBuffer: pb, rects: rawRects))
        XCTAssertEqual(payloads.count, 1, "small tiles fit one payload")
        let patches = try XCTUnwrap(DirtyRectCodec.decode(payloads[0], expectedWidth: 128, expectedHeight: 96))
        // 4-aligned rects are 8-aligned here; merged set must cover the same
        // three areas (they are disjoint).
        XCTAssertEqual(patches.count, 3)
        for patch in patches {
            XCTAssertEqual(patch.bgra, expectedRows(from: pb, rect: patch.rect),
                           "decoded tile bytes must equal the source rows")
        }
        // Every source rect is represented by exactly one patch of the same
        // geometry (disjoint inputs → no merging).
        let gotRects = Set(patches.map { $0.rect })
        for r in rawRects {
            XCTAssertTrue(gotRects.contains(DirtyRectMerger.merge([r], bounds: DirtyRect(x: 0, y: 0, width: 128, height: 96))[0]),
                          "rect \(r) missing from the patch set")
        }
    }

    func testPaddedStrideRoundTrip() throws {
        // Width 12 → 48 bytes of pixels, but the source stride is 64: the
        // encoder must skip the padding columns entirely.
        var storage = [UInt8](repeating: 0xEE, count: 64 * 8)
        for y in 0..<8 {
            for x in 0..<12 {
                for c in 0..<4 {
                    storage[y * 64 + x * 4 + c] = UInt8((x + y * 3 + c) & 0xFF)
                }
            }
        }
        let payloads = storage.withUnsafeBytes { raw -> [Data] in
            DirtyRectCodec.encode(width: 12, height: 8, base: raw, bytesPerRow: 64,
                                  rects: [DirtyRect(x: 0, y: 0, width: 12, height: 8)])
        }
        let payloadsGuard = try XCTUnwrap(payloads)
        let patches = try XCTUnwrap(DirtyRectCodec.decode(payloadsGuard[0], expectedWidth: 12, expectedHeight: 8))
        XCTAssertEqual(patches.count, 1)
        let patch = try XCTUnwrap(patches.first)
        XCTAssertEqual(patch.bytesPerRow, 48)
        // No 0xEE padding byte may leak into the patch.
        XCTAssertFalse(patch.bgra.contains(0xEE), "stride padding must not reach the wire")
        // The patch is the rows packed tightly (48 bytes/row), not the raw
        // strided storage.
        var expected: [UInt8] = []
        for y in 0..<8 { expected.append(contentsOf: storage[(y * 64)..<(y * 64 + 48)]) }
        XCTAssertEqual(patch.bgra, expected)
    }

    func testEncoderRejectsNonBGRA() {
        let pb = makeBuffer(width: 32, height: 32, pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        let encoder = DirtyRectEncoder()
        XCTAssertNil(encoder.encode(pixelBuffer: pb,
                                    rects: [DirtyRect(x: 0, y: 0, width: 8, height: 8)]),
                     "planar/4:2:0 buffers must never be tile-encoded")
    }

    func testEncodeNoRectsProducesNoPayload() {
        let pb = makeBuffer(width: 32, height: 32)
        let encoder = DirtyRectEncoder()
        let payloads = encoder.encode(pixelBuffer: pb, rects: [])
        XCTAssertEqual(payloads, [])
        let payloads2 = encoder.encode(pixelBuffer: pb,
                                       rects: [DirtyRect(x: 100, y: 100, width: 8, height: 8)])
        XCTAssertEqual(payloads2, [], "fully out-of-bounds rects encode to nothing")
    }

    func testChunkedEncodeProducesIndependentPayloads() throws {
        let pb = makeBuffer(width: 64, height: 64)
        fillPattern(pb)
        let encoder = DirtyRectEncoder()
        let rects = [
            DirtyRect(x: 0, y: 0, width: 16, height: 16),
            DirtyRect(x: 24, y: 24, width: 16, height: 16),
            DirtyRect(x: 48, y: 48, width: 16, height: 16),
        ]
        // A 1-byte chunk cap puts every rect into its own payload (a rect is
        // never split across payloads).
        let payloads = try XCTUnwrap(encoder.encode(pixelBuffer: pb, rects: rects, maxChunkBytes: 1))
        XCTAssertGreaterThanOrEqual(payloads.count, 2, "chunking should split small caps")
        var seen: [DirtyRect] = []
        for payload in payloads {
            let patches = try XCTUnwrap(DirtyRectCodec.decode(payload, expectedWidth: 64, expectedHeight: 64),
                                        "each chunk must be a valid standalone payload")
            seen.append(contentsOf: patches.map { $0.rect })
            for patch in patches {
                XCTAssertEqual(patch.bgra, expectedRows(from: pb, rect: patch.rect))
            }
        }
        XCTAssertEqual(seen.count, 3)
    }

    // MARK: decoder 防护 (fail closed)

    private func validPayload() throws -> Data {
        let pb = makeBuffer(width: 64, height: 64)
        fillPattern(pb)
        let encoder = DirtyRectEncoder()
        let payloads = try XCTUnwrap(encoder.encode(pixelBuffer: pb,
                                                    rects: [DirtyRect(x: 8, y: 8, width: 16, height: 16)]))
        return try XCTUnwrap(payloads.first)
    }

    private func decodeTampered(_ mutate: (inout [UInt8]) -> Void) throws -> [TilePatch]? {
        let payload = try validPayload()
        var bytes = [UInt8](payload)
        mutate(&bytes)
        return DirtyRectCodec.decode(Data(bytes), expectedWidth: 64, expectedHeight: 64)
    }

    func testDecodeRejectsOutOfBoundsRect() throws {
        // rectCount 4 bytes; rect x is the first payload byte after the count.
        let tampered = try decodeTampered { $0[4] = 0xFF; $0[5] = 0xFF; $0[6] = 0xFF; $0[7] = 0xFF }
        XCTAssertNil(tampered, "x = 0xFFFFFFFF must be rejected, not clamped into the stream")
    }

    func testDecodeRejectsBadRawLen() throws {
        // rawLen lives at rect header offset 16 (payload offset 4+16=20).
        let tampered = try decodeTampered { $0[4 + 16] ^= 0x01 }
        XCTAssertNil(tampered, "rawLen mismatch (w*h*4 invariant) must be rejected")
    }

    func testDecodeRejectsBadCompLen() throws {
        let tampered = try decodeTampered { $0[4 + 20] ^= 0x01 }
        XCTAssertNil(tampered, "compLen mismatch must be rejected")
    }

    func testDecodeRejectsTruncatedAndTrailingGarbage() throws {
        let payload = try validPayload()
        XCTAssertNil(DirtyRectCodec.decode(payload.prefix(payload.count - 1), expectedWidth: 64, expectedHeight: 64))
        var extra = payload
        extra.append(0x00)
        XCTAssertNil(DirtyRectCodec.decode(extra, expectedWidth: 64, expectedHeight: 64))
        XCTAssertNil(DirtyRectCodec.decode(Data(), expectedWidth: 64, expectedHeight: 64))
    }

    func testDecodeRejectsAbsurdRectCount() throws {
        let payload = try validPayload()
        var bytes = [UInt8](payload)
        bytes[0] = 0xFF; bytes[1] = 0xFF; bytes[2] = 0xFF; bytes[3] = 0xFF
        XCTAssertNil(DirtyRectCodec.decode(Data(bytes), expectedWidth: 64, expectedHeight: 64),
                     "rectCount over the cap must be rejected before any allocation")
    }

    func testDecodeRejectsWrongStreamSize() throws {
        // A rect tucked into the bottom-right corner of a 64×64 stream does
        // not fit a 32×32 stream: the decoder validates every rect against
        // the CONFIGURED size, so a payload from another session size cannot
        // apply. (A rect that fits both sizes is self-describing and decodes
        // into either — that is by design, the wire has no size header.)
        let pb = makeBuffer(width: 64, height: 64)
        fillPattern(pb)
        let encoder = DirtyRectEncoder()
        let payloads = try XCTUnwrap(encoder.encode(pixelBuffer: pb,
                                                    rects: [DirtyRect(x: 48, y: 48, width: 16, height: 16)]))
        let payload = try XCTUnwrap(payloads.first)
        XCTAssertNotNil(DirtyRectCodec.decode(payload, expectedWidth: 64, expectedHeight: 64))
        XCTAssertNil(DirtyRectCodec.decode(payload, expectedWidth: 32, expectedHeight: 32),
                     "a payload from another stream size must not apply")
    }

    // MARK: attachment reader (macOS 27 platform facts)

    func testAttachmentReaderDictForm() {
        // T8: macOS 27 renames the key and hands over {X, Y, Width, Height}
        // dictionaries inside the sample attachments array.
        let rect: [CFString: Any] = ["X" as CFString: 10,
                                     "Y" as CFString: 20.0,
                                     "Width" as CFString: 100,
                                     "Height" as CFString: 50]
        let dict: [CFString: Any] = ["SCStreamUpdateFrameDirtyRect" as CFString: [rect] as NSArray]
        XCTAssertEqual(DirtyRectsAttachment.rects(fromAttachment: dict),
                       [DirtyRect(x: 10, y: 20, width: 100, height: 50)])
        // Legacy key spelling still resolves.
        let legacy: [CFString: Any] = ["SCStreamFrameInfoDirtyRects" as CFString: [rect] as NSArray]
        XCTAssertEqual(DirtyRectsAttachment.rects(fromAttachment: legacy).count, 1)
        // Sample-attachments array form.
        XCTAssertEqual(DirtyRectsAttachment.rects(fromSampleAttachments: [dict, ["other" as CFString: 1]].map { $0 }).count, 1)
        XCTAssertEqual(DirtyRectsAttachment.rects(fromSampleAttachments: nil), [])
    }

    func testAttachmentReaderCGRectForm() {
        let value = NSValue(rect: CGRect(x: 4, y: 8, width: 20, height: 24))
        let dict: [CFString: Any] = ["DirtyRects" as CFString: [value] as NSArray]
        XCTAssertEqual(DirtyRectsAttachment.rects(fromAttachment: dict),
                       [DirtyRect(x: 4, y: 8, width: 20, height: 24)])
    }

    func testAttachmentReaderFractionalCoordsAndGarbage() {
        let rect: [CFString: Any] = ["X" as CFString: 10.7,
                                     "Y" as CFString: 20.2,
                                     "Width" as CFString: 100.5,
                                     "Height" as CFString: 50.9]
        let dict: [CFString: Any] = ["SCStreamUpdateFrameDirtyRect" as CFString: [rect] as NSArray]
        // Expand outward: floor origin, ceil far edge (10.7 → 10, 10.7+100.5
        // = 111.2 → 112) — no pixel is lost.
        XCTAssertEqual(DirtyRectsAttachment.rects(fromAttachment: dict),
                       [DirtyRect(x: 10, y: 20, width: 102, height: 52)])
        // Missing fields / non-numeric / zero-size entries are skipped, and a
        // dict without any known key yields no rects.
        let broken: [CFString: Any] = ["X" as CFString: 1, "Y" as CFString: 2]
        let mixed: [CFString: Any] = ["SCStreamUpdateFrameDirtyRect" as CFString:
                                        [broken, rect, "junk"] as NSArray]
        XCTAssertEqual(DirtyRectsAttachment.rects(fromAttachment: mixed).count, 1)
        let noKey: [CFString: Any] = ["kCMSampleAttachmentKey_NotSync" as CFString: true]
        XCTAssertEqual(DirtyRectsAttachment.rects(fromAttachment: noKey), [])
    }

    // MARK: adaptive mode state machine

    private var frameStep: UInt64 { 16_666_667 }  // 60 fps

    private func quickParams(holdMs: UInt64 = 500, refineMs: UInt64 = 200) -> DirtyAreaModeStateMachine.Params {
        DirtyAreaModeStateMachine.Params(enterThreshold: 0.15, exitThreshold: 0.30,
                                         enterHoldNanos: holdMs * 1_000_000,
                                         refineQuietNanos: refineMs * 1_000_000)
    }

    func testEnterTilesRequiresSustainedHalfSecondBelowThreshold() {
        var m = DirtyAreaModeStateMachine(params: quickParams())
        // A single low-dirty frame must NOT switch (the 35%-reject lesson:
        // no flapping on transient frames).
        XCTAssertEqual(m.observe(dirtyFraction: 0.10, nowNanos: 0), .none)
        XCTAssertEqual(m.mode, .video)
        // Sustained 10%: the frame at ≥500 ms flips the mode.
        var t: UInt64 = frameStep
        var sawTransition = false
        while t <= 600_000_000 {
            let tr = m.observe(dirtyFraction: 0.10, nowNanos: t)
            if tr == .enterTiles {
                sawTransition = true
                XCTAssertEqual(m.mode, .tiles)
                XCTAssertGreaterThanOrEqual(t, 500_000_000)
                break
            }
            t += frameStep
        }
        XCTAssertTrue(sawTransition, "0.5 s of sustained low dirty area must enter tile mode")
    }

    func testHoldTimerResetsOnBurst() {
        var m = DirtyAreaModeStateMachine(params: quickParams())
        _ = m.observe(dirtyFraction: 0.10, nowNanos: 0)
        _ = m.observe(dirtyFraction: 0.10, nowNanos: 200_000_000)
        // A burst above the threshold resets the hold clock.
        _ = m.observe(dirtyFraction: 0.25, nowNanos: 400_000_000)
        _ = m.observe(dirtyFraction: 0.10, nowNanos: 500_000_000)
        XCTAssertEqual(m.observe(dirtyFraction: 0.10, nowNanos: 700_000_000), .none,
                       "700 ms since the burst, but only 200 ms sustained — no switch yet")
        XCTAssertEqual(m.observe(dirtyFraction: 0.10, nowNanos: 1_000_000_000), .enterTiles,
                       "500 ms after the burst the switch fires")
    }

    func testExitIsImmediateAboveThreshold() {
        var m = DirtyAreaModeStateMachine(params: quickParams())
        // Enter tiles first.
        var t: UInt64 = frameStep
        while m.mode == .video { _ = m.observe(dirtyFraction: 0.10, nowNanos: t); t += frameStep }
        XCTAssertEqual(m.mode, .tiles)
        // The very next high-dirty frame exits — no hold, no debounce.
        XCTAssertEqual(m.observe(dirtyFraction: 0.31, nowNanos: t), .exitToVideo)
        XCTAssertEqual(m.mode, .video)
    }

    func testHysteresisBandStaysInTiles() {
        var m = DirtyAreaModeStateMachine(params: quickParams())
        var t: UInt64 = frameStep
        while m.mode == .video { _ = m.observe(dirtyFraction: 0.10, nowNanos: t); t += frameStep }
        // 15–30% is the hysteresis band: T8 p50s (13.8–29.4%) must not flap.
        for i in 0..<90 {
            let fraction = 0.16 + Double(i % 10) * 0.012
            XCTAssertEqual(m.observe(dirtyFraction: min(fraction, 0.30), nowNanos: t), .none)
            XCTAssertEqual(m.mode, .tiles)
            t += frameStep
        }
    }

    func testRefineDueAfterQuietFollowingVideoOutput() {
        var m = DirtyAreaModeStateMachine(params: quickParams())
        _ = m.observe(dirtyFraction: 0.50, nowNanos: 0)   // video mode, busy
        XCTAssertFalse(m.refineDue(nowNanos: 1_000_000_000), "no lossy output yet, no refine owed")
        m.noteEncodedVideoFrame(nowNanos: 10_000_000)     // HEVC frame out at 10 ms
        XCTAssertFalse(m.refineDue(nowNanos: 150_000_000), "quiet 140 ms < 200 ms")
        XCTAssertTrue(m.refineDue(nowNanos: 250_000_000), "quiet 240 ms ≥ 200 ms")
        m.noteRefineSent()
        XCTAssertFalse(m.refineDue(nowNanos: 260_000_000), "sent once — flag cleared")
        // New lossy output re-arms the refine.
        m.noteEncodedVideoFrame(nowNanos: 300_000_000)
        XCTAssertFalse(m.refineDue(nowNanos: 400_000_000))
        XCTAssertTrue(m.refineDue(nowNanos: 600_000_000))
    }

    func testRefineBlockedInTilesModeAndWithoutQuiet() {
        var m = DirtyAreaModeStateMachine(params: quickParams())
        _ = m.observe(dirtyFraction: 0.50, nowNanos: 0)
        m.noteEncodedVideoFrame(nowNanos: 0)
        // Enter tiles: sustained 10%.
        var t: UInt64 = frameStep
        while m.mode == .video { _ = m.observe(dirtyFraction: 0.10, nowNanos: t); t += frameStep }
        XCTAssertEqual(m.mode, .tiles)
        // Even with a stale lossy flag and a long quiet gap, tile-mode output
        // is lossless — no refine is owed (and there are no frames to sample).
        XCTAssertFalse(m.refineDue(nowNanos: t + 1_000_000_000))
        // Exiting back to video restores the rule (and the exit forces a
        // keyframe at the server, which itself re-arms the flag upstream).
        XCTAssertEqual(m.observe(dirtyFraction: 0.40, nowNanos: t + 2_000_000_000), .exitToVideo)
        m.noteEncodedVideoFrame(nowNanos: t + 2_000_000_000)
        XCTAssertFalse(m.refineDue(nowNanos: t + 2_100_000_000))
        XCTAssertTrue(m.refineDue(nowNanos: t + 2_300_000_000))
    }

    func testParamsFromEnvironment() {
        let p = DirtyAreaModeStateMachine.Params.fromEnvironment([
            "BOLTKVM_DIRTYRECT_ENTER_PCT": "18",
            "BOLTKVM_DIRTYRECT_EXIT_PCT": "35",
            "BOLTKVM_DIRTYRECT_HOLD_MS": "250",
            "BOLTKVM_DIRTYRECT_REFINE_MS": "100",
        ])
        XCTAssertEqual(p.enterThreshold, 0.18, accuracy: 1e-12)
        XCTAssertEqual(p.exitThreshold, 0.35, accuracy: 1e-12)
        XCTAssertEqual(p.enterHoldNanos, 250_000_000)
        XCTAssertEqual(p.refineQuietNanos, 100_000_000)
        // Defaults stay at the T8-calibrated values when nothing is set.
        let d = DirtyAreaModeStateMachine.Params.fromEnvironment([:])
        XCTAssertEqual(d.enterThreshold, 0.15, accuracy: 1e-12)
        XCTAssertEqual(d.exitThreshold, 0.30, accuracy: 1e-12)
        XCTAssertEqual(d.enterHoldNanos, 500_000_000)
        XCTAssertEqual(d.refineQuietNanos, 200_000_000)
        // Out-of-range values clamp instead of poisoning the machine.
        let weird = DirtyAreaModeStateMachine.Params.fromEnvironment(["BOLTKVM_DIRTYRECT_ENTER_PCT": "500"])
        XCTAssertEqual(weird.enterThreshold, 1.0, accuracy: 1e-12)
    }

    // MARK: T6 hybrid render pass order + shared clock offset

    /// 纯函数四分支 + 相等时间戳钉住补丁优先（>=）。
    func testHybridPassOrderBranches() {
        // Patch not older than the frame (the common refine case): two-frame
        // serial — the video pass runs this draw, the patches wait for the
        // next one (they must not be CPU-replaced under a pass that would
        // overwrite them).
        XCTAssertEqual(Renderer.hybridPassOrder(captureMicros: 1_000, tileMicros: 2_000),
                       .videoThenPatches)
        // Frame strictly newer than the patch (just switched back to the
        // video path): the full-screen pass replaces the stale patches.
        XCTAssertEqual(Renderer.hybridPassOrder(captureMicros: 3_000, tileMicros: 2_000),
                       .videoOnly)
        // Patches only (no video frame this draw).
        XCTAssertEqual(Renderer.hybridPassOrder(captureMicros: nil, tileMicros: 2_000),
                       .patchesOnly)
        // Video only (no patches this draw).
        XCTAssertEqual(Renderer.hybridPassOrder(captureMicros: 1_000, tileMicros: nil),
                       .videoOnly)
        // Equal timestamps count the patch as "not older" (>=): it must not
        // be applied under the frame's full-screen pass.
        XCTAssertEqual(Renderer.hybridPassOrder(captureMicros: 5_000, tileMicros: 5_000),
                       .videoThenPatches)
    }

    func testApplyClockOffsetPureFunction() {
        XCTAssertEqual(VideoDecoder.applyClockOffset(1_000_000, offset: 250_000), 750_000)
        XCTAssertEqual(VideoDecoder.applyClockOffset(1_000, offset: 0), 1_000)
        XCTAssertEqual(VideoDecoder.applyClockOffset(500, offset: 2_000), -1_500)
        // handleTileFrame feeds its captureLocalMicros through this same
        // function, so these assertions pin the tile path as well.
    }

    func testHandleDecodedSubtractsClockOffset() throws {
        // Bare decoder, renderer left nil: submit() is a no-op through the
        // optional chain — no Metal device, window, or MTKView is involved.
        let dec = VideoDecoder()
        let offset: Int64 = 60_000_000   // server clock claims 60 s more
        dec.setClockOffset(offset, rttMs: 5)
        let nowMicros = Int64(Date().timeIntervalSince1970 * 1_000_000)
        // Server stamped the frame 10 ms before "now" on the SERVER clock.
        let serverMicros = nowMicros - 10_000 + offset
        let pb = makeBuffer(width: 64, height: 48,
                            pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        dec.handleDecoded(status: noErr, flags: VTDecodeInfoFlags(), imageBuffer: pb,
                          pts: CMTime(value: CMTimeValue(serverMicros), timescale: 1_000_000))
        // captureLocal = serverMicros - offset lands in latencies as ~10 ms.
        // Without the offset subtraction the latency is negative by 60 s and
        // the < 10 s guard filters it — the count would stay 0.
        XCTAssertEqual(dec.latencies.count, 1,
                       "handleDecoded must subtract the clock offset from the server stamp")
        let latency = try XCTUnwrap(dec.latencies.first)
        XCTAssertGreaterThanOrEqual(latency, 8.0)
        XCTAssertLessThan(latency, 100.0)
        // decode() is the only recvLatencies writer and this test drove none.
        XCTAssertTrue(dec.recvLatencies.isEmpty)
    }

    /// 编码器被占住时，50 ms 排空超时并未取得许可证；后续正常归还后只能
    /// 再取一次。超时路径若也 signal，会把 inFlight=1 放大成 2 并破坏帧顺序。
    func testHybridDrainTimeoutDoesNotCreateExtraEncoderPermit() {
        let server = Server(width: 64, height: 48, codec: .hybridProRes,
                            connection: LegacyTCPTransport(TCPConnection(fd: -1)), dumpPath: nil)
        XCTAssertEqual(server.inFlight.wait(timeout: .now()), .success,
                       "test fixture holds the only permit")
        XCTAssertFalse(server.drainEncoderBeforeTileSend(), "occupied encoder must time out")
        server.inFlight.signal()   // encoder's normal completion, not the timed-out drain
        XCTAssertEqual(server.inFlight.wait(timeout: .now()), .success,
                       "normal completion must return exactly one permit")
        XCTAssertEqual(server.inFlight.wait(timeout: .now()), .timedOut,
                       "no second permit may be manufactured by the timed-out drain")
        server.inFlight.signal()
    }
}
