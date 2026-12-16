import CoreGraphics
import Foundation

/// Unicode 提交文本的 command 载荷编解码：`[action, flags(8B BE), UTF-8 text]`。
/// command 包走既有 `.command`（type 10），不引入新包类型；旧端读到未知
/// action 会忽略，不会破坏现有会话。
enum UnicodeTextWire {
    static let maxTextBytes = 64 << 10

    static func makePayload(_ text: String, flags: UInt64) -> Data? {
        let bytes = text.utf8.count
        guard !text.isEmpty, bytes <= maxTextBytes else { return nil }
        var d = Data(capacity: 9 + bytes)
        d.append(RemoteAction.unicodeText.rawValue)
        d.appendUInt64BE(flags)
        d.append(contentsOf: text.utf8)
        return d
    }

    static func parse(_ payload: Data) -> (text: String, flags: UInt64)? {
        // fail-closed：command 包里别的 action 绝不能被误当成文本注入，
        // 载荷上限也要与发送侧一致（防畸形大包占用解码线程）。
        guard payload.count > 9, payload.count <= 9 + maxTextBytes,
              payload[payload.startIndex] == RemoteAction.unicodeText.rawValue else { return nil }
        let flags = payload.readUInt64BE(payload.startIndex + 1)
        let text = String(decoding: payload.dropFirst(9), as: UTF8.self)
        guard !text.isEmpty else { return nil }
        return (text, flags)
    }
}

/// 把已提交（committed）文本切成 CGEvent 可注入的 UTF-16 块。
///
/// `CGEventKeyboardSetUnicodeString` 的稳妥上限是 20 个 UTF-16 码元；按码元
/// 切块时必须避开代理对（emoji / 部分中文扩展区），否则单块会以半个代理
/// 结尾、目标 App 收到 U+FFFD。这里只在切点落在「高代理 + 低代理」之间时
/// 把当前块缩短一个码元。
enum UnicodeTextChunker {
    static let maxUnitsPerEvent = 20

    static func chunks(_ text: String, maxUnits: Int = maxUnitsPerEvent) -> [[UInt16]] {
        guard maxUnits >= 2 else { return [] }
        let units = Array(text.utf16)
        guard !units.isEmpty else { return [] }
        var out: [[UInt16]] = []
        var i = 0
        while i < units.count {
            let remaining = units.count - i
            var take = min(maxUnits, remaining)
            if i + take < units.count,
               isHighSurrogate(units[i + take - 1]), isLowSurrogate(units[i + take]) {
                take -= 1
            }
            out.append(Array(units[i..<(i + take)]))
            i += take
        }
        return out
    }

    private static func isHighSurrogate(_ u: UInt16) -> Bool { u >= 0xD800 && u <= 0xDBFF }
    private static func isLowSurrogate(_ u: UInt16) -> Bool { u >= 0xDC00 && u <= 0xDFFF }
}

/// 在被控端把文本作为 Unicode 键盘事件投递到 HID 流（不碰剪贴板）。
/// `.cghidEventTap` 的 post 需要系统辅助功能 / PostEvent 授权：未授权时事件
/// 会被静默丢弃，因此调用方应确保被控端已授予对应权限（doctor 可预检）。
/// 每块发一对 keyDown/keyUp，flags 沿用主控端当时持有的修饰键。
func postUnicodeText(_ text: String, flags: UInt64) {
    let blocks = UnicodeTextChunker.chunks(text)
    guard !blocks.isEmpty else { return }
    DispatchQueue.main.async {
        let eventFlags = CGEventFlags(rawValue: flags)
        for block in blocks {
            guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else {
                continue
            }
            down.flags = eventFlags
            up.flags = eventFlags
            var units = block
            down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }
    }
}
