import Foundation
import CoreGraphics
import ScreenCaptureKit

/// 会话控制面：心跳、SCK 枚举超时保护、控制/时钟读循环、命令分发、权限监控与断连状态。
/// 从 Server.swift 拆出（硬伤 1 大文件拆分，纯搬移）。
extension Server {
    func startHeartbeat() {
        let t = DispatchSource.makeTimerSource(queue: sendQueue)
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock(); let gone = self.closed; self.lock.unlock()
            if gone { return }
            do {
                try self.connection.send(packet(type: .heartbeat, ptsMicros: Int64(Date().timeIntervalSince1970 * 1_000_000), payload: Data()))
            } catch {
                self.signalDisconnect()
            }
        }
        t.resume()
        heartbeatTimer = t
    }

    /// ScreenCaptureKit's first enumeration after a fresh virtual display can
    /// simply never call back: the client then sits at "connecting" forever and
    /// only a helper restart helps. Race it against a timeout so a stuck call
    /// becomes a retry instead of a hung session.
    func shareableContentWithTimeout(seconds: Double = 5) async throws -> SCShareableContent {
        try await withThrowingTaskGroup(of: SCShareableContent.self) { group in
            group.addTask {
                try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw NSError(domain: "boltkvm", code: 7,
                              userInfo: [NSLocalizedDescriptionKey: "shareable content timed out after \(Int(seconds))s"])
            }
            guard let first = try await group.next() else {
                throw NSError(domain: "boltkvm", code: 7,
                              userInfo: [NSLocalizedDescriptionKey: "shareable content produced nothing"])
            }
            group.cancelAll()
            return first
        }
    }

    func startClockResponder() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            while true {
                do {
                    let (h, payload) = try self.connection.recvFrame()
                    if h.type == .timeSync {
                        let t1 = h.ptsMicros
                        let t2 = Int64(Date().timeIntervalSince1970 * 1_000_000)
                        var echo = Data()
                        echo.appendInt64BE(t1)
                        try self.connection.send(packet(type: .timeSync, ptsMicros: t2, payload: echo))
                        _ = payload
                    } else if h.type == .input {
                        if let ev = InputEvent.decode(payload) {
                            self.inject(ev)
                        }
                    } else if h.type == .command {
                        self.handleCommand(payload)
                    } else if h.type == .config {
                        // A mid-session `.config` is ignored, as before T5:
                        // the experimental hot-switch handler behind it caused
                        // a WindowServer wedge + kernel panic under load
                        // (docs/reports/2026-12-07-vd-modeswitch-panic.md) and
                        // was removed in T4. Resolution/quality changes take
                        // the reconnect/destroy-and-recreate path.
                    } else if h.type == .clipboard {
                        self.clipboard?.handleClipboard(payload)
                    } else if h.type == .clipboardRequest {
                        // T11 懒拉取请求（promise request 帧）。
                        self.clipboard?.handleClipboard(payload)
                    } else if h.type == .fileTransfer {
                        self.clipboard?.handleFile(payload)
                    } else if h.type == .capability {
                        // T11 能力通告：对端声明支持懒拉取。旧对端不发送。
                        self.clipboard?.handleCapability(payload)
                    } else if h.type == .micAudio {
                        // Client → server microphone return (48 kHz stereo int16).
                        self.handleMicAudio(payload)
                    }
                } catch {
                    // A connection closed by the write side (send timeout,
                    // client quit) surfaces here as EBADF/ECONNRESET; that is
                    // an ordinary disconnect, not something worth a log line.
                    if let e = error as? POSIXError,
                       e.code == .EBADF || e.code == .ECONNRESET || e.code == .ENOTCONN || e.code == .EPIPE {
                        log("session: client disconnected")
                    } else {
                        log("session: read loop ended: \(error)")
                    }
                    self.signalDisconnect()
                    break
                }
            }
        }
    }

    /// `.command` dispatch: the first payload byte is a `RemoteAction`. Kept
    /// internal (not folded into the read loop) so the regression tests can
    /// drive it directly with injected closures; an unknown byte from a newer
    /// client is ignored, which is what keeps old servers alive across
    /// versions. A-6: `.lockScreen` runs the injected closure — a deliberate
    /// disconnect of the controller locks this Mac; the generic actions stay on
    /// the synthetic-event path.
    func handleCommand(_ payload: Data) {
        guard let raw = payload.first, let action = RemoteAction(rawValue: raw) else { return }
        switch action {
        case .muteLocalOutput:
            setClientAudioActive(true)
        case .unmuteLocalOutput:
            setClientAudioActive(false)
        case .lockScreen:
            lockScreen()
        case .requestKeyframe:
            // Client-side drop or tile/raw queue overflow: arms `forceKeyframe`
            // and delegates codec-specific re-anchor (e.g. clearing GPU baseline
            // or exiting hybrid `.tiles` mode) to the active `videoPipeline`.
            log("encoder: keyframe/re-anchor requested by client")
            lock.lock()
            forceKeyframe = true
            videoPipeline.onKeyframeRequestedLocked()
            lock.unlock()
        case .unicodeText:
            // payload: [action, flags UInt64 BE, UTF-8 committed text]。不记录
            // 文本本身（可能是密码/验证码），只记长度与修饰键。
            guard let parsed = UnicodeTextWire.parse(payload) else { return }
            let (text, flags) = (parsed.text, parsed.flags)
            log("input: unicode committed text (\(text.utf8.count) bytes, flags=0x\(String(flags, radix: 16)))")
            lock.lock()
            let injector = unicodeTextInjector
            lock.unlock()
            if let injector {
                injector(text, flags)
            } else {
                postUnicodeText(text, flags: flags)
            }
        default:
            performRemote(action)
        }
    }

    /// Consumes a pending keyframe request (client IDR request or the encode
    /// path's congestion recovery). True exactly once per request, so tests can
    /// drive `.requestKeyframe` without touching the VT callback.
    func takeKeyframeRequest() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let wasSet = forceKeyframe
        forceKeyframe = false
        return wasSet
    }

    /// Re-checks the input-injection permission every 60 s for the lifetime of
    /// the session. The startup preflight (2026-11-02 mini incident) only speaks
    /// once, into a log nobody watches: a TCC reset at runtime silently killed
    /// every click and keystroke while video kept flowing. On a healthy → broken
    /// (or broken → healthy) transition the server now tells the client over the
    /// `.notice` channel, which the GUI surfaces in its status line.
    func startPermissionMonitor() {
        let q = DispatchQueue(label: "boltkvm.perm-monitor", qos: .utility)
        var lastOK = CGPreflightPostEventAccess()
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 60, repeating: 60)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            if self.isDisconnected {
                self.permissionMonitorTimer?.cancel()
                return
            }
            let ok = CGPreflightPostEventAccess()
            guard ok != lastOK else { return }
            lastOK = ok
            if ok {
                log("permission monitor: input injection available again")
                self.sendNotice("被控端输入注入权限已恢复（input injection restored）。")
            } else {
                log("permission monitor: input injection permission lost at runtime; clicks/keys will not reach the remote")
                self.onPermissionWarning?("input injection permission lost at runtime; clicks/keys will not reach the remote")
                self.sendNotice("被控端输入注入权限失效：点击/按键无法控制被控端。请在被控端「系统设置 → 隐私与安全性 → 辅助功能」重新允许 BoltKVM，然后重启被控端的 BoltKVM。(input injection disabled)")
            }
        }
        t.resume()
        permissionMonitorTimer = t
    }

    /// Best-effort server → client text notice. Send failures (a closing
    /// connection) are the teardown itself and are ignored.
    func sendNotice(_ text: String) {
        do {
            try connection.send(packet(type: .notice, payload: Data(text.utf8)))
        } catch {
            log("notice send failed: \(error)")
        }
    }

    var isDisconnected: Bool {
        lockState.lock(); let v = disconnectedFlag; lockState.unlock(); return v
    }

    func signalDisconnect() {
        lockState.lock()
        let first = !disconnectedFlag
        disconnectedFlag = true
        lockState.unlock()
        if first {
            log("session: client disconnected")
            releaseInjectedInput()
        }
    }
}
