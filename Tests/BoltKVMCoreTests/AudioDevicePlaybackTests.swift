import XCTest
import Foundation
@testable import BoltKVMCore

/// Hardware-gated check for the fixed-output `AudioPlayer` used by microphone
/// return. Run with `BOLTKVM_AUDIO_DEVICE_TEST=1` on a Mac that has
/// "BlackHole 2ch"; the companion `ffmpeg -f avfoundation -i ":BlackHole 2ch"`
/// recording verifies the tone reaches BlackHole's input side.
final class AudioDevicePlaybackTests: XCTestCase {
    func testFixedBlackHoleOutputAcceptsTone() throws {
        guard ProcessInfo.processInfo.environment["BOLTKVM_AUDIO_DEVICE_TEST"] == "1" else {
            throw XCTSkip("set BOLTKVM_AUDIO_DEVICE_TEST=1 to exercise real BlackHole playback")
        }
        let player = AudioPlayer(play: true, recordPath: nil, wireFormat: .int16,
                                 outputDevice: "BlackHole 2ch")
        guard player.isPlaybackActive else {
            throw XCTSkip("BlackHole 2ch is not available as an output device")
        }
        let frames = 960
        let amplitude = 0.2 * 32767.0
        var phase = 0.0
        for _ in 0..<100 {
            var samples = [Int16](repeating: 0, count: frames * 2)
            for i in 0..<frames {
                let value = Int16(amplitude * sin(phase))
                phase += 2.0 * Double.pi * 440.0 / 48_000.0
                if phase > 2.0 * Double.pi { phase -= 2.0 * Double.pi }
                samples[2 * i] = value
                samples[2 * i + 1] = value
            }
            let data = samples.withUnsafeBytes { Data($0) }
            player.enqueue(data)
            Thread.sleep(forTimeInterval: 0.02)
        }
        Thread.sleep(forTimeInterval: 0.2)
        player.finish()
    }
}
