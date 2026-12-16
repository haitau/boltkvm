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

    func testDetectProfileFromLegacyPrefs() {
        XCTAssertEqual(SessionProfileResolver.profile(codec: "prores", quality: "pixel"), .auto)
        XCTAssertEqual(SessionProfileResolver.profile(codec: "hybrid-prores", quality: "pixel"), .quality)
        XCTAssertEqual(SessionProfileResolver.profile(codec: "hybrid", quality: "standard"), .latency)
        XCTAssertNil(SessionProfileResolver.profile(codec: "gpu-raw", quality: "pixel"),
                     "非常规组合不冒充已有档位")
    }
}
