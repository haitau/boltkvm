import XCTest
import Foundation
import CoreMedia
import CoreVideo
import VideoToolbox
@testable import BoltKVMCore

/// 无头全链回归：**贴片队列溢出 → 限流 requestKeyframe → 服务端退出 tiles →
/// 下一帧整帧锚定 → 静默保持后重入 tiles**。
///
/// 链条上每一跳都用生产代码，而不是只测纯函数/委托：
/// - 队列裁剪用 `Renderer.trimRawTileQueue`（`submitTiles` 的同一裁剪函数），
///   溢出后调用 `VideoDecoder.noteRawTileOverflow`（Renderer.onTileOverflow 的
///   生产回调目标，含 300 ms 限流）；
/// - `onRequestKeyframe` 收到的就是线上那一个 `RemoteAction.requestKeyframe`
///   字节，交给 `Server.handleCommand`（与读循环收到 `.command` 后的调用一致）；
/// - 帧由 `Server.handleHybridFrame` 走真实状态机 + 真实 ProRes VideoToolbox
///   编码，断言 `.frame` 包的 key 标志与 `forceKeyframe` 的消费；
/// - 静默保持（hybridProRes 100 ms）后下一帧重新进入 tiles，`.tileFrame` 恢复。
///
/// 不构造 `MTKView` / `NSWindow` / 虚拟屏（2026-12-07 红线）。
final class HybridReanchorChainTests: XCTestCase {

    // MARK: - 素材

    private func makeFrame(width: Int, height: Int, fill: UInt8) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height,
                                  kCVPixelFormatType_32BGRA, attrs as CFDictionary,
                                  &pb) == kCVReturnSuccess, let pb else { return nil }
        guard CVPixelBufferLockBaseAddress(pb, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        if let base = CVPixelBufferGetBaseAddress(pb) {
            memset(base, Int32(fill), CVPixelBufferGetBytesPerRow(pb) * height)
        }
        return pb
    }

    /// 捕获帧的替身：图像缓冲 + 可选的 `SCStreamUpdateFrameDirtyRect` 附件。
    /// 附件走 `CMSampleBufferGetSampleAttachmentsArray` 的同一读取路径。
    private func makeSampleBuffer(_ pb: CVPixelBuffer, pts: CMTime,
                                  dirty: DirtyRect?) throws -> CMSampleBuffer {
        var format: CMVideoFormatDescription?
        let fs = CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: pb, formatDescriptionOut: &format)
        guard fs == noErr, let format else {
            throw NSError(domain: "HybridReanchorChainTests", code: Int(fs))
        }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 60),
                                        presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        let ss = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: pb, formatDescription: format,
            sampleTiming: &timing, sampleBufferOut: &sb)
        guard ss == noErr, let sb else {
            throw NSError(domain: "HybridReanchorChainTests", code: Int(ss))
        }
        if let dirty,
           let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true)
               as? [NSMutableDictionary] {
            attachments[0]["SCStreamUpdateFrameDirtyRect"] = [
                ["X": dirty.x, "Y": dirty.y, "Width": dirty.width, "Height": dirty.height],
            ]
        }
        return sb
    }

    // MARK: - 传输/编码替身

    private final class CollectTransport: SessionTransport, @unchecked Sendable {
        private let lock = NSLock()
        private(set) var packets: [(PacketHeader, Data)] = []
        var tcpConnection: TCPConnection? { nil }
        func send(_ data: Data) throws {
            guard let h = PacketHeader.decode(data) else { return }
            let p = data.count > HEADER_SIZE ? Data(data.dropFirst(HEADER_SIZE)) : Data()
            lock.lock(); packets.append((h, p)); lock.unlock()
        }
        func send(header: PacketHeader, payload: Data) throws {
            lock.lock(); packets.append((header, payload)); lock.unlock()
        }
        func recvFrame() throws -> (PacketHeader, Data) { throw POSIXError(.ENODEV) }
        func waitReadable(seconds: Int) -> Bool { false }
        func setRecvTimeout(_ seconds: Int) {}
        func setSessionCiphers(send: SessionCipher?, recv: SessionCipher?) {}
        var hasSessionCipher: Bool { false }
        func close() {}
        func count(_ type: PacketType) -> Int {
            lock.lock(); defer { lock.unlock() }
            return packets.filter { $0.0.type == type }.count
        }
        /// 指定类型最近一个包的 header（nil 表示还没收到）。
        func lastHeader(_ type: PacketType) -> PacketHeader? {
            lock.lock(); defer { lock.unlock() }
            return packets.last(where: { $0.0.type == type })?.0
        }
    }

    @discardableResult
    private func installProResEncoder(on server: Server) throws -> VTCompressionSession {
        var created: VTCompressionSession?
        let refcon = Unmanaged.passUnretained(server).toOpaque()
        let st = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(server.captureWidth), height: Int32(server.captureHeight),
            codecType: kCMVideoCodecType_AppleProRes422,
            encoderSpecification: [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true] as CFDictionary,
            imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: { refcon, _, status, flags, sampleBuffer in
                guard let refcon else { return }
                let s = Unmanaged<Server>.fromOpaque(refcon).takeUnretainedValue()
                s.onEncoded(status: status, flags: flags, sampleBuffer: sampleBuffer)
            },
            refcon: refcon, compressionSessionOut: &created)
        guard st == noErr, let session = created else {
            throw NSError(domain: "HybridReanchorChainTests", code: Int(st))
        }
        server.session = session
        return session
    }

    private func waitFor(_ stub: CollectTransport, _ type: PacketType, count: Int,
                         timeout: TimeInterval = 5) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if stub.count(type) >= count { return true }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return stub.count(type) >= count
    }

    private func forceKeyframeArmed(_ server: Server) -> Bool {
        server.lock.lock(); defer { server.lock.unlock() }
        return server.forceKeyframe
    }

    // MARK: - 全链

    /// 丢帧重锚定不只看 HEVC：hybrid* / auto-hybrid-prores / gpu-raw 的整帧是
    /// 持久 baseTexture 的锚点，解码队列满或 VT 失败丢掉它后，后续贴片会叠在
    /// 过期底图上且服务端基线已推进，必须限速请求整帧重锚定。纯 ProRes 帧独立，
    /// 丢帧不得触发 requestKeyframe。
    func testDecodeFailureRequestsKeyframeForPersistentBaseCodecs() throws {
        let cases: [(VideoCodec, Bool)] = [
            (.autoHybridProRes, true),
            (.hybridProRes, true),
            (.gpuRawTile, true),
            (.prores422, false),
        ]
        for (codec, expectsRequest) in cases {
            let decoder = VideoDecoder()
            try decoder.configure(StreamFormat(width: 256, height: 128,
                                               codec: codec, parameterSets: []))
            var requests = 0
            decoder.onRequestKeyframe = { requests += 1 }
            // handleDecoded(status != noErr, imageBuffer: nil) 就是 VT 失败/丢帧
            // 回调路径（与解码队列满走同一个 noteFrameLost 门）。
            decoder.handleDecoded(status: -1, flags: VTDecodeInfoFlags(),
                                  imageBuffer: nil,
                                  pts: CMTime(value: 1_000, timescale: 1_000_000))
            XCTAssertEqual(requests, expectsRequest ? 1 : 0,
                           "\(codec) 丢整帧后 requestKeyframe 次数不对")
            // 300 ms 限流窗口内再丢一帧不得重复请求。
            decoder.handleDecoded(status: -1, flags: VTDecodeInfoFlags(),
                                  imageBuffer: nil,
                                  pts: CMTime(value: 2_000, timescale: 1_000_000))
            XCTAssertEqual(requests, expectsRequest ? 1 : 0,
                           "\(codec) 丢帧重锚定必须受 300 ms 限流")
        }
    }

    func testTileOverflowReanchorsToVideoFrameAndReentersTiles() throws {
        let stub = CollectTransport()
        let server = Server(width: 256, height: 128, codec: .hybridProRes,
                            connection: stub, dumpPath: nil)
        let session = try installProResEncoder(on: server)
        defer { VTCompressionSessionInvalidate(session) }
        let pipe = try XCTUnwrap(server.hybridPipeline)
        let lowDirty = DirtyRect(x: 0, y: 0, width: 8, height: 8)

        // 1) 先以正常帧路径进入 tiles：首帧视频，静默保持（hybridProRes 100 ms）
        //    后下一帧低脏区即触发 enterTiles。
        let f1 = try XCTUnwrap(makeFrame(width: 256, height: 128, fill: 0))
        server.handleHybridFrame(try makeSampleBuffer(f1, pts: CMTime(value: 1, timescale: 600),
                                                      dirty: lowDirty),
                                 pb: f1, pts: CMTime(value: 1, timescale: 600))
        XCTAssertTrue(waitFor(stub, .frame, count: 1), "首帧应产出视频整帧")
        XCTAssertEqual(pipe.dirtyState.mode, .video)

        Thread.sleep(forTimeInterval: 0.15)
        let f2 = try XCTUnwrap(makeFrame(width: 256, height: 128, fill: 0))
        server.handleHybridFrame(try makeSampleBuffer(f2, pts: CMTime(value: 2, timescale: 600),
                                                      dirty: lowDirty),
                                 pb: f2, pts: CMTime(value: 2, timescale: 600))
        XCTAssertEqual(pipe.dirtyState.mode, .tiles, "静默保持后应进入 tiles")
        XCTAssertTrue(waitFor(stub, .tileFrame, count: 1), "tiles 态应产出贴片包")

        // 2) 客户端贴片队列溢出：用生产裁剪函数确认 33 批超过 32 批上限，再走
        //    Renderer.onTileOverflow 的生产目标 VideoDecoder.noteRawTileOverflow。
        let batchBytes = 64 * 64 * TileFrameLayout.bytesPerPixel
        let dropped = Renderer.trimRawTileQueue(
            payloadBytes: Array(repeating: batchBytes, count: 33),
            maxFrames: Renderer.maxPendingTileFrames,
            maxBytes: Renderer.maxPendingTileBytes)
        XCTAssertEqual(dropped, 1, "33 批超过 32 批上限 → 丢最旧 1 批（生产裁剪）")

        let decoder = VideoDecoder()
        try decoder.configure(StreamFormat(width: 256, height: 128,
                                           codec: .hybridProRes, parameterSets: []))
        var requests = 0
        decoder.onRequestKeyframe = {
            requests += 1
            // 与线上一致：onRequestKeyframe 发出的是单个 RemoteAction 字节，
            // 服务端读循环收到 `.command` 后就是这一次 handleCommand。
            server.handleCommand(Data([RemoteAction.requestKeyframe.rawValue]))
        }
        decoder.noteRawTileOverflow(now: 1_000_000_000)
        XCTAssertEqual(requests, 1, "溢出应发一次 requestKeyframe")
        XCTAssertTrue(forceKeyframeArmed(server), "服务端应 armed forceKeyframe")
        XCTAssertEqual(pipe.dirtyState.mode, .video, "服务端应退出 tiles")

        // 300 ms 限流窗口内再次溢出不得重复请求（生产 KeyframeRequestPolicy）。
        decoder.noteRawTileOverflow(now: 1_100_000_000)
        XCTAssertEqual(requests, 1, "限流窗口内不得重复 requestKeyframe")

        // 3) 下一帧在 video 态编码：消费 forceKeyframe，整帧包必须带 key 标志。
        let framesBefore = stub.count(.frame)
        let f3 = try XCTUnwrap(makeFrame(width: 256, height: 128, fill: 1))
        server.handleHybridFrame(try makeSampleBuffer(f3, pts: CMTime(value: 3, timescale: 600),
                                                      dirty: lowDirty),
                                 pb: f3, pts: CMTime(value: 3, timescale: 600))
        XCTAssertTrue(waitFor(stub, .frame, count: framesBefore + 1),
                      "退出 tiles 后应发出整帧锚定")
        XCTAssertFalse(forceKeyframeArmed(server), "整帧编码必须消费 forceKeyframe")
        XCTAssertEqual((stub.lastHeader(.frame)?.flags ?? 0) & 1, 1, "锚定整帧必须是 keyframe")
        XCTAssertEqual(pipe.dirtyState.mode, .video)

        // 4) 静默保持后重入 tiles：低脏区下一帧应重新产出贴片包。
        let tilesBefore = stub.count(.tileFrame)
        Thread.sleep(forTimeInterval: 0.15)
        let f4 = try XCTUnwrap(makeFrame(width: 256, height: 128, fill: 1))
        server.handleHybridFrame(try makeSampleBuffer(f4, pts: CMTime(value: 4, timescale: 600),
                                                      dirty: lowDirty),
                                 pb: f4, pts: CMTime(value: 4, timescale: 600))
        XCTAssertEqual(pipe.dirtyState.mode, .tiles, "静默保持后应重新进入 tiles")
        XCTAssertTrue(waitFor(stub, .tileFrame, count: tilesBefore + 1),
                      "重入 tiles 后应恢复 tileFrame 输出")
    }
}
