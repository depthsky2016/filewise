import XCTest
@testable import Guiwei
import FilewiseCore

// D 线：窗格级标签页的状态模型——增删切换与重开、每标签独立历史、⌘W 的三种落点、会话恢复（含旧格式）、
// 后台标签延迟列目录、布局切换带着整组标签走。全部走真实临时目录（标签切换会真的列目录、挂监听）。
@MainActor
final class TabsFMDTests: XCTestCase {
    private var telemetryWasEnabled = true
    private var home: URL!
    private var work: URL!
    private var browser: BrowserState!
    private var pane: PaneState!

    override func setUp() async throws {
        telemetryWasEnabled = Telemetry.isEnabled
        Telemetry.isEnabled = false
        let tmp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        home = tmp.appendingPathComponent("TabsFMDTests-" + UUID().uuidString)
        work = home.appendingPathComponent("work")
        for d in ["a", "b", "c"] {
            try FileManager.default.createDirectory(at: work.appendingPathComponent(d), withIntermediateDirectories: true)
        }
        try Data("x".utf8).write(to: work.appendingPathComponent("f.txt"))
        setenv("FILEWISE_HOME", home.appendingPathComponent("support").path, 1)
        browser = BrowserState()
        pane = PaneState(work, owner: browser)
        browser.panes = [pane]
        pane.go(work, record: false)
        try await wait("首个标签列完") { self.pane.phase == .loaded }
    }
    override func tearDown() async throws {
        for t in browser?.allTabs ?? [] { t.shutDown() }
        Telemetry.isEnabled = telemetryWasEnabled
        try? FileManager.default.removeItem(at: home)
        unsetenv("FILEWISE_HOME")
    }

    private func wait(_ what: String, timeout: TimeInterval = 5, _ cond: () -> Bool) async throws {
        let t0 = Date()
        while !cond() {
            if Date().timeIntervalSince(t0) > timeout { XCTFail("等待超时：\(what)"); return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }
    private func dir(_ n: String) -> URL { work.appendingPathComponent(n) }
    private var slot0: PaneSlot { browser.slots[0] }

    // MARK: 增删切换与重开

    func testNewTabCopiesCurrentFolderWithFreshHistoryAndBecomesActive() async throws {
        pane.navigate(to: dir("a"))
        try await wait("a 列完") { self.pane.phase == .loaded && self.pane.current == self.dir("a").standardizedFileURL }
        let t = browser.newTab()
        XCTAssertEqual(slot0.tabs.count, 2)
        XCTAssertEqual(slot0.current, 1, "新标签开在当前标签右边并切过去")
        XCTAssertTrue(browser.activePane === t)
        XCTAssertEqual(t.current.selectionKey, dir("a").selectionKey, "⌘T 复制当前文件夹")
        XCTAssertTrue(t.back.isEmpty && t.forward.isEmpty, "新标签不带历史（与访达一致）")
        try await wait("新标签列完") { t.phase == .loaded }
        XCTAssertTrue(browser.panes.count == 1 && browser.panes[0] === t, "panes 给出的是各窗格当前显示的标签")
        XCTAssertFalse(browser.dual, "多个标签不等于多个窗格")
    }

    func testSelectAndCycleTabsWrapAround() {
        let t2 = browser.newTab(), t3 = browser.newTab()
        XCTAssertTrue(browser.activePane === t3)
        browser.cycleTab(by: 1)
        XCTAssertTrue(browser.activePane === pane, "⌃Tab 从最后一个回到第一个")
        browser.cycleTab(by: -1)
        XCTAssertTrue(browser.activePane === t3, "⌃⇧Tab 从第一个绕到最后一个")
        browser.selectTab(1, in: 0)
        XCTAssertTrue(browser.activePane === t2)
        XCTAssertEqual(slot0.tabs.map(\.id), [pane.id, t2.id, t3.id], "新标签依次开在当前标签右边")
    }

    func testEachTabKeepsItsOwnHistoryFilterAndSelection() async throws {
        pane.navigate(to: dir("a"))
        try await wait("a") { self.pane.phase == .loaded && self.pane.current.lastPathComponent == "a" }
        pane.navigate(to: dir("b"))
        try await wait("b") { self.pane.phase == .loaded && self.pane.current.lastPathComponent == "b" }
        pane.filterText = "zz"
        let t2 = browser.newTab(work)
        try await wait("t2 列完") { t2.phase == .loaded }
        t2.navigate(to: dir("c"))
        try await wait("c") { t2.phase == .loaded && t2.current.lastPathComponent == "c" }
        XCTAssertEqual(pane.back.map(\.lastPathComponent), ["work", "a"])
        XCTAssertEqual(t2.back.map(\.lastPathComponent), ["work"])
        XCTAssertEqual(browser.filterText, "", "筛选词是每个标签自己的")
        t2.goBack()
        try await wait("t2 后退到 work") { t2.phase == .loaded && t2.current.selectionKey == self.work.selectionKey }
        XCTAssertEqual(pane.current.lastPathComponent, "b", "后退只动当前标签")
        XCTAssertEqual(pane.back.map(\.lastPathComponent), ["work", "a"])
        browser.selectTab(0, in: 0)
        XCTAssertEqual(browser.filterText, "zz")
        XCTAssertEqual(browser.current.lastPathComponent, "b")
    }

    func testCloseTabPicksRightNeighbourThenLeftAndKeepsAtLeastOne() {
        let t2 = browser.newTab(), t3 = browser.newTab()
        browser.selectTab(1, in: 0)                 // 当前 = t2
        browser.closeTab(at: 1, in: 0)
        XCTAssertTrue(browser.activePane === t3, "关掉当前标签：右边的邻居接替")
        XCTAssertTrue(t2.isShutDown, "关掉的标签停监听、作废列举")
        browser.closeTab(at: 1, in: 0)               // 关最后一个（当前）
        XCTAssertTrue(browser.activePane === pane, "最右的被关：左边接替")
        browser.closeTab(at: 0, in: 0)
        XCTAssertEqual(slot0.tabs.count, 1, "最后一个标签不能用 closeTab 关掉")
        XCTAssertFalse(pane.isShutDown)
    }

    func testCloseNonCurrentTabKeepsCurrent() {
        let t2 = browser.newTab()
        _ = browser.newTab()
        browser.selectTab(1, in: 0)
        browser.closeTab(at: 0, in: 0)
        XCTAssertTrue(browser.activePane === t2, "关掉左边的非当前标签，当前标签不变")
        XCTAssertEqual(slot0.current, 0)
    }

    func testReopenClosedTabRestoresPlaceHistorySortFilterAndSelection() async throws {
        let t2 = browser.newTab(work)
        try await wait("t2") { t2.phase == .loaded }
        t2.navigate(to: dir("a"))
        try await wait("a") { t2.phase == .loaded && t2.current.lastPathComponent == "a" }
        t2.navigate(to: work)
        try await wait("回到 work") { t2.phase == .loaded && t2.current.selectionKey == self.work.selectionKey && t2.items.count == 4 }
        t2.setSort(.size)
        t2.filterText = "f"
        let file = try XCTUnwrap(t2.items.first { $0.name == "f.txt" })
        t2.selection = [file.url]
        _ = browser.newTab()                          // t2 不在最右边：重开要回到原来的位置
        browser.closeTab(at: 1, in: 0)
        XCTAssertEqual(browser.closedTabs.count, 1)
        XCTAssertEqual(slot0.tabs.count, 2)
        browser.reopenClosedTab()
        XCTAssertTrue(browser.closedTabs.isEmpty)
        XCTAssertEqual(slot0.tabs.count, 3)
        XCTAssertEqual(slot0.current, 1, "回到原来的位置并切过去")
        let r = browser.activePane
        XCTAssertFalse(r === t2, "重开的是新对象，旧的已停掉")
        XCTAssertEqual(r.current.selectionKey, work.selectionKey)
        XCTAssertEqual(r.back.map(\.lastPathComponent), ["work", "a"], "后退历史跟着回来")
        XCTAssertEqual(r.sortKey, .size)
        XCTAssertEqual(r.filterText, "f")
        try await wait("重开的标签列完并恢复选中") { r.phase == .loaded && !r.selection.isEmpty }
        XCTAssertEqual(r.selection.map(\.lastPathComponent), ["f.txt"])
    }

    func testReopenGoesToActivePaneWhenOriginalPaneIsGone() {
        browser.setLayout(.dual)
        browser.setActivePane(1)
        _ = browser.newTab(in: 1)
        browser.closeTab(at: 1, in: 1)
        browser.setActivePane(0)
        browser.setLayout(.single)                     // 原来的窗格没了
        browser.reopenClosedTab()
        XCTAssertEqual(browser.slots.count, 1)
        XCTAssertEqual(slot0.tabs.count, 2, "开在激活窗格里")
    }

    func testClosedTabsKeepOnlyTheLatestTen() {
        for _ in 0..<12 { _ = browser.newTab() }
        for _ in 0..<12 { browser.closeTab(at: 1, in: 0) }
        XCTAssertEqual(slot0.tabs.count, 1)
        XCTAssertEqual(browser.closedTabs.count, ClosedTab.limit)
        XCTAssertTrue(browser.canReopenTab)
    }

    func testCloseOtherTabsMoveTabAndDuplicateTab() async throws {
        let t2 = browser.newTab(), t3 = browser.newTab()
        browser.moveTab(in: 0, from: 2, to: 0)
        XCTAssertTrue(slot0.tabs.map(\.id) == [t3.id, pane.id, t2.id], "拖动排序")
        XCTAssertTrue(browser.activePane === t3, "排序不改变当前标签")
        browser.closeOtherTabs(keeping: 1, in: 0)
        XCTAssertEqual(slot0.tabs.map(\.id), [pane.id])
        XCTAssertTrue(browser.activePane === pane)
        XCTAssertEqual(browser.closedTabs.count, 2)
        XCTAssertTrue(t2.isShutDown && t3.isShutDown)

        pane.navigate(to: dir("a"))
        try await wait("a") { self.pane.phase == .loaded && self.pane.current.lastPathComponent == "a" }
        browser.duplicateTab(at: 0, in: 0)
        let d = browser.activePane
        XCTAssertFalse(d === pane)
        XCTAssertEqual(d.current.selectionKey, pane.current.selectionKey)
        XCTAssertEqual(d.back, pane.back, "复制标签带着历史")
    }

    // MARK: ⌘W

    func testCommandWClosesTabThenCollapsesPanesThenLetsWindowClose() {
        browser.setLayout(.dual)
        browser.setActivePane(0)
        _ = browser.newTab()
        XCTAssertTrue(browser.closeActiveTabOrPane())
        XCTAssertEqual(browser.slots.count, 2, "有多个标签：只关标签，不收窗格")
        XCTAssertEqual(slot0.tabs.count, 1)
        XCTAssertTrue(browser.closeActiveTabOrPane())
        XCTAssertEqual(browser.layout, .single, "只剩一个标签：只收起这一栏（双栏 → 单栏，复审 D-1）")
        XCTAssertFalse(browser.closeActiveTabOrPane(), "单栏单标签：交给调用方关窗口")
    }

    // MARK: 布局与旧调用点

    func testLayoutChangeKeepsActivePaneTabsAndStopsDroppedOnes() {
        _ = browser.newTab()
        browser.setLayout(.dual)
        XCTAssertEqual(slot0.tabs.count, 2, "加窗格不动原有标签")
        browser.setActivePane(1)
        let right = browser.slots[1].tab
        let extra = browser.newTab(in: 1)
        browser.setLayout(.single)
        XCTAssertEqual(browser.slots.count, 1)
        XCTAssertTrue(browser.slots[0].tabs.map(\.id) == [right.id, extra.id], "保留激活窗格连同它的整组标签")
        XCTAssertTrue(pane.isShutDown, "收掉的窗格里每个标签都停监听")
    }

    func testPanesSetterAndAppendKeepExistingTabs() {
        let t2 = browser.newTab()
        let other = PaneState(work, owner: browser)
        browser.panes.append(other)
        XCTAssertEqual(browser.slots.count, 2)
        XCTAssertEqual(browser.slots[0].tabs.map(\.id), [pane.id, t2.id], "整体替换 panes 时已有窗格的标签组原样保留")
        XCTAssertEqual(browser.indexOf(pane), 0, "后台标签也能找到所在窗格")
        XCTAssertEqual(browser.indexOf(other), 1)
    }

    // MARK: 会话恢复

    func testSessionSavesTabsAndCurrentTabPerPane() {
        _ = browser.newTab(dir("a"))
        _ = browser.newTab(dir("b"))
        browser.selectTab(1, in: 0)
        browser.saveSession()
        let s = try! XCTUnwrap(Store.shared.session)
        XCTAssertEqual(s.panes, [dir("a").standardizedFileURL.path], "panes 写每个窗格当前标签：旧版本读这份会话照样能用")
        XCTAssertEqual(s.tabs?.first?.map { URL(fileURLWithPath: $0).lastPathComponent }, ["work", "a", "b"])
        XCTAssertEqual(s.tabActive, [1])
    }

    func testRestoreNewFormatDropsMissingTabsAndDefersBackgroundTabs() async throws {
        let gone = work.appendingPathComponent("gone").path
        let sess = Store.Session(panes: [dir("b").path, dir("c").path], layout: "dual", active: 1,
                                 tabs: [[dir("a").path, gone, dir("b").path], [dir("c").path]], tabActive: [2, 0])
        let b2 = BrowserState()
        b2.restoreSession(sess, home: home)
        XCTAssertEqual(b2.layout, .dual)
        XCTAssertEqual(b2.activeIndex, 1)
        XCTAssertEqual(b2.slots.count, 2)
        XCTAssertEqual(b2.slots[0].tabs.map { $0.current.lastPathComponent }, ["a", "b"], "不存在的标签直接丢掉")
        XCTAssertEqual(b2.slots[0].current, 1, "当前标签按路径跟过来（下标随丢掉的标签前移）")
        XCTAssertEqual(b2.slots[1].tabs.map { $0.current.lastPathComponent }, ["c"])
        b2.startTabs()
        let bg = b2.slots[0].tabs[0]
        XCTAssertTrue(bg.deferredLoad)
        XCTAssertNil(bg.watcher, "后台标签先不挂监听")
        b2.selectTab(0, in: 0)
        XCTAssertFalse(bg.deferredLoad, "第一次切过去才列目录")
        try await wait("后台标签切过去后列完") { bg.phase == .loaded }
        XCTAssertEqual(b2.activeIndex, 0)
        for t in b2.allTabs { t.shutDown() }
    }

    func testRestoreOldFormatOnePaneOneTab() throws {
        // 0.8.0-beta.1 及更早的 session.json：只有 panes / layout / active
        let json = #"{"panes":["\#(dir("a").path)","/nonexistent-\#(UUID().uuidString)"],"layout":"dual","active":1}"#
        let sess = try JSONDecoder().decode(Store.Session.self, from: Data(json.utf8))
        XCTAssertNil(sess.tabs)
        let b2 = BrowserState()
        b2.restoreSession(sess, home: home)
        XCTAssertEqual(b2.slots.count, 2)
        XCTAssertTrue(b2.slots.allSatisfy { $0.tabs.count == 1 }, "旧格式：每个窗格一个标签")
        XCTAssertEqual(b2.slots[0].tab.current.lastPathComponent, "a")
        XCTAssertEqual(b2.slots[1].tab.current.selectionKey, home.selectionKey, "旧格式里不存在的窗格路径照旧回到个人文件夹")
        XCTAssertEqual(b2.activeIndex, 1)
    }

    func testStoreSessionRoundTripWithTabs() async throws {
        let dirURL = home.appendingPathComponent("store-rt")
        let s1 = Store(dir: dirURL, defaultFavoritePaths: [])
        s1.saveSession(panes: ["/x"], layout: "single", active: 0, tabs: [["/x", "/y"]], tabActive: [1])
        let file = dirURL.appendingPathComponent("session.json")
        try await wait("会话落盘") { (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Store.Session.self, from: $0) }?.tabs != nil }
        let s2 = Store(dir: dirURL, defaultFavoritePaths: [])
        XCTAssertEqual(s2.session?.tabs, [["/x", "/y"]])
        XCTAssertEqual(s2.session?.tabActive, [1])
        XCTAssertEqual(s2.session?.panes, ["/x"])
    }

    // MARK: 标题

    func testTabTitlesDisambiguateSameNamedFolders() {
        let a = URL(fileURLWithPath: "/tmp/p1/x/docs"), b = URL(fileURLWithPath: "/tmp/p2/x/docs")
        let c = URL(fileURLWithPath: "/tmp/p1/other"), d = URL(fileURLWithPath: "/tmp/p3/docs")
        XCTAssertEqual(tabTitles([c]), ["other"])
        XCTAssertEqual(tabTitles([a, c]), ["docs", "other"], "不撞名就只写文件夹名")
        XCTAssertEqual(tabTitles([a, a]), ["docs", "docs"], "同一个文件夹开两个标签不算撞名")
        XCTAssertEqual(tabTitles([a, d]), ["docs — x", "docs — p3"], "撞名补上级名")
        XCTAssertEqual(tabTitles([a, b]), ["docs — p1/x", "docs — p2/x"], "上级也撞名就再往上补")
    }
}
