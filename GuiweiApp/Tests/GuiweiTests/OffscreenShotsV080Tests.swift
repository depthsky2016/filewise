import XCTest
import AppKit
import SwiftUI
@testable import Guiwei
import FilewiseCore

// 0.8.0 评审图：用产品里的真视图（FileTableView 真表格、AIBar、StatusBar、BrainStatusView、AboutView、引导 sheet）
// 经 NSHostingView.cacheDisplay 离屏出图，深浅 × 中英。不拉起 App、不上屏、不出声。
// 只在设了 FILEWISE_SHOTS_DIR 时才跑（默认跳过，不拖慢 swift test）：
//   FILEWISE_SHOTS_DIR=<目录> swift test --filter OffscreenShotsV080Tests
// 示例文件名与内容全部虚构，不含真实目录名 / 邮箱 / 联系人。
@MainActor
final class OffscreenShotsV080Tests: XCTestCase {
    private var out: URL!
    private var home: URL!
    private var folder: URL!
    private var telemetryWasEnabled = true
    private var prefsSuite = ""

    override func setUpWithError() throws {
        guard let dir = ProcessInfo.processInfo.environment["FILEWISE_SHOTS_DIR"], !dir.isEmpty else { throw XCTSkip("未设 FILEWISE_SHOTS_DIR，跳过评审图") }
        out = URL(fileURLWithPath: dir, isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        telemetryWasEnabled = Telemetry.isEnabled
        Telemetry.isEnabled = false
        prefsSuite = "OffscreenShotsV080Tests-" + UUID().uuidString
        FileColumnPrefs.defaults = UserDefaults(suiteName: prefsSuite)!
        home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("OffscreenShotsV080-" + UUID().uuidString)
        setenv("FILEWISE_HOME", home.appendingPathComponent("support").path, 1)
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

    // MARK: 数据（全部虚构）

    private struct Row { let name: String; let read: String; let new: String?; let conf: String; let size: Int64 }

    private func rows(en: Bool) -> [Row] {
        en ? [
            Row(name: "IMG_4821.pdf", read: "VAT invoice · Yunqi Office Supplies · ¥1,280.00", new: "2026-09-18 VAT Invoice Yunqi Office Supplies 1280.00.pdf", conf: "high", size: 212_000),
            Row(name: "scan 0007.pdf", read: "Lease agreement · landlord Beichen Property", new: "Lease Agreement Beichen Property 2026.pdf", conf: "high", size: 1_400_000),
            Row(name: "Screenshot 2026-10-02 14.31.07.png", read: "Train ticket · Beijing South to Shanghai Hongqiao", new: "2026-10-02 Train Ticket Beijing South to Shanghai Hongqiao.png", conf: "medium", size: 386_000),
            Row(name: "download (3).pdf", read: "Paper · “Sparse Attention for Long Contexts”", new: "Sparse Attention for Long Contexts.pdf", conf: "high", size: 3_100_000),
            Row(name: "Untitled document.docx", read: "Meeting notes · weekly product sync", new: "2026-10-12 Weekly Product Sync Notes.docx", conf: "medium", size: 48_000),
            Row(name: "scan_0012.jpg", read: "Looks like a receipt, text too blurry to read", new: "Receipt.jpg", conf: "low", size: 905_000),
            Row(name: "Document.pdf", read: "A few slides, no clear title", new: "Lecture Slides.pdf", conf: "low", size: 5_700_000),
            Row(name: "2026-08 Payslip.pdf", read: "Already a good name", new: nil, conf: "—", size: 96_000),
            Row(name: "IMG_0093.heic", read: "No readable content, name kept", new: nil, conf: "—", size: 2_200_000),
        ] : [
            Row(name: "IMG_4821.pdf", read: "增值税电子发票 · 云栖办公用品 · ¥1,280.00", new: "2026-09-18 增值税发票 云栖办公用品 1280.00.pdf", conf: "high", size: 212_000),
            Row(name: "扫描件 0007.pdf", read: "房屋租赁合同 · 出租方 北辰物业", new: "租赁合同 北辰物业 2026.pdf", conf: "high", size: 1_400_000),
            Row(name: "截屏 2026-10-02 14.31.07.png", read: "高铁车票 · 北京南到上海虹桥", new: "2026-10-02 高铁车票 北京南至上海虹桥.png", conf: "medium", size: 386_000),
            Row(name: "download (3).pdf", read: "论文 ·《长上下文的稀疏注意力》", new: "长上下文的稀疏注意力.pdf", conf: "high", size: 3_100_000),
            Row(name: "未命名文稿.docx", read: "会议纪要 · 产品周会", new: "2026-10-12 产品周会纪要.docx", conf: "medium", size: 48_000),
            Row(name: "scan_0012.jpg", read: "像是一张收据，字迹太糊读不清", new: "收据.jpg", conf: "low", size: 905_000),
            Row(name: "文档.pdf", read: "几页课件，没有明确标题", new: "课件.pdf", conf: "low", size: 5_700_000),
            Row(name: "2026-08 工资条.pdf", read: "已是合适的名字", new: nil, conf: "—", size: 96_000),
            Row(name: "IMG_0093.heic", read: "没读出可命名的内容，保留原名", new: nil, conf: "—", size: 2_200_000),
        ]
    }

    private func makeBrowser(en: Bool, organized: Bool, organizing: Int = 0) throws -> BrowserState {
        let dir = home.appendingPathComponent(en ? "Sample Folder" : "示例文件夹", isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        folder = dir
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
            if organized && !pending {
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

    private func window(_ b: BrowserState, banner: Bool = false) -> some View {
        VStack(spacing: 0) {
            if banner { BrainStatusView(state: BrainViewState.live(ollamaUp: false), style: .banner) }
            AIBar()
            Divider()
            FileTableView(pane: b.activePane, state: b).frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            StatusBar()
        }
        .environment(b)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: 出图

    private func render<V: View>(_ v: V, width: CGFloat, height: CGFloat = 0, dark: Bool, name: String) {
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

    func testRenderAfterShots() throws {
        try forEachVariant { en, dark, name in
            // 01 对照表（整理完成）
            let done = try makeBrowser(en: en, organized: true)
            render(window(done), width: 1180, height: 440, dark: dark, name: name(1, "对照表"))

            // 02 整理中可取消
            let running = try makeBrowser(en: en, organized: true, organizing: 4)
            running.scanning = true; running.progress = 12.0 / 40; running.organizeDone = 12; running.organizeTotal = 40; running.organizeETA = 25
            running.status = BrowserState.organizingStatus(done: 12, total: 40, eta: 25)
            render(window(running), width: 1180, height: 440, dark: dark, name: name(2, "整理中可取消"))

            // 03–10 大脑 8 态
            let states: [(String, BrainViewState)] = [
                ("排队", BrainViewState(phase: .queued, source: "ModelScope")),
                ("下载中", BrainViewState(phase: .downloading, fraction: 0.43, downloadedMB: 900, totalMB: 2_105, etaSeconds: 170, source: "ModelScope")),
                ("校验", BrainViewState(phase: .verifying)),
                ("失败-网络断了", BrainViewState(phase: .failed(.network), downloadedMB: 900, totalMB: 2_105)),
                ("失败-下载源不可用", BrainViewState(phase: .failed(.source), downloadedMB: 900, totalMB: 2_105)),
                ("失败-文件不完整", BrainViewState(phase: .failed(.incomplete))),
                ("磁盘不足", BrainViewState(phase: .failed(.disk(needBytes: 2_600_000_000, freeBytes: 1_400_000_000)))),
                ("完成", BrainViewState(phase: .ready, modelLine: L("Qwen3.5-4B · 约 2.7 GB · 本机运行"))),
            ]
            for (i, (slug, st)) in states.enumerated() {
                render(BrainStatusView(state: st).padding(24).background(Color(nsColor: .windowBackgroundColor)), width: 488, dark: dark, name: name(3 + i, "大脑-" + slug))
            }

            // 11 主窗口只出现一处下载状态（顶部横幅；工具条小标只剩「准备中」）
            LocalBrain.renderOverride = .preparing(0.43)
            ModelDownload.shared.downloadedMB = 900; ModelDownload.shared.totalMB = 2_105
            ModelDownload.shared.etaSeconds = 170; ModelDownload.shared.sourceLabel = "ModelScope"
            let plain = try makeBrowser(en: en, organized: false)
            plain.status = en ? "9 items" : "9 个项目"
            render(window(plain, banner: true), width: 1180, height: 440, dark: dark, name: name(11, "主窗口只出现一处下载状态"))
            LocalBrain.renderOverride = nil
            ModelDownload.shared.downloadedMB = 0; ModelDownload.shared.totalMB = 0; ModelDownload.shared.etaSeconds = nil; ModelDownload.shared.sourceLabel = ""

            // 13 关于
            render(AboutView().background(Color(nsColor: .windowBackgroundColor)), width: 400, height: 470, dark: dark, name: name(13, "关于"))

            // 14 / 15 引导第 2 步（与顶部横幅、设置同一个 BrainStatusView）
            render(OnboardingSheetBody(state: OnboardingState(step: .brain, hasFDA: true, brain: states[1].1)), width: 520, dark: dark, name: name(14, "引导第2步-下载中"))
            render(OnboardingSheetBody(state: OnboardingState(step: .brain, hasFDA: true, brain: states[3].1)), width: 520, dark: dark, name: name(15, "引导第2步-失败"))
        }
    }
}
