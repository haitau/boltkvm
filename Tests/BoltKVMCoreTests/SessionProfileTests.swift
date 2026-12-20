import XCTest
@testable import BoltKVMCore

/// GUI 三档配置：档位 → codec/quality 映射、与 CLI 名称互通、旧偏好反推。
final class SessionProfileTests: XCTestCase {
    func testAutoKeepsCurrentDefault() {
        let c = SessionProfileResolver.config(for: .auto)
        XCTAssertEqual(c.codec, .autoHybridProRes)
        XCTAssertEqual(c.codecName, "auto-hybrid-prores")
        XCTAssertEqual(c.quality, "pixel", "Auto 不改变既有 pixel 默认")
    }

    func testQualityAndLatencyProfiles() {
        let q = SessionProfileResolver.config(for: .quality)
        XCTAssertEqual(q.codec, .hybridProRes)
        XCTAssertEqual(q.codecName, "hybrid-prores")
        XCTAssertEqual(q.quality, "pixel")
        let l = SessionProfileResolver.config(for: .latency)
        XCTAssertEqual(l.codec, .hybrid444)
        XCTAssertEqual(l.codecName, "hybrid")
        XCTAssertEqual(l.quality, "standard")
    }

    func testEveryProfileCodecNameParsesBack() {
        for profile in SessionProfile.allCases {
            let config = SessionProfileResolver.config(for: profile)
            XCTAssertEqual(CLI.parseCodecName(config.codecName), config.codec,
                           "\(profile) 的 codecName 必须能透传 helper")
        }
    }

    /// 改端口/分辨率不得覆写通过 defaults write 选的高级 codec。
    /// 这条不变量靠 ServerSettingsModel 的两条独立写回路径保证。
    func testPortChangeNeverOverwritesAdvancedCodec() {
        let d = UserDefaults.standard
        let keys = ["server.codec", "server.quality", "server.sessionProfile",
                    "server.port", "server.displaySize"]
        var saved: [String: Any?] = [:]
        for key in keys { saved[key] = d.object(forKey: key) }
        defer {
            for (key, value) in saved {
                if let value { d.set(value, forKey: key) } else { d.removeObject(forKey: key) }
            }
        }

        d.set("gpu-raw", forKey: "server.codec")
        d.set("pixel", forKey: "server.quality")
        d.removeObject(forKey: "server.sessionProfile")
        let model = ServerSettingsModel(server: nil)
        model.reload()
        model.portText = "7777"
        model.settingsChanged()

        XCTAssertEqual(Prefs.serverCodec, "gpu-raw", "改端口不得抹掉高级 codec")
        XCTAssertEqual(Prefs.serverQuality, "pixel")
        XCTAssertNil(Prefs.serverSessionProfile, "未主动选档位时不应写入档位偏好")
        XCTAssertEqual(Prefs.serverPort, 7777)
    }

    func testProfileChangeWritesCodecAndQuality() {
        let d = UserDefaults.standard
        let keys = ["server.codec", "server.quality", "server.sessionProfile"]
        var saved: [String: Any?] = [:]
        for key in keys { saved[key] = d.object(forKey: key) }
        defer {
            for (key, value) in saved {
                if let value { d.set(value, forKey: key) } else { d.removeObject(forKey: key) }
            }
        }

        let model = ServerSettingsModel(server: nil)
        model.sessionProfile = .latency
        model.profileChanged()
        XCTAssertEqual(Prefs.serverSessionProfile, "latency")
        XCTAssertEqual(Prefs.serverCodec, "hybrid")
        XCTAssertEqual(Prefs.serverQuality, "standard")
    }

    func testDetectProfileFromLegacyPrefs() {
        XCTAssertEqual(SessionProfileResolver.profile(codec: "auto-hybrid-prores", quality: "pixel"), .auto)
        XCTAssertEqual(SessionProfileResolver.profile(codec: "prores", quality: "pixel"), .auto)
        XCTAssertEqual(SessionProfileResolver.profile(codec: "hybrid-prores", quality: "pixel"), .quality)
        XCTAssertEqual(SessionProfileResolver.profile(codec: "hybrid", quality: "standard"), .latency)
        XCTAssertNil(SessionProfileResolver.profile(codec: "gpu-raw", quality: "pixel"),
                     "非常规组合不冒充已有档位")
    }

    /// 质量菜单直改后重算档位：三档各自的 (codec, quality) 组合都能映射回
    /// 档位 rawValue，供 pickQuality 写入 serverSessionProfile。
    func testProfileAfterQualityChangeMapsRegularCombos() {
        XCTAssertEqual(SessionProfileResolver.profileAfterQualityChange(codec: "auto-hybrid-prores", quality: "pixel"), "auto")
        XCTAssertEqual(SessionProfileResolver.profileAfterQualityChange(codec: "prores", quality: "pixel"), "auto")
        XCTAssertEqual(SessionProfileResolver.profileAfterQualityChange(codec: "hybrid-prores", quality: "pixel"), "quality")
        XCTAssertEqual(SessionProfileResolver.profileAfterQualityChange(codec: "hybrid", quality: "standard"), "latency")
    }

    /// 非常规组合（高级 codec / 混搭 quality）返回 nil：调用方必须清除
    /// 显式档位，面板才能回退到推断，而不是显示一个名不副实的档位。
    func testProfileAfterQualityChangeNilForUnmappedCombos() {
        XCTAssertNil(SessionProfileResolver.profileAfterQualityChange(codec: "gpu-raw", quality: "pixel"),
                     "高级 codec 不冒充档位")
        XCTAssertNil(SessionProfileResolver.profileAfterQualityChange(codec: "prores", quality: "standard"),
                     "prores 配 standard 不属于任何档位")
    }

    /// pickQuality 依赖「写 nil 会移除键」：面板 reload 走
    /// profile(codec:quality:) 推断的前提是这个键真的不存在。
    func testSettingSessionProfileNilRemovesStoredKey() {
        let d = UserDefaults.standard
        let saved = d.object(forKey: "server.sessionProfile")
        defer {
            if let saved { d.set(saved, forKey: "server.sessionProfile") }
            else { d.removeObject(forKey: "server.sessionProfile") }
        }

        Prefs.serverSessionProfile = "latency"
        XCTAssertEqual(d.string(forKey: "server.sessionProfile"), "latency")
        Prefs.serverSessionProfile = nil
        XCTAssertNil(d.object(forKey: "server.sessionProfile"),
                     "写 nil 必须移除键，面板才能回退到 codec/quality 推断")
    }

    /// 面板展示口径：高级 codec 不得被显示成 Auto；三档组合仍映射回档位。
    func testDisplayDoesNotPretendAdvancedCodecIsAuto() {
        let advanced = SessionProfileResolver.display(codec: "gpu-raw", quality: "pixel")
        XCTAssertNil(advanced.profile)
        XCTAssertEqual(advanced.advancedLabel, "gpu-raw / pixel")

        let auto = SessionProfileResolver.display(codec: "auto-hybrid-prores", quality: "pixel")
        XCTAssertEqual(auto.profile, .auto)
        XCTAssertNil(auto.advancedLabel)
    }

    /// 面板 reload 读到高级 codec 时显示高级模式摘要；「改回自动档」写回默认组合。
    func testModelShowsAdvancedCodecInsteadOfAutoAndCanReset() {
        let d = UserDefaults.standard
        let keys = ["server.codec", "server.quality", "server.sessionProfile"]
        var saved: [String: Any?] = [:]
        for key in keys { saved[key] = d.object(forKey: key) }
        defer {
            for (key, value) in saved {
                if let value { d.set(value, forKey: key) } else { d.removeObject(forKey: key) }
            }
        }

        d.set("gpu-raw", forKey: "server.codec")
        d.set("pixel", forKey: "server.quality")
        d.set("auto", forKey: "server.sessionProfile")   // 过期档位不得盖过实际 codec
        let model = ServerSettingsModel(server: nil)
        model.reload()
        XCTAssertEqual(model.advancedCodecLabel, "gpu-raw / pixel",
                       "高级 codec 不能显示成 Auto")
        model.resetToAutoProfile()
        XCTAssertNil(model.advancedCodecLabel)
        XCTAssertEqual(model.sessionProfile, .auto)
        XCTAssertEqual(Prefs.serverCodec, "auto-hybrid-prores")
        XCTAssertEqual(Prefs.serverQuality, "pixel")
        XCTAssertEqual(Prefs.serverSessionProfile, "auto")
    }
}
