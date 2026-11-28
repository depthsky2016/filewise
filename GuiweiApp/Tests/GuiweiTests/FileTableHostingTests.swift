import XCTest
import AppKit
import SwiftUI
@testable import Guiwei
import FilewiseCore

// 真的经过 SwiftUI：把 FileListView 放进 NSHostingView，改 PaneState / BrowserState 的状态，
// 验证 updateNSView 里读到的 Observation 依赖真的会把变化推给表格（刷新 / 选中 / 新建文件夹进改名）。
// 这是 FileTableViewFMTests（直接调 apply()）验不到的那一层。
@MainActor
final class FileTableHostingTests: XCTestCase {
    private var telemetryWasEnabled = true
    private var home: URL!
    private var browser: BrowserState!
    private var pane: PaneState!
    private var window: NSWindow!
    private var table: FileNSTableView!
    private var prefsSuite = ""

    override func setUp() async throws {
        telemetryWasEnabled = Telemetry.isEnabled
        Telemetry.isEnabled = false
        prefsSuite = "FileTableHostingTests-prefs-" + UUID().uuidString
        FileColumnPrefs.defaults = UserDefaults(suiteName: prefsSuite)!
        home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("FileTableHosting-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        setenv("FILEWISE_HOME", home.appendingPathComponent("support").path, 1)
        browser = BrowserState()
        pane = PaneState(home, owner: browser)
        browser.panes = [pane]
        pane.phase = .loaded
        let host = NSHostingView(rootView: FileListView(pane: pane).environment(browser))
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 320), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        host.frame = NSRect(x: 0, y: 0, width: 900, height: 320)
        window.layoutIfNeeded()
        await spin()
        table = try XCTUnwrap(find(in: host), "NSHostingView 里应该有 FileNSTableView")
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

    private func find(in view: NSView) -> FileNSTableView? {
        if let t = view as? FileNSTableView { return t }
        for s in view.subviews { if let t = find(in: s) { return t } }
        return nil
    }
    private func spin(_ seconds: TimeInterval = 0.25) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }
    private func item(_ name: String, dir: Bool = false, size: Int64 = 10) -> FileItem {
        FileItem(url: home.appendingPathComponent(name), name: name, isDir: dir, size: size,
                 modified: Date(timeIntervalSince1970: 1_000_000), created: Date(timeIntervalSince1970: 1_000_000))
    }
    private func cellText(_ col: FileColumn, row: Int) -> String? {
        (table.view(atColumn: table.column(withIdentifier: .init(col.rawValue)), row: row, makeIfNecessary: true) as? NSTableCellView)?.textField?.stringValue
    }

    func testItemsChangesReachTheTableThroughSwiftUI() async throws {
        pane.items = (0..<5).map { item("f\($0).txt") }
        await spin()
        XCTAssertEqual(table.numberOfRows, 5, "pane.items 变化要通过 SwiftUI 推到表格")
        var changed = pane.items
        changed[2] = FileItem(url: changed[2].url, name: "f2.txt", isDir: false, size: 5_000_000,
                              modified: Date(timeIntervalSince1970: 3_000_000), created: changed[2].created)
        pane.items = changed
        await spin()
        XCTAssertTrue(cellText(.size, row: 2)?.contains("MB") ?? false, "大小变化要刷到格子里：\(cellText(.size, row: 2) ?? "nil")")
        pane.items[0].suggestion = "发票-2026"   // 原地改动
        await spin()
        XCTAssertEqual(table.tableColumn(withIdentifier: .init("suggestion"))?.isHidden, false, "AI 建议出现后建议列显示")
        XCTAssertEqual(cellText(.suggestion, row: 0), "发票-2026")
    }

    func testSelectionAndFilterChangesReachTheTable() async throws {
        pane.items = (0..<6).map { item("f\($0).txt") }
        await spin()
        pane.selection = [pane.items[4].url]
        await spin()
        XCTAssertEqual(table.selectedRow, 4, "程序设置的选中要通过 SwiftUI 同步到表格")
        pane.filterText = "f1"
        await spin()
        XCTAssertEqual(table.numberOfRows, 1, "筛选词变化要通过 SwiftUI 推到表格")
        pane.filterText = ""
        await spin()
        XCTAssertEqual(table.numberOfRows, 6)
    }

    func testSortChangeReachesTableHeaderAndRows() async throws {
        pane.items = [item("b.txt", size: 1), item("a.txt", size: 9), item("c.txt", size: 5)]
        await spin()
        pane.setSort(.size)   // 菜单路径：排序 + 表头箭头
        await spin()
        XCTAssertEqual(table.sortDescriptors.first?.key, "size")
        XCTAssertEqual((0..<3).compactMap { cellText(.name, row: $0) }, ["b.txt", "c.txt", "a.txt"], "按大小升序")
    }

    func testNewFolderRequestStartsEditingThroughSwiftUI() async throws {
        pane.items = [item("a.txt")]
        await spin()
        let folder = item("未命名文件夹", dir: true)
        browser.editingRename = folder.url   // BrowserState.newFolder 的做法：先设 editingRename，列表晚一步才刷新出来
        await spin(0.1)
        XCTAssertFalse(table.window?.firstResponder is NSTextView)
        pane.items = [item("a.txt"), folder]
        await spin(0.4)
        XCTAssertEqual(table.selectedRow, 1, "行出现后选中")
        XCTAssertTrue((table.window?.firstResponder as? NSTextView)?.delegate is NSTextField, "并进入编辑（右栏重命名按钮同一条路径）")
        window.makeFirstResponder(table)
        await spin()
        XCTAssertNil(browser.editingRename)
    }

    func testFolderChangeStartsFromTopAndClearsOldRows() async throws {
        pane.items = (0..<300).map { item(String(format: "f%03d.txt", $0)) }
        await spin()
        table.scrollRowToVisible(250)
        XCTAssertGreaterThan(table.visibleRect.minY, 100)
        // 切目录：旧内容立即清空
        let other = home.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        pane.navigate(to: other)
        await spin(0.4)
        XCTAssertEqual(table.numberOfRows, 0, "切到空目录后表格是空的")
        XCTAssertLessThan(table.visibleRect.minY, 5, "新目录从顶部开始")
    }
}
