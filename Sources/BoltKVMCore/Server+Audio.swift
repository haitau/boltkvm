import Foundation
import CoreMedia
import AVFoundation

/// 音频通路：SCK 回调格式转换与发送，以及客户端选中音频时的本地静音状态机。
/// 从 Server.swift 拆出（硬伤 1 大文件拆分，纯搬移）。
extension Server {
    /// Stop() is async; taking the state out under a synchronous helper keeps
    /// NSLock out of the async body (Swift 6 flags that as an error).
    func takeClientAudioState() -> (active: Bool, mute: AudioOutputMute?) {
        clientAudioMuteLock.lock()
        defer { clientAudioMuteLock.unlock() }
        let state = (clientAudioActive, clientAudioMute)
        clientAudioActive = false
        clientAudioEnding = true
        clientAudioMute = nil
        return state
    }

    func setClientAudioActive(_ active: Bool) {
        clientAudioMuteLock.lock()
        defer { clientAudioMuteLock.unlock() }
        guard !clientAudioEnding else {
            // A mute command already queued on the socket can be processed while
            // stop() is waiting for Now Playing to pause. Ignoring it prevents a
            // fresh mute after the state has been restored.
            log("audio: ignoring client audio command; session is ending")
            return
        }
        if active {
            clientAudioActive = true
            guard clientAudioMute == nil, localMute == nil else { return }
            let mute = AudioOutputMute()
            if mute.start() {
                clientAudioMute = mute
                log("audio: client selected audio; local output is muted")
            } else {
                log("audio: client selected audio, but local output could not be muted; remote audio continues")
            }
        } else {
            clientAudioActive = false
            if let mute = clientAudioMute {
                mute.stop()
                clientAudioMute = nil
                log("audio: client audio ended; restored controlled Mac output")
            }
        }
    }

    // MARK: capture audio

    /// Guarded access for the read loop vs. start()/stop(). The lock is held
    /// only while copying the reference; `enqueue`/`finish` run outside it.
    func installMicPlayer(_ player: AudioPlayer) {
        lock.lock()
        micPlayer = player
        lock.unlock()
    }

    func takeMicPlayer() -> AudioPlayer? {
        lock.lock()
        defer { lock.unlock() }
        let player = micPlayer
        micPlayer = nil
        return player
    }

    /// Client microphone return: raw 48 kHz stereo int16 PCM, played to the
    /// configured output device. The packet is already in the sink's wire
    /// format, so no conversion is needed on this side.
    func handleMicAudio(_ payload: Data) {
        // A well-formed capture packet is 4,800 frames (19,200 bytes) or less.
        // Reject malformed/oversized payloads before they reach AVAudioPCMBuffer
        // allocation; 64 KiB leaves ample headroom for other clients.
        let valid = !payload.isEmpty && payload.count % 4 == 0 && payload.count <= 64 * 1024
        lock.lock()
        let player = micPlayer
        let droppedAlready = micAudioDropLogged
        let invalidAlready = micInvalidLogged
        if !valid, !invalidAlready { micInvalidLogged = true }
        if valid, player == nil, !droppedAlready { micAudioDropLogged = true }
        lock.unlock()
        guard valid else {
            if !invalidAlready {
                log("audio: invalid microphone audio packet (\(payload.count) bytes); dropping")
            }
            return
        }
        guard let player else {
            if !droppedAlready {
                log("audio: received microphone audio but no microphone output device is configured; dropping")
            }
            return
        }
        player.enqueue(payload)
    }

    /// ScreenCaptureKit hands back the display's audio in whatever format the
    /// system picked; convert once to the fixed wire format (48 kHz, 2 ch,
    /// int16 interleaved) so the client can schedule buffers untouched.
    func handleAudio(_ sbuf: CMSampleBuffer) {
        guard let fmt = CMSampleBufferGetFormatDescription(sbuf),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmt),
              let src = AVAudioFormat(streamDescription: asbd) else { return }
        let frames = AVAudioFrameCount(CMSampleBufferGetNumSamples(sbuf))
        guard frames > 0 else { return }

        if audioSourceFormat != src {
            audioSourceFormat = src
            audioConverter = AVAudioConverter(from: src, to: audioTarget)
            lock.lock()
            let firstTime = !audioLoggedSource
            audioLoggedSource = true
            lock.unlock()
            if firstTime {
                let target = audioFormat == .int16 ? "int16" : "int24"
                log("audio source: \(Int(src.sampleRate)) Hz \(src.channelCount) ch interleaved=\(src.isInterleaved) float=\(src.commonFormat == .pcmFormatFloat32) target=\(target)")
            }
        }
        guard audioConverter != nil,
              let inBuf = AVAudioPCMBuffer(pcmFormat: src, frameCapacity: frames) else { return }
        inBuf.frameLength = frames
        let copyStatus = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sbuf, at: 0, frameCount: Int32(frames), into: inBuf.mutableAudioBufferList)
        guard copyStatus == noErr else { return }

        let capacity = AVAudioFrameCount(Double(frames) * audioTarget.sampleRate / src.sampleRate) + 1024
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: audioTarget, frameCapacity: capacity) else { return }
        guard let converter = audioConverter else { return }
        // The simple convert(to:from:) overload is not valid for sample-rate
        // conversion (44.1 kHz devices are common); it throws -50 and the packet
        // used to vanish silently. Feed the converter through the block API.
        var supplied = false
        var conversionError: NSError?
        _ = converter.convert(to: outBuf, error: &conversionError) { _, status in
            if supplied {
                // Do NOT use .endOfStream: it permanently ends this converter,
                // so only the first ScreenCaptureKit buffer would ever produce
                // audio. .noDataNow says "no more input for now" and leaves the
                // converter reusable for the next buffer.
                status.pointee = .noDataNow
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return inBuf
        }
        if let conversionError {
            if !audioConversionErrorLogged {
                audioConversionErrorLogged = true
                log("audio: conversion from \(Int(src.sampleRate)) Hz failed: \(conversionError.localizedDescription)")
            }
            return
        }

        let n = Int(outBuf.frameLength)
        guard n > 0 else { return }
        let data: Data
        if audioFormat == .int16 {
            guard let ch = outBuf.int16ChannelData else { return }
            data = Data(bytes: ch[0], count: n * 4)
        } else {
            guard let ch = outBuf.int32ChannelData else { return }
            data = AudioPCM24.pack(UnsafeBufferPointer(start: ch[0], count: n * 2))
        }
        lock.lock()
        audioPackets += 1
        audioBytes += data.count
        let dead = closed
        lock.unlock()
        guard !dead else { return }
        let micros = Int64(Date().timeIntervalSince1970 * 1_000_000)
        sendQueue.async { [weak self] in
            guard let self else { return }
            do { try self.connection.send(packet(type: .audio, ptsMicros: micros, payload: data)) }
            catch {
                self.lock.lock(); self.closed = true; self.lock.unlock()
                self.signalDisconnect()
            }
        }
    }
}
