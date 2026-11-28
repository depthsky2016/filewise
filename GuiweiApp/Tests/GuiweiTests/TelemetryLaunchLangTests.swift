import XCTest
@testable import Guiwei

// v0.7.1 B 回归：launch 事件加语言维度。extra 编码 "mode|channel|lang"，lang 只接受
// zhHans/en/other 三个 token——不能直接透传 Loc 的语言码 "zh-Hans"："-" 不在 sanitize()
// legacy 正则的字符集里，会让整条 extra（连同 mode/channel）一起被清空。
final class TelemetryLaunchLangTests: XCTestCase {

    func testLangTokenMapsSupportedCodes() {
        XCTAssertEqual(Telemetry.langToken("zh-Hans"), "zhHans")
        XCTAssertEqual(Telemetry.langToken("en"), "en")
    }

    func testLangTokenFallsBackToOtherForUnsupportedCodes() {
        XCTAssertEqual(Telemetry.langToken("zh-Hant"), "other")
        XCTAssertEqual(Telemetry.langToken("ja"), "other")
        XCTAssertEqual(Telemetry.langToken(""), "other")
    }

    func testLaunchEventEncodesThreeSegments() {
        let event = Telemetry.Event.launch(mode: "cold", channel: "dmg", lang: Telemetry.langToken("zh-Hans"))
        XCTAssertEqual(event.type, "launch")
        let (extra, primary, secondary) = event.payload
        XCTAssertEqual(extra, "cold|dmg|zhHans")
        XCTAssertEqual(primary, 0)
        XCTAssertEqual(secondary, 0)
    }

    // 关键回归：三段式 extra 必须原样通过 sanitize()，不能被规则清空——
    // 这条钉住"不许放宽正则"的约束下，新增的第三段依然合法。
    func testLaunchExtraSurvivesSanitize() {
        for lang in ["zhHans", "en", "other"] {
            let extra = "cold|dmg|\(lang)"
            XCTAssertEqual(Telemetry.sanitize(extra), extra, "「\(extra)」应原样通过 sanitize()")
        }
    }

    func testLaunchExtraWithRawHyphenatedLangWouldBeWiped() {
        // 反证：如果直接透传 "zh-Hans"（带连字符），sanitize() 会把整条 extra 清空——
        // 这正是不能直接用 Loc.shared.language 作为 wire token 的原因，写成测试钉住这个事实，
        // 避免以后有人"看起来更直观"就把 langToken() 改回直接返回 Loc 的语言码。
        XCTAssertEqual(Telemetry.sanitize("cold|dmg|zh-Hans"), "")
    }
}
