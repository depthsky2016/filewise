import XCTest
import AppKit
import SwiftUI
@testable import Guiwei
import FilewiseCore

// 建议卡：右栏最窄时按钮文字不许截断；点「保留原名」要当场收起（2026-12-20 用户反馈）。
@MainActor
final class SuggestionCardTests: XCTestCase {
    private var telemetryWasEnabled = true
    private var home: URL!

    override func setUpWithError() throws {
        telemetryWasEnabled = Telemetry.isEnabled
        Telemetry.isEnabled = false
        home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("SuggestionCardTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        setenv("FILEWISE_HOME", home.appendingPathComponent("support").path, 1)
    }
    override func tearDownWithError() throws {
        LocalBrain.renderOverride = nil
        Loc.shared.installForRendering(language: "zh-Hans", table: nil)
        Telemetry.isEnabled = telemetryWasEnabled
        unsetenv("FILEWISE_HOME")
        try? FileManager.default.removeItem(at: home)
    }

    private func install(en: Bool) throws {
        guard en else { Loc.shared.installForRendering(language: "zh-Hans", table: nil); return }
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Localization/generated/en.lproj/Localizable.strings")
        Loc.shared.installForRendering(language: "en", table: try XCTUnwrap(NSDictionary(contentsOf: path) as? [String: String]))
    }

    /// 右栏最窄 270：减去栏内边距 16×2、卡片内边距 12×2，两个按钮各占一半，较长的那个也要放得下
    func testChoiceButtonsFitAtNarrowestPane() throws {
        let half = (RightPaneLayout.minWidth - 56 - 8) / 2
        for en in [false, true] {
            try install(en: en)
            for key in ["修改后再用", "保留原名"] {
                let w = NSHostingView(rootView: Button {} label: { Text(L(key)).lineLimit(1) }).fittingSize.width
                XCTAssertGreaterThan(w, 20)
                XCTAssertLessThanOrEqual(w, half, "\(L(key)) 在最窄右栏会被截断")
            }
        }
    }

    private func makeBrowser(en: Bool) async throws -> (BrowserState, FileItem) {
        let dir = home.appendingPathComponent(en ? "Sample" : "示例", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(en ? "scan_001.pdf" : "扫描件_001.pdf")
        try Data("x".utf8).write(to: url)
        let b = BrowserState()
        var m = ScenarioMatch(kind: .invoice, conf: .high)
        m.recognized = en ? "Looks like an invoice from Yunqi Office Supplies, ¥1280" : "这看起来是云栖办公用品有限公司的报销发票，¥1280"
        m.base = en ? "Yunqi Office Supplies_Invoice_¥1280" : "云栖办公用品有限公司_发票_¥1280"
        m.datePrefix = "2026-06-18"; m.folderHint = en ? "Finance" : "财务"; m.renameReady = true; m.filingReady = true
        let analysis = ScenarioAnalysis(text: "正文足够长的内容", src: "text", match: m)
        b.scenarioStore = ScenarioCache(capacity: 10, compute: { _, _, _ in analysis })
        let pane = PaneState(dir, owner: b)
        b.panes = [pane]
        let item = FileItem(url: url, name: url.lastPathComponent, isDir: false, size: 24_000, modified: Date(), created: Date())
        pane.items = [item]; pane.phase = .loaded
        b.selection = [url]
        _ = await b.scenarioForSelection(url)   // 先进缓存，卡片一出现就是完整状态
        return (b, item)
    }

    private func render(_ b: BrowserState, width: CGFloat) async throws -> Data {
        let host = NSHostingView(rootView: ActionPane().environment(b).frame(width: width, height: 760).background(Color(nsColor: .windowBackgroundColor)))
        host.appearance = NSAppearance(named: .aqua)
        host.frame = CGRect(x: 0, y: 0, width: width, height: 760)
        let win = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        win.contentView = host
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(600))
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(width * 2), pixelsHigh: 1520, bitsPerSample: 8,
                                                 samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = host.bounds.size
        host.cacheDisplay(in: host.bounds, to: rep)
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }

    /// 点「保留原名」= keptOriginalNames 加入该文件：界面要变，恢复后要变回来
    func testKeepNameChangesCardAndCanBeRestored() async throws {
        let (b, it) = try await makeBrowser(en: false)
        let before = try await render(b, width: 340)
        b.keptOriginalNames.insert(it.url)
        let kept = try await render(b, width: 340)
        XCTAssertNotEqual(before, kept, "保留原名后卡片必须有变化")
        b.keptOriginalNames.remove(it.url)
        let restored = try await render(b, width: 340)
        XCTAssertEqual(before, restored, "恢复建议后回到原样")
    }

    /// 保留原名后归位：只移动，名字不变
    func testFileWithoutRenameKeepsOriginalName() async throws {
        let (b, it) = try await makeBrowser(en: false)
        b.fileScenario(it.url, folder: "财务", finalName: nil, kind: "invoice")
        let dest = it.url.deletingLastPathComponent().appendingPathComponent("财务/扫描件_001.pdf")
        for _ in 0..<50 where b.filingResult == nil { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: dest.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: it.url.path))
    }

    /// 评审图：FILEWISE_SHOTS_DIR=<目录> swift test --filter SuggestionCardTests
    func testRenderShots() async throws {
        guard let dir = ProcessInfo.processInfo.environment["FILEWISE_SHOTS_DIR"], !dir.isEmpty else { throw XCTSkip("未设 FILEWISE_SHOTS_DIR，跳过评审图") }
        let out = URL(fileURLWithPath: dir, isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        for en in [false, true] {
            try install(en: en)
            let (b, it) = try await makeBrowser(en: en)
            for w in [270, 340, 560] {
                for kept in [false, true] {
                    if kept { b.keptOriginalNames.insert(it.url) } else { b.keptOriginalNames.remove(it.url) }
                    try await render(b, width: CGFloat(w)).write(to: out.appendingPathComponent("card-\(en ? "en" : "zh")-\(w)-\(kept ? "kept" : "offer").png"))
                }
            }
        }
    }
}
