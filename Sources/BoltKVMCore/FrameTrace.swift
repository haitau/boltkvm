import Foundation
import Darwin

/// 同帧跨进程逐帧 trace。
///
/// `BOLTKVM_FRAME_TRACE=<path>` 时开启：服务端与客户端各自把同一帧（pts =
/// 服务端采集 wall time，微秒）的分段耗时以 JSONL 追加到该文件；由
/// `scripts/frame-trace-join.py` 按 pts join 出逐帧「采集→编码→入队→发送→
/// 收包→解码→上屏」分段。默认关闭（静态 shared 判断 nil 即返回，热路径无
/// 额外开销）。
///
/// 两个进程可能写同一文件：用 O_APPEND 打开、每行一次 write(2)，内核保证
/// 追加写入的偏移原子性，行不会互相覆盖。
final class FrameTrace: @unchecked Sendable {
    static let shared = FrameTrace(environment: ProcessInfo.processInfo.environment)

    private let handle: FileHandle?
    private let lock = NSLock()

    init(path: String?) {
        guard let path, !path.isEmpty else { handle = nil; return }
        let fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        if fd >= 0 {
            handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        } else {
            handle = nil
            log("frame-trace: cannot open \(path) (errno \(errno))")
        }
    }

    convenience init(environment: [String: String]) {
        self.init(path: environment["BOLTKVM_FRAME_TRACE"])
    }

    var isEnabled: Bool { handle != nil }

    /// 追加一行 JSONL。`fields` 的值须是 JSONSerialization 可编码的类型。
    func record(_ role: String, _ event: String, pts: Int64, _ fields: [String: Any] = [:]) {
        guard let handle else { return }
        var obj: [String: Any] = ["role": role, "event": event, "pts": pts]
        for (k, v) in fields { obj[k] = v }
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else { return }
        lock.lock()
        defer { lock.unlock() }
        try? handle.write(contentsOf: data + Data([0x0A]))
    }
}
