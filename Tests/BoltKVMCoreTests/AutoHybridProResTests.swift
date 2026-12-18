import XCTest
import Metal
import CoreVideo
import CoreMedia
import VideoToolbox
@testable import BoltKVMCore

/// auto-hybrid-prores（审计原型，opt-in）测试：codec 语义、调度策略纯函数、
/// 统一帧账本、脏块→矩形几何，以及真实 Metal + 收集型传输替身驱动的
/// 锚定 / LZ4 脏块 / noChange / overflow 回退 / requestKeyframe 重锚定状态机。
/// 不构造 MTKView/NSWindow（2026-12-07 虚拟屏红线）。
final class AutoHybridProResTests: XCTestCase {

    // MARK: - codec 语义

    func testCodecNameAndSemantics() {
        XCTAssertEqual(CLI.parseCodecName("auto-hybrid-prores"), .autoHybridProRes)
        let c = VideoCodec.autoHybridProRes
        XCTAssertEqual(c.rawValue, 6, "append-only 线格式版本")
        XCTAssertTrue(c.usesTiles)
        XCTAssertTrue(c.usesGpuDiffTiles)
        XCTAssertFalse(c.usesGpuRawTiles)
        XCTAssertTrue(c.videoSubCodecIsProRes, "回退子编码是 ProRes 422")
        XCTAssertFalse(c.videoSubCodecIsHEVC)
    }

    // MARK: - 调度策略纯函数

    func testPolicyEnvironmentParsing() {
        typealias P = Server.AutoHybridPolicy
        XCTAssertEqual(P.maxDirtyPct(fromEnvironment: [:]), P.defaultMaxDirtyPct)
        XCTAssertEqual(P.maxDirtyPct(fromEnvironment: [P.maxPctEnvKey: "5"]), 5)
        XCTAssertEqual(P.maxDirtyPct(fromEnvironment: [P.maxPctEnvKey: "0"]), 1)
        XCTAssertEqual(P.maxDirtyPct(fromEnvironment: [P.maxPctEnvKey: "999"]), 100)
        XCTAssertEqual(P.maxDirtyPct(fromEnvironment: [P.maxPctEnvKey: "junk"]), P.defaultMaxDirtyPct)
        XCTAssertEqual(P.maxCompressedBytes(fromEnvironment: [P.maxBytesEnvKey: "4096"]), 4096)
        XCTAssertEqual(P.maxCompressedBytes(fromEnvironment: [P.maxBytesEnvKey: "-1"]), 1)
        XCTAssertEqual(P.maxCompressedBytes(fromEnvironment: [:]), P.defaultMaxCompressedBytes)
        XCTAssertEqual(P.maxLZ4Micros(fromEnvironment: [P.maxLZ4MsEnvKey: "8"]), 8_000)
        XCTAssertEqual(P.maxLZ4Micros(fromEnvironment: [P.maxLZ4MsEnvKey: "-2"]), 0)
        XCTAssertEqual(P.maxLZ4Micros(fromEnvironment: [:]), P.defaultMaxLZ4Micros)
    }

    func testPolicyDecisionMatrix() {
        typealias P = Server.AutoHybridPolicy
        /// 预算：软占比预算 1 块、字节 1024、LZ4 8000us；streak 可注入。
        func decide(_ tiles: Int, _ bytes: Int, _ us: Int, _ queued: Int, _ cap: Int,
                    streak: Int = 0, maxTiles: Int = 1) -> P.Decision {
            P.decide(dirtyTiles: tiles, maxDirtyTiles: maxTiles,
                     compressedBytes: bytes, lz4EncodeMicros: us,
                     queuedBytes: queued, sendByteCap: cap,
                     maxCompressedBytes: 1024, maxLZ4Micros: 8_000,
                     softOvershootStreak: streak)
        }
        XCTAssertEqual(decide(0, 100, 10, 0, 1000), .proResFallback(reason: "empty"))
        XCTAssertEqual(decide(1, 0, 10, 0, 1000), .proResFallback(reason: "encode-failed"))
        // 硬条件：字节预算放不下 / 队列压力——单帧即回退（P2-3c 保持不变）。
        XCTAssertEqual(decide(1, 1025, 10, 0, 1000), .proResFallback(reason: "byte-budget"))
        XCTAssertEqual(decide(1, 100, 10, 950, 1000), .proResFallback(reason: "queue-pressure"))
        // 软条件：仅 LZ4 耗时超预算——单帧放行，连续第 2 帧才回退。
        XCTAssertEqual(decide(1, 100, 8001, 0, 1000), .tiles(newSoftStreak: 1))
        XCTAssertEqual(decide(1, 100, 8001, 0, 1000, streak: 1),
                       .proResFallback(reason: "encode-time"))
        // 软条件：仅脏区占比超预算——同款滞回。
        XCTAssertEqual(decide(2, 100, 10, 0, 1000), .tiles(newSoftStreak: 1))
        XCTAssertEqual(decide(2, 100, 10, 0, 1000, streak: 1), .proResFallback(reason: "pct"))
        // 双软超同帧仍按软条件处理（字节/队列硬条件都不涉及），reason 取 pct。
        XCTAssertEqual(decide(2, 100, 8001, 0, 1000, streak: 1), .proResFallback(reason: "pct"))
        // 无软超帧把 streak 清零交回。
        XCTAssertEqual(decide(1, 100, 10, 0, 1000), .tiles(newSoftStreak: 0))
        XCTAssertEqual(decide(1, 100, 10, 0, 1000, streak: 1), .tiles(newSoftStreak: 0))
        XCTAssertEqual(decide(1, 1024, 8_000, 0, 1024, maxTiles: 1024),
                       .tiles(newSoftStreak: 0), "恰好等于预算应走脏块")
    }

    // MARK: - P2-3 回退震荡治理

    func testFallbackStatsLineBuckets() {
        typealias P = Server.AutoHybridPolicy
        XCTAssertEqual(P.fallbackStatsLine(counts: [:]), "autoFallback=pct:0,bytes:0,lz4:0,queue:0")
        XCTAssertEqual(
            P.fallbackStatsLine(counts: ["overflow": 2, "byte-budget": 3,
                                         "encode-time": 5, "queue-pressure": 1]),
            "autoFallback=pct:2,bytes:3,lz4:5,queue:1")
        XCTAssertEqual(P.fallbackStatsLine(counts: ["ring-busy": 4, "empty": 1]),
                       "autoFallback=pct:0,bytes:0,lz4:0,queue:0,ring:4,empty:1")
    }

    /// P2-3a/b：同 reason 2s 限频、reason 变化立即打、计数与 suppressed 累加、
    /// 回退发生即清零软超 streak。
    func testFallbackLogRateLimitAndCounts() {
        let server = Server(width: 256, height: 128, codec: .autoHybridProRes,
                            connection: CollectTransport(), dumpPath: nil)
        server.noteAutoHybridFallback(key: "pct", detail: "first")  // 首次：打日志
        server.noteAutoHybridFallback(key: "pct", detail: "second") // 同 reason <2s：压制
        server.noteAutoHybridFallback(key: "lz4", detail: "switch") // reason 变化：打日志
        server.lock.lock()
        XCTAssertEqual(server.autoHybridFallbackCounts, ["pct": 2, "lz4": 1])
        XCTAssertEqual(server.autoHybridSuppressedFallbackLogs, 1)
        XCTAssertEqual(server.autoHybridLastFallbackReason, "lz4")
        server.autoHybridSoftOvershootStreak = 1
        server.lock.unlock()
        // 距上次该 reason 日志 ≥2s：再打，不压制。
        server.lock.lock()
        server.autoHybridLastFallbackLogTimes["lz4"] =
            DispatchTime.now().uptimeNanoseconds - 2_100_000_000
        server.lock.unlock()
        server.noteAutoHybridFallback(key: "lz4", detail: "after 2s")
        server.lock.lock()
        XCTAssertEqual(server.autoHybridFallbackCounts["lz4"], 2)
        XCTAssertEqual(server.autoHybridSuppressedFallbackLogs, 1, "≥2s 不压制")
        XCTAssertEqual(server.autoHybridSoftOvershootStreak, 0, "回退发生即清零 streak")
        server.lock.unlock()
    }

    // MARK: - 统一帧账本

    func testFrameLedgerAdvancesBaselineOnlyOnAdmission() {
        var ledger = FrameLedger(capacity: 3)
        let f1 = ledger.beginFrame(), f2 = ledger.beginFrame()
        XCTAssertEqual(f1, 1)
        XCTAssertEqual(f2, 2)
        _ = ledger.complete(frameID: f1, kind: .proresFrame, capturePTSMicros: 100,
                            admission: .admitted, advanceBaseline: true)
        XCTAssertEqual(ledger.baselineID, 1)
        _ = ledger.complete(frameID: f2, kind: .lz4Tiles, capturePTSMicros: 200,
                            admission: .dropped, advanceBaseline: false)
        XCTAssertEqual(ledger.baselineID, 1, "丢弃帧不得推进基线")
        XCTAssertEqual(ledger.admittedCount, 1)
        XCTAssertEqual(ledger.droppedCount, 1)
        XCTAssertEqual(ledger.byKind[.proresFrame], 1)
        let f3 = ledger.beginFrame()
        _ = ledger.complete(frameID: f3, kind: .noChange, capturePTSMicros: 300,
                            admission: .noChange, advanceBaseline: false)
        XCTAssertEqual(ledger.noChangeCount, 1)
        XCTAssertEqual(ledger.records.count, 3)
        let f4 = ledger.beginFrame()
        let rec = ledger.complete(frameID: f4, kind: .gpuRawTiles, capturePTSMicros: 400,
                                  admission: .admitted, advanceBaseline: true)
        XCTAssertEqual(ledger.records.count, 3, "环形账本容量上限")
        XCTAssertEqual(ledger.records.first?.frameID, 2, "最旧记录被裁掉")
        XCTAssertEqual(ledger.baselineID, 2)
        XCTAssertEqual(rec.baselineID, 2)
        XCTAssertEqual(rec.capturePTSMicros, 400)
    }

    // MARK: - 脏块 → 矩形几何

    func testTileGeometryMergesAdjacentAndClips() {
        typealias G = Server.AutoHybridTileGeometry
        XCTAssertTrue(G.rects(for: [], width: 128, height: 128).isEmpty)
        XCTAssertEqual(
            G.rects(for: [RawTileCoord(tx: 0, ty: 0), RawTileCoord(tx: 1, ty: 0)],
                    width: 128, height: 128),
            [DirtyRect(x: 0, y: 0, width: 128, height: 64)], "相邻块合并成一个矩形")
        XCTAssertTrue(G.rects(for: [RawTileCoord(tx: 2, ty: 0)],
                              width: 128, height: 128).isEmpty, "越界块裁掉")
        let diagonal = G.rects(for: [RawTileCoord(tx: 0, ty: 0), RawTileCoord(tx: 1, ty: 1)],
                               width: 128, height: 128)
        XCTAssertEqual(diagonal.count, 2, "对角相接不合并")
    }

    // MARK: - 像素素材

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

    private func copyFrame(_ src: CVPixelBuffer) -> CVPixelBuffer? {
        let w = CVPixelBufferGetWidth(src), h = CVPixelBufferGetHeight(src)
        guard let dst = makeFrame(width: w, height: h, fill: 0) else { return nil }
        guard CVPixelBufferLockBaseAddress(src, .readOnly) == kCVReturnSuccess,
              CVPixelBufferLockBaseAddress(dst, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(dst, []); CVPixelBufferUnlockBaseAddress(src, .readOnly) }
        let sb = CVPixelBufferGetBytesPerRow(src), db = CVPixelBufferGetBytesPerRow(dst)
        guard let s = CVPixelBufferGetBaseAddress(src), let d = CVPixelBufferGetBaseAddress(dst) else { return nil }
        for row in 0..<h { memcpy(d + row * db, s + row * sb, min(sb, db)) }
        return dst
    }

    private func paintTile(_ pb: CVPixelBuffer, tx: Int, ty: Int, value: UInt8) {
        let rowBytes = CVPixelBufferGetBytesPerRow(pb)
        precondition(CVPixelBufferLockBaseAddress(pb, []) == kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let base = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) else { return }
        for row in 0..<64 {
            let y = ty * 64 + row
            guard y < CVPixelBufferGetHeight(pb) else { break }
            memset(base + y * rowBytes + tx * 64 * 4, Int32(value), 64 * 4)
        }
    }

    // MARK: - 传输替身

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
            throw NSError(domain: "AutoHybridProResTests", code: Int(st))
        }
        server.session = session
        return session
    }

    private func waitUntilEncoded(_ server: Server, atLeast count: Int,
                                  timeout: TimeInterval = 10) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            server.lock.lock(); let e = server.encoded; server.lock.unlock()
            if e >= count { return true }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return false
    }

    private func waitFor(_ stub: CollectTransport, _ type: PacketType, count: Int,
                         timeout: TimeInterval = 3) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if stub.count(type) >= count { return true }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return stub.count(type) >= count
    }

    private func makeServer(_ stub: CollectTransport) throws -> (Server, VTCompressionSession) {
        let server = Server(width: 256, height: 128, codec: .autoHybridProRes,
                            connection: stub, dumpPath: nil)
        return (server, try installProResEncoder(on: server))
    }

    // MARK: - 状态机集成

    /// 首帧 ProRes 锚定 → GPU 脏块走 LZ4 tileFrame → 同内容帧 noChange 零字节。
    func testAnchorsThenLZ4TilesThenNoChange() throws {
        guard MTLCreateSystemDefaultDevice() != nil else {
            return XCTFail("需要真实 Metal 设备")
        }
        let stub = CollectTransport()
        let (server, session) = try makeServer(stub)
        defer { VTCompressionSessionInvalidate(session) }
        guard let f1 = makeFrame(width: 256, height: 128, fill: 0) else { return XCTFail("f1") }

        server.handleAutoHybridProResFrame(pb: f1, pts: CMTime(value: 1, timescale: 600))
        XCTAssertTrue(waitUntilEncoded(server, atLeast: 1))
        XCTAssertTrue(waitFor(stub, .frame, count: 1))
        XCTAssertEqual(server.autoHybridProResFrames, 1)
        XCTAssertEqual(server.autoHybridHasBaseline, true)
        XCTAssertEqual(server.frameLedger.baselineID, 1)

        guard let f2 = copyFrame(f1) else { return XCTFail("f2") }
        paintTile(f2, tx: 0, ty: 0, value: 1)
        server.handleAutoHybridProResFrame(pb: f2, pts: CMTime(value: 2, timescale: 600))
        XCTAssertTrue(waitFor(stub, .tileFrame, count: 1), "脏区帧必须发出 LZ4 tileFrame")
        XCTAssertEqual(server.frameLedger.records.last?.kind, .lz4Tiles)
        XCTAssertEqual(server.frameLedger.baselineID, 2)

        guard let f3 = copyFrame(f2) else { return XCTFail("f3") }
        server.handleAutoHybridProResFrame(pb: f3, pts: CMTime(value: 3, timescale: 600))
        Thread.sleep(forTimeInterval: 0.1)
        XCTAssertEqual(server.autoHybridNoChangeFrames, 1, "同内容帧走 noChange")
        XCTAssertEqual(stub.count(.tileFrame), 1, "noChange 不发任何包")
        XCTAssertEqual(server.frameLedger.baselineID, 2)
    }

    /// 客户端 requestKeyframe 触发整帧重锚定：下一帧必须走 ProRes（而非继续贴块）。
    func testClientKeyframeReanchors() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { return XCTFail("需要真实 Metal 设备") }
        let stub = CollectTransport()
        let (server, session) = try makeServer(stub)
        defer { VTCompressionSessionInvalidate(session) }
        guard let f1 = makeFrame(width: 256, height: 128, fill: 0),
              let f2 = copyFrame(f1) else { return XCTFail("f1/f2") }
        server.handleAutoHybridProResFrame(pb: f1, pts: CMTime(value: 1, timescale: 600))
        XCTAssertTrue(waitUntilEncoded(server, atLeast: 1))
        paintTile(f2, tx: 0, ty: 0, value: 1)
        server.handleAutoHybridProResFrame(pb: f2, pts: CMTime(value: 2, timescale: 600))
        XCTAssertTrue(waitFor(stub, .tileFrame, count: 1))

        server.handleCommand(Data([RemoteAction.requestKeyframe.rawValue]))
        server.lock.lock(); let cleared = !server.autoHybridHasBaseline; server.lock.unlock()
        XCTAssertTrue(cleared, "requestKeyframe 必须清 GPU 基线")

        guard let f3 = copyFrame(f2) else { return XCTFail("f3") }
        server.handleAutoHybridProResFrame(pb: f3, pts: CMTime(value: 3, timescale: 600))
        XCTAssertTrue(waitFor(stub, .frame, count: 2), "下一帧必须 ProRes 整帧重锚定")
        XCTAssertEqual(stub.count(.tileFrame), 1, "重锚定帧不发脏块")
        XCTAssertEqual(server.autoHybridProResFrames, 2)
        XCTAssertEqual(server.frameLedger.baselineID, 3)
        XCTAssertEqual(server.frameLedger.records.last?.kind, .proresFrame)
    }

    /// P2-1：回退 ProRes 时不能提前消费 feedTimes，否则 onEncoded 拿不到
    /// 该帧的 encLat 采样（延迟指标会静默少一帧）。
    func testFallbackKeepsLatencySampleForProRes() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { return XCTFail("需要真实 Metal 设备") }
        let stub = CollectTransport()
        let (server, session) = try makeServer(stub)
        defer { VTCompressionSessionInvalidate(session) }
        guard let f1 = makeFrame(width: 256, height: 128, fill: 0),
              let f2 = copyFrame(f1) else { return XCTFail("f1/f2") }
        server.handleAutoHybridProResFrame(pb: f1, pts: CMTime(value: 1, timescale: 600))
        XCTAssertTrue(waitUntilEncoded(server, atLeast: 1))

        server.lock.lock()
        let before = server.latencyCount
        server.feedTimes[2] = Server.FeedStamp(host: DispatchTime.now().uptimeNanoseconds, wall: 123)
        server.lock.unlock()

        for tx in 0..<4 { paintTile(f2, tx: tx, ty: 0, value: 1) }
        paintTile(f2, tx: 0, ty: 1, value: 1)
        paintTile(f2, tx: 1, ty: 1, value: 1)
        server.handleAutoHybridProResFrame(pb: f2, pts: CMTime(value: 2, timescale: 600))
        XCTAssertTrue(waitFor(stub, .frame, count: 2))

        server.lock.lock()
        let after = server.latencyCount
        let stale = server.feedTimes[2] != nil
        server.lock.unlock()
        XCTAssertEqual(after, before + 1, "回退帧的 feedTimes 必须由 onEncoded 消费")
        XCTAssertFalse(stale, "feedTimes 条目必须被取走，不能泄漏")
    }

    /// P2-2：一帧脏块被队列上限全部拒绝时，客户端一帧都没收到，
    /// displayUpdates 不得增加（否则 FPS 虚高）。
    func testSendTileChunksDoesNotInflateFPSWhenAllDropped() throws {
        let server = Server(width: 256, height: 128, codec: .hybridProRes,
                            connection: CollectTransport(), dumpPath: nil)
        server.lock.lock()
        server.queuedBytes = server.sendByteCap
        server.lock.unlock()
        let pipe = try XCTUnwrap(server.hybridPipeline)
        server.sendTileChunks([(Data(repeating: 0xA5, count: 100), 100)], ptsMicros: 1, pipe: pipe)
        server.lock.lock()
        let updates = server.displayUpdates
        let dropped = server.tilesDropped
        server.lock.unlock()
        XCTAssertEqual(updates, 0, "全丢帧不得计入画面更新")
        XCTAssertEqual(dropped, 1)
    }

    /// 脏区超预算（differ overflow）→ ProRes 整帧回退且基线 seed 到本帧。
    func testOverflowFallsBackToProRes() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { return XCTFail("需要真实 Metal 设备") }
        let stub = CollectTransport()
        let (server, session) = try makeServer(stub)
        defer { VTCompressionSessionInvalidate(session) }
        guard let f1 = makeFrame(width: 256, height: 128, fill: 0),
              let f2 = copyFrame(f1) else { return XCTFail("f1/f2") }
        server.handleAutoHybridProResFrame(pb: f1, pts: CMTime(value: 1, timescale: 600))
        XCTAssertTrue(waitUntilEncoded(server, atLeast: 1))

        // 256×128 = 4×2 = 8 块，涂 6 块（75%）远超 20% 预算 → overflow。
        for tx in 0..<4 { paintTile(f2, tx: tx, ty: 0, value: 1) }
        paintTile(f2, tx: 0, ty: 1, value: 1)
        paintTile(f2, tx: 1, ty: 1, value: 1)
        server.handleAutoHybridProResFrame(pb: f2, pts: CMTime(value: 2, timescale: 600))
        XCTAssertTrue(waitFor(stub, .frame, count: 2), "overflow 必须回退 ProRes 整帧")
        XCTAssertEqual(stub.count(.tileFrame), 0, "overflow 帧不发脏块")
        XCTAssertEqual(server.autoHybridProResFrames, 2)
        XCTAssertEqual(server.frameLedger.baselineID, 2)
        XCTAssertEqual(server.frameLedger.records.last?.kind, .proresFrame)
    }

    // MARK: - P1-2 在途 ProRes 排空守卫 + P2-3c 软超滞回（真实 Metal+VT）

    /// 占住唯一 inFlight 许可模拟前一帧 ProRes 的 onEncoded 迟迟不归：
    /// tiles 帧排空超时后必须丢弃脏块、不动基线、不泄漏 feedTimes；
    /// 许可恢复后下一帧 diff 重发同一批脏块并正常推进基线。
    func testInFlightDrainTimeoutDropsTilesAndHoldsBaseline() throws {
        guard MTLCreateSystemDefaultDevice() != nil else {
            return XCTFail("需要真实 Metal 设备")
        }
        let stub = CollectTransport()
        let (server, session) = try makeServer(stub)
        defer { VTCompressionSessionInvalidate(session) }
        guard let f1 = makeFrame(width: 256, height: 128, fill: 0),
              let f2 = copyFrame(f1) else { return XCTFail("f1/f2") }
        server.handleAutoHybridProResFrame(pb: f1, pts: CMTime(value: 1, timescale: 600))
        XCTAssertTrue(waitUntilEncoded(server, atLeast: 1))
        XCTAssertTrue(waitFor(stub, .frame, count: 1))
        XCTAssertEqual(server.frameLedger.baselineID, 1)

        XCTAssertTrue(server.inFlight.wait(timeout: .now() + 1.0) == .success,
                      "锚定帧完成后 inFlight 许可应空闲")
        server.lock.lock()
        server.feedTimes[2] = Server.FeedStamp(host: DispatchTime.now().uptimeNanoseconds, wall: 42)
        let latBefore = server.latencyCount
        server.lock.unlock()

        paintTile(f2, tx: 0, ty: 0, value: 1)
        server.handleAutoHybridProResFrame(pb: f2, pts: CMTime(value: 2, timescale: 600))
        XCTAssertEqual(stub.count(.tileFrame), 0, "排空超时帧不得发出脏块")
        XCTAssertEqual(stub.count(.frame), 1, "排空超时帧也不得回退整帧")
        server.lock.lock()
        let dropped = server.tilesDropped
        let hasBaseline = server.autoHybridHasBaseline
        let staleFeed = server.feedTimes[2] != nil
        let latAfter = server.latencyCount
        server.lock.unlock()
        XCTAssertEqual(dropped, 1, "超时帧计入丢弃计数（stats 行 tiles=... dropped 位）")
        XCTAssertTrue(hasBaseline, "基线保持，下一帧 diff 重发")
        XCTAssertFalse(staleFeed, "feedTimes 条目须取走防泄漏")
        XCTAssertEqual(latAfter, latBefore, "超时帧不记延迟采样")
        XCTAssertEqual(server.frameLedger.baselineID, 1, "丢弃帧不得推进基线")
        XCTAssertEqual(server.frameLedger.records.last?.admission, .dropped)

        server.inFlight.signal()
        guard let f3 = copyFrame(f2) else { return XCTFail("f3") }
        server.handleAutoHybridProResFrame(pb: f3, pts: CMTime(value: 3, timescale: 600))
        XCTAssertTrue(waitFor(stub, .tileFrame, count: 1), "许可恢复后脏块正常入队")
        XCTAssertEqual(stub.count(.frame), 1, "不得额外插整帧")
        server.lock.lock()
        let hasBaseline2 = server.autoHybridHasBaseline
        server.lock.unlock()
        XCTAssertTrue(hasBaseline2)
        XCTAssertEqual(server.frameLedger.baselineID, 2, "tiles 入队后基线推进")
        XCTAssertEqual(server.frameLedger.records.last?.kind, .lz4Tiles)
        XCTAssertEqual(server.frameLedger.records.last?.admission, .admitted)
    }

    /// P2-3c：单帧软超（2 脏块 > 1 块软预算，≤ 2× differ 硬顶）仍走 tiles
    /// 且 streak 记 1；连续第 2 帧仍超预算才回退 ProRes，回退后 streak 清零。
    func testSoftOvershootSingleFrameStaysTilesThenSecondFallsBack() throws {
        guard MTLCreateSystemDefaultDevice() != nil else {
            return XCTFail("需要真实 Metal 设备")
        }
        let stub = CollectTransport()
        let (server, session) = try makeServer(stub)
        defer { VTCompressionSessionInvalidate(session) }
        guard let f1 = makeFrame(width: 256, height: 128, fill: 0),
              let f2 = copyFrame(f1) else { return XCTFail("f1/f2") }
        server.handleAutoHybridProResFrame(pb: f1, pts: CMTime(value: 1, timescale: 600))
        XCTAssertTrue(waitUntilEncoded(server, atLeast: 1))

        // 256×128 = 8 块；软预算 = max(1, 8×20%) = 1 块，differ 硬顶 = 2× = 3 块。
        paintTile(f2, tx: 0, ty: 0, value: 1)
        paintTile(f2, tx: 1, ty: 0, value: 1)
        server.handleAutoHybridProResFrame(pb: f2, pts: CMTime(value: 2, timescale: 600))
        XCTAssertTrue(waitFor(stub, .tileFrame, count: 1), "单帧软超仍走 tiles")
        XCTAssertEqual(stub.count(.frame), 1, "单帧软超不得回退整帧")
        server.lock.lock()
        let streak1 = server.autoHybridSoftOvershootStreak
        server.lock.unlock()
        XCTAssertEqual(streak1, 1, "软超帧放行时 streak +1")
        XCTAssertEqual(server.frameLedger.baselineID, 2)

        guard let f3 = copyFrame(f2) else { return XCTFail("f3") }
        paintTile(f3, tx: 0, ty: 1, value: 1)
        paintTile(f3, tx: 1, ty: 1, value: 1)
        server.handleAutoHybridProResFrame(pb: f3, pts: CMTime(value: 3, timescale: 600))
        XCTAssertTrue(waitFor(stub, .frame, count: 2), "连续第 2 帧软超必须回退 ProRes")
        XCTAssertEqual(stub.count(.tileFrame), 1, "回退帧不再贴块")
        server.lock.lock()
        let streak2 = server.autoHybridSoftOvershootStreak
        server.lock.unlock()
        XCTAssertEqual(streak2, 0, "回退后 streak 清零")
        XCTAssertEqual(server.autoHybridProResFrames, 2)
        XCTAssertEqual(server.frameLedger.baselineID, 3)
        XCTAssertEqual(server.frameLedger.records.last?.kind, .proresFrame)
    }

    /// P2-3c：队列压力是硬条件，单帧即回退（整帧随后被 onEncoded 拥塞丢弃，
    /// 基线不动——投递门禁与滞回解耦）。
    func testQueuePressureFallsBackImmediately() throws {
        guard MTLCreateSystemDefaultDevice() != nil else {
            return XCTFail("需要真实 Metal 设备")
        }
        let stub = CollectTransport()
        let (server, session) = try makeServer(stub)
        defer { VTCompressionSessionInvalidate(session) }
        guard let f1 = makeFrame(width: 256, height: 128, fill: 0),
              let f2 = copyFrame(f1) else { return XCTFail("f1/f2") }
        server.handleAutoHybridProResFrame(pb: f1, pts: CMTime(value: 1, timescale: 600))
        XCTAssertTrue(waitUntilEncoded(server, atLeast: 1))

        paintTile(f2, tx: 0, ty: 0, value: 1)
        server.lock.lock(); server.queuedBytes = server.sendByteCap; server.lock.unlock()
        server.handleAutoHybridProResFrame(pb: f2, pts: CMTime(value: 2, timescale: 600))
        XCTAssertEqual(stub.count(.tileFrame), 0, "队列压力帧不得发脏块")
        XCTAssertEqual(stub.count(.frame), 1, "回退整帧被拥塞丢弃，不再有新整帧")
        XCTAssertEqual(server.frameLedger.records.last?.kind, .proresFrame)
        XCTAssertEqual(server.frameLedger.records.last?.admission, .dropped)
        XCTAssertEqual(server.frameLedger.baselineID, 1, "整帧未投递，基线不动")
        server.lock.lock()
        let streak = server.autoHybridSoftOvershootStreak
        server.lock.unlock()
        XCTAssertEqual(streak, 0, "回退发生即清零 streak")
    }
}
