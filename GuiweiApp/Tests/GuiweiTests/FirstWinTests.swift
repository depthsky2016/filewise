import XCTest
@testable import Guiwei

/// 2026-12-07 首胜：
/// - 大脑没下完（model 传空，不调本地模型）时，示例文件里至少发票、付款凭证两份能用基础命名改出名字（中英两套）；
///   筛子与 BrowserState.demoProposals 一致：hit ∧ renameReady ∧ base 非空 ∧ 新名 ≠ 旧名。
/// - first_win 只在新装设备第一次真的改成名时发一次；老设备（引导走完 / 改过名 / 跑过示例）不发。
final class FirstWinTests: XCTestCase {
    private func defaults() -> UserDefaults {
        let name = "firstwin-test-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    func testSampleDemoGivesBasicNamesWithoutModel() async {
        for lang in ["zh-Hans", "en"] {
            var named: [String] = []
            for s in SampleGen.samples(language: lang) {
                let url = URL(fileURLWithPath: "/tmp/\(s.name)")
                let m = await ScenarioDetector.detect(url: url, text: s.body, src: s.pdf ? "pdf-text" : "text", model: "")
                guard m.hit, m.renameReady, !m.base.isEmpty else { continue }
                let nn = NamingTemplate.current.render(base: m.base, date: m.datePrefix, ext: url.pathExtension)
                if nn != s.name { named.append(nn) }
            }
            XCTAssertGreaterThanOrEqual(named.count, 2, "\(lang)：大脑没就绪时示例至少要出两个名字，实际 \(named)")
            print("[FirstWinTests] \(lang) 无模型示例结果：\(named)")
        }
    }

    func testFirstWinOnlyForFreshInstallsOnce() {
        var sent: [String] = []
        let send: (Telemetry.Event) -> Void = { sent.append("\($0.type):\($0.payload.0)") }   // 不走网络
        let d = defaults()
        OnboardingFlags.primeFirstWin(d)
        XCTAssertTrue(d.bool(forKey: OnboardingFlags.firstWinEligibleKey))
        XCTAssertTrue(OnboardingFlags.noteFirstWin(demo: true, ai: false, d, send: send))
        XCTAssertFalse(OnboardingFlags.noteFirstWin(demo: false, ai: true, d, send: send), "第二次不再发")
        XCTAssertEqual(sent, ["first_win:demo|basic"])
        print("[FirstWinTests] 新装设备发出：\(sent)")

        let old = defaults()
        old.set(true, forKey: OnboardingFlags.completed)
        OnboardingFlags.primeFirstWin(old)
        XCTAssertFalse(OnboardingFlags.noteFirstWin(demo: false, ai: true, old, send: send), "走完过引导的老设备不发")
        XCTAssertEqual(sent.count, 1)

        // 定过一次就不再改：之后完成引导也不会把新装设备变成老设备
        let fresh = defaults()
        OnboardingFlags.primeFirstWin(fresh)
        fresh.set(true, forKey: OnboardingFlags.completed)
        OnboardingFlags.primeFirstWin(fresh)
        XCTAssertTrue(fresh.bool(forKey: OnboardingFlags.firstWinEligibleKey))
    }

    func testFirstWinPayloadIsEnumOnly() {
        let e = Telemetry.Event.firstWin(path: "demo", tier: "basic")
        XCTAssertEqual(e.type, "first_win")
        XCTAssertEqual(e.payload.0, "demo|basic")
        XCTAssertEqual(Telemetry.sanitize(e.payload.0), "demo|basic")
        XCTAssertEqual(Telemetry.Event.firstWin(path: "/Users/x/文件", tier: "?").payload.0, "real|basic", "乱传也只会落到枚举")
    }
}
