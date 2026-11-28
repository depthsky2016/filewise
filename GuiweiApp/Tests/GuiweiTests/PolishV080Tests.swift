import XCTest
import AppKit
import SwiftUI
@testable import Guiwei
import FilewiseCore

// 0.8.0 打磨版：整理对照表（默认勾选 / 计数文案）、整理可取消、本地大脑状态（BrainStatusView 8 态、磁盘不足文案）、
// 侧栏协作分区随开关显隐。全部不碰真实下载、真实模型、真实数据（FILEWISE_HOME 指向临时目录）。
@MainActor
final class PolishV080Tests: XCTestCase {
    private var telemetryWasEnabled = true
    private var home: URL!
    private var browser: BrowserState!
    private var pane: PaneState!

    override func setUp() async throws {
        telemetryWasEnabled = Telemetry.isEnabled
        Telemetry.isEnabled = false
        home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("PolishV080Tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        setenv("FILEWISE_HOME", home.appendingPathComponent("support").path, 1)
        browser = BrowserState()
        pane = PaneState(home, owner: browser)
        browser.panes = [pane]
        pane.phase = .loaded
    }
    override func tearDown() async throws {
        for t in browser?.allTabs ?? [] { t.shutDown() }
        pane?.shutDown(); pane = nil; browser = nil
        Telemetry.isEnabled = telemetryWasEnabled
        try? FileManager.default.removeItem(at: home)
        unsetenv("FILEWISE_HOME")
    }

    private func item(_ name: String, suggestion: String? = nil, conf: String = "—", reason: String = "", accept: Bool = false) -> FileItem {
        var it = FileItem(url: home.appendingPathComponent(name), name: name, isDir: false, size: 10,
                          modified: Date(timeIntervalSince1970: 1_000_000), created: Date(timeIntervalSince1970: 1_000_000))
        it.suggestion = suggestion; it.conf = conf; it.reason = reason; it.accept = accept
        return it
    }

    // MARK: 对照表：默认勾选与计数

    func testLowConfidenceSuggestionsAreNotCheckedByDefault() {
        func p(_ conf: String, changed: Bool = true) -> Proposal {
            Proposal(url: home, oldName: "a", newName: "b", confidence: conf, reason: "r", changed: changed)
        }
        XCTAssertTrue(p("high").defaultAccept)
        XCTAssertTrue(p("medium").defaultAccept)
        XCTAssertFalse(p("low").defaultAccept, "低把握的建议默认不勾，由用户自己决定")
        XCTAssertFalse(p("high", changed: false).defaultAccept, "没有改动的不会被勾")
    }

    func testCountsAndStatusSummaryFollowTheChecks() {
        pane.items = [
            item("a.pdf", suggestion: "A.pdf", conf: "high", reason: "发票", accept: true),
            item("b.pdf", suggestion: "B.pdf", conf: "medium", reason: "合同", accept: true),
            item("c.jpg", suggestion: "C.jpg", conf: "low", reason: "像收据", accept: false),
            item("d.pdf", reason: "已是合适的名字"),
        ]
        var counts = browser.organizeCounts
        XCTAssertEqual([counts.suggested, counts.checked, counts.low, counts.kept], [3, 2, 1, 1])
        XCTAssertEqual(counts.checked, browser.acceptCount, "状态栏的「已勾选」与工具条「应用 · n」同一个数")
        XCTAssertEqual(counts.summary, "3 个有建议，已勾选 2 个 · 1 个把握低，默认没勾 · 1 个保持原样")

        browser.setAccept(home.appendingPathComponent("c.jpg"), true)
        browser.setAccept(home.appendingPathComponent("a.pdf"), false)
        counts = browser.organizeCounts
        XCTAssertEqual(counts.checked, 2)
        XCTAssertEqual(counts.checked, browser.acceptCount)
        XCTAssertTrue(counts.summary.hasPrefix("3 个有建议，已勾选 2 个"))
    }

    // MARK: 整理：默认勾选落到列表 + 可取消

    private func stubStore(delayNs: UInt64 = 0, lowFor: Set<String> = []) -> ScenarioCache {
        ScenarioCache(compute: { url, _, _ in
            if delayNs > 0 { try? await Task.sleep(nanoseconds: delayNs) }
            var m = ScenarioMatch(kind: .document, conf: lowFor.contains(url.lastPathComponent) ? .low : .high)
            m.recognized = "识别：" + url.lastPathComponent; m.base = "主体-" + url.deletingPathExtension().lastPathComponent; m.renameReady = true
            return ScenarioAnalysis(text: "足够长的正文内容 " + url.lastPathComponent, src: "text", match: m)
        })
    }

    private func makeFiles(_ n: Int) throws -> [URL] {
        try (0..<n).map { i in
            let u = home.appendingPathComponent("f\(i).txt")
            try Data(repeating: 0x61, count: 50).write(to: u)
            return u
        }
    }

    func testOrganizeChecksHighConfidenceAndLeavesLowUnchecked() async throws {
        let urls = try makeFiles(4)
        pane.items = urls.map { item($0.lastPathComponent) }
        browser.scenarioStore = stubStore(lowFor: ["f3.txt"])
        await browser.organizeURLs(urls)
        let byName = Dictionary(uniqueKeysWithValues: pane.items.map { ($0.name, $0) })
        XCTAssertTrue(byName["f0.txt"]?.accept ?? false)
        XCTAssertNotNil(byName["f3.txt"]?.suggestion, "低把握也给出建议")
        XCTAssertFalse(byName["f3.txt"]?.accept ?? true, "但默认不勾")
        XCTAssertFalse(byName["f0.txt"]?.reason.isEmpty ?? true, "「读到」列有内容")
        XCTAssertFalse(browser.scanning)
        XCTAssertTrue(pane.items.allSatisfy { !$0.organizing }, "整理结束后没有「正在读取」残留")
        XCTAssertEqual(browser.status, browser.organizeCounts.summary)
    }

    func testOrganizeCanBeCancelledAndKeepsNoPendingMarks() async throws {
        let urls = try makeFiles(12)
        pane.items = urls.map { item($0.lastPathComponent) }
        browser.scenarioStore = stubStore(delayNs: 250_000_000)
        let run = Task { await browser.organizeURLs(urls) }
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertTrue(browser.scanning, "整理在跑")
        XCTAssertTrue(pane.items.contains { $0.organizing }, "没轮到的行标「正在读取」")
        browser.cancelOrganize()
        await run.value
        XCTAssertFalse(browser.scanning, "取消后立即结束")
        XCTAssertTrue(pane.items.allSatisfy { !$0.organizing }, "取消后没轮到的行恢复原样")
        XCTAssertLessThan(pane.items.filter { $0.suggestion != nil }.count, 12, "没读完的不会有建议")
        XCTAssertTrue(browser.status.hasPrefix("已取消整理"), browser.status)
    }

    // MARK: 本地大脑：磁盘不足文案

    func testDiskShortageMessageIsHumanAndSaysTwoPointSixGB() throws {
        let dl = ModelDownload()
        dl.freeSpaceProvider = { 1_400_000_000 }
        let spec = ModelDownload.Spec(urls: ["http://127.0.0.1:9/never"], sha256: "00",
                                      targetPath: home.appendingPathComponent("models/m.gguf").path,
                                      needBytes: 2_600_000_000, label: L("约 2GB"))
        dl.start(spec)
        guard case .failed(let message) = dl.state else { return XCTFail("预检应同步失败，实际 \(dl.state)") }
        XCTAssertFalse(message.contains("约 约"), message)
        XCTAssertTrue(message.contains("2.6 GB"), message)
        XCTAssertEqual(dl.failureKind, .disk(needBytes: 2_600_000_000, freeBytes: 1_400_000_000))
        let view = BrainViewState(phase: .failed(dl.failureKind))
        XCTAssertTrue(view.detail.contains("1.4 GB"), view.detail)
    }

    func testFailureKindClassification() {
        XCTAssertEqual(BrainFailureKind.classify(sourceReason: "sha256", message: ""), .incomplete)
        XCTAssertEqual(BrainFailureKind.classify(sourceReason: "http", message: ""), .source)
        XCTAssertEqual(BrainFailureKind.classify(sourceReason: "mismatch", message: ""), .source)
        XCTAssertEqual(BrainFailureKind.classify(sourceReason: "network", message: ""), .network)
        XCTAssertEqual(BrainFailureKind.classify(sourceReason: nil, message: "磁盘写入失败"), .storage("磁盘写入失败"))
    }

    func testEtaNeedsEnoughSamplesAndIsRoughlyRight() {
        XCTAssertNil(ModelDownload.eta(written: 4_000_000, total: 2_000_000_000, startBytes: 0, elapsed: 5), "不足 8 MB 不给")
        XCTAssertNil(ModelDownload.eta(written: 50_000_000, total: 2_000_000_000, startBytes: 0, elapsed: 1), "不足 3 秒不给")
        // 10 MB/s，剩 1000 MB → 100 秒
        XCTAssertEqual(ModelDownload.eta(written: 1_000_000_000, total: 2_000_000_000, startBytes: 0, elapsed: 100), 100)
        // 续传：起点 900 MB 不计入速度
        XCTAssertEqual(ModelDownload.eta(written: 1_000_000_000, total: 2_000_000_000, startBytes: 900_000_000, elapsed: 10), 100)
    }

    // MARK: BrainStatusView 8 种状态

    func testBrainStatusHasEightDistinctHumanStates() {
        let states: [(String, BrainViewState)] = [
            ("排队", BrainViewState(phase: .queued)),
            ("下载中", BrainViewState(phase: .downloading, fraction: 0.43, downloadedMB: 900, totalMB: 2_105, etaSeconds: 170, source: "ModelScope")),
            ("校验", BrainViewState(phase: .verifying)),
            ("网络断了", BrainViewState(phase: .failed(.network), downloadedMB: 900, totalMB: 2_105)),
            ("下载源", BrainViewState(phase: .failed(.source), downloadedMB: 900, totalMB: 2_105)),
            ("不完整", BrainViewState(phase: .failed(.incomplete))),
            ("磁盘", BrainViewState(phase: .failed(.disk(needBytes: 2_600_000_000, freeBytes: 1_400_000_000)))),
            ("完成", BrainViewState(phase: .ready)),
        ]
        var seen = Set<String>()
        for (name, st) in states {
            XCTAssertFalse(st.headline.isEmpty, name); XCTAssertFalse(st.detail.isEmpty, name)
            XCTAssertTrue(seen.insert(st.headline).inserted, "\(name) 的标题与别的状态重复：\(st.headline)")
            for bad in ["HTTP", "sha256", "416", "NSURLError", "约 约"] {
                XCTAssertFalse((st.headline + st.detail).contains(bad), "\(name) 露出了系统话术 \(bad)")
            }
        }
        XCTAssertEqual(states[1].1.headline, "正在下载本地大脑 43%")
        XCTAssertEqual(states[1].1.detail, "900 MB / 2,105 MB · 约 3 分钟")
        XCTAssertEqual(states[3].1.headline, "网络断开了，下载停在 42%")   // 900 / 2105，整数百分比
        XCTAssertEqual(BrainFailureKind.incomplete.retryLabel, "重新下载")
        XCTAssertEqual(BrainFailureKind.network.retryLabel, "重试")
    }

    func testBrainStatusViewRendersEveryStateOffscreen() throws {
        for phase in [BrainViewState.Phase.needsSetup, .queued, .downloading, .verifying, .failed(.network), .failed(.source), .failed(.incomplete),
                      .failed(.disk(needBytes: 2_600_000_000, freeBytes: 1_400_000_000)), .ready] {
            let st = BrainViewState(phase: phase, fraction: 0.4, downloadedMB: 800, totalMB: 2_100, etaSeconds: 90, source: "ModelScope")
            let png = try XCTUnwrap(OffscreenRender.pngData(BrainStatusView(state: st), width: 440), "\(phase) 渲染失败")
            XCTAssertGreaterThan(png.count, 1_000)
        }
    }

    // MARK: 对照表四列（真表格）

    func testReviewColumnsAppearOnlyAfterOrganizingAndShowReadingConfidenceAndCheckbox() throws {
        let prefsSuite = "PolishV080Tests-prefs-" + UUID().uuidString
        FileColumnPrefs.defaults = UserDefaults(suiteName: prefsSuite)!
        defer { FileColumnPrefs.defaults.removePersistentDomain(forName: prefsSuite); FileColumnPrefs.defaults = .standard }
        let c = FileTableView.Coordinator(pane: pane, state: browser)
        let scroll = FileTableView.build(coordinator: c, pane: pane)
        let table = try XCTUnwrap(c.table)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = scroll
        scroll.frame = NSRect(x: 0, y: 0, width: 1000, height: 300)
        window.layoutIfNeeded()
        defer { window.contentView = nil }
        func hidden(_ col: FileColumn) -> Bool? { table.tableColumn(withIdentifier: .init(col.rawValue))?.isHidden }
        func cell(_ col: FileColumn, row: Int) -> NSTableCellView? {
            table.view(atColumn: table.column(withIdentifier: .init(col.rawValue)), row: row, makeIfNecessary: true) as? NSTableCellView
        }

        pane.items = [item("plain.txt")]; c.apply()
        for col in [FileColumn.accept, .read, .suggestion, .confidence] { XCTAssertEqual(hidden(col), true, "没整理过：\(col) 列隐藏") }

        pane.items = [
            item("a.pdf", suggestion: "发票.pdf", conf: "high", reason: "增值税发票", accept: true),
            item("b.jpg", suggestion: "收据.jpg", conf: "low", reason: "像收据", accept: false),
            item("c.pdf", reason: "已是合适的名字"),
        ]
        c.apply()
        for col in [FileColumn.accept, .read, .suggestion, .confidence] { XCTAssertEqual(hidden(col), false, "整理过：\(col) 列出现") }
        XCTAssertLessThan(table.column(withIdentifier: .init("accept")), table.column(withIdentifier: .init("name")), "勾选在名称左边")
        XCTAssertEqual(cell(.read, row: 0)?.textField?.stringValue, "增值税发票")
        XCTAssertEqual(cell(.read, row: 2)?.textField?.stringValue, "已是合适的名字", "保持原样的行也写清「读到」了什么")
        XCTAssertTrue(cell(.confidence, row: 0)?.textField?.attributedStringValue.string.contains("高") ?? false)
        XCTAssertTrue(cell(.confidence, row: 1)?.textField?.attributedStringValue.string.contains("低") ?? false)
        XCTAssertEqual(cell(.confidence, row: 2)?.textField?.attributedStringValue.string, "", "没有建议的行不写把握")
        let box0 = try XCTUnwrap((cell(.accept, row: 0) as? AcceptCellView)?.box)
        let box1 = try XCTUnwrap((cell(.accept, row: 1) as? AcceptCellView)?.box)
        let box2 = try XCTUnwrap((cell(.accept, row: 2) as? AcceptCellView)?.box)
        XCTAssertEqual(box0.state, .on); XCTAssertEqual(box1.state, .off)
        XCTAssertTrue(box2.isHidden, "没有建议的行没有勾选框")

        // 点勾选框 → 写回窗格，计数同步
        box1.performClick(nil)
        XCTAssertTrue(pane.items[1].accept)
        XCTAssertEqual(browser.acceptCount, 2)
    }

    // MARK: 侧栏协作分区跟开关走

    func testCollaborationSidebarSectionFollowsTheSwitch() throws {
        let key = "showAICollaboration"
        let previous = UserDefaults.standard.object(forKey: key)
        defer { if let previous { UserDefaults.standard.set(previous, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) } }
        // 侧栏每个可折叠分区的标题上有一个展开 / 收起控件（无障碍树里的 AXDisclosureTriangle）；开关打开时会多出协作分区的那一个
        func sectionToggleCount() -> Int {
            let host = NSHostingView(rootView: Sidebar().environment(browser).frame(width: 240, height: 700))
            let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 700), styleMask: [.borderless], backing: .buffered, defer: false)
            win.contentView = host
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.4))
            host.layoutSubtreeIfNeeded()
            var n = 0
            func walk(_ e: Any, depth: Int = 0) {
                guard depth < 12 else { return }
                if let o = e as? NSAccessibilityProtocol {
                    if o.accessibilityRole() == .disclosureTriangle { n += 1 }
                    (o.accessibilityChildren() ?? []).forEach { walk($0, depth: depth + 1) }
                }
                if let v = e as? NSView { v.subviews.forEach { walk($0, depth: depth + 1) } }
            }
            walk(host)
            return n
        }
        UserDefaults.standard.set(false, forKey: key)
        let off = sectionToggleCount()
        UserDefaults.standard.set(true, forKey: key)
        let on = sectionToggleCount()
        XCTAssertGreaterThan(off, 0, "至少数得到别的分区")
        XCTAssertGreaterThan(on, off, "开关打开：多出协作分区的展开控件；关着时不出现")
        UserDefaults.standard.set(false, forKey: key)
        XCTAssertEqual(sectionToggleCount(), off, "再关上：回到原样")
    }
}
