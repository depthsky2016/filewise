import XCTest
@testable import Guiwei
import FilewiseCore

// B 线对 PaneState 的行为测试：目录被删 / 卷被推出后回退上层、无权限与空文件夹区分、
// 切目录先清空旧内容、连续导航只认最后一次、排序（含修改 / 添加日期）与每文件夹排序记忆、displayed 缓存。
@MainActor
final class PaneStateFMTests: XCTestCase {
    private var telemetryWasEnabled = true
    private var home: URL!
    private var work: URL!

    override func setUpWithError() throws {
        telemetryWasEnabled = Telemetry.isEnabled
        Telemetry.isEnabled = false
        let tmp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        home = tmp.appendingPathComponent("PaneStateFMTests-" + UUID().uuidString)
        work = home.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        setenv("FILEWISE_HOME", home.appendingPathComponent("support").path, 1)
    }
    override func tearDownWithError() throws {
        Telemetry.isEnabled = telemetryWasEnabled
        if let en = FileManager.default.enumerator(atPath: home.path) {
            for case let p as String in en { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: home.appendingPathComponent(p).path) }
        }
        try? FileManager.default.removeItem(at: home)
        unsetenv("FILEWISE_HOME")
    }

    private func mkdir(_ rel: String) throws -> URL {
        let u = work.appendingPathComponent(rel, isDirectory: true)
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
    private func touch(_ dir: URL, _ names: [String]) throws {
        for n in names { try Data(n.utf8).write(to: dir.appendingPathComponent(n)) }
    }
    /// 等条件成立（主 actor 上轮询，给后台列举留时间）
    private func wait(_ what: String, timeout: TimeInterval = 5, _ cond: () -> Bool) async throws {
        let t0 = Date()
        while !cond() {
            if Date().timeIntervalSince(t0) > timeout { XCTFail("等待超时：\(what)"); return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private func fi(_ name: String, dir: Bool = false, size: Int64 = 0, modified: TimeInterval = 0, created: TimeInterval = 0, added: TimeInterval = 0) -> FileItem {
        FileItem(url: URL(fileURLWithPath: "/tmp/fw-sort/\(name)"), name: name, isDir: dir, size: size,
                 modified: Date(timeIntervalSince1970: modified), created: Date(timeIntervalSince1970: created),
                 added: Date(timeIntervalSince1970: added))
    }

    // MARK: 目录异常

    func testDeletedCurrentFolderFallsBackToNearestExistingAncestor() async throws {
        let a = try mkdir("a"); let b = try mkdir("a/b")
        try touch(a, ["in-a.txt"])
        let browser = BrowserState()
        let pane = PaneState(work, owner: browser)
        browser.panes = [pane]
        pane.navigate(to: b)
        try await wait("b 列完") { pane.phase == .loaded && pane.current == b }
        XCTAssertTrue(pane.items.isEmpty)

        try FileManager.default.removeItem(at: b)
        pane.refresh()
        try await wait("回退到 a") { pane.current == a && pane.phase == .loaded }
        XCTAssertEqual(pane.items.map(\.name), ["in-a.txt"], "回退后显示上层的真实内容，不是 AI 空状态")
        XCTAssertTrue(browser.status.contains("b"), "状态栏要说明发生了什么：\(browser.status)")
        XCTAssertFalse(pane.back.contains(b) && pane.back.last == b, "死掉的目录不留在前一步里")
    }

    /// 不手动刷新：目录被外部删掉，FSWatcher 的 .delete 事件要自己把窗格带回上层
    func testWatcherDeleteEventFallsBackWithoutManualRefresh() async throws {
        let a = try mkdir("wa"); let b = try mkdir("wa/wb")
        let browser = BrowserState()
        let pane = PaneState(work, owner: browser)
        pane.navigate(to: b)
        try await wait("wb 列完且监听就位") { pane.phase == .loaded && pane.current == b && pane.watcher != nil }
        try FileManager.default.removeItem(at: b)
        try await wait("监听触发后回退到 wa", timeout: 8) { pane.current == a && pane.phase == .loaded }
        XCTAssertFalse(browser.status.isEmpty)
    }

    func testDeletedSeveralLevelsFallsBackToFirstExisting() async throws {
        let x = try mkdir("x"); let deep = try mkdir("x/y/z")
        let pane = PaneState(work, owner: BrowserState())
        pane.navigate(to: deep)
        try await wait("deep 列完") { pane.phase == .loaded && pane.current == deep }
        try FileManager.default.removeItem(at: x.appendingPathComponent("y"))
        pane.refresh()
        try await wait("回退到 x") { pane.current == x && pane.phase == .loaded }
    }

    func testUnreadableFolderShowsPermissionNotEmptyState() async throws {
        try XCTSkipIf(getuid() == 0, "root 不受权限位限制")
        let locked = try mkdir("locked")
        try touch(locked, ["secret.txt"])
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        let pane = PaneState(work, owner: BrowserState())
        pane.navigate(to: locked)
        try await wait("failed") { if case .failed = pane.phase { return true } else { return false } }
        XCTAssertEqual(pane.phase, .failed(.permissionDenied))
        XCTAssertEqual(pane.current, locked, "无权限不回退，留在原地给出授权入口")
        XCTAssertTrue(pane.items.isEmpty)
    }

    func testTrulyEmptyFolderIsLoadedNotFailed() async throws {
        let empty = try mkdir("empty")
        let pane = PaneState(work, owner: BrowserState())
        pane.navigate(to: empty)
        try await wait("loaded") { pane.phase == .loaded }
        XCTAssertTrue(pane.items.isEmpty)
        XCTAssertEqual(pane.phase, .loaded, "真的空 = loaded + 空；这时才该出空状态")
    }

    // MARK: 加载

    func testNavigationClearsOldContentImmediately() async throws {
        let a = try mkdir("a"); let b = try mkdir("b")
        try touch(a, ["a1.txt", "a2.txt"]); try touch(b, ["b1.txt"])
        let pane = PaneState(a, owner: BrowserState())
        pane.go(a, record: false)
        try await wait("a 列完") { pane.phase == .loaded && pane.items.count == 2 }
        pane.navigate(to: b)
        // 同一个主线程回合里：面包屑已经是 b，列表绝不能还是 a 的内容
        XCTAssertEqual(pane.current, b)
        XCTAssertTrue(pane.items.isEmpty, "旧内容必须立即清空")
        XCTAssertEqual(pane.phase, .loading)
        XCTAssertTrue(pane.selection.isEmpty)
        try await wait("b 列完") { pane.phase == .loaded }
        XCTAssertEqual(pane.items.map(\.name), ["b1.txt"])
    }

    func testRapidNavigationOnlyLastListingWins() async throws {
        let big = try mkdir("big"); let small = try mkdir("small")
        for i in 0..<1500 { try Data("x".utf8).write(to: big.appendingPathComponent("f\(i).txt")) }
        try touch(small, ["only.txt"])
        let pane = PaneState(work, owner: BrowserState())
        pane.navigate(to: big)
        pane.navigate(to: small)   // big 的列举还没回来就换了目的地
        try await wait("small 列完") { pane.phase == .loaded }
        try await Task.sleep(nanoseconds: 400_000_000)   // 给过期的 big 结果机会（错误地）写回
        XCTAssertEqual(pane.current, small)
        XCTAssertEqual(pane.items.map(\.name), ["only.txt"], "过期的列举结果不能写回")
    }

    func testRefreshKeepsContentAndSelectionWhileReloading() async throws {
        let d = try mkdir("d")
        try touch(d, ["a.txt", "b.txt"])
        let pane = PaneState(d, owner: BrowserState())
        pane.go(d, record: false)
        try await wait("loaded") { pane.phase == .loaded }
        // 用列表里的真实 URL 选（/var 与 /private/var 两种写法互不相等，是 URL 比较的老坑，只出现在临时目录）
        pane.selection = [try XCTUnwrap(pane.items.first { $0.name == "b.txt" }).url]
        pane.refresh()
        XCTAssertEqual(pane.items.count, 2, "刷新不清空列表")
        XCTAssertEqual(pane.phase, .loaded)
        try await wait("刷新落地") { true }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(pane.selection.map(\.lastPathComponent), ["b.txt"], "刷新保持选中")
    }

    // MARK: 排序

    func testSortByModifiedAndAddedAreIndependentOfCreated() {
        var items = [
            fi("old-created-new-modified", modified: 300, created: 100, added: 200),
            fi("new-created-old-modified", modified: 100, created: 300, added: 100),
            fi("mid", modified: 200, created: 200, added: 300),
        ]
        PaneState.sort(&items, key: .modified, asc: true)
        XCTAssertEqual(items.map(\.name), ["new-created-old-modified", "mid", "old-created-new-modified"], "「修改日期」真的按修改日期排")
        PaneState.sort(&items, key: .date, asc: true)
        XCTAssertEqual(items.map(\.name), ["old-created-new-modified", "mid", "new-created-old-modified"], "date = 创建日期")
        PaneState.sort(&items, key: .added, asc: false)
        XCTAssertEqual(items.map(\.name), ["mid", "old-created-new-modified", "new-created-old-modified"])
    }

    func testDateSortsMixFoldersWithFilesOthersGroupFoldersFirst() {
        var items = [fi("file-old", modified: 100), fi("dir-mid", dir: true, modified: 200), fi("file-new", modified: 300)]
        PaneState.sort(&items, key: .modified, asc: false)
        XCTAssertEqual(items.map(\.name), ["file-new", "dir-mid", "file-old"], "日期排序文件夹不压在最上")
        PaneState.sort(&items, key: .name, asc: true)
        XCTAssertEqual(items.first?.name, "dir-mid", "名称排序文件夹归在最前")
    }

    func testMenuSortAndHeaderSortBothWriteFolderMemory() async throws {
        let d = try mkdir("sortmem")
        let pane = PaneState(d, owner: BrowserState())
        pane.go(d, record: false)
        try await wait("loaded") { pane.phase == .loaded }

        pane.setSort(.modified)   // 菜单路径
        XCTAssertEqual(pane.sortKey, .modified); XCTAssertFalse(pane.sortAsc, "日期类首选降序")
        XCTAssertEqual(Store.shared.sortFor(d)?.sortKey, "modified")
        XCTAssertEqual(Store.shared.sortFor(d)?.asc, false)

        pane.applySort(.size, asc: true)   // 表头路径：过去不写记忆
        XCTAssertEqual(Store.shared.sortFor(d)?.sortKey, "size", "点表头排序也要写进每文件夹排序记忆")
        XCTAssertEqual(Store.shared.sortFor(d)?.asc, true)

        // 走开再回来，记忆生效
        let other = try mkdir("elsewhere")
        pane.navigate(to: other)
        pane.sortKey = .name; pane.sortAsc = true
        pane.navigate(to: d)
        XCTAssertEqual(pane.sortKey, .size); XCTAssertTrue(pane.sortAsc)
    }

    func testSetSortTogglesDirectionOnSameKey() {
        let pane = PaneState(work, owner: nil)
        pane.setSort(.name)
        XCTAssertTrue(pane.sortAsc == false, "同一个键再点翻转方向")
        pane.setSort(.name)
        XCTAssertTrue(pane.sortAsc)
        pane.setSort(.added)
        XCTAssertEqual(pane.sortKey, .added); XCTAssertFalse(pane.sortAsc)
        pane.setSort(.kind)
        XCTAssertTrue(pane.sortAsc)
    }

    func testLargeListingIsSortedOffMainThread() async throws {
        let d = try mkdir("many")
        for i in 0..<400 { try Data("x".utf8).write(to: d.appendingPathComponent("file\(400 - i).txt")) }
        let pane = PaneState(d, owner: BrowserState())
        pane.go(d, record: false)
        try await wait("loaded") { pane.phase == .loaded }
        XCTAssertEqual(pane.items.first?.name, "file1.txt", "落地时已按名称自然排序（后台排好再赋值）")
        XCTAssertEqual(pane.items.last?.name, "file400.txt")
    }

    // MARK: displayed 缓存 / 版本

    func testDisplayedCacheStampOnlyMovesWhenListChanges() {
        let pane = PaneState(work, owner: nil)
        pane.items = [fi("a"), fi("b")]
        _ = pane.displayed
        let s0 = pane.displayedStamp
        _ = pane.displayed; _ = pane.displayed
        pane.selection = [URL(fileURLWithPath: "/tmp/fw-sort/a")]
        _ = pane.displayed
        XCTAssertEqual(pane.displayedStamp, s0, "选中变化不触发重算（5 万项时一次 87 ms）")
        pane.items[0].accept = true       // 原地改动也算列表变化
        _ = pane.displayed
        XCTAssertGreaterThan(pane.displayedStamp, s0)
        let s1 = pane.displayedStamp
        pane.filterText = "b"
        XCTAssertEqual(pane.displayed.map(\.name), ["b"])
        XCTAssertGreaterThan(pane.displayedStamp, s1, "筛选词变化要重算")
    }

    // MARK: 2026-12-23 补课：文件夹内过滤 / ⌘↑ / 批量规则范围

    func testFolderFilterMatchesPinyinInitialsAndMultipleWords() {
        let pane = PaneState(work, owner: nil)
        pane.items = [fi("季度报告 2026.pdf"), fi("合同.docx"), fi("report final.txt")]
        pane.filterText = "jdbg"
        XCTAssertEqual(pane.displayed.map(\.name), ["季度报告 2026.pdf"], "首字母")
        pane.filterText = "hetong"
        XCTAssertEqual(pane.displayed.map(\.name), ["合同.docx"], "全拼")
        pane.filterText = "final report"
        XCTAssertEqual(pane.displayed.map(\.name), ["report final.txt"], "多词取交集，不要求顺序")
    }

    func testGoUpSelectsTheFolderWeCameFrom() async throws {
        let parent = try mkdir("up")
        let child = try mkdir("up/child")
        try touch(parent, ["a.txt"])
        let pane = PaneState(child, owner: BrowserState())
        pane.go(child, record: false)
        try await wait("child loaded") { pane.phase == .loaded }
        pane.goUp()
        try await wait("parent loaded with selection") { pane.current.selectionKey == parent.selectionKey && !pane.selection.isEmpty }
        XCTAssertEqual(pane.selection.map(\.lastPathComponent), ["child"])
    }

    func testBatchRuleOnlyTouchesSelectionWhenSeveralSelected() {
        let state = BrowserState()
        let pane = state.activePane
        pane.items = [fi("a.txt"), fi("b.txt"), fi("c.txt")]
        pane.selection = [pane.items[0].url, pane.items[1].url]
        state.applyBatchRule(find: "", replace: "", prefix: "x-", addSeq: false)
        XCTAssertEqual(pane.items.map(\.suggestion), ["x-a.txt", "x-b.txt", nil])
        pane.selection = []
        state.applyBatchRule(find: "", replace: "", prefix: "y-", addSeq: false)
        XCTAssertEqual(pane.items.map(\.suggestion), ["y-a.txt", "y-b.txt", "y-c.txt"], "没有选区 = 整个文件夹")
    }

    // MARK: 手写的 items 观察（SwiftUI 靠它重绘表格）

    func testItemsObservationFiresOnAssignmentAndInPlaceMutation() {
        let pane = PaneState(work, owner: nil)
        pane.items = [fi("a"), fi("b")]
        var fired = 0
        withObservationTracking { _ = pane.items } onChange: { fired += 1 }
        pane.items = [fi("c")]
        XCTAssertEqual(fired, 1, "整体赋值要通知观察者")
        withObservationTracking { _ = pane.items } onChange: { fired += 1 }
        pane.items[0].accept = true
        XCTAssertEqual(fired, 2, "原地改动（items[i].x = …）也要通知")
    }

    func testDisplayedObservationFiresOnItemsFilterAndCacheHitStillSubscribes() {
        let pane = PaneState(work, owner: nil)
        pane.items = [fi("a"), fi("b")]
        _ = pane.displayed   // 填缓存
        var fired = 0
        withObservationTracking { _ = pane.displayed } onChange: { fired += 1 }   // 这次是缓存命中，仍必须订阅 items
        pane.items = [fi("a")]
        XCTAssertEqual(fired, 1, "缓存命中的读取也要订阅列表变化，否则表格再也收不到刷新")
        withObservationTracking { _ = pane.displayed } onChange: { fired += 1 }
        pane.filterText = "a"
        XCTAssertEqual(fired, 2, "筛选词变化要通知")
    }

    func testPackagesAreNotOfferedToAINaming() {
        let pane = PaneState(work, owner: nil)
        var app = fi("Foo.app"); app = FileItem(url: app.url, name: app.name, isDir: false, size: 0, modified: app.modified, created: app.created, isPackage: true)
        let doc = fi("a.pdf")
        pane.items = [app, doc]
        pane.selection = [app.url, doc.url]
        XCTAssertEqual(pane.selectedFileURLs, [doc.url], "包不参与「整理选中」")
        XCTAssertTrue(FileFilter.shouldSkipForNaming(app.url), "包的名字是身份，批量 / 盯梢整理绝不碰")
        XCTAssertFalse(FileFilter.shouldSkipForNaming(URL(fileURLWithPath: "/tmp/report.pages")), "单文件 .pages 仍是正常文档")
    }

    func testCountText() {
        let pane = PaneState(work, owner: nil)
        pane.items = [fi("a"), fi("b"), fi("c")]
        XCTAssertEqual(pane.countText, L("共 %lld 项", 3))
        pane.filterText = "a"
        XCTAssertEqual(pane.countText, L("显示 %lld 项，共 %lld 项", 1, 3))
    }

    func testSampleDirDetection() {
        let tmp = FileManager.default.temporaryDirectory
        XCTAssertTrue(SampleGen.isSampleDir(tmp.appendingPathComponent("Filewise 示例-ABCD1234", isDirectory: true)))
        XCTAssertTrue(SampleGen.isSampleDir(tmp.appendingPathComponent("Filewise Sample-ABCD1234", isDirectory: true)))
        XCTAssertFalse(SampleGen.isSampleDir(tmp.appendingPathComponent("Documents", isDirectory: true)))
        XCTAssertFalse(SampleGen.isSampleDir(URL(fileURLWithPath: "/Users/someone/Filewise 示例-ABCD1234")), "必须在临时目录里")
    }
}
