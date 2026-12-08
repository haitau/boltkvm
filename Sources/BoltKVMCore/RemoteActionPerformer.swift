import CoreGraphics
import Foundation

/// Executes the remote system-UI actions (Mission Control, App Exposé, Show
/// Desktop, Space switching).
///
/// macOS ignores synthetic CGEvents for these system shortcuts — measured: ⌃↑
/// posted into the HID stream leaves the frame rate at 57 fps, i.e. nothing
/// happens — and AppleScript needed Automation permission that macOS never even
/// prompts a background accessory app for (-1743, no entry under 自动化).
///
/// What works is the Dock's own notification channel: `CoreDockSendNotification`
/// from HIServices. It is a private symbol, so it is resolved with dlsym and its
/// absence is tolerated (logged, then the key-injection fallback runs).
private typealias CoreDockSendNotificationFn = @convention(c) (CFString, Int32) -> Int32
private typealias MediaRemoteSendCommandFn = @convention(c) (Int32, CFDictionary?) -> Bool
private typealias MediaRemoteGetIsPlayingFn = @convention(c) (DispatchQueue, @escaping @convention(block) (Bool) -> Void) -> Void

private let dockNotify: CoreDockSendNotificationFn? = {
    let path = "/System/Library/Frameworks/ApplicationServices.framework/Frameworks/HIServices.framework/HIServices"
    guard let handle = dlopen(path, RTLD_NOW), let symbol = dlsym(handle, "CoreDockSendNotification") else {
        log("command: CoreDockSendNotification unavailable; falling back to key injection")
        return nil
    }
    return unsafeBitCast(symbol, to: CoreDockSendNotificationFn.self)
}()

/// MediaRemote's pause command (1) is app-agnostic: it reaches whatever app
/// currently owns Now Playing, including third-party players that do not expose
/// AppleScript. The framework is private, so resolve it at runtime and tolerate
/// its absence.
private let mediaRemotePause: MediaRemoteSendCommandFn? = {
    let path = "/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote"
    guard let handle = dlopen(path, RTLD_NOW),
          let symbol = dlsym(handle, "MRMediaRemoteSendCommand") else {
        log("media: MediaRemote unavailable; cannot pause the remote player")
        return nil
    }
    return unsafeBitCast(symbol, to: MediaRemoteSendCommandFn.self)
}()

/// A pause command is only an acknowledgement that MediaRemote accepted the
/// command; the player stops asynchronously. Querying this lets the server keep
/// the output muted until the app actually reports paused, instead of unmuting
/// on the same runloop tick and leaking a short burst.
private let mediaRemoteGetIsPlaying: MediaRemoteGetIsPlayingFn? = {
    let path = "/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote"
    guard let handle = dlopen(path, RTLD_NOW),
          let symbol = dlsym(handle, "MRMediaRemoteGetNowPlayingApplicationIsPlaying") else {
        return nil
    }
    return unsafeBitCast(symbol, to: MediaRemoteGetIsPlayingFn.self)
}()

/// Locks the screen the same way ⌃⌘Q does (A-6). The symbol lives in the
/// private login framework, so resolve it at runtime and tolerate its absence:
/// a failed lock is a log line, never a session teardown. There is deliberately
/// no pmset display-sleep fallback — on the mini the display-sleep assertion is
/// held by caffeinate/boltkvm-server, and asleep ≠ locked anyway.
private typealias SACLockScreenImmediateFn = @convention(c) () -> Void

private let sacLockScreen: SACLockScreenImmediateFn? = {
    let path = "/System/Library/PrivateFrameworks/login.framework/login"
    guard let handle = dlopen(path, RTLD_NOW),
          let symbol = dlsym(handle, "SACLockScreenImmediate") else {
        log("lock: SACLockScreenImmediate unavailable; cannot lock the screen")
        return nil
    }
    return unsafeBitCast(symbol, to: SACLockScreenImmediateFn.self)
}()

/// Production lock closure handed to `Server` (injectable, so regression tests
/// never lock the machine running them).
func lockScreenImmediate() {
    guard let sacLockScreen else { return }
    log("lock: locking the screen via SACLockScreenImmediate")
    sacLockScreen()
}

private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func take() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

private func queryMediaPlaying() async -> Bool? {
    guard let query = mediaRemoteGetIsPlaying else { return nil }
    return await withCheckedContinuation { continuation in
        let once = ResumeOnce()
        let queue = DispatchQueue.global(qos: .userInitiated)
        query(queue) { playing in
            if once.take() { continuation.resume(returning: playing) }
        }
        queue.asyncAfter(deadline: .now() + 0.4) {
            if once.take() { continuation.resume(returning: nil) }
        }
    }
}

/// Wait until the Now Playing app reports stopped. A second poll after a short
/// settle avoids treating the first "no" as final while the player is still
/// draining its buffer. Returns false if MediaRemote cannot answer or the
/// timeout expires; the caller then keeps a conservative mute grace period.
func waitForMediaPause(timeout: TimeInterval = 1.5) async -> Bool {
    guard mediaRemoteGetIsPlaying != nil else {
        try? await Task.sleep(nanoseconds: 600_000_000)
        return false
    }
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if let playing = await queryMediaPlaying(), !playing {
            try? await Task.sleep(nanoseconds: 250_000_000)
            if let again = await queryMediaPlaying(), !again { return true }
        }
        try? await Task.sleep(nanoseconds: 80_000_000)
    }
    log("media: Now Playing still reports playing after pause timeout")
    return false
}

/// 屏幕上普通窗口的几何快照（排除本进程/桌面元素/过小的窗）。用于验证
/// Dock 私有通知是否真的产生了视觉效果——新系统上它们可能「返回成功但
/// 无任何视觉变化」（B1: expose.front 实测；27.2.1 的 showdesktop.set 同
/// 样如此，2026-12-08 双端实测），只看返回值会误判成功。
private func onScreenWindowGeometryExcludingOwnProcess() -> [CGRect]? {
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return nil }
    let ownPID = ProcessInfo.processInfo.processIdentifier
    return list.compactMap { entry in
        guard let pid = entry[kCGWindowOwnerPID as String] as? Int32, pid != ownPID,
              (entry[kCGWindowLayer as String] as? Int) == 0,
              let bounds = entry[kCGWindowBounds as String] as? [String: NSNumber] else { return nil }
        let frame = CGRect(x: bounds["X"]?.doubleValue ?? 0,
                           y: bounds["Y"]?.doubleValue ?? 0,
                           width: bounds["Width"]?.doubleValue ?? 0,
                           height: bounds["Height"]?.doubleValue ?? 0)
        guard frame.width >= 200, frame.height >= 120 else { return nil }
        return frame
    }.sorted { ($0.origin.x, $0.origin.y, $0.width, $0.height)
             < ($1.origin.x, $1.origin.y, $1.width, $1.height) }
}

/// 触发 Dock 私有通知后 0.45s 比对窗口几何：窗口纹丝不动说明通知被接受但
/// 无视觉效果，自动落到降级路径（合成快捷键）。异步执行，不阻塞命令分发。
private func runWithVisualVerification(label: String,
                                       primary: () -> Bool,
                                       fallback: @escaping () -> Void) {
    let before = onScreenWindowGeometryExcludingOwnProcess()
    guard primary() else { fallback(); return }
    DispatchQueue.global().asyncAfter(deadline: .now() + 0.45) {
        let after = onScreenWindowGeometryExcludingOwnProcess() ?? []
        if let before, before == after {
            log("command: \(label) dock notification accepted but had no visual effect; falling back to shortcut")
            fallback()
        }
    }
}

@discardableResult
private func sendDockNotification(_ name: String, argument: Int32 = 0) -> Bool {
    guard let dockNotify else { return false }
    let status = dockNotify(name as CFString, argument)
    if status != 0 { log("command: \(name) \(argument) returned \(status)") }
    return status == 0
}

/// `com.apple.showdesktop.awake` is a *toggle*: call it twice and the windows
/// come back, which reads as "the button did the wrong thing". The Dock also
/// understands `com.apple.showdesktop.set` with an explicit 1/0, measured on
/// macOS 15: set 1 twice keeps the desktop shown, set 0 restores the windows.
private func setDesktopShown(_ shown: Bool) -> Bool {
    let flag: Int32 = shown ? 1 : 0
    guard sendDockNotification("com.apple.showdesktop.set", argument: flag) else { return false }
    log("command: showDesktop set \(flag) via dock notification")
    return true
}

func performRemoteAction(_ action: RemoteAction) {
    switch action {
    case .missionControl:
        // expose.awake 在部分系统版本「接受但无效果」——验证级联兜底到 ⌃↑。
        runWithVisualVerification(label: "missionControl",
                                  primary: { sendDockNotification("com.apple.expose.awake") },
                                  fallback: { postShortcut(.missionControl) })
    case .appWindows:
        // B1 实测 expose.front 的 Dock 通知被接受但无视觉效果（App Exposé
        // 工具栏按钮因此移除）。合成 ⌃↓ 在补 SecondaryFn 位后与 ⌃←/→ 同族
        // 可用（2026-12-02 实测），直接走热键路径。
        postShortcut(.appWindows)
    case .showDesktop:
        // showdesktop.set 在 27.2.1 上返回成功但无视觉效果（2026-12-08 实
        // 测）——验证级联：窗口没动就落 F11 切换。
        runWithVisualVerification(label: "showDesktop",
                                  primary: { setDesktopShown(true) },
                                  fallback: { postShortcut(.showDesktop) })
    case .hideDesktop:
        // 同上；F11 本身是 toggle——主路径无效（桌面并未真的收起）时，
        // 一次 F11 切换正是「还原窗口」所需的效果。
        runWithVisualVerification(label: "hideDesktop",
                                  primary: { setDesktopShown(false) },
                                  fallback: { postShortcut(.showDesktop) })
    case .spaceLeft:
        postShortcut(.spaceLeft)
    case .spaceRight:
        postShortcut(.spaceRight)
    case .muteLocalOutput, .unmuteLocalOutput:
        // Handled by Server before this generic action dispatcher.
        return
    case .lockScreen:
        // Handled by Server's injected lock closure; this generic dispatcher
        // posts synthetic events, and screen lock is not one of those.
        return
    case .requestKeyframe:
        // Handled by Server's encoder state (force a keyframe on the next
        // captured frame); nothing to synthesise here.
        return
    case .pauseMedia:
        guard let mediaRemotePause else { return }
        // Pause is command 1; some players expose Stop (3) but not Pause.
        // Both satisfy "do not keep playing on a speaker nobody is using".
        var ok = mediaRemotePause(1, nil)
        if !ok { ok = mediaRemotePause(3, nil) }
        log(ok ? "media: paused the current Now Playing app" : "media: pause command was rejected")
    case .spotlight:
        // 聚焦搜索走 ⌘Space 合成热键；面板在 27 上由 WindowManager 进程承载
        // （layer 16 浮层——旧版归 Spotlight 进程，不能按 owner 找）。屏幕
        // 休眠时窗口的 onScreen 标记全为 false，所以扫全量窗口表而非
        // on-screen（2026-12-03 实测：休眠虚拟屏上 onScreenOnly 恒空，误判
        // "未出现"）。未检测到面板时退回 `open -a Spotlight`——27 的 launchd
        // 会报 RBSRequestError 5 拒绝拉起，但请求仍会唤醒面板（实测），留着
        // 兼容老系统。检测与兜底都异步执行，绝不阻塞注入主线程。
        postShortcut(.spotlight)
        DispatchQueue.global(qos: .userInitiated).async {
            if waitSpotlightPanel(seconds: 1.2) {
                log("command: spotlight panel visible")
            } else {
                log("command: spotlight panel not detected; trying open -a Spotlight")
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                p.arguments = ["-a", "Spotlight"]
                try? p.run()
                _ = waitSpotlightPanel(seconds: 1.5)
            }
        }
    }
}

/// 27 的 Spotlight 面板是 WindowManager 名下 layer ≥ 16 的浮层；屏幕休眠时
/// `onScreen` 标记不可靠，因此扫全量窗口表。通知横幅同属浮层层段，误报的
/// 代价只是跳过 `open -a` 兜底，可接受。
private func spotlightPanelDetected() -> Bool {
    guard let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else {
        return false
    }
    return list.contains {
        ($0[kCGWindowOwnerName as String] as? String) == "WindowManager"
            && ($0[kCGWindowLayer as String] as? Int).map { $0 >= 16 } == true
    }
}

private func waitSpotlightPanel(seconds: TimeInterval) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if spotlightPanelDetected() { return true }
        usleep(120_000)
    }
    return false
}

private enum Shortcut {
    case missionControl, showDesktop, appWindows, spaceLeft, spaceRight, spotlight

    var key: CGKeyCode {
        switch self {
        case .missionControl: return 126   // ↑
        case .appWindows: return 125       // ↓
        case .showDesktop: return 103      // F11
        case .spaceLeft: return 123        // ←
        case .spaceRight: return 124       // →
        case .spotlight: return 49         // Space
        }
    }

    /// Flags for the final keystroke. Arrows carry SecondaryFn (fn) — without
    /// that bit macOS 26/27 ignore the synthetic shortcut (Hammerspoon #1946,
    /// measured 2026-12-02 on 27.2.1). Spotlight is ⌘Space: command, no fn.
    var flags: CGEventFlags {
        switch self {
        case .missionControl, .appWindows, .spaceLeft, .spaceRight:
            return [.maskControl, .maskSecondaryFn]
        case .showDesktop:
            // F11 必须带 fn（SecondaryFn）位：不带时 27.2.1 无视合成 F11
            // （笔记本上裸 F11 还是音量键），「显示桌面」不触发。与箭头家族
            // 同根，见上方 2026-12-02 实测注释（2026-12-08 桌面按钮回归）。
            return [.maskSecondaryFn]
        case .spotlight:
            return [.maskCommand]
        }
    }

    /// The physical modifier key held before `key` (⌃ for the arrow family,
    /// ⌘ for Spotlight); nil when the shortcut has no modifier.
    var modifierKey: CGKeyCode? {
        switch self {
        case .missionControl, .appWindows, .spaceLeft, .spaceRight: return 59 // ⌃
        case .spotlight: return 55                                            // ⌘
        case .showDesktop: return nil
        }
    }

    var name: String {
        switch self {
        case .missionControl: return "missionControl ⌃↑"
        case .appWindows: return "appWindows ⌃↓"
        case .showDesktop: return "showDesktop F11"
        case .spaceLeft: return "spaceLeft ⌃←"
        case .spaceRight: return "spaceRight ⌃→"
        case .spotlight: return "spotlight ⌘Space"
        }
    }
}

private func postShortcut(_ shortcut: Shortcut) {
    let source = CGEventSource(stateID: .hidSystemState)

    if let modKey = shortcut.modifierKey,
       let down = CGEvent(keyboardEventSource: source, virtualKey: modKey, keyDown: true) {
        down.flags = shortcut.flags
        down.post(tap: .cghidEventTap)
    }

    if let keyDown = CGEvent(keyboardEventSource: source, virtualKey: shortcut.key, keyDown: true),
       let keyUp = CGEvent(keyboardEventSource: source, virtualKey: shortcut.key, keyDown: false) {
        keyDown.flags = shortcut.flags
        keyUp.flags = shortcut.flags
        keyDown.post(tap: .cghidEventTap)
        usleep(40_000)
        keyUp.post(tap: .cghidEventTap)
    }

    if let modKey = shortcut.modifierKey,
       let up = CGEvent(keyboardEventSource: source, virtualKey: modKey, keyDown: false) {
        up.flags = []
        up.post(tap: .cghidEventTap)
    }

    log("command: posted \(shortcut.name)")
}
