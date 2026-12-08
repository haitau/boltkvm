import Foundation
import AppKit
import CoreGraphics
import Darwin

/// macOS virtual key codes for the three hardware volume keys. When the client
/// is playing forwarded audio, these must adjust the controller's own output
/// instead of being sent to the controlled Mac; otherwise the remote HUD jumps
/// mute/100% while the user is only changing local headphone volume.
private let audioPassthroughVolumeKeys: Set<UInt16> = [0x48, 0x49, 0x4A]

private func inputTapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let refcon else { return Unmanaged.passUnretained(event) }
    let capture = Unmanaged<InputCapture>.fromOpaque(refcon).takeUnretainedValue()
    return capture.handle(type: type, event: event)
}

/// Captures local HID events and forwards them to the controlled Mac.
/// While active, all captured events are swallowed so the local Mac does not
/// also react (needed for ⌘Tab / ⌘Space / ⌃↑).
/// Input writes never run on the caller's thread. An event that has to wait for
/// the socket is already stale, so a full backlog drops it instead of freezing
/// the main thread (a single `send` can block for up to 2 s on SO_SNDTIMEO).
/// Release packets bypass the cap: dropping one would strand a key or button
/// down on the remote.
final class InputSender {
    private let transport: SessionTransport
    private let queue = DispatchQueue(label: "boltkvm.input.send", qos: .userInteractive)
    private let lock = NSLock()
    private var backlog = 0
    private let maxBacklog = 64
    var onError: ((Error) -> Void)?

    init(transport: SessionTransport) { self.transport = transport }

    func send(_ pkt: Data, critical: Bool = false) {
        lock.lock()
        if !critical && backlog >= maxBacklog {
            lock.unlock()
            return
        }
        backlog += 1
        lock.unlock()
        queue.async { [weak self] in
            guard let self else { return }
            defer {
                self.lock.lock()
                self.backlog -= 1
                self.lock.unlock()
            }
            do {
                try self.transport.send(pkt)
            } catch {
                // A closing session fails queued packets with EBADF/EPIPE; that
                // is the teardown itself, not an error worth a log line.
                switch (error as? POSIXError)?.code {
                case .EBADF, .EPIPE, .ECONNRESET, .ENOTCONN: return
                default: self.onError?(error)
                }
            }
        }
    }

    /// Semantic command (RemoteAction) over the same connection. Commands are
    /// tiny and losing one reads as "the shortcut did nothing", so they always
    /// bypass the backlog cap.
    func sendAction(_ action: RemoteAction) {
        send(packet(type: .command, payload: Data([action.rawValue])), critical: true)
    }
}

/// ⌃⌥←/⌃⌥→ 切换远端空间、⌃⌥↑ 远端调度中心、⌃⌥↓ 远端 App Exposé、
/// ⇧⌘Space 远端聚焦搜索；裸 ⌃箭头 与 ⌘Space 保持主控本机行为（窗口监听
/// 根本看不到系统热键——那个"盲区"是键盘切回主控的既定出口）。纯决策助手，
/// 窗口与 tap 两条捕获路径共用，测试无需真实事件即可钉住路由。
enum RemoteHotkeyTranslation {
    static let leftKey: UInt16 = 123
    static let rightKey: UInt16 = 124
    static let missionControlKey: UInt16 = 126
    static let appWindowsKey: UInt16 = 125
    static let spotlightKey: UInt16 = 49   // Space

    static func action(keyCode: UInt16, control: Bool, option: Bool,
                       command: Bool, shift: Bool) -> RemoteAction? {
        switch keyCode {
        case leftKey, rightKey, missionControlKey, appWindowsKey:
            guard control, option else { return nil }
            switch keyCode {
            case leftKey: return .spaceLeft
            case rightKey: return .spaceRight
            case missionControlKey: return .missionControl
            default: return .appWindows
            }
        case spotlightKey:
            // ⌘Space 是主控聚焦搜索的热键（盲区），远端入口用 ⇧⌘Space。
            guard command, shift else { return nil }
            return .spotlight
        default:
            return nil
        }
    }

    /// 调度中心 / App Exposé / 聚焦搜索是开合式覆盖层，按住不放重复触发
    /// 只会闪屏；空间切换则与原生热键一致，按住连续切。
    static func shouldFire(_ action: RemoteAction, isRepeat: Bool) -> Bool {
        if isRepeat { return action == .spaceLeft || action == .spaceRight }
        return true
    }
}

final class InputCapture {
    private let transport: SessionTransport
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var active = false
    private var sent = 0
    private var tapDisabled = 0
    private let statsLock = NSLock()
    private let displayBounds: CGRect
    private let tapLocation: CGEventTapLocation
    /// Playing forwarded audio: keep hardware volume keys local.
    private let audioSelected: Bool
    private lazy var sender: InputSender = {
        let sender = InputSender(transport: transport)
        sender.onError = { [weak self] error in
            log("input: send failed: \(error)")
            DispatchQueue.main.async { self?.stop() }
        }
        return sender
    }()

    /// Event types the tap subscribes to. Written as a list folded into a mask
    /// rather than one long `(1 << …) | (1 << …)` chain: with Swift 6.0/6.1
    /// (the toolchain GitHub's macos-15 runners ship) that chain makes the type
    /// checker give up with "unable to type-check this expression in reasonable
    /// time", while newer toolchains accept it in ~2 ms. Keep the literals out
    /// of the fold so the solver has nothing to disambiguate.
    static let capturedEventTypes: [CGEventType] = [
        .keyDown, .keyUp, .flagsChanged,
        .mouseMoved,
        .leftMouseDown, .leftMouseUp, .leftMouseDragged,
        .rightMouseDown, .rightMouseUp, .rightMouseDragged,
        .otherMouseDown, .otherMouseUp, .otherMouseDragged,
        .scrollWheel,
    ]

    /// One bit per event type in `capturedEventTypes`, fully typed as
    /// `CGEventMask` (UInt64) so no integer-literal overloading is involved.
    static let eventMask: CGEventMask = capturedEventTypes.reduce(into: CGEventMask(0)) { mask, type in
        mask |= CGEventMask(1) << CGEventMask(type.rawValue)
    }

    init(transport: SessionTransport, tapLocation: CGEventTapLocation = .cgSessionEventTap,
         audioSelected: Bool = false) {
        self.transport = transport
        self.audioSelected = audioSelected
        self.tapLocation = tapLocation
        self.displayBounds = CGDisplayBounds(CGMainDisplayID())
    }

    func start() -> Bool {
        guard CGPreflightListenEventAccess() else {
            log("input: listen-event access not granted (Input Monitoring)")
            return false
        }
        let mask = Self.eventMask

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: tapLocation,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: inputTapCallback,
            userInfo: refcon
        ) else {
            log("input: CGEvent.tapCreate failed (Accessibility?)")
            return false
        }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.tap = tap
        self.source = source
        active = true
        CGDisplayHideCursor(CGMainDisplayID())
        log("input: capture started tap=\(tapLocation == .cghidEventTap ? "hid" : "session") bounds=\(displayBounds)")
        return true
    }

    var sentEvents: Int {
        statsLock.lock(); defer { statsLock.unlock() }
        return sent
    }

    var tapDisabledCount: Int {
        statsLock.lock(); defer { statsLock.unlock() }
        return tapDisabled
    }

    func stop() {
        guard active else { return }
        active = false
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        }
        tap = nil
        source = nil
        CGDisplayShowCursor(CGMainDisplayID())
        log("input: capture stopped sent=\(sentEvents)")
    }

    fileprivate func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            // Counted so a long run can tell "the system killed the tap"
            // (lock screen / secure input / slow callback) from "no input happened".
            statsLock.lock(); tapDisabled += 1; statsLock.unlock()
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        guard active else { return Unmanaged.passUnretained(event) }
        if audioSelected, type == .keyDown || type == .keyUp {
            let code = UInt16(clamping: event.getIntegerValueField(.keyboardEventKeycode))
            if audioPassthroughVolumeKeys.contains(code) {
                return Unmanaged.passUnretained(event)
            }
        }

        // ⌃⌥⌘Q stops forwarding and quits the client.
        if type == .keyDown {
            let key = event.getIntegerValueField(.keyboardEventKeycode)
            let flags = event.flags
            if key == 12,
               flags.contains(.maskControl),
               flags.contains(.maskAlternate),
               flags.contains(.maskCommand) {
                stop()
                DispatchQueue.main.async { NSApp.terminate(nil) }
                return nil
            }
        }

        // ⌃⌥←/→ 切远端空间、⌃⌥↑ 开远端调度中心——语义命令，不转发裸键
        // （远端 Dock 无视缺 SecondaryFn 位的合成 ⌃箭头，2026-12-02 于
        // macOS 27.2.1 实测）。按下与抬起都本地吞掉；调度中心只在首按触发。
        if type == .keyDown || type == .keyUp,
           let action = RemoteHotkeyTranslation.action(
            keyCode: UInt16(event.getIntegerValueField(.keyboardEventKeycode)),
            control: event.flags.contains(.maskControl),
            option: event.flags.contains(.maskAlternate),
            command: event.flags.contains(.maskCommand),
            shift: event.flags.contains(.maskShift)) {
            let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            if type == .keyDown, RemoteHotkeyTranslation.shouldFire(action, isRepeat: isRepeat) {
                sender.sendAction(action)
                log("input: ⌃⌥hotkey → remote \(action)")
            }
            return nil
        }

        let loc = event.location
        let nx = displayBounds.width > 0 ? min(1, max(0, (loc.x - displayBounds.minX) / displayBounds.width)) : 0
        let ny = displayBounds.height > 0 ? min(1, max(0, (loc.y - displayBounds.minY) / displayBounds.height)) : 0

        var ev: InputEvent?
        switch type {
        case .keyDown, .keyUp:
            let key = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            let repeat_ = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            ev = InputEvent(type: type == .keyDown ? .keyDown : .keyUp,
                            keyCode: key, flags: event.flags.rawValue,
                            x: nx, y: ny, isRepeat: repeat_)
        case .flagsChanged:
            let key = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            ev = InputEvent(type: .flagsChanged, keyCode: key, flags: event.flags.rawValue, x: nx, y: ny)
        case .mouseMoved:
            ev = InputEvent(type: .mouseMoved, flags: event.flags.rawValue, x: nx, y: ny)
        case .leftMouseDown, .leftMouseUp, .leftMouseDragged,
             .rightMouseDown, .rightMouseUp, .rightMouseDragged,
             .otherMouseDown, .otherMouseUp, .otherMouseDragged:
            let map: [CGEventType: InputEventType] = [
                .leftMouseDown: .leftMouseDown, .leftMouseUp: .leftMouseUp, .leftMouseDragged: .leftMouseDragged,
                .rightMouseDown: .rightMouseDown, .rightMouseUp: .rightMouseUp, .rightMouseDragged: .rightMouseDragged,
                .otherMouseDown: .otherMouseDown, .otherMouseUp: .otherMouseUp, .otherMouseDragged: .otherMouseDragged,
            ]
            let button = UInt8(truncatingIfNeeded: event.getIntegerValueField(.mouseEventButtonNumber))
            let clickCount = UInt8(truncatingIfNeeded: max(1, event.getIntegerValueField(.mouseEventClickState)))
            ev = InputEvent(type: map[type] ?? .mouseMoved, flags: event.flags.rawValue,
                            x: nx, y: ny, button: button, clickCount: clickCount)
        case .scrollWheel:
            let dy = Double(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1))
            let dx = Double(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2))
            let phase = UInt8(truncatingIfNeeded: event.getIntegerValueField(.scrollWheelEventScrollPhase))
            let momentum = UInt8(truncatingIfNeeded: event.getIntegerValueField(.scrollWheelEventMomentumPhase))
            ev = InputEvent(type: .scroll, flags: event.flags.rawValue, x: nx, y: ny,
                            scrollX: dx, scrollY: dy, phase: phase, momentum: momentum)
        default:
            return Unmanaged.passUnretained(event)
        }

        guard let ev else { return Unmanaged.passUnretained(event) }
        let pkt = packet(type: .input, ptsMicros: Int64(Date().timeIntervalSince1970 * 1_000_000), payload: ev.encode())
        sender.send(pkt)
        statsLock.lock(); sent += 1; statsLock.unlock()
        return nil // swallow locally
    }
}

/// Windowed client used by the app. A local NSEvent monitor sees events
/// delivered to our own window, so forwarding needs no Input Monitoring grant
/// (TCC applies to the global tap below, which is what the CLI client uses).
/// Coordinates are normalised inside the view, which is what the remote screen
/// is mapped onto.
final class WindowInputCapture {
    private let transport: SessionTransport
    /// Playing forwarded audio: keep hardware volume keys local.
    private let audioSelected: Bool
    private lazy var sender: InputSender = {
        let sender = InputSender(transport: transport)
        sender.onError = { [weak self] error in
            log("input: send failed: \(error)")
            DispatchQueue.main.async { self?.stop() }
        }
        return sender
    }()
    private weak var view: NSView?
    /// Aspect ratio of the picture (letterboxed inside the view); nil before the
    /// first frame arrives, in which case the whole view is used.
    var aspectProvider: (() -> CGFloat)?
    private var monitor: Any?
    private var sent = 0
    /// Key codes whose keyDown we forwarded (and therefore swallowed). The
    /// matching keyUp must only be swallowed if we swallowed the keyDown —
    /// otherwise the local system is left with a keyDown and no release, which
    /// repeats the character forever (seen 2026-10-22: a stuck "aaaaa").
    private var forwardedKeys = Set<UInt16>()
    /// Modifier key codes forwarded as down and not yet released remotely.
    private var forwardedModifiers = Set<UInt16>()
    /// Mouse buttons forwarded as down and not yet released remotely.
    private var forwardedButtons = Set<UInt8>()
    /// Last position sent, reused when a release has to be sent from outside
    /// the picture (where there is no meaningful new position).
    private var lastPoint: (x: Double, y: Double) = (0.5, 0.5)
    /// 一次性诊断：确认键盘事件确实到达了本地 monitor（GUI 双击启动时
    /// stderr 不可见，走 NSLog 进统一日志）。
    private var loggedFirstKey = false

    /// AppKit modifier bits, keyed by the key code that carries them. They are
    /// the same bits as `CGEventFlags`, which is what goes over the wire.
    private static let modifierFlag: [UInt16: UInt64] = [
        55: 0x100000, 54: 0x100000,  // command (left/right)
        56: 0x020000, 60: 0x020000,  // shift
        57: 0x010000,                // caps lock (toggle, never "released")
        58: 0x080000, 61: 0x080000,  // option
        59: 0x040000, 62: 0x040000,  // control
    ]

    /// Caps lock is a toggle: sending a key-up would switch it back off on the
    /// remote, so it is never part of any release sweep.
    private static let toggleKey: UInt16 = 57

    init(transport: SessionTransport, view: NSView, audioSelected: Bool = false) {
        self.transport = transport
        self.view = view
        self.audioSelected = audioSelected
    }

    /// 输入转发计数，与 `transmit` 同步递增；路由测试用它断言“这一下点了
    /// 远端还是留在本机”。
    var forwardedEventCount: Int { sent }

    func start() -> Bool {
        guard view != nil else { return false }
        let mask: NSEvent.EventTypeMask = [
            .keyDown, .keyUp, .flagsChanged, .mouseMoved,
            .leftMouseDown, .leftMouseUp, .leftMouseDragged,
            .rightMouseDown, .rightMouseUp, .rightMouseDragged,
            .otherMouseDown, .otherMouseUp, .otherMouseDragged,
            .scrollWheel,
        ]
        monitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            guard let self else { return event }
            // Only the picture area belongs to the remote Mac. Everything else
            // (the HUD, the window title, menu shortcuts) has to keep working
            // locally, so those events pass through untouched.
            return self.route(event)
        }
        log("input: window monitor started (no TCC needed)")
        return true
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        // Release anything we may have left down, locally and on the remote.
        for code in forwardedKeys where code != Self.toggleKey {
            CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: false)?
                .post(tap: .cghidEventTap)
        }
        if !forwardedKeys.isEmpty { log("input: released \(forwardedKeys.count) held key(s)") }
        releaseRemoteOnStop()
        forwardedKeys.removeAll()
        forwardedModifiers.removeAll()
        forwardedButtons.removeAll()
        log("input: window monitor stopped sent=\(sent)")
    }

    private func transmit(_ ev: InputEvent) {
        let pkt = packet(type: .input,
                         ptsMicros: Int64(Date().timeIntervalSince1970 * 1_000_000),
                         payload: ev.encode())
        sender.send(pkt)
        sent += 1
        if sent % 60 == 0 { log("input: forwarded=\(sent)") }
    }

    /// Modifiers the local side has already released but the remote still holds
    /// (the release happened while the pointer was outside the picture).
    private func releaseStaleModifiers(flags: UInt64) {
        for code in forwardedModifiers where code != Self.toggleKey {
            guard let bit = Self.modifierFlag[code], flags & bit == 0 else { continue }
            forwardedModifiers.remove(code)
            forwardedKeys.remove(code)
            transmit(InputEvent(type: .keyUp, keyCode: code, flags: flags,
                                x: lastPoint.x, y: lastPoint.y))
        }
    }

    /// Give the remote every key/button we forwarded and never released.
    private func releaseForwardedState(flags: UInt64) {
        guard !forwardedKeys.isEmpty || !forwardedButtons.isEmpty else { return }
        let keys = forwardedKeys
        let modifiers = forwardedModifiers
        let buttons = forwardedButtons
        forwardedKeys.removeAll()
        forwardedModifiers.removeAll()
        forwardedButtons.removeAll()
        for code in keys where !modifiers.contains(code) {
            transmit(InputEvent(type: .keyUp, keyCode: code, flags: flags,
                                x: lastPoint.x, y: lastPoint.y))
        }
        for code in modifiers {
            transmit(InputEvent(type: .keyUp, keyCode: code, flags: flags,
                                x: lastPoint.x, y: lastPoint.y))
        }
        for button in buttons {
            let type: InputEventType = button == 0 ? .leftMouseUp : (button == 1 ? .rightMouseUp : .otherMouseUp)
            transmit(InputEvent(type: type, flags: flags, x: lastPoint.x, y: lastPoint.y, button: button))
        }
        log("input: released \(keys.count) key(s)/\(buttons.count) button(s) on leaving the picture")
    }

    /// Same release, best effort, when the session is torn down.
    private func releaseRemoteOnStop() {
        let flags: UInt64 = 0
        for code in forwardedKeys where code != Self.toggleKey {
            sender.send(packet(type: .input, ptsMicros: Int64(Date().timeIntervalSince1970 * 1_000_000),
                               payload: InputEvent(type: .keyUp, keyCode: code, flags: flags,
                                                   x: lastPoint.x, y: lastPoint.y).encode()), critical: true)
        }
        for button in forwardedButtons {
            let type: InputEventType = button == 0 ? .leftMouseUp : (button == 1 ? .rightMouseUp : .otherMouseUp)
            sender.send(packet(type: .input, ptsMicros: Int64(Date().timeIntervalSince1970 * 1_000_000),
                               payload: InputEvent(type: type, flags: flags,
                                                   x: lastPoint.x, y: lastPoint.y, button: button).encode()), critical: true)
        }
    }

    private func fittedRect(in bounds: CGRect, aspect: CGFloat) -> CGRect {
        guard aspect > 0.01, bounds.width > 0, bounds.height > 0 else { return bounds }
        let viewAspect = bounds.width / bounds.height
        if viewAspect > aspect {
            let w = bounds.height * aspect
            return CGRect(x: bounds.midX - w / 2, y: bounds.minY, width: w, height: bounds.height)
        }
        let h = bounds.width / aspect
        return CGRect(x: bounds.minX, y: bounds.midY - h / 2, width: bounds.width, height: h)
    }

    /// Event routing: return nil when the event was forwarded to the remote
    /// Mac (and must be swallowed locally), or the event itself when it stays
    /// local. Internal rather than private so the routing tests can drive it
    /// with synthesized events.
    func route(_ event: NSEvent) -> NSEvent? {
        // Escape hatch: ⌃⌥⌘Q always reaches the local Mac (disconnect + quit).
        if event.type == .keyDown,
           event.keyCode == 12,
           event.modifierFlags.contains([.control, .option, .command]) {
            stop()
            DispatchQueue.main.async { NSApp.terminate(nil) }
            return nil
        }
        guard let view, let window = view.window else { return event }
        // Local monitors receive events for every window in the app, including
        // the popups we open (快捷键说明). Never let an event that AppKit has
        // already routed to another window fall through to the video hit test:
        // treating it as a picture click is exactly the old "click-through" bug.
        if let eventWindow = event.window, eventWindow !== window {
            return event
        }
        // The first click on an inactive window belongs to AppKit (activate the
        // window), not to the remote Mac. Forwarding it would make that click
        // act on the remote app instead.
        if event.type == .leftMouseDown || event.type == .rightMouseDown || event.type == .otherMouseDown,
           !window.isKeyWindow {
            window.makeKeyAndOrderFront(nil)
            return event
        }

        // Keyboard follows keyboard focus, not the pointer. Gating keyDown on
        // "pointer inside the picture" (as the unified hit test did since T3)
        // made typing die whenever the mouse parked on a second display, the
        // dock or a black bar: the server logged mouse events but keys=0
        // (2026-12-08, 双端实测). Keys only need our window to be the key
        // window — the local monitor by construction sees only this app's
        // events, and the popup-window check above keeps HUD panels local.
        // Coordinates: reuse lastPoint (the last in-picture position); a key
        // event's locationInWindow is wherever the mouse happens to be and
        // must not move the remote pointer or the picture-relative origin.
        if event.type == .keyDown || event.type == .keyUp || event.type == .flagsChanged {
            // 键盘焦点守卫（2026-12-08 二轮审计 P1）：键盘焦点在别的窗口时，
            // keyDown / flagsChanged 属于持焦窗口，放行本地、绝不转发——否则
            // 用户在本地其他窗口打字，远端却同步收到按键。唯一的例外是已
            // 转发 keyDown 的成对 keyUp：那个 keyDown 当时被本地吞掉、已经
            // 发给了远端，切焦瞬间的 keyUp 若也被丢掉，远端会一直卡着这颗
            // 键（直到下一次全量释放扫描才有机会解）。成对转发并清理集合，
            // 本地同样吞掉，与 key 窗口路径保持事件流配平。
            guard window.isKeyWindow else {
                if event.type == .keyUp, forwardedKeys.remove(event.keyCode) != nil {
                    forwardedModifiers.remove(event.keyCode)
                    transmit(InputEvent(type: .keyUp, keyCode: event.keyCode,
                                        flags: UInt64(event.modifierFlags.rawValue),
                                        x: lastPoint.x, y: lastPoint.y))
                    return nil
                }
                return event
            }
            // Hardware volume keys are the one exception: with forwarded
            // audio, the controller's own output is what the user hears.
            if audioSelected, event.type != .flagsChanged,
               audioPassthroughVolumeKeys.contains(event.keyCode) {
                return event
            }
            // ⌃⌥←/→ 切远端空间、⌃⌥↑/↓ 调度中心/App Exposé、⇧⌘Space 聚焦搜索
            // ——语义命令，不转发裸键（远端 Dock 无视缺 SecondaryFn 位的合成
            // ⌃箭头，2026-12-02 实测）。按下与抬起都本地吞掉；覆盖层只在首按触发。
            if event.type != .flagsChanged,
               let action = RemoteHotkeyTranslation.action(
                keyCode: event.keyCode,
                control: event.modifierFlags.contains(.control),
                option: event.modifierFlags.contains(.option),
                command: event.modifierFlags.contains(.command),
                shift: event.modifierFlags.contains(.shift)) {
                if event.type == .keyDown,
                   RemoteHotkeyTranslation.shouldFire(action, isRepeat: event.isARepeat) {
                    sender.sendAction(action)
                    log("input: ⌃⌥hotkey → remote \(action)")
                }
                return nil
            }
            let flags = UInt64(event.modifierFlags.rawValue)
            releaseStaleModifiers(flags: flags)
            switch event.type {
            case .keyDown:
                forwardedKeys.insert(event.keyCode)
                if Self.modifierFlag[event.keyCode] != nil { forwardedModifiers.insert(event.keyCode) }
                if !loggedFirstKey {
                    loggedFirstKey = true
                    NSLog("BoltKVM input: first keyDown forwarded (keyCode=%d isKey=%@)",
                          Int(event.keyCode), window.isKeyWindow ? "y" : "n")
                }
                transmit(InputEvent(type: .keyDown, keyCode: event.keyCode, flags: flags,
                                    x: lastPoint.x, y: lastPoint.y, isRepeat: event.isARepeat))
            case .keyUp:
                // Only swallow the release of a key we actually captured.
                guard forwardedKeys.remove(event.keyCode) != nil else { return event }
                forwardedModifiers.remove(event.keyCode)
                transmit(InputEvent(type: .keyUp, keyCode: event.keyCode, flags: flags,
                                    x: lastPoint.x, y: lastPoint.y))
            default:
                if let bit = Self.modifierFlag[event.keyCode], flags & bit != 0 {
                    forwardedModifiers.insert(event.keyCode)
                    forwardedKeys.insert(event.keyCode)
                } else {
                    forwardedModifiers.remove(event.keyCode)
                    forwardedKeys.remove(event.keyCode)
                }
                transmit(InputEvent(type: .flagsChanged, keyCode: event.keyCode, flags: flags,
                                    x: lastPoint.x, y: lastPoint.y))
            }
            return nil
        }
        // "Does this event belong to the remote picture or to local chrome" is
        // a plain hit test on the event's own location. Fullscreen has no
        // separate toolbar band any more: the picture always fills the window
        // and the HUD floats above it, so a hit on the visible HUD (or any of
        // its subviews) stays local, and everything landing inside the picture
        // forwards. No screen-coordinate offsets are involved.
        let inWindow = event.locationInWindow
        let root = window.contentView?.superview ?? window.contentView
        let hit = root?.hitTest(inWindow)
        let flags = UInt64(event.modifierFlags.rawValue)
        if let hud = FullScreenHUDView.current, hud.isShown,
           hit === hud || hit?.isDescendant(of: hud) == true {
            if event.type == .leftMouseDown {
                log("input: HUD click kept local")
            }
            releaseForwardedState(flags: flags)
            return event
        }
        let inVideo = hit === view || hit?.isDescendant(of: view) == true
        let point = view.convert(inWindow, from: nil)
        // The picture is centred with black bars, so map only inside the picture:
        // clicks on a bar belong to nobody and are passed through.
        let fit = fittedRect(in: view.bounds, aspect: aspectProvider?() ?? 0)
        if !inVideo || !fit.contains(point) {
            // The pointer left the picture. Anything we forwarded and never saw
            // the release for stays down on the remote, and a stuck ⌃ turns the
            // next plain click into a control-click — i.e. a right click. Hand
            // everything back instead of dropping the release.
            releaseForwardedState(flags: flags)
            return event
        }
        // Hardware volume keys and ⌃⌥ semantic hotkeys are handled in the
        // keyboard branch above, before the pointer gate: keys must not
        // depend on where the mouse is.
        var nx = Double((point.x - fit.minX) / max(1, fit.width))
        var ny = Double((point.y - fit.minY) / max(1, fit.height))
        if !view.isFlipped { ny = 1 - ny }
        nx = min(1, max(0, nx)); ny = min(1, max(0, ny))
        // A release that happened while the pointer was elsewhere never reached
        // the remote; correcting before this event keeps state in sync.
        releaseStaleModifiers(flags: flags)

        func send(_ ev: InputEvent) {
            var e = ev
            e.x = nx
            e.y = ny
            lastPoint = (nx, ny)
            transmit(e)
        }

        switch event.type {
        case .mouseMoved:
            send(InputEvent(type: .mouseMoved, flags: flags, x: nx, y: ny))
        case .leftMouseDown, .leftMouseUp, .leftMouseDragged,
             .rightMouseDown, .rightMouseUp, .rightMouseDragged,
             .otherMouseDown, .otherMouseUp, .otherMouseDragged:
            let map: [NSEvent.EventType: InputEventType] = [
                .leftMouseDown: .leftMouseDown, .leftMouseUp: .leftMouseUp, .leftMouseDragged: .leftMouseDragged,
                .rightMouseDown: .rightMouseDown, .rightMouseUp: .rightMouseUp, .rightMouseDragged: .rightMouseDragged,
                .otherMouseDown: .otherMouseDown, .otherMouseUp: .otherMouseUp, .otherMouseDragged: .otherMouseDragged,
            ]
            if let t = map[event.type] {
                let button = UInt8(truncatingIfNeeded: event.buttonNumber)
                let clickCount = UInt8(truncatingIfNeeded: max(1, event.clickCount))
                if event.type == .leftMouseDown || event.type == .rightMouseDown || event.type == .otherMouseDown {
                    forwardedButtons.insert(button)
                } else {
                    forwardedButtons.remove(button)
                }
                send(InputEvent(type: t, flags: flags, x: nx, y: ny, button: button,
                                clickCount: clickCount))
            }
        case .scrollWheel:
            send(InputEvent(type: .scroll, flags: flags, x: nx, y: ny,
                            scrollX: Double(event.scrollingDeltaX),
                            scrollY: Double(event.scrollingDeltaY),
                            phase: UInt8(truncatingIfNeeded: event.phase.rawValue),
                            momentum: UInt8(truncatingIfNeeded: event.momentumPhase.rawValue)))
        default:
            break
        }
        // Swallow what we forwarded: the local Mac must not react to keys that
        // were meant for the remote one.
        return nil
    }
}
