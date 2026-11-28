import XCTest
import AppKit
import SwiftUI
@testable import Guiwei
import FilewiseCore

// D 线：导航记忆。后退 / 前进回到文件夹时恢复离开时的选中与滚动位置；切标签回来恢复滚动；每文件夹记住列表 / 图标视图；
// 鼠标侧键 / 轻扫的方向判定。滚动相关的用例在真实 NSHostingView + NSTableView 里跑（不显示窗口、不启动 App）。
@MainActor
final class NavMemoryFMDTests: XCTestCase {
    private var telemetryWasEnabled = true
    private var home: URL!
    private var big: URL!
    private var browser: BrowserState!
    private var pane: PaneState!
    private var window: NSWindow?
    private var prefsSuite = ""

    override func setUp() async throws {
        telemetryWasEnabled = Telemetry.isEnabled
        Telemetry.isEnabled = false
        prefsSuite = "NavMemoryFMDTests-prefs-" + UUID().uuidString
        FileColumnPrefs.defaults = UserDefaults(suiteName: prefsSuite)!
        home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("NavMemoryFMD-" + UUID().uuidString)
        big = home.appendingPathComponent("big")
        try FileManager.default.createDirectory(at: big.appendingPathComponent("zsub"), withIntermediateDirectories: true)
        for i in 0..<150 { try Data("x".utf8).write(to: big.appendingPathComponent(String(format: "f%03d.txt", i))) }
        setenv("FILEWISE_HOME", home.appendingPathComponent("support").path, 1)
        browser = BrowserState()
        pane = PaneState(big, owner: browser)
        browser.panes = [pane]
    }
    override func tearDown() async throws {
        window?.contentView = nil
        window = nil
        for t in browser?.allTabs ?? [] { t.shutDown() }
        FileColumnPrefs.defaults.removePersistentDomain(forName: prefsSuite)
        FileColumnPrefs.defaults = .standard
        Telemetry.isEnabled = telemetryWasEnabled
        try? FileManager.default.removeItem(at: home)
        unsetenv("FILEWISE_HOME")
    }

    // MARK: 工具

    private func spin(_ s: TimeInterval = 0.15) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
    private func wait(_ what: String, timeout: TimeInterval = 5, _ cond: () -> Bool) async throws {
        let t0 = Date()
        while !cond() {
            if Date().timeIntervalSince(t0) > timeout { XCTFail("等待超时：\(what)"); return }
            await spin(0.03)
        }
    }
    private func host<V: View>(_ view: V) {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        let h = NSHostingView(rootView: view.environment(browser))
        h.frame = NSRect(x: 0, y: 0, width: 800, height: 300)
        w.contentView = h
        w.layoutIfNeeded()
        window = w
    }
    private func table(for p: PaneState) -> FileNSTableView? {
        guard let t = PaneTableRegistry.table(for: p.id), t.window != nil else { return nil }
        return t
    }
    private func topRow(_ t: FileNSTableView) -> Int { t.rows(in: t.visibleRect).location }
    private func scroll(_ t: FileNSTableView, toRow r: Int) {
        let clip = t.enclosingScrollView!.contentView
        clip.scroll(to: NSPoint(x: 0, y: t.rect(ofRow: r).minY))
        t.enclosingScrollView!.reflectScrolledClipView(clip)
    }
    private func row(_ t: FileNSTableView, _ name: String) -> Int? {
        t.coordinator?.items.firstIndex { $0.name == name }
    }
    /// 等表格显示 p 的当前文件夹、且行数对上
    private func waitTable(_ p: PaneState, rows: Int) async throws -> FileNSTableView {
        try await wait("表格就位") {
            guard let t = self.table(for: p), let c = t.coordinator else { return false }
            return p.phase == .loaded && c.items.count == rows && t.numberOfRows == rows
                && c.items.first?.url.deletingLastPathComponent().selectionKey == p.current.selectionKey
        }
        await spin()
        return try XCTUnwrap(table(for: p))
    }

    // MARK: 后退 / 前进恢复选中与滚动

    func testBackRestoresSelectionAndScrollPosition() async throws {
        host(FileListView(pane: pane))
        pane.refresh()
        var t = try await waitTable(pane, rows: 151)
        let target = try XCTUnwrap(pane.items.first { $0.name == "f110.txt" })
        pane.selection = [target.url]
        await spin()
        scroll(t, toRow: 100)
        await spin()
        XCTAssertEqual(topRow(t), 100)

        pane.navigate(to: big.appendingPathComponent("zsub"))
        try await wait("进了 zsub") { self.pane.phase == .loaded && self.pane.current.lastPathComponent == "zsub" }
        await spin()
        pane.goBack()
        t = try await waitTable(pane, rows: 151)
        XCTAssertEqual(pane.selection.map(\.lastPathComponent), ["f110.txt"], "后退回来：选中还是离开时那一项")
        XCTAssertEqual(topRow(t), 100, "后退回来：滚动位置还是离开时那样，而不是回到顶部")
        XCTAssertEqual(t.selectedRowIndexes, IndexSet(integer: try XCTUnwrap(row(t, "f110.txt"))), "表格的选中同步")

        // 从记住的文件夹再前进：zsub 离开时什么都没选
        pane.goForward()
        try await wait("前进回 zsub") { self.pane.phase == .loaded && self.pane.current.lastPathComponent == "zsub" }
        XCTAssertTrue(pane.selection.isEmpty)
    }

    func testOrdinaryNavigationIntoRememberedFolderStartsFresh() async throws {
        host(FileListView(pane: pane))
        pane.refresh()
        var t = try await waitTable(pane, rows: 151)
        pane.selection = [try XCTUnwrap(pane.items.first { $0.name == "f120.txt" }).url]
        await spin()
        scroll(t, toRow: 110)
        await spin()
        pane.navigate(to: big.appendingPathComponent("zsub"))
        try await wait("zsub") { self.pane.phase == .loaded && self.pane.current.lastPathComponent == "zsub" }
        await spin()
        pane.navigate(to: big)                            // 不是后退：普通导航进同一个文件夹
        t = try await waitTable(pane, rows: 151)
        XCTAssertTrue(pane.selection.isEmpty, "普通导航不套用记忆（与访达一致）")
        XCTAssertEqual(topRow(t), 0)
    }

    func testHistoryMenuJumpAlsoRestores() async throws {
        host(FileListView(pane: pane))
        pane.refresh()
        let t = try await waitTable(pane, rows: 151)
        pane.selection = [try XCTUnwrap(pane.items.first { $0.name == "f005.txt" }).url]
        await spin()
        _ = t
        let sub = big.appendingPathComponent("zsub")
        try FileManager.default.createDirectory(at: sub.appendingPathComponent("deeper"), withIntermediateDirectories: true)
        pane.navigate(to: sub)
        try await wait("zsub") { self.pane.phase == .loaded && self.pane.current.lastPathComponent == "zsub" }
        pane.navigate(to: sub.appendingPathComponent("deeper"))
        try await wait("deeper") { self.pane.phase == .loaded && self.pane.current.lastPathComponent == "deeper" }
        pane.jumpBack(2)
        try await wait("跳回 big") { self.pane.phase == .loaded && self.pane.current.selectionKey == self.big.selectionKey && !self.pane.selection.isEmpty }
        XCTAssertEqual(pane.selection.map(\.lastPathComponent), ["f005.txt"], "历史菜单一次跳多步同样恢复")
    }

    func testMemoryIsBoundedPerPane() {
        for i in 0..<(PaneState.folderMemoryLimit + 10) {
            pane.folderMemoryOrder.append("/k\(i)"); pane.folderMemory["/k\(i)"] = FolderViewMemory(selection: [], scroll: nil)
        }
        pane.phase = .loaded
        pane.rememberView()
        XCTAssertEqual(pane.folderMemory.count, PaneState.folderMemoryLimit, "记忆有上限，最久没用的先丢")
        XCTAssertNotNil(pane.folderMemory[big.selectionKey], "刚记下的在")
    }

    // MARK: 切标签恢复滚动

    private struct ActiveTabHost: View {
        @Environment(BrowserState.self) private var s
        var body: some View { FileListView(pane: s.activePane) }
    }

    func testSwitchingTabsRestoresEachTabsScrollAndSelection() async throws {
        host(ActiveTabHost())
        pane.go(big, record: false)
        var t1 = try await waitTable(pane, rows: 151)
        pane.selection = [try XCTUnwrap(pane.items.first { $0.name == "f095.txt" }).url]
        await spin()
        scroll(t1, toRow: 90)
        await spin()
        XCTAssertEqual(topRow(t1), 90)

        let t2 = browser.newTab()                         // 同一个文件夹的新标签：从顶上开始、什么都没选
        let tab2Table = try await waitTable(t2, rows: 151)
        XCTAssertFalse(tab2Table === t1, "每个标签一张自己的表格")
        XCTAssertEqual(topRow(tab2Table), 0)
        XCTAssertTrue(tab2Table.selectedRowIndexes.isEmpty, "新标签不继承别的标签的选中")

        browser.selectTab(0, in: 0)
        t1 = try await waitTable(pane, rows: 151)
        XCTAssertEqual(topRow(t1), 90, "切回来滚动位置还在")
        XCTAssertEqual(t1.selectedRowIndexes, IndexSet(integer: try XCTUnwrap(row(t1, "f095.txt"))), "选中也还在")
    }

    // MARK: 每文件夹视图记忆

    func testViewModeIsRememberedPerFolder() async throws {
        let a: URL = big, b: URL = big.appendingPathComponent("zsub")
        pane.go(a, record: false)
        try await wait("a") { self.pane.phase == .loaded }
        browser.viewMode = .icon
        XCTAssertEqual(Store.shared.viewModeFor(a.standardizedFileURL), "icon")
        pane.navigate(to: b)
        try await wait("b") { self.pane.phase == .loaded && self.pane.current.lastPathComponent == "zsub" }
        XCTAssertEqual(browser.viewMode, .icon, "没记过的文件夹保持当前视图")
        browser.viewMode = .list
        pane.goBack()
        XCTAssertEqual(browser.viewMode, .icon, "回到 a：图标视图")
        pane.navigate(to: b)
        XCTAssertEqual(browser.viewMode, .list, "进 b：列表视图")
        XCTAssertEqual(Store.shared.viewModeFor(b.standardizedFileURL), "list")
    }

    func testViewModeFollowsActiveTabOnly() async throws {
        let a: URL = big, b: URL = big.appendingPathComponent("zsub")
        Store.shared.setViewMode(b.standardizedFileURL, "icon")
        pane.go(a, record: false)
        let t2 = browser.newTab(b, activate: false)        // 后台标签：不该改当前视图
        XCTAssertEqual(browser.viewMode, .list)
        browser.selectTab(1, in: 0)
        XCTAssertTrue(browser.activePane === t2)
        XCTAssertEqual(browser.viewMode, .icon, "切到 b 的标签：套用 b 的视图记忆")
    }

    func testFolderViewStoreKeepsSortAndViewTogetherAndReadsOldFormat() throws {
        let dir = home.appendingPathComponent("store")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // 旧版 folderviews.json：没有 viewMode
        try Data(#"{"/x":{"sortKey":"size","asc":false,"last":0}}"#.utf8).write(to: dir.appendingPathComponent("folderviews.json"))
        let s = Store(dir: dir, defaultFavoritePaths: [])
        let x = URL(fileURLWithPath: "/x"), y = URL(fileURLWithPath: "/y")
        XCTAssertEqual(s.sortFor(x)?.sortKey, "size")
        XCTAssertNil(s.viewModeFor(x))
        s.setViewMode(x, "icon")
        XCTAssertEqual(s.sortFor(x)?.sortKey, "size", "记视图不冲掉排序")
        XCTAssertEqual(s.sortFor(x)?.asc, false)
        s.setSort(x, key: "name", asc: true)
        XCTAssertEqual(s.viewModeFor(x), "icon", "记排序不冲掉视图")
        s.setViewMode(y, "icon")
        XCTAssertNil(SortKey(rawValue: s.sortFor(y)?.sortKey ?? "?"), "只记了视图的文件夹没有排序记忆（空串，旧版本也会忽略）")
    }

    // MARK: 鼠标侧键 / 轻扫

    func testGestureDirections() {
        XCTAssertEqual(NavGesture.forMouseButton(3), .back, "鼠标第 4 键")
        XCTAssertEqual(NavGesture.forMouseButton(4), .forward, "鼠标第 5 键")
        XCTAssertNil(NavGesture.forMouseButton(2), "中键不管")
        XCTAssertEqual(NavGesture.forSwipe(deltaX: 1), .back)
        XCTAssertEqual(NavGesture.forSwipe(deltaX: -1), .forward)
        XCTAssertNil(NavGesture.forSwipe(deltaX: 0))
        // 手指向右 = 后退：自然滚动下 scrollingDeltaX 为正，非自然滚动下为负
        XCTAssertEqual(NavGesture.forScrollStart(deltaX: 8, deltaY: 1, invertedFromDevice: true), .back)
        XCTAssertEqual(NavGesture.forScrollStart(deltaX: -8, deltaY: 1, invertedFromDevice: false), .back)
        XCTAssertEqual(NavGesture.forScrollStart(deltaX: -8, deltaY: 0, invertedFromDevice: true), .forward)
        XCTAssertNil(NavGesture.forScrollStart(deltaX: 3, deltaY: 4, invertedFromDevice: true), "竖向为主的滚动不是翻页")
    }

    func testHorizontallyScrollableViewKeepsItsScroll() {
        let sv = NSScrollView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        let doc = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 400))
        sv.documentView = doc
        XCTAssertFalse(NavEvents.canScrollHorizontally(sv, towardLeft: true), "内容不比视图宽：轻扫就是翻页")
        doc.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        XCTAssertFalse(NavEvents.canScrollHorizontally(sv, towardLeft: true), "已在最左：往左没得滚，轻扫后退")
        XCTAssertTrue(NavEvents.canScrollHorizontally(sv, towardLeft: false), "往右还能滚：让表格滚")
    }

    func testPerformMovesThePaneUnderTheGestureAndActivatesIt() async throws {
        browser.setLayout(.dual)
        let right = browser.slots[1].tab
        try await wait("右栏列完") { right.phase == .loaded }
        right.navigate(to: big.appendingPathComponent("zsub"))
        try await wait("右栏进 zsub") { right.phase == .loaded && right.current.lastPathComponent == "zsub" }
        browser.setActivePane(0)
        NavEvents.perform(.back, on: browser, pane: right)
        XCTAssertEqual(browser.activeIndex, 1, "手势作用的窗格变成激活窗格")
        XCTAssertEqual(right.current.selectionKey, big.selectionKey)
        NavEvents.perform(.forward, on: browser, pane: right)
        XCTAssertEqual(right.current.lastPathComponent, "zsub")
    }
}
