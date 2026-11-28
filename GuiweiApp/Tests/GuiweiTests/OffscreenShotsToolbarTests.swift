import XCTest
import AppKit
import SwiftUI
@testable import Guiwei
import FilewiseCore

// 2026-11-02 工具条收敛评审图：TopBar（含「整理」下拉）+ 整理条三态（平时不出现 / 整理中 / 有结果）+ 真表格 + 状态栏（撤销、大脑小圆点）。
// 用产品里的真视图经 NSHostingView.cacheDisplay 离屏出图，深浅 × 中英。不拉起 App、不上屏、不出声。
// 只在设了 FILEWISE_SHOTS_DIR 时才跑：FILEWISE_SHOTS_DIR=<目录> swift test --filter OffscreenShotsToolbarTests
// 示例文件名全部虚构，不含真实目录名。
@MainActor
final class OffscreenShotsToolbarTests: XCTestCase {
    private var out: URL!
    private var home: URL!
    private var telemetryWasEnabled = true
    private var prefsSuite = ""

    override func setUpWithError() throws {
        guard let dir = ProcessInfo.processInfo.environment["FILEWISE_SHOTS_DIR"], !dir.isEmpty else { throw XCTSkip("未设 FILEWISE_SHOTS_DIR，跳过评审图") }
        out = URL(fileURLWithPath: dir, isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        telemetryWasEnabled = Telemetry.isEnabled
        Telemetry.isEnabled = false
        prefsSuite = "OffscreenShotsToolbarTests-" + UUID().uuidString
        FileColumnPrefs.defaults = UserDefaults(suiteName: prefsSuite)!
        home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("OffscreenShotsToolbar-" + UUID().uuidString)
        setenv("FILEWISE_HOME", home.appendingPathComponent("support").path, 1)
        LocalBrain.renderOverride = .ready
    }
    override func tearDownWithError() throws {
        guard out != nil else { return }
        LocalBrain.renderOverride = nil
        Loc.shared.installForRendering(language: "zh-Hans", table: nil)
        FileColumnPrefs.defaults.removePersistentDomain(forName: prefsSuite)
        FileColumnPrefs.defaults = .standard
        Telemetry.isEnabled = telemetryWasEnabled
        try? FileManager.default.removeItem(at: home)
        unsetenv("FILEWISE_HOME")
    }

    private struct Row { let name: String; let read: String; let new: String?; let conf: String; let size: Int64 }
    private func rows(en: Bool) -> [Row] {
        en ? [
            Row(name: "IMG_4821.pdf", read: "VAT invoice · Yunqi Office Supplies · ¥1,280.00", new: "2026-09-18 VAT Invoice Yunqi Office Supplies 1280.00.pdf", conf: "high", size: 212_000),
            Row(name: "scan 0007.pdf", read: "Lease agreement · landlord Beichen Property", new: "Lease Agreement Beichen Property 2026.pdf", conf: "high", size: 1_400_000),
            Row(name: "Screenshot 2026-10-02 14.31.07.png", read: "Train ticket · Beijing South to Shanghai Hongqiao", new: "2026-10-02 Train Ticket.png", conf: "medium", size: 386_000),
            Row(name: "download (3).pdf", read: "Paper · “Sparse Attention for Long Contexts”", new: "Sparse Attention for Long Contexts.pdf", conf: "high", size: 3_100_000),
            Row(name: "Untitled document.docx", read: "Meeting notes · weekly product sync", new: "2026-10-12 Weekly Product Sync Notes.docx", conf: "medium", size: 48_000),
            Row(name: "scan_0012.jpg", read: "Looks like a receipt, text too blurry to read", new: "Receipt.jpg", conf: "low", size: 905_000),
            Row(name: "2026-08 Payslip.pdf", read: "Already a good name", new: nil, conf: "—", size: 96_000),
            Row(name: "IMG_0093.heic", read: "No readable content, name kept", new: nil, conf: "—", size: 2_200_000),
            Row(name: "archive.zip", read: "", new: nil, conf: "—", size: 12_200_000),
        ] : [
            Row(name: "IMG_4821.pdf", read: "增值税电子发票 · 云栖办公用品 · ¥1,280.00", new: "2026-09-18 增值税发票 云栖办公用品 1280.00.pdf", conf: "high", size: 212_000),
            Row(name: "扫描件 0007.pdf", read: "房屋租赁合同 · 出租方 北辰物业", new: "租赁合同 北辰物业 2026.pdf", conf: "high", size: 1_400_000),
            Row(name: "截屏 2026-10-02 14.31.07.png", read: "高铁车票 · 北京南到上海虹桥", new: "2026-10-02 高铁车票.png", conf: "medium", size: 386_000),
            Row(name: "download (3).pdf", read: "论文 ·《长上下文的稀疏注意力》", new: "长上下文的稀疏注意力.pdf", conf: "high", size: 3_100_000),
            Row(name: "未命名文稿.docx", read: "会议纪要 · 产品周会", new: "2026-10-12 产品周会纪要.docx", conf: "medium", size: 48_000),
            Row(name: "scan_0012.jpg", read: "像是一张收据，字迹太糊读不清", new: "收据.jpg", conf: "low", size: 905_000),
            Row(name: "2026-08 工资条.pdf", read: "已是合适的名字", new: nil, conf: "—", size: 96_000),
            Row(name: "IMG_0093.heic", read: "没读出可命名的内容，保留原名", new: nil, conf: "—", size: 2_200_000),
            Row(name: "资料包.zip", read: "", new: nil, conf: "—", size: 12_200_000),
        ]
    }

    private func makeBrowser(en: Bool, organized: Bool, organizing: Int = 0) throws -> BrowserState {
        let dir = home.appendingPathComponent(en ? "Sample Folder" : "示例文件夹", isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let b = BrowserState()
        let pane = PaneState(dir, owner: b)
        b.panes = [pane]
        var items: [FileItem] = []
        let data = rows(en: en)
        for (i, r) in data.enumerated() {
            let u = dir.appendingPathComponent(r.name)
            try Data("x".utf8).write(to: u)
            var it = FileItem(url: u, name: r.name, isDir: false, size: r.size,
                              modified: Date(timeIntervalSince1970: 1_790_000_000 - Double(i) * 86_400), created: Date(timeIntervalSince1970: 1_790_000_000))
            it.kind = (r.name as NSString).pathExtension.uppercased()
            let pending = organizing > 0 && i >= data.count - organizing
            if organized && !pending && !r.read.isEmpty {
                it.reason = r.read; it.conf = r.conf
                if let n = r.new { it.suggestion = n; it.accept = r.conf != "low" }
            }
            if pending { it.organizing = true }
            items.append(it)
        }
        pane.items = items
        pane.phase = .loaded
        return b
    }

    private func window(_ b: BrowserState) -> some View {
        VStack(spacing: 0) {
            AIBar()
            FileTableView(pane: b.activePane, state: b).frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            StatusBar()
        }
        .environment(b)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func render<V: View>(_ v: V, width: CGFloat, height: CGFloat, dark: Bool, name: String) {
        let url = out.appendingPathComponent(name)
        OffscreenRender.write(v, to: url, width: width, height: height, dark: dark)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), name)
    }

    private func forEachVariant(_ body: (_ en: Bool, _ dark: Bool, _ name: (Int, String) -> String) throws -> Void) rethrows {
        for en in [false, true] {
            if en {
                let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                    .appendingPathComponent("Localization/generated/en.lproj/Localizable.strings")
                let table = NSDictionary(contentsOf: path) as? [String: String]
                XCTAssertNotNil(table, "先跑 python3 Localization/loc.py build")
                Loc.shared.installForRendering(language: "en", table: table)
            } else {
                Loc.shared.installForRendering(language: "zh-Hans", table: nil)
            }
            for dark in [false, true] {
                try body(en, dark) { i, s in String(format: "%02d_%@_%@_%@.png", i, s, en ? "en" : "zh-Hans", dark ? "dark" : "light") }
            }
        }
    }

    func testRenderToolbarShots() throws {
        try forEachVariant { en, dark, name in
            // 01 平时：没有整理条，文件列表直接顶到工具条下面；状态栏右侧只有大脑小圆点
            let idle = try makeBrowser(en: en, organized: false)
            render(window(idle), width: 1180, height: 420, dark: dark, name: name(1, "平时"))

            // 02 整理中：整理条出现（取消 + 进度）
            let running = try makeBrowser(en: en, organized: true, organizing: 3)
            running.scanning = true; running.progress = 12.0 / 40; running.organizeDone = 12; running.organizeTotal = 40; running.organizeETA = 25
            render(window(running), width: 1180, height: 420, dark: dark, name: name(2, "整理中"))

            // 03 有结果：整理条写「几个有建议、勾了几个」+ 清除 + 应用；对照表四列出现
            let done = try makeBrowser(en: en, organized: true)
            render(window(done), width: 1180, height: 420, dark: dark, name: name(3, "有结果"))
        }
    }
}
