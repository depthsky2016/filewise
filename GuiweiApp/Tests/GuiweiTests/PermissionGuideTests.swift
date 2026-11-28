import XCTest
import AppKit
import FilewiseCore
@testable import Guiwei

// 卡 PERM3：共用件 PermissionGuide 在 Filewise 里的接入。
// 纯逻辑（pending / 探针参数 / 面板深链 / ensure 已授权不建窗 / 日志行 / 文案）+ 一例离屏渲染引导窗。
// 全程不上屏、不动系统设置、不碰真实 FDA（探针经注入）。
@MainActor
final class PermissionGuideTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FilewisePermissionGuideTests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        Loc.shared.installForRendering(language: "zh-Hans", table: nil)
        PermissionGuide.logPrefix = nil
    }

    // MARK: pending（授权后重启续接用；FDA 当前不重启，但模板保持完整）

    func testPendingWriteThenTakeOnceThenGone() {
        let url = tempDir.appendingPathComponent("pending.json")
        RelaunchContinuation.write(kind: .fullDiskAccess, action: "resumeOnboarding", payload: ["step": "2"], to: url)
        let p = RelaunchContinuation.takePending(from: url)
        XCTAssertEqual(p?.action, "resumeOnboarding")
        XCTAssertEqual(p?.payload["step"], "2")
        XCTAssertEqual(p?.kind, "fullDiskAccess")
        XCTAssertNil(RelaunchContinuation.takePending(from: url), "读出即删，第二次必须是 nil")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testPendingExpiredIsDroppedAndDeleted() {
        let url = tempDir.appendingPathComponent("pending.json")
        let old = Date().addingTimeInterval(-600)
        RelaunchContinuation.write(kind: .fullDiskAccess, action: "x", to: url, now: old)
        XCTAssertNil(RelaunchContinuation.takePending(from: url), "超龄不续")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "超龄也要删，免得下次误续")
    }

    // MARK: 探针入口

    func testParseProbeArgument() {
        XCTAssertEqual(parseProbeArgument(["Guiwei", "--permission-probe", "fullDiskAccess"]), .fullDiskAccess)
        XCTAssertEqual(parseProbeArgument(["Guiwei", "--permission-probe", "accessibility"]), .accessibility)
        XCTAssertNil(parseProbeArgument(["Guiwei", "--permission-probe"]), "缺参")
        XCTAssertNil(parseProbeArgument(["Guiwei", "--permission-probe", "nonsense"]), "非法 kind")
        XCTAssertNil(parseProbeArgument(["Guiwei"]), "普通启动不触发探针")
    }

    // MARK: 面板深链

    func testFullDiskAccessPaneURLsHaveBothSchemes() {
        let urls = PermissionKind.fullDiskAccess.paneURLs
        XCTAssertTrue(urls.contains { $0.hasPrefix("x-apple.systempreferences:com.apple.preference.security?") && $0.hasSuffix("Privacy_AllFiles") })
        XCTAssertTrue(urls.contains { $0.hasPrefix("x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?") && $0.hasSuffix("Privacy_AllFiles") })
    }

    func testFullDiskAccessCapabilities() {
        let k = PermissionKind.fullDiskAccess
        XCTAssertTrue(k.supportsDragIntoList, "FDA 面板有 +，图标可拖")
        XCTAssertFalse(k.hasLiveProbe, "文件访问没有进程内 TCC 缓存，不需要活探针")
        XCTAssertFalse(k.needsRelaunchAfterGrant)
    }

    // MARK: ensure

    func testEnsureAlreadyGrantedCallsBackSynchronouslyAndBuildsNoWindow() {
        let c = PermissionGuideController()
        c.checkProvider = { _ in true }
        var granted = 0
        c.ensure(.fullDiskAccess, reason: "测试", onGranted: { granted += 1 })
        XCTAssertEqual(granted, 1, "已授权必须同步回调")
        XCTAssertFalse(c.hasOpenGuide(for: .fullDiskAccess), "已授权不得建引导窗")
    }

    // MARK: 接线

    func testConfigureInjectsFilewiseFDAProbeAndNames() {
        FilewisePermissions.configure()
        XCTAssertEqual(PermissionGuide.productName, "Filewise")
        XCTAssertEqual(PermissionGuide.bundleFallbackName, "Filewise")
        XCTAssertNotNil(PermissionCheck.fullDiskAccessProvider)
        XCTAssertEqual(PermissionCheck.inProcess(.fullDiskAccess), FDAProbe.hasAccess(),
                       "引导窗轮询用的就是产品原有的 TCC.db 探针")
    }

    func testLogLineFormat() {
        XCTAssertEqual(PermissionGuide.logLine(kind: .fullDiskAccess, event: "shown"), "permission guide shown: fullDiskAccess")
        XCTAssertEqual(PermissionGuide.logLine(kind: .fullDiskAccess, event: "closed(granted)"), "permission guide closed(granted): fullDiskAccess")
    }

    // MARK: 文案

    func testZhStringsHavePlaceholdersAndNoLeftoverKeys() {
        Loc.shared.installForRendering(language: "zh-Hans", table: nil)
        let s = FilewisePermissions.localizedStrings()
        let all = [s.title, s.reasonFormat, s.step1Drag, s.step1Find, s.step2, s.step3, s.noteStale, s.noteRestart,
                   s.statusWaiting, s.statusGranted, s.statusDropped, s.statusDropMissed,
                   s.buttonReveal, s.buttonSkip, s.buttonReopen, s.dragTooltip]
        XCTAssertTrue(all.allSatisfy { !$0.isEmpty })
        let title = s.render(s.title, kind: .fullDiskAccess)
        XCTAssertEqual(title, "把 Filewise 加进「完全磁盘访问权限」")
        XCTAssertFalse(title.contains("{"), "占位符必须被替换完")
    }

    func testEnStringsAreEnglishWhenEnglishTableInstalled() throws {
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Localization/generated/en.lproj/Localizable.strings")
        let table = try XCTUnwrap(NSDictionary(contentsOf: path) as? [String: String], "先跑 python3 Localization/loc.py build")
        Loc.shared.installForRendering(language: "en", table: table)
        let s = FilewisePermissions.localizedStrings()
        XCTAssertEqual(s.render(s.title, kind: .fullDiskAccess), "Add Filewise to “Full Disk Access”")
        XCTAssertEqual(s.buttonSkip, "Not now")
        let cjk = #"[一-鿿]"#
        for text in [s.title, s.reasonFormat, s.step1Drag, s.step2, s.step3, s.statusWaiting, s.statusDropMissed, s.buttonReveal] {
            XCTAssertNil(text.range(of: cjk, options: .regularExpression), "英文界面不得漏中文：\(text)")
        }
    }

    // MARK: 离屏渲染（不上屏）

    /// 设了 FILEWISE_SHOTS_DIR 就把 zh / en 两张 PNG 写到那里（评审图），否则写临时目录，只断言能出图。
    func testRenderGuideWindowZhAndEn() throws {
        _ = NSApplication.shared
        FilewisePermissions.configure()
        let outDir: URL
        if let d = ProcessInfo.processInfo.environment["FILEWISE_SHOTS_DIR"], !d.isEmpty {
            outDir = URL(fileURLWithPath: d, isDirectory: true)
            try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        } else { outDir = tempDir }
        let enPath = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Localization/generated/en.lproj/Localizable.strings")
        let enTable = NSDictionary(contentsOf: enPath) as? [String: String]
        for (lang, table, reason, file) in [("zh-Hans", nil as [String: String]?, "读取文件内容来起名", "guide-fda-zh.png"),
                                            ("en", enTable, "reading file contents to suggest names", "guide-fda-en.png")] {
            Loc.shared.installForRendering(language: lang, table: table)
            let win = PermissionGuideWindow(kind: .fullDiskAccess, reason: reason,
                                            strings: FilewisePermissions.localizedStrings(),
                                            bundlePath: "/Applications/Filewise.app")
            let view = try XCTUnwrap(win.contentView)
            view.layoutSubtreeIfNeeded()
            let b = view.bounds
            let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(b.width) * 2, pixelsHigh: Int(b.height) * 2,
                                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                     colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            rep.size = b.size
            view.cacheDisplay(in: b, to: rep)
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            let url = outDir.appendingPathComponent(file)
            try png.write(to: url)
            XCTAssertGreaterThan(png.count, 10_000, file)
            XCTAssertFalse(win.isVisible, "离屏渲染，窗口从未上屏")
        }
    }
}
