import Foundation
import AVFoundation

/// Client-side microphone return: capture the controller's default input,
/// convert it to the fixed 48 kHz stereo signed-16-bit wire format, and send it
/// as `.micAudio` packets. The server plays those packets into a configured
/// output device (normally BlackHole 2ch) so a meeting app on the controlled
/// Mac can select that device as its microphone.
///
/// Opt-in only: without `--mic` (or the per-host toggle) nothing is created.
/// Capture is best-effort: a denied TCC permission, a missing input device or
/// a send failure logs and stops the capture without affecting video/input.
final class MicrophoneCapture: @unchecked Sendable {
    private let transport: SessionTransport
    private let testToneHz: Double?
    private let queue = DispatchQueue(label: "boltkvm.mic.control", qos: .userInteractive)
    private let sendQueue = DispatchQueue(label: "boltkvm.mic.send", qos: .userInteractive)
    private let lock = NSLock()

    private var engine: AVAudioEngine?
    private var converter: AVAudioConverter?
    private var observer: NSObjectProtocol?
    private var toneTimer: DispatchSourceTimer?
    private var started = false
    private var stopped = false
    private var failed = false
    private var loggedConversionError = false

    private var frames = 0
    private var bytes = 0
    private var sumSquares = 0.0
    private var windowFrames = 0
    private var windowBytes = 0
    private var windowSumSquares = 0.0
    private var windowStart = DispatchTime.now().uptimeNanoseconds

    /// Called when capture cannot start or a send fails. The session uses this
    /// for a status-line notice; it does not tear the video session down.
    var onFailure: ((String) -> Void)?

    /// Diagnostic valve used by automated verification (no TCC prompt needed):
    /// `BOLTKVM_MIC_TEST_TONE=440` replaces the microphone with a generated
    /// sine while keeping the exact same wire path.
    static var defaultTestToneHz: Double? {
        guard let raw = ProcessInfo.processInfo.environment["BOLTKVM_MIC_TEST_TONE"],
              let hz = Double(raw), hz > 0, hz.isFinite else { return nil }
        return hz
    }

    init(transport: SessionTransport, testToneHz: Double? = MicrophoneCapture.defaultTestToneHz) {
        self.transport = transport
        self.testToneHz = testToneHz
    }

    func start() {
        lock.lock()
        if started || stopped { lock.unlock(); return }
        started = true
        lock.unlock()

        if let hz = testToneHz {
            startTestTone(hz)
            return
        }

        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            if !startEngine() { fail("could not start the audio input device") }
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                guard let self else { return }
                if granted {
                    if !self.startEngine() { self.fail("could not start the audio input device") }
                } else {
                    self.fail("microphone permission denied; allow BoltKVM in System Settings → Privacy & Security → Microphone")
                }
            }
        default:
            fail("microphone permission denied; allow BoltKVM in System Settings → Privacy & Security → Microphone")
        }
    }

    func stop() {
        lock.lock()
        if stopped { lock.unlock(); return }
        stopped = true
        let timer = toneTimer
        toneTimer = nil
        let finalFrames = frames
        let finalBytes = bytes
        let finalSquares = sumSquares
        lock.unlock()

        timer?.cancel()
        queue.sync { self.stopEngineLocked() }

        if finalFrames > 0 {
            let rms = (finalSquares / Double(finalFrames)).squareRoot()
            let dbfs = rms > 0 ? 20 * log10(rms / 32768.0) : -120
            let secs = Double(finalFrames) / 48_000.0
            log(String(format: "mic done frames=%d (%.1fs) rms=%.1f dBFS kb=%.0f",
                       finalFrames, secs, dbfs, Double(finalBytes) / 1024))
        } else {
            log("mic done frames=0")
        }
    }

    private func fail(_ why: String) {
        lock.lock()
        let alreadyFailed = failed
        failed = true
        lock.unlock()
        if !alreadyFailed { log("mic: \(why)") }
        onFailure?(why)
        stop()
    }

    private var isStopped: Bool {
        lock.lock(); defer { lock.unlock() }
        return stopped
    }

    // MARK: - AVAudioEngine input

    private func startEngine() -> Bool {
        queue.sync { self.startEngineLocked() }
    }

    /// Runs on `queue`.
    private func startEngineLocked() -> Bool {
        guard !isStopped else { return false }
        stopEngineLocked()

        let engine = AVAudioEngine()
        let input = engine.inputNode
        let hardware = input.outputFormat(forBus: 0)
        guard hardware.sampleRate > 0, hardware.channelCount > 0 else {
            log("mic: no usable audio input device")
            return false
        }
        guard let target = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                         sampleRate: 48_000,
                                         channels: 2,
                                         interleaved: true),
              let converter = AVAudioConverter(from: hardware, to: target) else {
            log("mic: cannot convert input \(Int(hardware.sampleRate)) Hz \(hardware.channelCount) ch to 48 kHz stereo int16")
            return false
        }

        lock.lock()
        self.converter = converter
        lock.unlock()

        input.installTap(onBus: 0, bufferSize: 1024, format: hardware) { [weak self] buffer, _ in
            self?.handleInput(buffer)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            lock.lock(); self.converter = nil; lock.unlock()
            log("mic: audio input failed to start: \(error.localizedDescription)")
            return false
        }
        self.engine = engine
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            self?.restart()
        }
        log("mic: capturing default input (\(Int(hardware.sampleRate)) Hz \(hardware.channelCount) ch → 48 kHz stereo int16)")
        return true
    }

    /// Runs on `queue`.
    private func stopEngineLocked() {
        if let observer {
            NotificationCenter.default.removeObserver(observer)
            self.observer = nil
        }
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            self.engine = nil
        }
        lock.lock()
        converter = nil
        lock.unlock()
    }

    private func restart() {
        queue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            self.stopEngineLocked()
            if !self.startEngineLocked() {
                log("mic: input device restart failed; microphone return is stopped")
            }
        }
    }

    private func handleInput(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        let converter = self.converter
        let dead = stopped
        lock.unlock()
        guard !dead, let converter else { return }

        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return }
        guard let target = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                         sampleRate: 48_000,
                                         channels: 2,
                                         interleaved: true) else { return }
        let capacity = AVAudioFrameCount(
            Double(frames) * target.sampleRate / buffer.format.sampleRate) + 1024
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }

        var supplied = false
        var conversionError: NSError?
        _ = converter.convert(to: output, error: &conversionError) { _, status in
            if supplied {
                status.pointee = .noDataNow
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return buffer
        }
        if let conversionError {
            lock.lock()
            let first = !loggedConversionError
            loggedConversionError = true
            lock.unlock()
            if first {
                log("mic: conversion from \(Int(buffer.format.sampleRate)) Hz failed: \(conversionError.localizedDescription)")
            }
            return
        }
        let n = Int(output.frameLength)
        guard n > 0, let channels = output.int16ChannelData else { return }
        let data = Data(bytes: channels[0], count: n * 4)
        send(data, frames: n)
    }

    // MARK: - Test tone

    private func startTestTone(_ hz: Double) {
        let timer = DispatchSource.makeTimerSource(queue: sendQueue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(20))
        var phase = 0.0
        let chunkFrames = 960
        let amplitude = 0.2 * 32767.0
        timer.setEventHandler { [weak self] in
            guard let self, !self.isStopped else { return }
            var samples = [Int16](repeating: 0, count: chunkFrames * 2)
            for i in 0..<chunkFrames {
                let value = Int16(amplitude * sin(phase))
                phase += 2.0 * Double.pi * hz / 48_000.0
                if phase > 2.0 * Double.pi { phase -= 2.0 * Double.pi }
                samples[2 * i] = value
                samples[2 * i + 1] = value
            }
            let data = samples.withUnsafeBytes { Data($0) }
            guard self.account(data, frames: chunkFrames) else { return }
            self.sendNow(data)
        }
        timer.resume()
        lock.lock()
        toneTimer = timer
        lock.unlock()
        log("mic: test tone \(Int(hz)) Hz (BOLTKVM_MIC_TEST_TONE)")
    }

    // MARK: - Sending and statistics

    private func send(_ data: Data, frames n: Int) {
        guard account(data, frames: n) else { return }
        sendQueue.async { [weak self] in self?.sendNow(data) }
    }

    /// Runs on `sendQueue` for both the capture path and the test tone.
    private func sendNow(_ data: Data) {
        lock.lock()
        let dead = stopped || failed
        lock.unlock()
        guard !dead else { return }
        let micros = Int64(Date().timeIntervalSince1970 * 1_000_000)
        do {
            try transport.send(packet(type: .micAudio, ptsMicros: micros, payload: data))
        } catch {
            lock.lock()
            failed = true
            lock.unlock()
            log("mic: send failed: \(error); stopping microphone return")
            stop()
        }
    }

    private func account(_ data: Data, frames n: Int) -> Bool {
        var acc = 0.0
        data.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for sample in samples {
                let value = Double(sample)
                acc += value * value
            }
        }
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        guard !stopped else { lock.unlock(); return false }
        frames += n
        bytes += data.count
        sumSquares += acc
        windowFrames += n
        windowBytes += data.count
        windowSumSquares += acc
        let due = now - windowStart >= 60_000_000_000
        lock.unlock()
        if due { reportWindow(now: now) }
        return true
    }

    private func reportWindow(now: UInt64) {
        lock.lock()
        let secs = Double(now - windowStart) / 1e9
        let n = max(1, windowFrames)
        let rms = (windowSumSquares / Double(n)).squareRoot()
        let mbps = secs > 0 ? Double(windowBytes) * 8 / secs / 1e6 : 0
        let count = windowFrames
        windowStart = now
        windowFrames = 0
        windowBytes = 0
        windowSumSquares = 0
        lock.unlock()
        let dbfs = rms > 0 ? 20 * log10(rms / 32768.0) : -120
        log(String(format: "mic.win frames=%d rms=%.1f dBFS mbps=%.2f", count, dbfs, mbps))
    }
}
