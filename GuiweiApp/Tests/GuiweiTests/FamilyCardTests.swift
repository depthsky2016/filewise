import XCTest
import AppKit
@testable import Guiwei
import GatheonFamily

// 家族导流卡（设置 → 通用 顶部）：挑选规则的逐条对齐在 GatheonFamilyTests；这里只测宿主侧的接线：
// 已装检测、不再显示、5 次轮换、点击清零、遥测事件形状与白名单、链接参数、图标没下到不显示。
@MainActor
final class FamilyCardTests: XCTestCase {
    private var dir: URL!
    private var events: [Telemetry.Event] = []
    private var opened: [URL] = []

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("FamilyCardTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("icons"), withIntermediateDirectories: true)
        events = []; opened = []
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func writeIcons(_ keys: [String]) {
        let img = NSImage(size: NSSize(width: 8, height: 8)); img.lockFocus(); NSColor.red.setFill(); NSRect(x: 0, y: 0, width: 8, height: 8).fill(); img.unlockFocus()
        let png = NSBitmapImageRep(data: img.tiffRepresentation!)!.representation(using: .png, properties: [:])!
        for k in keys { try? png.write(to: dir.appendingPathComponent("icons/\(k).png")) }
    }

    private func model(lang: String = "zh-Hans", installed: Set<String> = [], store: FamilyStateStore = MemoryFamilyStateStore()) -> FamilyCardModel {
        struct Stub: FamilyInstallChecker { let ids: Set<String>; func isInstalled(_ p: FamilyProduct) -> Bool { p.bundleIds.contains { ids.contains($0) } } }
        return FamilyCardModel(loader: FamilyRegistryLoader(directory: dir, bundled: Data(FamilyBundled.json.utf8)), stateStore: store, iconDirectory: dir.appendingPathComponent("icons"),
                               installed: Stub(ids: installed), uiLanguage: { lang }, region: { "CN" }, remoteEnabled: false,
                               track: { [unowned self] in events.append($0) }, openURL: { [unowned self] in opened.append($0) })
    }

    func testPrimaryIsVoiceInputAndLinkCarriesUtm() throws {
        writeIcons(["voiceinput", "zapthen", "shotbox"])
        let m = model()
        let p = try XCTUnwrap(m.pick)
        XCTAssertEqual(p.primary.key, "voiceinput")
        XCTAssertFalse(p.all.contains { $0.key == "filewise" })           // 去掉自己
        m.open(p.primary)
        let q = URLComponents(url: try XCTUnwrap(opened.first), resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(q.first { $0.name == "utm_source" }?.value, "filewise")
        XCTAssertEqual(q.first { $0.name == "utm_medium" }?.value, "app")
        XCTAssertEqual(q.first { $0.name == "utm_campaign" }?.value, "family")
    }

    func testIconNotDownloadedMeansNotShown() {
        writeIcons(["zapthen"])
        XCTAssertEqual(model().pick?.primary.key, "zapthen")             // 声忆图标没下到 → 跳过它，不出破图
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("icons/zapthen.png"))
        XCTAssertNil(model().pick)                                       // 一个都不剩 → 整块不显示
    }

    func testInstalledRemovedByBundleId() throws {
        writeIcons(["voiceinput", "zapthen", "shotbox"])
        let registry = try FamilyRegistry.decode(Data(FamilyBundled.json.utf8))
        let vi = try XCTUnwrap(registry.products["voiceinput"]).bundleIds
        XCTAssertFalse(vi.isEmpty)
        XCTAssertEqual(model(installed: Set(vi)).pick?.primary.key, "zapthen")
    }

    func testDismissPersistsAndRemovesFromList() throws {
        writeIcons(["voiceinput", "zapthen", "shotbox"])
        let store = MemoryFamilyStateStore()
        let m = model(store: store)
        m.dismiss(try XCTUnwrap(m.pick).primary)
        XCTAssertEqual(m.pick?.primary.key, "zapthen")
        XCTAssertFalse(try XCTUnwrap(m.pick).all.contains { $0.key == "voiceinput" })
        XCTAssertTrue(store.load().dismissed.contains("voiceinput"))
    }

    func testRotatesToNextAfterFiveUnclickedImpressionsAndClickResets() throws {
        writeIcons(["voiceinput", "zapthen", "shotbox"])
        let store = MemoryFamilyStateStore()
        for _ in 0..<5 { let m = model(store: store); m.noteAppeared() }
        let m = model(store: store)
        XCTAssertEqual(m.pick?.primary.key, "zapthen")                   // 声忆连续 5 次没点，轮到下一名
        m.open(try XCTUnwrap(m.pick).primary)
        XCTAssertEqual(store.load().misses["zapthen"] ?? 0, 0)
    }

    func testEnglishAndChineseCopyAndEnglishOnlyNeverInChinese() throws {
        writeIcons(["voiceinput", "zapthen", "shotbox"])
        XCTAssertEqual(model(lang: "zh-Hans").pick?.primary.name, "声忆")
        XCTAssertEqual(model(lang: "en").pick?.primary.name, "VoiceInput")
        let registry = try FamilyRegistry.decode(Data(FamilyBundled.json.utf8))
        XCTAssertTrue(registry.products.values.allSatisfy { $0.name["zh"] != nil })
        XCTAssertTrue(try XCTUnwrap(model(lang: "zh-Hans").pick).all.allSatisfy { registry.products[$0.key]?.name["zh"] != nil })
    }

    func testTelemetryEventsAndWhitelistShape() throws {
        writeIcons(["voiceinput", "zapthen", "shotbox"])
        let m = model()
        m.noteAppeared()
        m.noteExpanded()
        m.open(try XCTUnwrap(m.pick).primary)
        XCTAssertEqual(events.map(\.type), ["family_impression", "family_impression", "family_impression", "family_click"])
        XCTAssertEqual(events[0].payload.0, "voiceinput.top.primary")
        XCTAssertEqual(events[1].payload.0, "zapthen.top.more")
        XCTAssertEqual(events[3].payload.0, "voiceinput.top.primary")
        for e in events { XCTAssertEqual(Telemetry.sanitize(e.payload.0), e.payload.0, "extra 必须原样过 sanitize") }
        // 带连字符的登记表 key（如 voiceinput-ios）最长的一条也能原样过 sanitize
        let e = Telemetry.Event.familyClick(target: "voiceinput-ios", slot: "bottom", primary: false)
        XCTAssertEqual(e.payload.0, "voiceinput-ios.bottom.more")
        XCTAssertEqual(Telemetry.sanitize(e.payload.0), e.payload.0)
        // 事件名必须是服务端白名单里的两个新名字（30-网站服务/官方统计服务 PRODUCTS.filewise.allow）
        XCTAssertEqual(Set(events.map(\.type)), ["family_impression", "family_click"])
    }
}
