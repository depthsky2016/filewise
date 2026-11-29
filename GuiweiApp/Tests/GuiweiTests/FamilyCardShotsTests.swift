import XCTest
import AppKit
import SwiftUI
@testable import Guiwei
import FilewiseCore
import GatheonFamily

// 家族导流卡评审图：设置 → 通用（真视图 GeneralSettings，窗口 660×560）顶部的标准卡，深浅 × 中英，收起态；另出一张展开「全部作品」。
// 经 NSHostingView.cacheDisplay 离屏出图，不拉起 App、不上屏、不出声。只在设了 FILEWISE_SHOTS_DIR 与 FAMILY_ICONS_DIR（放 4 个图标 png）时才跑：
//   FILEWISE_SHOTS_DIR=<目录> FAMILY_ICONS_DIR=<目录> swift test --filter FamilyCardShotsTests
@MainActor
final class FamilyCardShotsTests: XCTestCase {
    private var out: URL!
    private var home: URL!
    private var telemetryWasEnabled = true

    override func setUpWithError() throws {
        let env = ProcessInfo.processInfo.environment
        guard let dir = env["FILEWISE_SHOTS_DIR"], !dir.isEmpty, let icons = env["FAMILY_ICONS_DIR"], !icons.isEmpty else { throw XCTSkip("未设 FILEWISE_SHOTS_DIR / FAMILY_ICONS_DIR，跳过评审图") }
        out = URL(fileURLWithPath: dir, isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        telemetryWasEnabled = Telemetry.isEnabled
        Telemetry.isEnabled = false
        home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("FamilyShots-" + UUID().uuidString)
        let iconDir = home.appendingPathComponent("family/icons")
        try FileManager.default.createDirectory(at: iconDir, withIntermediateDirectories: true)
        for f in try FileManager.default.contentsOfDirectory(atPath: icons) where f.hasSuffix(".png") {
            try FileManager.default.copyItem(at: URL(fileURLWithPath: icons).appendingPathComponent(f), to: iconDir.appendingPathComponent(f))
        }
        setenv("FILEWISE_HOME", home.appendingPathComponent("support").path, 1)
        // live() 的缓存目录 = FILEWISE_HOME/family：把图标放过去
        let target = home.appendingPathComponent("support/family/icons")
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: target)
        try FileManager.default.copyItem(at: iconDir, to: target)
        UserDefaults.standard.removeObject(forKey: "filewise.family.state.v1")
        FamilyCardModel.installedOverride = NoneInstalled()   // 本机装了兄弟产品，真检测会把它们去掉；评审图按「都没装」出
    }
    override func tearDownWithError() throws {
        guard out != nil else { return }
        Loc.shared.installForRendering(language: "zh-Hans", table: nil)
        FamilyCardModel.installedOverride = nil
        Telemetry.isEnabled = telemetryWasEnabled
        UserDefaults.standard.removeObject(forKey: "filewise.family.state.v1")
        try? FileManager.default.removeItem(at: home)
        unsetenv("FILEWISE_HOME")
    }

    private func install(en: Bool) {
        if en {
            let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Localization/generated/en.lproj/Localizable.strings")
            let table = NSDictionary(contentsOf: path) as? [String: String]
            XCTAssertNotNil(table, "先跑 python3 Localization/loc.py build")
            Loc.shared.installForRendering(language: "en", table: table)
        } else {
            Loc.shared.installForRendering(language: "zh-Hans", table: nil)
        }
    }

    func testRenderGeneralSettingsFirstScreen() throws {
        for en in [false, true] {
            install(en: en)
            for dark in [false, true] {
                let name = String(format: "settings-general_%@_%@.png", en ? "en" : "zh-Hans", dark ? "dark" : "light")
                OffscreenRender.write(GeneralSettings().background(Color(nsColor: .windowBackgroundColor)), to: out.appendingPathComponent(name), width: 660, height: 560, dark: dark)
                XCTAssertTrue(FileManager.default.fileExists(atPath: out.appendingPathComponent(name).path), name)
            }
        }
    }

    func testRenderExpandedAllApps() throws {
        for en in [false, true] {
            install(en: en)
            let model = FamilyCardModel.live()
            XCTAssertNotNil(model.pick)
            let v = Form { FamilyCard(model: model, startExpanded: true) }.formStyle(.grouped).padding().background(Color(nsColor: .windowBackgroundColor))
            let name = String(format: "settings-general-expanded_%@_light.png", en ? "en" : "zh-Hans")
            OffscreenRender.write(v, to: out.appendingPathComponent(name), width: 660, height: 330, dark: false)
            XCTAssertTrue(FileManager.default.fileExists(atPath: out.appendingPathComponent(name).path), name)
        }
    }
}
