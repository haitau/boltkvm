import XCTest
@testable import BoltKVMCore

/// GUI 三档配置：档位 → codec/quality 映射、与 CLI 名称互通、旧偏好反推。
final class SessionProfileTests: XCTestCase {
    func testAutoKeepsCurrentDefault() {
        let c = SessionProfileResolver.config(for: .auto)
        XCTAssertEqual(c.codec, .prores422)
        XCTAssertEqual(c.codecName, "prores")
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
        XCTAssertEqual(SessionProfileResolver.profile(codec: "prores", quality: "pixel"), .auto)
        XCTAssertEqual(SessionProfileResolver.profile(codec: "hybrid-prores", quality: "pixel"), .quality)
        XCTAssertEqual(SessionProfileResolver.profile(codec: "hybrid", quality: "standard"), .latency)
        XCTAssertNil(SessionProfileResolver.profile(codec: "gpu-raw", quality: "pixel"),
                     "非常规组合不冒充已有档位")
    }
}
