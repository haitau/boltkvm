import Foundation

/// 被控端会话档位。把过去只能 `defaults write` 的 codec/quality 组合收敛成
/// 三个可见选项；Auto 为项目默认（0.30.1 起 auto-hybrid-prores + 真像素，
/// ADR-0007）。档位只决定传给 helper 的 codec 与虚拟流质量，传输仍由既有
/// 连接逻辑选择。
enum SessionProfile: String, CaseIterable, Identifiable, Hashable {
    case auto
    case quality
    case latency

    var id: String { rawValue }

    var localizationKey: String {
        switch self {
        case .auto: return "server.panel.profile.auto"
        case .quality: return "server.panel.profile.quality"
        case .latency: return "server.panel.profile.latency"
        }
    }

    var detailKey: String {
        switch self {
        case .auto: return "server.panel.profile.auto.detail"
        case .quality: return "server.panel.profile.quality.detail"
        case .latency: return "server.panel.profile.latency.detail"
        }
    }
}

struct SessionProfileConfig: Equatable {
    let codec: VideoCodec
    let codecName: String
    let quality: String
}

enum SessionProfileResolver {
    /// Auto = 当前稳妥默认；Quality = 无损脏块 + ProRes 回退（4:4:4）；
    /// Latency = 脏矩形 LZ4 + HEVC 回退 + 限宽流。
    static func config(for profile: SessionProfile) -> SessionProfileConfig {
        switch profile {
        case .auto:
            return SessionProfileConfig(codec: .autoHybridProRes, codecName: "auto-hybrid-prores", quality: "pixel")
        case .quality:
            return SessionProfileConfig(codec: .hybridProRes, codecName: "hybrid-prores", quality: "pixel")
        case .latency:
            return SessionProfileConfig(codec: .hybrid444, codecName: "hybrid", quality: "standard")
        }
    }

    /// 从既有偏好反推档位，保证升级后旧配置在面板里显示成它实际所在的档；
    /// 旧默认组合（prores+pixel）仍映射 Auto 以保显示连续，重新选档才写入
    /// 新默认 codec；非常规组合落回 Auto（但不会被自动改写，直到用户主动选档）。
    static func profile(codec: String, quality: String) -> SessionProfile? {
        switch (codec, quality) {
        case ("auto-hybrid-prores", "pixel"): return .auto
        case ("prores", "pixel"): return .auto
        case ("hybrid-prores", "pixel"): return .quality
        case ("hybrid", "standard"): return .latency
        default: return nil
        }
    }

    /// 面板展示口径：实际 codec/quality 不在三档内（gpu-raw、hevc 或混搭
    /// quality 等 `defaults` 高级入口）时返回「高级模式」摘要，面板不得把
    /// 它显示成 Auto（用户会误以为当前就是 auto-hybrid-prores）。
    static func display(codec: String, quality: String) -> (profile: SessionProfile?, advancedLabel: String?) {
        if let profile = profile(codec: codec, quality: quality) {
            return (profile, nil)
        }
        return (nil, "\(codec) / \(quality)")
    }

    /// 质量菜单直改 standard/pixel 后重算档位：与 `profile(codec:quality:)`
    /// 同一映射，能落进三档就返回 rawValue（面板继续显示真实档位）；
    /// 非常规组合（gpu-raw 等高级 codec）返回 nil，调用方据此清除显式
    /// 档位，让面板回退到 codec/quality 推断。
    static func profileAfterQualityChange(codec: String, quality: String) -> String? {
        profile(codec: codec, quality: quality)?.rawValue
    }
}
