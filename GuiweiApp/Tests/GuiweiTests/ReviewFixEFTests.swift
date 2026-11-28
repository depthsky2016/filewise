import XCTest
import AppKit
@testable import Guiwei
import FilewiseCore

// 复审 4（第二批 E / F 与四线衔接）的修复回归：列目录不占协作线程池、同一文件夹同时只列一次、后台标签只记过期、
// 搜索结果里「归入新文件夹」被拦、结果里的文件夹行不挂「计算中…」、关标签停搜索、内容查询可取消、
// 大小条件跟随进制设置。全部走真实临时目录。
@MainActor
final class ReviewFixEFTests: XCTestCase {
    private var telemetryWasEnabled = true
    private var home: URL!
    private var work: URL!
    private var browser: BrowserState!
    private var loosePanes: [PaneState] = []   // 不在任何窗格槽里的窗格：tearDown 一并停掉
    private var habitsSuite = "", prefsSuite = "", viewSuite = ""
    private var window: NSWindow?

    override func setUp() async throws {
        telemetryWasEnabled = Telemetry.isEnabled
        Telemetry.isEnabled = false
        habitsSuite = "ReviewFixEFTests-habits-" + UUID().uuidString
        prefsSuite = "ReviewFixEFTests-prefs-" + UUID().uuidString
        viewSuite = "ReviewFixEFTests-view-" + UUID().uuidString
        Habits.defaults = UserDefaults(suiteName: habitsSuite)!
        FileColumnPrefs.defaults = UserDefaults(suiteName: prefsSuite)!
        ViewPrefs.defaults = UserDefaults(suiteName: viewSuite)!
        home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("ReviewFixEFTests-" + UUID().uuidString)
        work = home.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        setenv("FILEWISE_HOME", home.appendingPathComponent("support").path, 1)
        browser = BrowserState()
    }
    override func tearDown() async throws {
        window?.contentView = nil; window = nil
        for t in browser?.allTabs ?? [] { t.shutDown() }
        for p in loosePanes { p.shutDown() }
        loosePanes = []; browser = nil
        Habits.defaults.removePersistentDomain(forName: habitsSuite); Habits.defaults = .standard
        FileColumnPrefs.defaults.removePersistentDomain(forName: prefsSuite); FileColumnPrefs.defaults = .standard
        ViewPrefs.defaults.removePersistentDomain(forName: viewSuite); ViewPrefs.defaults = .standard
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
    @discardableResult
    private func write(_ rel: String, _ text: String = "x") throws -> URL {
        let u = work.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: u)
        return u
    }
    /// 只有一个标签的窗格，停在 work，列完
    private func listedPane() async throws -> PaneState {
        let pane = PaneState(work, owner: browser)
        browser.panes = [pane]
        pane.go(work, record: false)
        try await wait("列完") { pane.phase == .loaded }
        return pane
    }

    /// 后台线程里数列举：一共调了几次、此刻有几次在跑、最多同时几次
    private final class ListingProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var _calls = 0, _running = 0, _peak = 0
        var calls: Int { lock.lock(); defer { lock.unlock() }; return _calls }
        var running: Int { lock.lock(); defer { lock.unlock() }; return _running }
        var peak: Int { lock.lock(); defer { lock.unlock() }; return _peak }
        func enter() { lock.lock(); _calls += 1; _running += 1; _peak = max(_peak, _running); lock.unlock() }
        func leave() { lock.lock(); _running -= 1; lock.unlock() }
    }

    // MARK: #1 列目录与协作线程池

    /// 列目录是不可取消的阻塞调用（网络卷上可能卡几十秒）。卡住的列举再多，Swift 并发的协作线程池（线程数 = 核数）
    /// 也不能被占满——否则所有 Task.sleep 去抖、后台排序、搜索归并都跟着停（复审 4 用 sample 看到 8 条协作线程全停在 getxattr）。
    func testBlockedListingsDoNotStarveTheCooperativePool() async throws {
        let release = DispatchSemaphore(value: 0)
        let n = ProcessInfo.processInfo.activeProcessorCount + 4
        for _ in 0..<n {
            let p = PaneState(work, owner: nil)
            p.lister = { _, _, _ in
                _ = release.wait(timeout: .now() + 3)   // 兜底：修复前这里会把协作线程占住 3 秒
                return DirectoryListing(items: [], error: nil)
            }
            loosePanes.append(p)
            p.refresh()
        }
        let t0 = Date()
        await Task.detached(priority: .userInitiated) { try? await Task.sleep(nanoseconds: 10_000_000) }.value
        let waited = Date().timeIntervalSince(t0) * 1000
        for _ in 0..<n { release.signal() }
        XCTAssertLessThan(waited, 500, "\(n) 个卡住的列举不能占满协作线程池（一次 10 ms 的 Task.sleep 等了 \(Int(waited)) ms）")
    }

    /// 同一个文件夹连续收到刷新（目录监听、softRefresh）：同一时刻只跑一次列举，期间来的刷新合并成跑完后补的一次
    func testRefreshStormListsOneAtATimeAndCoalesces() async throws {
        try write("a.txt")
        let probe = ListingProbe()
        let pane = PaneState(work, owner: browser)
        browser.panes = [pane]
        pane.lister = { folder, hidden, cancelled in
            probe.enter(); defer { probe.leave() }
            Thread.sleep(forTimeInterval: 0.15)
            return FileLister.listing(folder, showHidden: hidden, isCancelled: cancelled)
        }
        for _ in 0..<10 { pane.refresh() }
        try await wait("列完") { pane.phase == .loaded && probe.running == 0 }
        try await Task.sleep(nanoseconds: 500_000_000)   // 补列（若有）也跑完
        try await wait("补列跑完") { probe.running == 0 }
        XCTAssertEqual(probe.peak, 1, "同一文件夹同时只跑一次列举")
        XCTAssertLessThanOrEqual(probe.calls, 2, "十次刷新 = 正在跑的一次 + 跑完后补的一次，实际 \(probe.calls) 次")
        XCTAssertEqual(pane.items.map(\.name), ["a.txt"])
    }

    /// 列过的后台标签：文件操作后的刷新、目录监听只记「过期」，不跟着重列；切回来时补列一次，选中原样保留
    func testBackgroundTabOnlyMarksStaleAndRelistsKeepingSelectionWhenShown() async throws {
        let a = try write("a.txt")
        try write("b.txt")
        let pane = try await listedPane()
        pane.selection = [try XCTUnwrap(pane.items.first { $0.name == "a.txt" }).url]
        let front = browser.newTab()                       // pane 退到后台
        try await wait("新标签列完") { front.phase == .loaded }
        XCTAssertTrue(browser.activePane === front)

        let probe = ListingProbe()
        pane.lister = { folder, hidden, cancelled in
            probe.enter(); defer { probe.leave() }
            return FileLister.listing(folder, showHidden: hidden, isCancelled: cancelled)
        }
        try write("c.txt")                                 // 目录监听（0.5 秒去抖）也会来
        browser.softRefresh()
        try await Task.sleep(nanoseconds: 900_000_000)
        XCTAssertEqual(probe.calls, 0, "后台标签不跟着重列")
        try await wait("前台标签照常刷新") { front.items.count == 3 }

        browser.selectTab(0, in: 0)
        try await wait("切回来补列") { pane.items.count == 3 }
        XCTAssertEqual(probe.calls, 1, "切回来只补列一次")
        XCTAssertEqual(pane.selection.map(\.selectionKey), [a.selectionKey], "补列不是新导航：选中原样保留")
        XCTAssertFalse(pane.deferredLoad)
    }

    // MARK: #2 搜索结果里作用于「当前文件夹」的命令

    /// 右栏「归入新文件夹」直接调 newFolderWithSelection：在结果里会把散在各处的结果移进搜索起点。守卫在函数里，所有入口共用
    func testFolderCommandsAreRefusedInsideSearchResults() async throws {
        try write("report.txt")
        try write("notes/deep/report-2.txt")
        let pane = try await listedPane()
        pane.filterText = "report"
        pane.search.setScope(.subfolders)
        await pane.search.waitUntilIdle()
        XCTAssertEqual(pane.search.results.count, 2)
        pane.selection = Set(pane.search.results.map(\.url))

        browser.newFolderWithSelection()
        XCTAssertEqual(browser.status, L("搜索结果里没有「当前文件夹」，请先退出搜索或进入一个文件夹"))
        browser.status = ""
        browser.newFolder()
        XCTAssertFalse(browser.status.isEmpty, "新建文件夹同样被拦并说明原因")
        browser.status = ""
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([work.appendingPathComponent("report.txt") as NSURL])
        browser.paste()
        XCTAssertFalse(browser.status.isEmpty, "粘贴同样被拦并说明原因")

        try await Task.sleep(nanoseconds: 1_000_000_000)   // 修复前：文件任务早已在后台建好文件夹并移进去
        let names = try FileManager.default.contentsOfDirectory(atPath: work.path).sorted()
        XCTAssertEqual(names, ["notes", "report.txt"], "结果模式下不建文件夹、不移动、不粘贴")
        XCTAssertTrue(FileManager.default.fileExists(atPath: work.appendingPathComponent("notes/deep/report-2.txt").path))
    }

    // MARK: #3 结果里的文件夹大小

    /// 结果模式下「计算所有大小」只量被挡住的文件夹列表，结果里的文件夹永远「计算中…」。结果里一律「--」，不挂着等
    func testFolderRowsInSearchResultsShowDashInsteadOfCalculating() async throws {
        try write("docs-report/a.txt")
        let pane = try await listedPane()
        let c = FileTableView.Coordinator(pane: pane, state: browser)
        let scroll = FileTableView.build(coordinator: c, pane: pane)
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        w.contentView = scroll; window = w
        browser.showAllSizes = true
        pane.filterText = "report"
        pane.search.setScope(.subfolders)
        await pane.search.waitUntilIdle()
        let dir = try XCTUnwrap(pane.search.results.first { $0.isDir })
        XCTAssertNil(dir.folderSize)
        XCTAssertEqual(c.sizeCellText(dir), "--", "结果里的文件夹不量：显示「--」，不是永远的「计算中…」")
        pane.search.exit()
        let listed = try XCTUnwrap(pane.items.first { $0.isDir })
        if listed.folderSize == nil { XCTAssertEqual(c.sizeCellText(listed), L("计算中…"), "回到文件夹列表照常量") }
    }

    /// 结果按大小排序与文件夹列表同一口径（sortSize）：文件夹自己的 st_size 是目录项大小，没有意义
    func testSearchResultsSortBySameSizeAsFolderList() {
        func dir(_ name: String, _ size: Int64) -> FileItem {
            FileItem(url: URL(fileURLWithPath: "/tmp/fw-sort/\(name)"), name: name, isDir: true, size: size,
                     modified: .distantPast, created: .distantPast)
        }
        let big = dir("a", 900), small = dir("b", 100)
        XCTAssertTrue(SearchOrder.ordered(big, small, key: .size, asc: true), "两个都没量过 = 都按 0，退回名称")
        var measured = small; measured.folderSize = 5_000
        XCTAssertTrue(SearchOrder.ordered(big, measured, key: .size, asc: true), "量过的按量出的大小")
    }

    // MARK: #4 关标签停搜索

    func testShuttingDownATabStopsItsSearch() async throws {
        try write("notes/x.txt")
        let pane = try await listedPane()
        pane.filterText = "zzz-never-matches"
        pane.search.setScope(.subfolders)
        XCTAssertEqual(pane.search.phase, .searching)
        pane.shutDown()
        XCTAssertNotEqual(pane.search.phase, .searching, "关标签时进行中的搜索立刻停掉")
        await pane.search.waitUntilIdle()
    }

    // MARK: #5 图标视图的按键

    /// 图标视图与列表视图同一套「使用习惯」：Return 默认改名、设成「打开」时打开；F2 总是改名；Esc 在搜索里退出搜索，否则交还系统
    func testIconViewKeysFollowHabitsAndEscapeLeavesSearch() {
        XCTAssertEqual(IconKeys.action("\r", returnKey: .rename, searchEngaged: false), .rename)
        XCTAssertEqual(IconKeys.action("\r", returnKey: .open, searchEngaged: false), .open, "「Return 键 = 打开」在图标视图里也生效")
        XCTAssertEqual(IconKeys.action("\u{F705}", returnKey: .open, searchEngaged: false), .rename, "F2 两种设置下都是改名")
        XCTAssertEqual(IconKeys.action(" ", returnKey: .rename, searchEngaged: false), .quickLook)
        XCTAssertEqual(IconKeys.action("\u{1B}", returnKey: .rename, searchEngaged: true), .exitSearch, "Esc 清掉筛选 / 退出结果")
        XCTAssertNil(IconKeys.action("\u{1B}", returnKey: .rename, searchEngaged: false), "没在搜索：Esc 交还系统")
        XCTAssertNil(IconKeys.action("a", returnKey: .rename, searchEngaged: false))
    }

    // MARK: #10 右栏量文件夹遵守网络卷开关

    func testInfoPaneDoesNotMeasureFoldersWhereSizingIsNotAllowed() async throws {
        let dir = try write("share/inner.txt").deletingLastPathComponent()
        let calls = ListingProbe()
        let svc = FolderSizeService(cache: FolderSizeCache(), limit: 2) { _, _ in
            calls.enter(); defer { calls.leave() }
            return FolderMeasure(logical: 1, allocated: 4096, fileCount: 1)
        }
        let blocked = FileInfoModel(service: svc, measureAllowed: { _ in false })   // 网络卷、开关关着
        await blocked.load(dir)
        XCTAssertEqual(calls.calls, 0, "不递归枚举")
        XCTAssertNil(blocked.folder)
        XCTAssertTrue(blocked.folderUnavailable, "大小显示「—」，不挂着「计算中…」")
        let local = FileInfoModel(service: svc, measureAllowed: { _ in true })
        await local.load(dir)
        XCTAssertEqual(calls.calls, 1)
        XCTAssertEqual(local.folder?.fileCount, 1)
    }

    // MARK: #8 内容查询可取消

    /// 内容索引的查询在 actor 上串行：快速打字时每次去抖后的查询都排进队列。已经被顶掉（任务已取消）的查询轮到时直接返回，不再全表扫
    func testCancelledContentQueryReturnsWithoutRunning() async throws {
        let db = try ContentIndexDatabase(url: home.appendingPathComponent("idx/index.sqlite"))
        let path = "/tmp/fw-review/contract.txt"
        try await db.upsert(ContentIndexDocument(path: path, name: "contract.txt", directory: "/tmp/fw-review", extensionName: "txt",
                                                 modified: .now, size: 30, source: "text", text: "违约金为合同总额的百分之十"))
        let live = try await db.search("违约金", limit: 10)
        XCTAssertEqual(live.map(\.path), [path])
        let stale = await Task { () -> Int in
            withUnsafeCurrentTask { $0?.cancel() }
            return (try? await db.search("违约金", limit: 10))?.count ?? 0
        }.value
        XCTAssertEqual(stale, 0, "已取消的查询不跑")
    }

    // MARK: #12 大小条件与进制设置

    func testSizeFilterFollowsTheSizeUnitSetting() {
        let item = FileItem(url: URL(fileURLWithPath: "/tmp/fw-size/x.bin"), name: "x.bin", isDir: false, size: 1_000_001,
                            modified: .distantPast, created: .distantPast)
        var f = SearchFilters(); f.minSizeMB = 1
        Habits.defaults.set(Habits.SizeUnit.decimal.rawValue, forKey: Habits.Key.sizeUnit)
        XCTAssertTrue(f.matches(item))
        XCTAssertEqual(SpotlightQuery.queryString(query: "", filters: f), "kMDItemFSSize > 1000000")
        Habits.defaults.set(Habits.SizeUnit.binary.rawValue, forKey: Habits.Key.sizeUnit)
        XCTAssertFalse(f.matches(item), "1024 进制下列表里显示「977 KB」的文件不算「大于 1 MB」")
        XCTAssertEqual(SpotlightQuery.queryString(query: "", filters: f), "kMDItemFSSize > 1048576")
    }
}
