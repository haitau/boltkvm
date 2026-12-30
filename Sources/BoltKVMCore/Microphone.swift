import Foundation
import AVFoundation
import AudioToolbox
import CoreAudio

/// Client-side microphone return: capture the controller's default input,
/// convert it to the fixed 48 kHz stereo signed-16-bit wire format, and send it
/// as `.micAudio` packets. The server plays those packets into a configured
/// output device (normally BlackHole 2ch) so a meeting app on the controlled
/// Mac can select that device as its microphone.
///
/// Opt-in only: without `--mic` (or the per-host toggle) nothing is created.
/// Capture is best-effort: a denied TCC permission, a missing input device or
/// a send failure logs and stops the capture without affecting video/input.
///
/// Capture uses a HAL output audio unit in input-only mode (AUHAL) instead of
/// an `AVAudioEngine` input tap. On macOS 27 the engine tap delivered 4,800
/// frames per callback at 48 kHz (≈100 ms), which showed up as a ~96 ms
/// inter-packet gap on the server; the HAL unit follows the device's 512-frame
/// IO buffer (≈10.7 ms) and keeps the existing `AVAudioConverter` for
/// device-format → 48 kHz stereo int16 conversion.
final class MicrophoneCapture: @unchecked Sendable {
    private let transport: SessionTransport
    private let testToneHz: Double?
    private let queue = DispatchQueue(label: "boltkvm.mic.control", qos: .userInteractive)
    private let sendQueue = DispatchQueue(label: "boltkvm.mic.send", qos: .userInteractive)
    private let lock = NSLock()

    private var unit: AudioUnit?
    private var inputFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var renderBuffer: UnsafeMutableRawPointer?
    private var renderBufferBytes = 0
    private var defaultInputListener: AudioObjectPropertyListenerBlock?
    private var deviceListener: AudioObjectPropertyListenerBlock?
    private var listenedDevice: AudioDeviceID = 0
    private var toneTimer: DispatchSourceTimer?
    private var started = false
    private var stopped = false
    private var failed = false
    private var loggedConversionError = false
    private var loggedRenderError = false
    private var loggedBufferError = false

    private var frames = 0
    private var bytes = 0
    private var sumSquares = 0.0
    private var windowFrames = 0
    private var windowBytes = 0
    private var windowSumSquares = 0.0
    private var windowStart = DispatchTime.now().uptimeNanoseconds
    private var lastCaptureArrival: UInt64 = 0
    private var captureGaps: [Double] = []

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

    deinit {
        if let buffer = renderBuffer { free(buffer) }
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
        let finalGaps = captureGaps
        lock.unlock()

        timer?.cancel()
        queue.sync { self.stopEngineLocked() }

        if finalFrames > 0 {
            let rms = (finalSquares / Double(finalFrames)).squareRoot()
            let dbfs = rms > 0 ? 20 * log10(rms / 32768.0) : -120
            let secs = Double(finalFrames) / 48_000.0
            var gapLine = ""
            if finalGaps.count > 1 {
                let sorted = finalGaps.sorted()
                let p50 = sorted[sorted.count / 2]
                gapLine = String(format: " gap p50=%.1fms p95=%.1fms", p50, sorted.last ?? 0)
            }
            log(String(format: "mic done frames=%d (%.1fs) rms=%.1f dBFS kb=%.0f%@",
                       finalFrames, secs, dbfs, Double(finalBytes) / 1024, gapLine))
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

    // MARK: - HAL input unit

    private func startEngine() -> Bool {
        queue.sync { self.startEngineLocked() }
    }

    private static func defaultInputDevice() -> AudioDeviceID {
        var device = AudioDeviceID(0)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        guard status == noErr, device != kAudioObjectUnknown else { return 0 }
        return device
    }

    /// Runs on `queue`.
    private func startEngineLocked() -> Bool {
        guard !isStopped else { return false }
        stopEngineLocked()

        var device = Self.defaultInputDevice()
        guard device != 0 else {
            log("mic: no usable audio input device")
            return false
        }

        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &description) else {
            log("mic: HAL input audio unit unavailable")
            return false
        }
        var created: AudioUnit?
        guard AudioComponentInstanceNew(component, &created) == noErr, let unit = created else {
            log("mic: could not create input audio unit")
            return false
        }

        func abandon(_ why: String) -> Bool {
            AudioComponentInstanceDispose(unit)
            log("mic: \(why)")
            return false
        }

        var enableInput: UInt32 = 1
        var disableOutput: UInt32 = 0
        let configured = AudioUnitSetProperty(
            unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1,
            &enableInput, UInt32(MemoryLayout<UInt32>.size)) == noErr
            && AudioUnitSetProperty(
                unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0,
                &disableOutput, UInt32(MemoryLayout<UInt32>.size)) == noErr
            && AudioUnitSetProperty(
                unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                &device, UInt32(MemoryLayout<AudioDeviceID>.size)) == noErr
        guard configured else {
            return abandon("could not configure input audio unit for device \(device)")
        }

        // The device's native input format; reported in the capture log line.
        var hardware = AudioStreamBasicDescription()
        var hardwareSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioUnitGetProperty(
            unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1,
            &hardware, &hardwareSize) == noErr,
            hardware.mSampleRate > 0, hardware.mChannelsPerFrame > 0 else {
            return abandon("no usable audio input device")
        }

        // Ask the HAL unit for the native rate/channels as interleaved float32;
        // the existing AVAudioConverter then performs sample-rate/channel
        // conversion to the 48 kHz stereo int16 wire format (44.1 kHz devices
        // included).
        let bytesPerFrame = 4 * hardware.mChannelsPerFrame
        var client = AudioStreamBasicDescription(
            mSampleRate: hardware.mSampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: bytesPerFrame,
            mFramesPerPacket: 1,
            mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: hardware.mChannelsPerFrame,
            mBitsPerChannel: 32,
            mReserved: 0)
        guard AudioUnitSetProperty(
            unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1,
            &client, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)) == noErr else {
            return abandon("cannot set \(Int(hardware.mSampleRate)) Hz \(hardware.mChannelsPerFrame) ch input format")
        }
        guard let clientFormat = AVAudioFormat(streamDescription: &client),
              let target = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                         sampleRate: 48_000,
                                         channels: 2,
                                         interleaved: true),
              let converter = AVAudioConverter(from: clientFormat, to: target) else {
            return abandon("cannot convert input \(Int(hardware.mSampleRate)) Hz \(hardware.mChannelsPerFrame) ch to 48 kHz stereo int16")
        }

        var maximumFrames: UInt32 = 0
        var maximumFramesSize = UInt32(MemoryLayout<UInt32>.size)
        AudioUnitGetProperty(
            unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0,
            &maximumFrames, &maximumFramesSize)
        let neededBytes = max(Int(maximumFrames), 8192) * Int(client.mBytesPerFrame)
        let buffer: UnsafeMutableRawPointer
        if let existing = renderBuffer, renderBufferBytes >= neededBytes {
            // Reuse across device restarts; never freed while a unit runs.
            buffer = existing
        } else {
            guard let fresh = malloc(neededBytes) else {
                return abandon("out of memory for audio input buffer")
            }
            if let existing = renderBuffer { free(existing) }
            renderBuffer = fresh
            renderBufferBytes = neededBytes
            buffer = fresh
        }

        var callback = AURenderCallbackStruct(
            inputProc: Self.inputCallback,
            inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        guard AudioUnitSetProperty(
            unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0,
            &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)) == noErr else {
            return abandon("could not install input callback")
        }

        lock.lock()
        self.unit = unit
        self.inputFormat = clientFormat
        self.converter = converter
        self.loggedRenderError = false
        self.loggedConversionError = false
        self.loggedBufferError = false
        lock.unlock()

        guard AudioUnitInitialize(unit) == noErr, AudioOutputUnitStart(unit) == noErr else {
            stopEngineLocked()
            log("mic: audio input failed to start")
            return false
        }
        installDeviceListeners(device: device)
        log("mic: capturing default input (\(Int(hardware.mSampleRate)) Hz \(hardware.mChannelsPerFrame) ch → 48 kHz stereo int16)")
        return true
    }

    /// Runs on `queue`.
    private func stopEngineLocked() {
        removeDeviceListenersLocked()
        let unit = self.unit
        if let unit {
            AudioOutputUnitStop(unit)
            AudioUnitUninitialize(unit)
        }
        lock.lock()
        self.unit = nil
        self.inputFormat = nil
        self.converter = nil
        self.lastCaptureArrival = 0
        lock.unlock()
        if let unit {
            AudioComponentInstanceDispose(unit)
        }
        // renderBuffer is intentionally kept until deinit: a callback that was
        // already past its pointer copy must never see freed memory.
    }

    private func installDeviceListeners(device: AudioDeviceID) {
        var defaultAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let defaultListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.restart()
        }
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &defaultAddress, queue, defaultListener)
        self.defaultInputListener = defaultListener

        let deviceListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.restart()
        }
        var aliveAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(device, &aliveAddress, queue, deviceListener)
        var rateAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(device, &rateAddress, queue, deviceListener)
        self.deviceListener = deviceListener
        self.listenedDevice = device
    }

    private func removeDeviceListenersLocked() {
        if let listener = defaultInputListener {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultInputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject), &address, queue, listener)
            defaultInputListener = nil
        }
        if let listener = deviceListener {
            let device = listenedDevice
            var aliveAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsAlive,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            AudioObjectRemovePropertyListenerBlock(device, &aliveAddress, queue, listener)
            var rateAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyNominalSampleRate,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            AudioObjectRemovePropertyListenerBlock(device, &rateAddress, queue, listener)
            deviceListener = nil
            listenedDevice = 0
        }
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

    // MARK: - Real-time input callback

    private static let inputCallback: AURenderCallback = { refCon, flags, timestamp, _, frames, _ in
        let capture = Unmanaged<MicrophoneCapture>.fromOpaque(refCon).takeUnretainedValue()
        return capture.render(flags: flags, timestamp: timestamp, frames: frames)
    }

    private func render(flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                        timestamp: UnsafePointer<AudioTimeStamp>,
                        frames: UInt32) -> OSStatus {
        lock.lock()
        let unit = self.unit
        let buffer = self.renderBuffer
        let capacity = self.renderBufferBytes
        let format = self.inputFormat
        let converter = self.converter
        let dead = self.stopped
        lock.unlock()
        guard !dead, let unit, let buffer, let format, let converter else { return noErr }

        let frameCount = Int(frames)
        guard frameCount > 0 else { return noErr }
        let needed = frameCount * Int(format.streamDescription.pointee.mBytesPerFrame)
        guard needed <= capacity else {
            lock.lock()
            let first = !loggedBufferError
            loggedBufferError = true
            lock.unlock()
            if first { log("mic: input buffer too small for \(frameCount) frames (\(needed) > \(capacity) bytes)") }
            return noErr
        }

        var list = AudioBufferList(
            mNumberBuffers: 1,
            mBuffers: AudioBuffer(mNumberChannels: format.channelCount,
                                  mDataByteSize: UInt32(needed),
                                  mData: buffer))
        let status = AudioUnitRender(unit, flags, timestamp, 1, frames, &list)
        guard status == noErr else {
            lock.lock()
            let first = !loggedRenderError
            loggedRenderError = true
            lock.unlock()
            if first { log("mic: audio input render failed (status \(status))") }
            return status
        }

        guard let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)) else {
            return noErr
        }
        input.frameLength = AVAudioFrameCount(frameCount)
        guard let destination = input.floatChannelData?[0] else { return noErr }
        memcpy(destination, buffer, needed)
        convertAndSend(input, converter: converter)
        return noErr
    }

    private func convertAndSend(_ buffer: AVAudioPCMBuffer, converter: AVAudioConverter) {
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
        if lastCaptureArrival != 0 {
            let gap = Double(now - lastCaptureArrival) / 1e6
            if gap > 0, gap < 10_000 { captureGaps.append(gap) }
        }
        lastCaptureArrival = now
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
        let gaps = captureGaps
        captureGaps.removeAll(keepingCapacity: true)
        windowStart = now
        windowFrames = 0
        windowBytes = 0
        windowSumSquares = 0
        lock.unlock()
        let dbfs = rms > 0 ? 20 * log10(rms / 32768.0) : -120
        var gapLine = ""
        if gaps.count > 1 {
            let sorted = gaps.sorted()
            let p50 = sorted[sorted.count / 2]
            let p95 = sorted[min(sorted.count - 1, Int((Double(sorted.count) * 0.95).rounded(.up)) - 1)]
            gapLine = String(format: " gap p50=%.1fms p95=%.1fms max=%.1fms n=%d",
                             p50, p95, sorted.last ?? 0, sorted.count)
        }
        log(String(format: "mic.win frames=%d rms=%.1f dBFS mbps=%.2f%@", count, dbfs, mbps, gapLine))
    }
}
