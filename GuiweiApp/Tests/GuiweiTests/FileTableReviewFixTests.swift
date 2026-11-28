import XCTest
import AppKit
@testable import Guiwei
import FilewiseCore

// 复审后在真表格上补的行为测试：拼音预算不卡主线程（#7）、排序后选中项保持可见（MINOR 11）、
// 列宽落盘去抖且只存用户的拖动（MINOR 18）。搭法同 FileTableViewFMTests：不经 SwiftUI，直接驱动 Coordinator。
@MainActor
final class FileTableReviewFixTests: XCTestCase {
    private var telemetryWasEnabled = true
    private var home: URL!
    private var browser: BrowserState!
    private var pane: PaneState!
    private var c: FileTableView.Coordinator!
    private var scroll: NSScrollView!
    private var table: FileNSTableView!
    private var window: NSWindow!
    private var prefsSuite = ""

    override func setUp() async throws {
        telemetryWasEnabled = Telemetry.isEnabled
        Telemetry.isEnabled = false
        prefsSuite = "FileTableReviewFixTests-prefs-" + UUID().uuidString
        FileColumnPrefs.defaults = UserDefaults(suiteName: prefsSuite)!
        home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("FileTableReviewFix-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        setenv("FILEWISE_HOME", home.appendingPathComponent("support").path, 1)
        browser = BrowserState()
        pane = PaneState(home, owner: browser)
        browser.panes = [pane]
        c = FileTableView.Coordinator(pane: pane, state: browser)
        scroll = FileTableView.build(coordinator: c, pane: pane)
        table = c.table
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = scroll
        scroll.frame = NSRect(x: 0, y: 0, width: 800, height: 300)
        window.layoutIfNeeded()
        pane.phase = .loaded
    }
    override func tearDown() async throws {
        window?.contentView = nil
        window = nil
        FileColumnPrefs.defaults.removePersistentDomain(forName: prefsSuite)
        FileColumnPrefs.defaults = .standard
        for t in browser?.allTabs ?? [] { t.shutDown() }   // 先停监听、作废列举，再删临时目录：泄漏的窗格会回退到系统临时目录并一直监听它（复审 4 #1）
        pane?.shutDown(); pane = nil; browser = nil
        Telemetry.isEnabled = telemetryWasEnabled
        try? FileManager.default.removeItem(at: home)
        unsetenv("FILEWISE_HOME")
    }

    private func item(_ name: String, size: Int64 = 10) -> FileItem {
        FileItem(url: home.appendingPathComponent(name), name: name, isDir: false, size: size,
                 modified: Date(timeIntervalSince1970: 1_000_000), created: Date(timeIntervalSince1970: 1_000_000))
    }
    private func load(_ items: [FileItem]) { pane.items = items; c.apply() }
    private func wait(_ what: String, timeout: TimeInterval = 10, _ cond: () -> Bool) async {
        let t0 = Date()
        while !cond() {
            if Date().timeIntervalSince(t0) > timeout { XCTFail("等待超时：\(what)"); return }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    // MARK: 拼音预算（复审 #7）

    /// 1 万个中文名：列表落地后拼音钥匙在后台预算，主线程第一次敲键不转拼音（旧实现这一下要卡约 1 秒）
    func testPinyinIsPrecomputedInBackgroundAndTypeSelectStaysCheapOnMainThread() async throws {
        var items = (0..<10_000).map { item("中文文件\($0).txt") }
        items[5000] = item("汉字特别.txt")
        load(items)

        let t0 = Date()
        c.typeSelect("h", at: 100.0)          // 后台还没算完：只做普通前缀匹配，不当场转 1 万个拼音
        let cold = Date().timeIntervalSince(t0)
        XCTAssertLessThan(cold, 0.3, "主线程第一次敲键不能转拼音（1 万个约 1 秒），实测 \(cold)s")

        await wait("后台预算完拼音") { self.c.nameKeys.missingCount(in: self.c.items, stopAfter: 0) == 0 }
        XCTAssertGreaterThanOrEqual(c.nameKeys.count, 10_000)

        let t1 = Date()
        c.typeSelect("h", at: 200.0); c.typeSelect("z", at: 200.1); c.typeSelect("t", at: 200.2)   // 汉字特别 → hzt
        let warm = Date().timeIntervalSince(t1)
        XCTAssertEqual(table.selectedRow, 5000, "预算好之后，拼音首字母 hzt 命中「汉字特别」")
        XCTAssertLessThan(warm, 0.3, "之后每个键只是查表，实测 \(warm)s")
    }

    /// 只有几个汉字名还没算好时当场转（比等后台更准），不会让刚打开的小目录里拼音失灵
    func testSmallListConvertsPinyinImmediately() {
        load([item("alpha.txt"), item("中国报告.pdf"), item("beta.txt")])
        c.typeSelect("z", at: 10.0); c.typeSelect("g", at: 10.2)
        XCTAssertEqual(table.selectedRow, 1, "小目录里 zg 立刻命中「中国报告」")
    }

    func testNameKeyCacheLookupNeverComputes() {
        let cache = NameKeyCache()
        let it = item("中国.txt")
        XCTAssertNil(cache.lookup(it))
        XCTAssertEqual(cache.count, 0, "lookup 只查表，不计算")
        XCTAssertEqual(cache.missingCount(in: [it, item("ascii.txt")], stopAfter: 10), 1, "纯英文名不算「没算好」")
        cache.warm([it, item("ascii.txt")])
        XCTAssertEqual(cache.count, 1, "纯英文名不进表（本来就便宜）")
        XCTAssertEqual(cache.lookup(it)?.initials, "zg")
        let renamed = FileItem(url: it.url, name: "别的.txt", isDir: false, size: 1, modified: .distantPast, created: .distantPast)
        XCTAssertNil(cache.lookup(renamed), "同一个 URL 改了名，旧钥匙作废")
    }

    func testTypeSelectWithoutComputingFallsBackToPlainPrefix() {
        let items = [item("中国报告.pdf"), item("report.pdf")]
        let cold = NameKeyCache()
        XCTAssertNil(TypeSelect.firstMatch(in: items, query: "zg", cache: cold, computeMissing: false), "没算好就不做拼音匹配")
        XCTAssertEqual(TypeSelect.firstMatch(in: items, query: "rep", cache: cold, computeMissing: false), 1, "英文名的普通前缀照常")
        XCTAssertEqual(TypeSelect.firstMatch(in: items, query: "中", cache: cold, computeMissing: false), 0, "汉字名按原文前缀照常")
        XCTAssertEqual(cold.count, 0)
        XCTAssertEqual(TypeSelect.firstMatch(in: items, query: "zg", cache: cold), 0, "默认（同步）仍然转拼音")
    }

    // MARK: 排序后选中项保持可见（MINOR 11）

    func testSortChangeKeepsSelectedRowVisible() {
        let many = (0..<500).map { item(String(format: "f%03d.txt", $0)) }
        load(many)
        let target = many[250]
        pane.selection = [target.url]; c.apply()
        XCTAssertTrue(table.visibleRect.intersects(table.rect(ofRow: 250)), "前提：程序选中后滚到了可见")
        // 同一个键再点 = 翻转方向：选中项从第 250 行换到第 249 行，而旧的锚定逻辑会按「原来顶部那一行」摆放，把它甩出视野
        pane.setSort(.name)
        c.apply()
        let row = c.row(for: target.url)
        XCTAssertEqual(row, 249)
        XCTAssertEqual(table.selectedRowIndexes, IndexSet(integer: 249))
        XCTAssertTrue(table.visibleRect.intersects(table.rect(ofRow: 249)), "排序后选中项保持可见")
    }

    func testSortChangeWithoutSelectionKeepsAnchor() {
        let many = (0..<500).map { item(String(format: "f%03d.txt", $0)) }
        load(many)
        table.scrollRowToVisible(300)
        let y = table.visibleRect.minY
        XCTAssertGreaterThan(y, 100)
        pane.setSort(.size)   // 没有选中项：不该有滚动动作冒出来（名字相同大小相同，顺序不变 → 直接 identical）
        c.apply()
        XCTAssertEqual(table.visibleRect.minY, y, accuracy: 0.5)
    }

    // MARK: 列宽落盘（MINOR 18）

    private func postResize() {
        NotificationCenter.default.post(name: NSTableView.columnDidResizeNotification, object: table)
    }

    func testColumnLayoutIsSavedOnlyForUserDragsAndDebounced() async {
        c.layoutSaveDelay = 0.05
        // 窗口缩放 / 代码改列宽：不是用户拖表头，不存（否则多个窗格互相盖掉用户调好的宽度）
        c.isUserAdjustingColumns = { false }
        for _ in 0..<20 { postResize() }
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(c.layoutWrites, 0, "被动的列宽变化不落盘")
        XCTAssertTrue(FileColumnPrefs.layout().widths.isEmpty)

        // 用户拖表头：拖动的每一帧都有通知，停手之后只写一次，写的是最终宽度
        c.isUserAdjustingColumns = { true }
        let col = table.tableColumn(withIdentifier: .init(FileColumn.size.rawValue))!
        for w in stride(from: CGFloat(80), through: 140, by: 3) { col.width = w; postResize() }
        XCTAssertEqual(c.layoutWrites, 0, "去抖：拖动期间不写")
        try? await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertEqual(c.layoutWrites, 1, "停手后只写一次")
        XCTAssertEqual(FileColumnPrefs.layout().widths[FileColumn.size.rawValue] ?? 0, col.width, accuracy: 0.5)
    }
}
