import XCTest
@testable import BoltKVMCore

/// The pipeline extraction moved codec-specific state and lifecycle hooks out
/// of `Server` into one strategy object per codec family. These tests pin the
/// contract between `Server` and every strategy so a future codec cannot be
/// wired with the wrong buffer budget, colour mode, or re-anchor behaviour.
final class VideoEncodingPipelineContractTests: XCTestCase {
    private final class NoopTransport: SessionTransport, @unchecked Sendable {
        var tcpConnection: TCPConnection? { nil }
        func send(_ data: Data) throws {}
        func send(header pkt: PacketHeader, payload: Data) throws {}
        func recvFrame() throws -> (PacketHeader, Data) { throw POSIXError(.ENODEV) }
        func waitReadable(seconds: Int) -> Bool { false }
        func setRecvTimeout(_ seconds: Int) {}
        func setSessionCiphers(send: SessionCipher?, recv: SessionCipher?) {}
        var hasSessionCipher: Bool { false }
        func close() {}
    }

    /// Every `VideoCodec` raw value, listed explicitly so adding a case forces
    /// a deliberate decision in this contract test (the enum is append-only).
    private let allCodecs: [VideoCodec] = [
        .hevc, .prores422, .hybrid444, .hybridProRes, .gpuRawTile, .autoHybridProRes,
    ]

    private func makeServer(_ codec: VideoCodec, colorMode: ColorMode = .standard) -> Server {
        Server(width: 64, height: 64, codec: codec, connection: NoopTransport(),
               dumpPath: nil, colorMode: colorMode, lockScreenHandler: {})
    }

    func testEveryCodecGetsItsMatchingPipelineAndBudgets() {
        let expectedBudget: [VideoCodec: Int] = [
            .hevc: 4, .prores422: 2,
            .hybrid444: 1, .hybridProRes: 1, .gpuRawTile: 1, .autoHybridProRes: 1,
        ]
        let expectedByteCap: [VideoCodec: Int] = [
            .hevc: 8 << 20, .prores422: 8 << 20,
            .hybrid444: 8 << 20, .hybridProRes: 8 << 20,
            .gpuRawTile: 16 << 20, .autoHybridProRes: 8 << 20,
        ]
        for codec in allCodecs {
            let server = makeServer(codec)
            let pipeline = server.videoPipeline
            switch codec {
            case .hevc, .prores422:
                XCTAssertTrue(pipeline is PureVideoPipeline, "\(codec) → pure video")
            case .hybrid444, .hybridProRes:
                XCTAssertTrue(pipeline is SCDirtyRectHybridPipeline, "\(codec) → dirty-rect hybrid")
            case .gpuRawTile:
                XCTAssertTrue(pipeline is GpuRawPipeline, "\(codec) → gpu-raw")
            case .autoHybridProRes:
                XCTAssertTrue(pipeline is AutoHybridProResPipeline, "\(codec) → auto-hybrid-prores")
            }
            XCTAssertEqual(pipeline.requiresBGRA8StandardColor,
                           codec.usesTiles || codec.usesGpuRawTiles,
                           "\(codec) BGRA pin must follow the tile/raw paths")
            XCTAssertEqual(pipeline.inFlightBudget, expectedBudget[codec], "\(codec) encoder budget")
            XCTAssertEqual(server.sendByteCap, expectedByteCap[codec], "\(codec) send byte cap")
            XCTAssertEqual(server.sendByteCap, pipeline.sendByteCap)

            // Drain the semaphore to observe the configured permit count, then
            // put every permit back so the server is left untouched.
            var drained = 0
            while server.inFlight.wait(timeout: .now()) == .success { drained += 1 }
            for _ in 0..<drained { server.inFlight.signal() }
            XCTAssertEqual(drained, pipeline.inFlightBudget, "\(codec) inFlight permits")
        }
    }

    func testBGRAPipelinesForceStandardColourMode() {
        for codec in allCodecs {
            let server = makeServer(codec, colorMode: .wide)
            let expected: ColorMode = (codec.usesTiles || codec.usesGpuRawTiles) ? .standard : .wide
            XCTAssertEqual(server.colorMode, expected, "\(codec) colour mode")
        }
    }

    func testRequestKeyframeDelegatesToTheActivePipeline() throws {
        for codec in allCodecs {
            let server = makeServer(codec)
            let pipeline = server.videoPipeline

            switch pipeline {
            case let pipe as GpuRawPipeline:
                pipe.hasBaseline = true
            case let pipe as AutoHybridProResPipeline:
                pipe.hasBaseline = true
            case let pipe as SCDirtyRectHybridPipeline:
                // Drive the state machine into .tiles without capture: a low
                // dirty fraction sustained for long enough enters tiles mode.
                _ = pipe.dirtyState.observe(dirtyFraction: 0.01, nowNanos: 1_000_000_000)
                _ = pipe.dirtyState.observe(dirtyFraction: 0.01, nowNanos: 1_000_000_000_000)
                XCTAssertEqual(pipe.dirtyState.mode, .tiles, "\(codec) precondition: tiles mode")
            default:
                break
            }

            server.handleCommand(Data([RemoteAction.requestKeyframe.rawValue]))

            switch pipeline {
            case let pipe as GpuRawPipeline:
                XCTAssertFalse(pipe.hasBaseline, "\(codec) must drop the GPU baseline")
            case let pipe as AutoHybridProResPipeline:
                XCTAssertFalse(pipe.hasBaseline, "\(codec) must drop the GPU baseline")
            case let pipe as SCDirtyRectHybridPipeline:
                XCTAssertEqual(pipe.dirtyState.mode, .video, "\(codec) must leave tiles mode")
            default:
                break
            }

            XCTAssertTrue(server.takeKeyframeRequest(), "\(codec) must arm forceKeyframe")
            XCTAssertFalse(server.takeKeyframeRequest(), "\(codec) consumes the request once")
        }
    }
}
