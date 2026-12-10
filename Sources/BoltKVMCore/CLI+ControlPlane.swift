import Foundation
import CoreGraphics
import Darwin

// MARK: - T6b control plane (helper half of the T6 helper IPC)

/// One display change requested over the control plane (`updateDisplay`).
/// Pure data so the apply/queue decision can be tested without touching a
/// real display (2026-12-07 panic red line: no test or default path may
/// create, destroy or mode-switch a display).
struct HelperDisplayRequest: Equatable {
    let width: Int
    let height: Int
    /// The T1 captureSize quality: 0 caps the stream at 3840 wide, 1 doubles
    /// the logical size. The App's `Prefs.serverQuality` strings map onto
    /// this in `CLI.displayQuality(from:)`.
    let quality: UInt8
}

/// State the control plane shares with runServer's accept loop. The accept
/// loop owns both the virtual display and the live session; each field has
/// exactly one writer at a time:
/// - `virtualDisplay`: accept loop at startup/session rebuild, the
///   serialized control-plane worker otherwise;
/// - `server`: accept loop only (weak — it owns the strong reference);
/// - `pendingDisplay`: control-plane worker writes, accept loop drains once
///   the current session ends.
final class HelperServerControlContext {
    var virtualDisplay: BuiltinVirtualDisplay?
    weak var server: Server?
    var pendingDisplay: HelperDisplayRequest?

    init() {}
}

/// Runs control-plane display work strictly one request at a time. Two rapid
/// `updateDisplay` commands must never race two rebuilds of the same display:
/// while one request is in flight, later ones overwrite a single pending slot
/// and the newest wins, which is also how the settings panel behaves when a
/// user clicks through presets.
final class HelperDisplayRequestSerializer {
    private let lock = NSLock()
    private var pending: HelperDisplayRequest?
    private var pendingContinuations: [CheckedContinuation<Void, Never>] = []
    private var running = false
    private let apply: (HelperDisplayRequest) async -> Void

    init(apply: @escaping (HelperDisplayRequest) async -> Void) {
        self.apply = apply
    }

    /// Fire-and-forget: the newest request wins; the caller never suspends.
    func submit(_ request: HelperDisplayRequest) {
        enqueue(request, continuation: nil)
    }

    /// Same gate, but the caller suspends until the queued display work has
    /// settled. The accept loop drains a request parked during a session
    /// through this, so a rebuild it starts can never race a command-driven
    /// one arriving mid-rebuild.
    func applyNow(_ request: HelperDisplayRequest) async {
        await withCheckedContinuation { continuation in
            enqueue(request, continuation: continuation)
        }
    }

    private func enqueue(_ request: HelperDisplayRequest,
                         continuation: CheckedContinuation<Void, Never>?) {
        lock.lock()
        // Newest wins. A waiter folded into the slot simply resumes when the
        // slot is applied — it asked "wait until the display work settles".
        pending = request
        if let continuation { pendingContinuations.append(continuation) }
        let start = !running
        running = true
        lock.unlock()
        guard start else { return }
        Task { [weak self] in
            while let self {
                if let job = self.takeJob() {
                    await self.apply(job.request)
                    job.continuations.forEach { $0.resume() }
                    continue
                }
                // Only drop the running flag when nothing arrived between the
                // last take and here; a request that slipped in must keep
                // this worker going (enqueue() would not have started another).
                if !self.markIdleIfIdle() { break }
            }
        }
    }

    private func takeJob() -> (request: HelperDisplayRequest,
                               continuations: [CheckedContinuation<Void, Never>])? {
        lock.lock(); defer { lock.unlock() }
        guard let request = pending else { return nil }
        pending = nil
        let continuations = pendingContinuations
        pendingContinuations = []
        return (request, continuations)
    }

    /// Returns true when another request is already waiting (keep running);
    /// clears `running` only under the same lock hold that saw pending empty.
    private func markIdleIfIdle() -> Bool {
        lock.lock()
        let more = pending != nil
        if !more { running = false }
        lock.unlock()
        return more
    }
}

/// T10：一次只允许一个活动会话（TCP 与 QUIC 接受路径共用的互斥槽）。
/// async 代码里不能用 NSLock 跨 await——用自旋轮询 + 200 ms 睡眠，带
/// deadline 时可被打断。
final class SessionSlot {
    private let lock = NSLock()
    private var busy = false

    func tryAcquire() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if busy { return false }
        busy = true
        return true
    }

    func release() {
        lock.lock(); busy = false; lock.unlock()
    }
}

extension CLI {
    // MARK: - T6b control plane (command → action mapping)

    /// BindTarget.Kind → the stable wire strings T6's decoder documents
    /// ("bridge" / "wiredLAN" / "explicit"). The listening event carries the
    /// same information as the `listening on ...` log line.
    static func bindKindName(_ kind: BindTarget.Kind) -> String {
        switch kind {
        case .bridge: return "bridge"
        case .wiredLAN: return "wiredLAN"
        case .explicit: return "explicit"
        }
    }

    /// The App's quality strings (`Prefs.serverQuality`: "standard" / "pixel")
    /// onto the quality the T1 `captureSize` path takes: 0 caps the stream at
    /// 3840 wide, 1 doubles the logical size. Unknown strings decode as
    /// "pixel" (the App default) — the protocol's tolerant-decode philosophy,
    /// with a log line so surprises stay visible.
    static func displayQuality(from rawQuality: String) -> UInt8 {
        if rawQuality == "standard" { return 0 }
        if rawQuality != "pixel" {
            log("control: unknown quality '\(rawQuality)'; treating it as pixel")
        }
        return 1
    }

    /// The `virtualDisplay` control event: exactly the fields of the
    /// "virtual display: id=… logical=… backing=… hiDPI=…" log line, with the
    /// backing size read back from the system like that line does.
    static func emitVirtualDisplayEvent(_ display: BuiltinVirtualDisplay, to control: HelperControlServer?) {
        let backing = display.backingPixels() ?? (width: 0, height: 0)
        control?.send(.virtualDisplay(id: Int(display.displayID),
                                      logicalWidth: display.logicalWidth,
                                      logicalHeight: display.logicalHeight,
                                      backingWidth: backing.width,
                                      backingHeight: backing.height,
                                      hiDPI: display.isHiDPI))
    }

    /// Maps one App command to a helper-side action. Called on the control
    /// server's worker thread; anything slow or display-touching is handed to
    /// the serialized worker so this channel stays responsive.
    ///
    /// - `shutdown` takes the same clean exit as SIGTERM (the atexit display
    ///   release from `installDisplayCleanup` runs, because exit() skips
    ///   Swift deinits);
    /// - `updateDisplay` reuses the client-requested-size logic: the T1
    ///   `captureSize` path; while a session is live the request is parked
    ///   for the idle accept loop (see applyDisplayRequest);
    /// - `updateAudio`/`updateClipboard` have no runtime toggle on the helper
    ///   (audio capture and clipboard are fixed per session when the
    ///   SCStream/ClipboardSync are created) — answered with a not-supported
    ///   ack that keeps the connection; the App's restart path remains how a
    ///   real toggle lands.
    static func handleControlCommand(_ command: HelperCommand,
                                     ctx: HelperServerControlContext,
                                     control: HelperControlServer,
                                     worker: HelperDisplayRequestSerializer) {
        switch command {
        case .shutdown:
            log("control: shutdown command; exiting the way SIGTERM does")
            control.sendAck(command: "shutdown", applied: true, detail: "exiting")
            // stop() from this (the IPC worker) thread would deadlock on its
            // own shutdown wait, so the teardown happens on the main queue,
            // which the server entry point keeps running. exit(0) then runs
            // the atexit handler that releases the virtual display.
            DispatchQueue.main.async {
                control.stop()
                exit(0)
            }
        case .updateDisplay(let width, let height, let quality):
            // Tolerant decode can yield zero sizes; captureSize divides by the
            // width, so refuse them before any arithmetic.
            guard width > 0, height > 0 else {
                log("control: ignoring updateDisplay \(width)x\(height) (bad size)")
                control.sendAck(command: "updateDisplay", applied: false, detail: "bad size")
                return
            }
            let q = displayQuality(from: quality)
            let size = captureSize(logicalWidth: width, logicalHeight: height, quality: q)
            log("control: updateDisplay \(width)x\(height) quality=\(quality) (stream \(size.width)x\(size.height))")
            worker.submit(HelperDisplayRequest(width: width, height: height, quality: q))
        case .updateAudio(let enabled):
            log("control: updateAudio(\(enabled)) not supported at runtime; audio applies on helper restart")
            control.sendAck(command: "updateAudio", applied: false,
                            detail: "not supported at runtime; applies on helper restart")
        case .updateClipboard(let enabled):
            log("control: updateClipboard(\(enabled)) not supported at runtime; clipboard applies on the next session")
            control.sendAck(command: "updateClipboard", applied: false,
                            detail: "not supported at runtime; applies on next session")
        }
    }

    /// Applies one control-plane display request:
    ///
    /// - live session → parked in `ctx.pendingDisplay` and applied by the
    ///   accept loop once the session ends. A streaming display is NEVER torn
    ///   down or mode-switched under a client here — the destroy-and-rebuild
    ///   branch belongs to the idle accept loop, exactly as before (and as the
    ///   2026-12-07 panic report demands: no automated mode switching, ever);
    /// - idle → the accept loop's destroy-and-recreate branch (T1), minus
    ///   the 1.2 s capture settle: nothing captures yet, the next session
    ///   start re-enumerates displays with its own retries.
    static func applyDisplayRequest(_ request: HelperDisplayRequest,
                                    ctx: HelperServerControlContext,
                                    control: HelperControlServer?) async {
        let size = captureSize(logicalWidth: request.width, logicalHeight: request.height,
                               quality: request.quality)
        // Live session: the rebuild path must stay out of reach entirely —
        // the request waits for the idle accept loop instead.
        if let server = ctx.server, !server.isDisconnected {
            log("control: session in use; display request queued until the session ends")
            ctx.pendingDisplay = request  // last request wins
            control?.sendAck(command: "updateDisplay", applied: false,
                             detail: "queued; applied when the current session ends")
            return
        }
        // Idle. Without a builtin display there is nothing to resize, and
        // none may be conjured here (external mode owns its own screen).
        guard let previous = ctx.virtualDisplay else {
            log("control: updateDisplay ignored (no builtin virtual display)")
            control?.sendAck(command: "updateDisplay", applied: false,
                             detail: "no builtin virtual display")
            return
        }
        log("control: recreating virtual display at \(request.width)x\(request.height) (stream \(size.width)x\(size.height))")
        await MainActor.run { previous.stop() }
        try? await Task.sleep(nanoseconds: 400_000_000)
        let made = await MainActor.run {
            BuiltinVirtualDisplay(name: "boltKVM-\(request.width)x\(request.height)",
                                  width: request.width, height: request.height, hiDPI: true)
        }
        guard let made else {
            // The accept-loop branch's failure contract: the old display is
            // already destroyed and nothing is left to capture, so exit and
            // let the supervisor rebuild helper, display and port from scratch.
            log("control: rebuild for \(request.width)x\(request.height) failed; exiting so the supervisor can recreate the helper")
            control?.sendAck(command: "updateDisplay", applied: false,
                             detail: "rebuild failed; helper exits")
            displayToRelease?.stop()
            displayToRelease = nil
            exit(3)
        }
        ctx.virtualDisplay = made
        installDisplayCleanup(made)
        made.onLost = {
            log("virtual display: removed by the system; exiting so the supervisor can recreate it")
            exit(3)
        }
        emitVirtualDisplayEvent(made, to: control)
        // Same reason as at startup: a fresh display without user activity is
        // throttled to ~27 fps.
        await MainActor.run { wakeDisplay() }
        log("control: virtual display recreated: logical \(request.width)x\(request.height), streaming \(size.width)x\(size.height)")
        control?.sendAck(command: "updateDisplay", applied: true,
                         detail: "\(request.width)x\(request.height)")
    }
}
