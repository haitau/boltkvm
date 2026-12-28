import Foundation

/// 环境变量门控的阶段日志：`BOLTKVM_QUIC_TRACE=1` 时输出
/// `quic-trace:` 行，覆盖 listener 状态/连接处理器、engine adopt、
/// 四条流标签登记与 waitConnection 结果。用于定位回环测试在
/// accept → inboundStreams → readyQueue 链路上的超时卡点。
/// 关闭时为零日志、零字符串构造。
enum QUICTrace {
    static let enabled = ProcessInfo.processInfo.environment["BOLTKVM_QUIC_TRACE"] == "1"

    static func emit(_ message: @autoclosure () -> String) {
        guard enabled else { return }
        log("quic-trace: \(message())")
    }
}
