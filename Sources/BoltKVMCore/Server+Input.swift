import Foundation
import CoreGraphics

/// 输入注入：把客户端发来的 InputEvent 重放为 HID 事件——修饰键双边状态机、
/// 点击序、滚动相位；断连时全量释放防止按键卡死。performRemote（系统快捷键
/// 动作）同属 HID 注入一侧。从 Server.swift 拆出（硬伤 1 大文件拆分，纯搬移）。
extension Server {
    /// A client that goes away mid-chord leaves the remote with the key or
    /// button still down (clicks then behave as drags, and a stuck ⌃ turns the
    /// next click into a right click). Release everything we may have posted.
    func releaseInjectedInput() {
        injectLock.lock()
        defer { injectLock.unlock() }
        let point = lastMousePoint ?? CGPoint(x: displayBounds.midX, y: displayBounds.midY)
        // Release the keys we actually pressed (either hand), not just the left
        // ones: a right ⌘ held at disconnect would stay down otherwise.
        var keys = heldModifiers
        keys.formUnion(pressedKeys)
        if keys.isEmpty { keys = Set<CGKeyCode>([55, 56, 58, 59]) }
        for code in keys {
            guard let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) else { continue }
            e.flags = []
            e.post(tap: .cghidEventTap)
        }
        heldModifiers.removeAll()
        pressedKeys.removeAll()
        injectedFlags = 0
        let ups: [(CGEventType, CGMouseButton)] = [
            (.leftMouseUp, .left), (.rightMouseUp, .right), (.otherMouseUp, .center),
        ]
        for (type, button) in ups {
            CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: button)?
                .post(tap: .cghidEventTap)
        }
    }

    /// System-UI actions: post the shortcut into the HID stream (no TCC needed).
    func performRemote(_ action: RemoteAction) {
        log("command: \(action)")
        DispatchQueue.main.async {
            performRemoteAction(action)
        }
    }

    /// Modifier key codes and their bit in the flags word (both sides of the
    /// keyboard: left control and right control set the same bit).
    private static let modifierKeys: [(key: CGKeyCode, bit: UInt64)] = [
        (55, 0x100000), (54, 0x100000),  // command
        (56, 0x020000), (60, 0x020000),  // shift
        (58, 0x080000), (61, 0x080000),  // option
        (59, 0x040000), (62, 0x040000),  // control
    ]

    /// One key per bit, used when the client reports a bit we are not holding.
    private static let canonicalModifiers: [(key: CGKeyCode, bit: UInt64)] = [
        (55, 0x100000), (56, 0x020000), (58, 0x080000), (59, 0x040000),
    ]

    private func modifierBit(of key: CGKeyCode) -> UInt64 {
        Self.modifierKeys.first { $0.key == key }?.bit ?? 0
    }

    private func postModifier(_ key: CGKeyCode, down: Bool, flags: UInt64) {
        guard let e = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down) else { return }
        e.flags = CGEventFlags(rawValue: flags)
        e.post(tap: .cghidEventTap)
    }

    /// Make the remote's held modifiers match the flags the client had when it
    /// sent this event. A plain left click must not arrive as a control-click
    /// (which macOS shows as a right click) just because a key-up went missing;
    /// the same sync makes ⌘-click and ⇧-click behave like they did locally.
    private func syncModifiers(to flags: UInt64) {
        let mask: UInt64 = 0x1F0000  // cmd/shift/caps/option/control
        let want = flags & mask
        for key in Array(heldModifiers) {
            let bit = modifierBit(of: key)
            if bit == 0 || want & bit == 0 {
                postModifier(key, down: false, flags: want)
                heldModifiers.remove(key)
            }
        }
        for (key, bit) in Self.canonicalModifiers where want & bit != 0 {
            if !heldModifiers.contains(where: { modifierBit(of: $0) == bit }) {
                postModifier(key, down: true, flags: want)
                heldModifiers.insert(key)
            }
        }
        injectedFlags = (injectedFlags & ~mask) | want
    }

    /// Record a modifier key we injected directly (flagsChanged/keyDown path).
    private func noteModifierKey(_ key: CGKeyCode, flags: UInt64) {
        let bit = modifierBit(of: key)
        guard bit != 0 else { return }
        if flags & bit != 0 { heldModifiers.insert(key) } else { heldModifiers.remove(key) }
    }

    func inject(_ ev: InputEvent) {
        injectLock.lock()
        defer { injectLock.unlock() }
        // A late event after the disconnect release would leave the key down
        // with no later sweep to fix it.
        guard !isDisconnected else { return }
        let p = CGPoint(
            x: displayBounds.minX + ev.x * displayBounds.width,
            y: displayBounds.minY + ev.y * displayBounds.height
        )
        inputCount += 1
        lastMousePoint = p
        if ev.type == .keyDown || ev.type == .keyUp || ev.type == .flagsChanged { keyCount += 1 }
        if inputCount % 120 == 0 { log("input events=\(inputCount) keys=\(keyCount)") }

        switch ev.type {
        case .keyDown, .keyUp:
            syncModifiers(to: ev.flags)
            let code = CGKeyCode(ev.keyCode)
            guard let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: ev.type == .keyDown) else { return }
            e.flags = CGEventFlags(rawValue: ev.flags)
            if ev.isRepeat { e.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
            e.post(tap: .cghidEventTap)
            if ev.type == .keyDown { pressedKeys.insert(code) } else { pressedKeys.remove(code) }
        case .flagsChanged:
            guard let e = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(ev.keyCode), keyDown: true) else { return }
            e.type = .flagsChanged
            e.flags = CGEventFlags(rawValue: ev.flags)
            e.post(tap: .cghidEventTap)
            injectedFlags = ev.flags
            noteModifierKey(CGKeyCode(ev.keyCode), flags: ev.flags)
        case .mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDragged,
             .rightMouseDown, .rightMouseUp, .rightMouseDragged,
             .otherMouseDown, .otherMouseUp, .otherMouseDragged:
            let type: CGEventType
            let button: CGMouseButton
            switch ev.type {
            case .mouseMoved: type = .mouseMoved; button = .left
            case .leftMouseDown: type = .leftMouseDown; button = .left
            case .leftMouseUp: type = .leftMouseUp; button = .left
            case .leftMouseDragged: type = .leftMouseDragged; button = .left
            case .rightMouseDown: type = .rightMouseDown; button = .right
            case .rightMouseUp: type = .rightMouseUp; button = .right
            case .rightMouseDragged: type = .rightMouseDragged; button = .right
            case .otherMouseDown: type = .otherMouseDown; button = .center
            case .otherMouseUp: type = .otherMouseUp; button = .center
            case .otherMouseDragged: type = .otherMouseDragged; button = .center
            default: return
            }
            syncModifiers(to: ev.flags)
            guard let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: button) else { return }
            e.setIntegerValueField(.mouseEventButtonNumber, value: Int64(ev.button))
            e.flags = CGEventFlags(rawValue: ev.flags)
            if ev.type != .mouseMoved && ev.type != .leftMouseDragged && ev.type != .rightMouseDragged && ev.type != .otherMouseDragged {
                // A double-click is two down/up pairs; the second pair must carry
                // click state 2 or the remote app sees two single clicks.
                e.setIntegerValueField(.mouseEventClickState, value: Int64(max(1, ev.clickCount)))
            }
            e.post(tap: .cghidEventTap)
        case .scroll:
            scrollCount += 1
            if scrollCount <= 10 { log("scroll \(scrollCount) phase=\(ev.phase) momentum=\(ev.momentum) dx=\(ev.scrollX) dy=\(ev.scrollY)") }
            let dy = Int32(max(-1_000_000, min(1_000_000, ev.scrollY)))
            let dx = Int32(max(-1_000_000, min(1_000_000, ev.scrollX)))
            guard let e = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) else { return }
            e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            e.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(ev.phase))
            e.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(ev.momentum))
            e.post(tap: .cghidEventTap)
        }
    }
}
