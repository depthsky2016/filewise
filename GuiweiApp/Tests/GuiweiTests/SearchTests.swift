import XCTest
import AppKit
import SwiftUI
@testable import Guiwei
import FilewiseCore

// F 线：统一搜索。纯逻辑（筛选条件 / 名称匹配含拼音 / 递归枚举的取消与流式 / Spotlight 查询构造 / 排序归并）、
// 窗格里的行为（范围切换、选中保存与恢复、导航结束搜索、文件操作后结果刷新、内容索引范围、动作可用性）、
// 表格上的表现（位置列、排序、Esc、右键菜单）。

// MARK: - 纯逻辑

final class SearchLogicTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("SearchLogicTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    @discardableResult
    private func write(_ rel: String, _ text: String = "x") throws -> URL {
        let u = root.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: u)
        return u
    }
    private func item(_ name: String, dir: Bool = false, size: Int64 = 10, modified: Date = Date(), package: Bool = false) -> FileItem {
        FileItem(url: URL(fileURLWithPath: "/tmp/fw-search/\(name)"), name: name, isDir: dir, size: size,
                 modified: modified, created: modified, isPackage: package)
    }
    private func names(_ items: [FileItem]) -> [String] { items.map(\.name).sorted() }

    // MARK: 筛选条件

    func testKindFilters() {
        let png = item("a.png"), pdf = item("b.pdf"), docx = item("c.docx"), md = item("d.md"), zip = item("e.zip"), folder = item("f", dir: true)
        let legacy = item("g.doc"), app = item("H.app", package: true), tgz = item("i.tar.gz")
        func hits(_ kind: SearchKind) -> [String] { names([png, pdf, docx, md, zip, folder, legacy, app, tgz].filter { SearchFilters(kind: kind).matches($0) }) }
        XCTAssertEqual(hits(.image), ["a.png"])
        XCTAssertEqual(hits(.pdf), ["b.pdf"])
        XCTAssertEqual(hits(.document), ["b.pdf", "c.docx", "d.md", "g.doc"], "文档含 PDF、Office、文本、老格式；不含压缩包、文件夹、App 包")
        XCTAssertEqual(hits(.archive), ["e.zip", "i.tar.gz"])
        XCTAssertEqual(hits(.folder), ["f"])
        XCTAssertTrue(SearchFilters().matches(app), "没有条件 = 都命中")
        XCTAssertFalse(SearchFilters().isActive)
        XCTAssertTrue(SearchFilters(kind: .image).isActive)
    }

    func testAgeAndSizeFilters() {
        let now = Date()
        let today = item("today.txt", modified: now)
        let threeDays = item("three.txt", modified: now.addingTimeInterval(-3 * 86_400))
        let twenty = item("twenty.txt", modified: now.addingTimeInterval(-20 * 86_400))
        let forty = item("forty.txt", modified: now.addingTimeInterval(-40 * 86_400))
        let all = [today, threeDays, twenty, forty]
        func hits(_ age: SearchAge) -> [String] { names(all.filter { SearchFilters(age: age).matches($0, now: now) }) }
        XCTAssertEqual(hits(.today), ["today.txt"])
        XCTAssertEqual(hits(.week), ["three.txt", "today.txt"])
        XCTAssertEqual(hits(.month), ["three.txt", "today.txt", "twenty.txt"])

        let big = item("big.bin", size: 5_000_000), small = item("small.bin", size: 900_000), folder = item("dir", dir: true, size: 99_000_000)
        XCTAssertTrue(SearchFilters(minSizeMB: 1).matches(big))
        XCTAssertFalse(SearchFilters(minSizeMB: 1).matches(small))
        XCTAssertFalse(SearchFilters(minSizeMB: 10).matches(big), "大于 10 MB")
        XCTAssertFalse(SearchFilters(minSizeMB: 1).matches(folder), "文件夹没有可比的大小，带大小条件时不命中")
        XCTAssertTrue(SearchFilters(kind: .image, age: .week, minSizeMB: 1).isActive)
    }

    // MARK: 名称匹配

    func testNameMatcherCaseDiacriticsWidthAndMultiTerm() {
        XCTAssertTrue(NameSearchMatcher(query: "resume").matches("Résumé 2026.pdf"), "不区分变音")
        XCTAssertTrue(NameSearchMatcher(query: "REPORT").matches("annual-report.txt"), "不区分大小写")
        XCTAssertTrue(NameSearchMatcher(query: "abc").matches("ＡＢＣ.txt"), "不区分全半角")
        XCTAssertTrue(NameSearchMatcher(query: "report 2026").matches("annual report 2026.pdf"), "多个词取交集")
        XCTAssertTrue(NameSearchMatcher(query: "2026 report").matches("annual report 2026.pdf"), "词序无关")
        XCTAssertFalse(NameSearchMatcher(query: "report 2027").matches("annual report 2026.pdf"))
        XCTAssertTrue(NameSearchMatcher(query: "").matches("anything"), "空查询不限名称（只带筛选条件的搜索）")
        XCTAssertTrue(NameSearchMatcher(query: "  ").isEmpty)
        XCTAssertTrue(NameSearchMatcher(query: "报告").matches("年度报告.docx"), "汉字直接子串匹配")
    }

    func testNameMatcherPinyinFullAndInitials() {
        let m = { (q: String, name: String) in NameSearchMatcher(query: q).matches(name) }
        XCTAssertTrue(m("baogao", "年度报告.docx"), "全拼")
        XCTAssertTrue(m("dubao", "年度报告.docx"), "全拼可以从中间开始")
        XCTAssertTrue(m("ndbg", "年度报告.docx"), "首字母")
        XCTAssertTrue(m("bg", "年度报告.docx"), "首字母可以是连续的一段")
        XCTAssertTrue(m("BAOGAO", "年度报告.docx"), "拼音查询也不区分大小写")
        XCTAssertFalse(m("b", "年度报告.docx"), "单个字母不走拼音（会命中几乎所有汉字名）")
        XCTAssertFalse(m("xyz", "年度报告.docx"))
        XCTAssertTrue(m("bg report", "年度报告 report.docx"), "拼音词与普通词可以混用")
        XCTAssertFalse(m("bg", "baogao.txt"), "纯英文名没有首字母这把钥匙，只做普通子串匹配")
        XCTAssertTrue(m("baogao", "baogao.txt"))
    }

    // MARK: 递归枚举

    private func buildTree() throws {
        try write("report.txt")
        try write("Report-2026.pdf")
        try write("notes/meeting-report.md")
        try write("notes/deep/年度报告.docx")
        try write(".hidden/secret-report.txt")
        try write("Demo.app/Contents/report-inside.txt")
        try write("node_modules/pkg/report.js")
        try write("other/readme.md")
    }
    private func run(_ query: String, filters: SearchFilters = SearchFilters(), hidden: Bool = false, limit: Int = 5000, skip: Int = 0, batch: Int = 200,
                     cancelAfterBatches: Int? = nil) -> (items: [FileItem], batches: Int, outcome: RecursiveSearch.Outcome) {
        var cfg = RecursiveSearch.Config(root: root, query: query, filters: filters, includeHidden: hidden, limit: limit, skip: skip)
        cfg.batchSize = batch
        var all: [FileItem] = []
        var batches = 0
        let outcome = RecursiveSearch.run(cfg, isCancelled: { cancelAfterBatches.map { batches >= $0 } ?? false }, emit: { all += $0; batches += 1 })
        return (all, batches, outcome)
    }

    func testRecursiveFindsNestedAndSkipsHiddenAndPackageInternals() throws {
        try buildTree()
        let r = run("report")
        XCTAssertEqual(names(r.items), ["Report-2026.pdf", "meeting-report.md", "report.js", "report.txt"],
                       "命中子文件夹里的；隐藏文件夹（.hidden）和包内部（Demo.app/Contents）不展开")
        XCTAssertFalse(r.outcome.truncated); XCTAssertFalse(r.outcome.cancelled)
        let pkg = run("demo")
        XCTAssertEqual(names(pkg.items), ["Demo.app"], "包本身是一个文件，按名字能找到")
        XCTAssertTrue(pkg.items.first?.isPackage ?? false)
        XCTAssertEqual(names(run("report", hidden: true).items), ["Report-2026.pdf", "meeting-report.md", "report.js", "report.txt", "secret-report.txt"],
                       "显示隐藏文件时才进隐藏文件夹")
    }

    func testRecursivePinyinAndFiltersWithoutQuery() throws {
        try buildTree()
        XCTAssertEqual(names(run("ndbg").items), ["年度报告.docx"], "递归搜索支持拼音首字母")
        XCTAssertEqual(names(run("nianduba").items), ["年度报告.docx"], "和全拼")
        // 只有筛选条件、没有词：枚举全部再按条件过滤
        XCTAssertEqual(names(run("", filters: SearchFilters(kind: .pdf)).items), ["Report-2026.pdf"])
        XCTAssertEqual(names(run("", filters: SearchFilters(kind: .folder)).items), ["deep", "node_modules", "notes", "other", "pkg"],
                       "文件夹条件：真文件夹（含 node_modules 下的）；App 包算文件，不在其中；隐藏文件夹不进")
    }

    func testRecursiveLimitSkipAndContinuationCoverEverythingOnce() throws {
        for i in 0..<25 { try write(String(format: "bulk/item-%02d.txt", i)) }
        let page1 = run("item", limit: 10)
        XCTAssertEqual(page1.items.count, 10); XCTAssertTrue(page1.outcome.truncated, "命中超过上限要说「还有更多」")
        let page2 = run("item", limit: 10, skip: 10)
        XCTAssertEqual(page2.items.count, 10); XCTAssertTrue(page2.outcome.truncated)
        let page3 = run("item", limit: 10, skip: 20)
        XCTAssertEqual(page3.items.count, 5); XCTAssertFalse(page3.outcome.truncated, "最后一页没有更多")
        let union = Set((page1.items + page2.items + page3.items).map(\.name))
        XCTAssertEqual(union.count, 25, "三页不重不漏")
        // 带筛选条件时 skip 数的是「过滤之后」的命中
        let filtered = run("item", filters: SearchFilters(kind: .document), limit: 10, skip: 20)
        XCTAssertEqual(filtered.items.count, 5)
    }

    func testRecursiveStreamsInBatchesAndStopsWhenCancelled() throws {
        for i in 0..<25 { try write(String(format: "bulk/item-%02d.txt", i)) }
        let streamed = run("item", batch: 5)
        XCTAssertGreaterThanOrEqual(streamed.batches, 5, "分批流式：25 个命中、每批 5 个，至少 5 次回调")
        XCTAssertEqual(streamed.items.count, 25)
        let cancelled = run("item", batch: 5, cancelAfterBatches: 1)
        XCTAssertTrue(cancelled.outcome.cancelled, "取消后 run 立即收工并标记")
        XCTAssertLessThan(cancelled.items.count, 25, "取消之后不再继续枚举")
        XCTAssertGreaterThanOrEqual(cancelled.items.count, 5, "取消之前已经流出的那批在")
    }

    func testResultsKeepTheRootsOwnSpellingAcrossPrivateAlias() throws {
        // /tmp 在磁盘上是 /private/tmp：枚举器给的是真实路径，结果的 URL 必须和窗格自己的 /tmp/… 同一种写法
        let aliasRoot = URL(fileURLWithPath: "/tmp/SearchSpelling-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: aliasRoot.appendingPathComponent("sub"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: aliasRoot) }
        try Data("x".utf8).write(to: aliasRoot.appendingPathComponent("sub/report.txt"))
        var cfg = RecursiveSearch.Config(root: aliasRoot, query: "report")
        cfg.batchSize = 10
        var got: [FileItem] = []
        _ = RecursiveSearch.run(cfg, isCancelled: { false }, emit: { got += $0 })
        XCTAssertEqual(got.count, 1)
        XCTAssertTrue(got.first?.url.path.hasPrefix("/tmp/SearchSpelling-") ?? false, "结果 URL：\(got.first?.url.path ?? "nil")")
        XCTAssertEqual(got.first?.url.selectionKey, aliasRoot.appendingPathComponent("sub/report.txt").selectionKey)
        XCTAssertEqual(SearchPaths.display(URL(fileURLWithPath: "/private/tmp/x")), "/tmp/x", "位置列也用同一种写法")
    }

    func testCancellationLatencyOnLargeTree() throws {
        for d in 0..<40 { for i in 0..<100 { try write("t\(d)/f\(i).txt") } }   // 4000 个文件
        let t0 = Date()
        var seen = 0
        var cfg = RecursiveSearch.Config(root: root, query: "")
        cfg.batchSize = 50
        let out = RecursiveSearch.run(cfg, isCancelled: { seen >= 100 }, emit: { seen += $0.count })
        XCTAssertTrue(out.cancelled)
        XCTAssertLessThan(Date().timeIntervalSince(t0), 2, "取消要立刻生效，不能枚举完整棵树")
        XCTAssertLessThan(out.scanned, 4000)
    }

    // MARK: Spotlight 查询构造

    func testSpotlightQueryString() throws {
        XCTAssertNil(SpotlightQuery.queryString(query: "", filters: SearchFilters()), "没有词也没有条件不发查询（否则返回全盘）")
        let q = try XCTUnwrap(SpotlightQuery.queryString(query: "合同 2026", filters: SearchFilters(kind: .pdf, age: .week, minSizeMB: 10)))
        XCTAssertTrue(q.contains("(kMDItemFSName == \"*合同*\"cd || kMDItemTextContent == \"合同*\"cd)"), q)
        XCTAssertTrue(q.contains("(kMDItemFSName == \"*2026*\"cd || kMDItemTextContent == \"2026*\"cd)"), "多个词取交集")
        XCTAssertTrue(q.contains("kMDItemContentType == \"com.adobe.pdf\""))
        XCTAssertTrue(q.contains("kMDItemFSContentChangeDate >= $time.today(-6)"), "7 天内 = 含今天的 7 个自然日")
        XCTAssertTrue(q.contains("kMDItemFSSize > 10000000"))
        XCTAssertEqual(q.components(separatedBy: " && ").count, 5)
        XCTAssertNotNil(NSPredicate(fromMetadataQueryString: q), "构造出的串系统要能解析")
        XCTAssertEqual(SpotlightQuery.queryString(query: "", filters: SearchFilters(age: .today)), "kMDItemFSContentChangeDate >= $time.today")
        for kind in SearchKind.allCases {
            let s = try XCTUnwrap(SpotlightQuery.queryString(query: "x", filters: SearchFilters(kind: kind)))
            XCTAssertNotNil(NSPredicate(fromMetadataQueryString: s), "\(kind) 的查询串能解析")
        }
    }

    func testSpotlightQueryEscapesQuotesBackslashesAndWildcards() throws {
        let q = try XCTUnwrap(SpotlightQuery.queryString(query: "a\"b*c\\d", filters: SearchFilters()))
        XCTAssertFalse(q.contains("*c"), "用户输入的 * 不能变成通配")
        XCTAssertTrue(q.contains("a\\\"bc\\\\d"), "引号和反斜杠转义：\(q)")
        XCTAssertNotNil(NSPredicate(fromMetadataQueryString: q))
    }

    // MARK: 排序

    func testOrderingIsTotalForSameNamesInDifferentFolders() {
        func f(_ dir: String, _ name: String) -> FileItem {
            FileItem(url: URL(fileURLWithPath: "/tmp/\(dir)/\(name)"), name: name, isDir: false, size: 1,
                     modified: Date(timeIntervalSince1970: 100), created: Date(timeIntervalSince1970: 100))
        }
        let items = [f("c", "readme.md"), f("a", "readme.md"), f("b", "readme.md"), f("a", "zeta.md")]
        for key in [SortKey.name, .size, .kind, .modified, .location] {
            for asc in [true, false] {
                let sorted = items.sorted { SearchOrder.ordered($0, $1, key: key, asc: asc) }
                let again = items.reversed().sorted { SearchOrder.ordered($0, $1, key: key, asc: asc) }
                XCTAssertEqual(sorted.map(\.url), again.map(\.url), "\(key) \(asc)：同名文件在不同目录也有唯一顺序，与输入顺序无关")
            }
        }
        let byLocation = items.sorted { SearchOrder.ordered($0, $1, key: .location, asc: true) }.map { $0.url.deletingLastPathComponent().lastPathComponent }
        XCTAssertEqual(byLocation, ["a", "a", "b", "c"])
    }

    func testMergeEqualsFullSort() {
        func f(_ i: Int) -> FileItem {
            FileItem(url: URL(fileURLWithPath: "/tmp/m\(i % 7)/file\(i * 37 % 101).txt"), name: "file\(i * 37 % 101).txt", isDir: i % 11 == 0, size: Int64(i * 13 % 50),
                     modified: Date(timeIntervalSince1970: Double(i % 9)), created: Date(timeIntervalSince1970: 0))
        }
        let all = (0..<300).map(f)
        for key in [SortKey.name, .size, .modified, .location] {
            let a = Array(all[0..<120]).sorted { SearchOrder.ordered($0, $1, key: key, asc: true) }
            let b = Array(all[120...]).sorted { SearchOrder.ordered($0, $1, key: key, asc: true) }
            let merged = SearchOrder.merge(a, b, key: key, asc: true)
            XCTAssertEqual(merged.map(\.url), all.sorted { SearchOrder.ordered($0, $1, key: key, asc: true) }.map(\.url), "\(key)：归并结果等于整体排序")
        }
    }
}

// MARK: - 窗格里的搜索

@MainActor
final class PaneSearchTests: XCTestCase {
    private var telemetryWasEnabled = true
    private var home: URL!
    private var work: URL!
    private var browser: BrowserState!
    private var pane: PaneState!

    override func setUp() async throws {
        telemetryWasEnabled = Telemetry.isEnabled
        Telemetry.isEnabled = false
        home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("PaneSearchTests-" + UUID().uuidString)
        work = home.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        setenv("FILEWISE_HOME", home.appendingPathComponent("support").path, 1)
        try write("report.txt")
        try write("budget.xlsx")
        try write("notes/meeting-report.md")
        try write("notes/deep/年度报告.docx")
        try write("notes/deep/readme.md")
        browser = BrowserState()
        pane = PaneState(work, owner: browser)
        browser.panes = [pane]
        pane.go(work, record: false)
        try await waitFor("文件夹列表落地") { pane.phase == .loaded }
    }
    override func tearDown() async throws {
        Telemetry.isEnabled = telemetryWasEnabled
        for t in browser?.allTabs ?? [] { t.shutDown() }   // 先停监听、作废列举，再删临时目录（复审 4 #1）
        pane?.shutDown(); pane = nil; browser = nil
        try? FileManager.default.removeItem(at: home)
        unsetenv("FILEWISE_HOME")
    }

    @discardableResult
    private func write(_ rel: String, _ text: String = "x") throws -> URL {
        let u = work.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: u)
        return u
    }
    private func waitFor(_ what: String, timeout: TimeInterval = 5, _ cond: () -> Bool) async throws {
        let t0 = Date()
        while !cond() {
            if Date().timeIntervalSince(t0) > timeout { XCTFail("等待超时：\(what)"); return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }
    private var shownNames: [String] { pane.displayed.map(\.name).sorted() }
    private func search(_ q: String, scope: SearchScope = .subfolders) async {
        pane.filterText = q
        pane.search.setScope(scope)
        await pane.search.waitUntilIdle()
    }

    // MARK: 范围与结果

    func testFolderScopeIsTheInstantFilterAndNeverRunsAnEngine() {
        XCTAssertEqual(pane.search.scope, .folder)
        XCTAssertFalse(pane.search.showsResults)
        pane.filterText = "report"
        XCTAssertEqual(shownNames, ["report.txt"], "当前文件夹范围 = 即时筛选，只看这一层")
        XCTAssertEqual(pane.search.phase, .idle)
        XCTAssertTrue(pane.search.results.isEmpty)
    }

    func testSubfolderScopeShowsFlatResultsAndKeepsTheFolderListUntouched() async throws {
        let before = pane.items.map(\.name)
        await search("report")
        XCTAssertTrue(pane.search.showsResults)
        XCTAssertEqual(pane.search.phase, .done)
        XCTAssertEqual(shownNames, ["meeting-report.md", "report.txt"], "子文件夹里的命中也在")
        XCTAssertEqual(pane.items.map(\.name), before, "窗格自己的文件夹列表原样保留")
        let hit = try XCTUnwrap(pane.displayed.first { $0.name == "meeting-report.md" })
        XCTAssertEqual(hit.url.deletingLastPathComponent().lastPathComponent, "notes", "结果带完整 URL，位置列从它推出")
        // 切回「当前文件夹」：同一个词变回即时筛选，文件夹列表回来
        pane.search.setScope(.folder)
        XCTAssertEqual(shownNames, ["report.txt"])
        XCTAssertFalse(pane.search.showsResults)
    }

    func testPinyinAndFiltersInPane() async throws {
        await search("ndbg")
        XCTAssertEqual(shownNames, ["年度报告.docx"])
        pane.search.setFilters(SearchFilters(kind: .pdf))
        await pane.search.waitUntilIdle()
        XCTAssertTrue(pane.displayed.isEmpty, "加了「PDF」条件，之前的命中不满足，要重搜")
        XCTAssertEqual(pane.search.phase, .done)
        // 只有条件没有词：递归范围照样搜
        pane.filterText = ""
        pane.search.setFilters(SearchFilters(kind: .document))
        await pane.search.waitUntilIdle()
        XCTAssertEqual(shownNames, ["budget.xlsx", "meeting-report.md", "readme.md", "report.txt", "年度报告.docx"])
    }

    func testFiltersApplyInFolderScopeToo() async throws {
        try write("pic.png")
        pane.rebuild(preserveSelection: false)
        try await waitFor("新文件进列表") { pane.items.contains { $0.name == "pic.png" } }
        pane.search.setFilters(SearchFilters(kind: .image))
        XCTAssertFalse(pane.search.showsResults, "条件在「当前文件夹」范围里也生效，仍是文件夹列表")
        XCTAssertEqual(shownNames, ["pic.png"])
        pane.search.setFilters(SearchFilters())
        XCTAssertEqual(pane.displayed.count, pane.items.count)
    }

    func testNewKeystrokeSupersedesTheOldSearch() async throws {
        pane.search.setScope(.subfolders)
        pane.filterText = "report"
        pane.filterText = "readme"   // 防抖期间又敲了键：第一次搜索根本不会开跑
        await pane.search.waitUntilIdle()
        XCTAssertEqual(shownNames, ["readme.md"], "只有最后一次的结果")
        pane.filterText = "budget"
        await pane.search.waitUntilIdle()
        XCTAssertEqual(shownNames, ["budget.xlsx"], "上一轮的结果被清掉，不残留")
    }

    func testEmptyQueryWithoutFiltersShowsPromptStateNotFolder() async throws {
        pane.search.setScope(.subfolders)
        XCTAssertTrue(pane.search.showsResults)
        XCTAssertFalse(pane.search.canRun, "没有词也没有条件：不跑引擎，窗格显示「输入名称」的提示")
        XCTAssertTrue(pane.displayed.isEmpty)
        XCTAssertEqual(pane.search.phase, .idle)
    }

    // MARK: 选中、Esc、导航

    func testExitRestoresOriginalSelectionAndFolderList() async throws {
        let file = try XCTUnwrap(pane.items.first { $0.name == "budget.xlsx" })
        pane.selection = [file.url]
        await search("report")
        XCTAssertTrue(pane.selection.isEmpty, "进入结果模式：选中是结果的，原选中先存起来")
        let result = try XCTUnwrap(pane.displayed.first { $0.name == "meeting-report.md" })
        pane.assignSelection([result.url])
        XCTAssertEqual(pane.selectedItems.map(\.name), ["meeting-report.md"], "结果里的选中（不在本文件夹里）也认")
        XCTAssertEqual(browser.selectedItems.map(\.name), ["meeting-report.md"])
        pane.search.exit()   // Esc
        XCTAssertFalse(pane.search.showsResults)
        XCTAssertEqual(pane.filterText, "", "Esc 清词")
        XCTAssertEqual(pane.search.scope, .folder)
        XCTAssertFalse(pane.search.barVisible)
        XCTAssertEqual(pane.selection.map(\.selectionKey), [file.url.selectionKey], "回到原文件夹并恢复原选中")
        XCTAssertEqual(pane.displayed.count, pane.items.count)
    }

    func testNavigatingEndsTheSearch() async throws {
        await search("report")
        let notes = work.appendingPathComponent("notes", isDirectory: true)
        pane.navigate(to: notes)
        XCTAssertEqual(pane.search.scope, .folder, "进了别的文件夹 = 搜索结束")
        XCTAssertEqual(pane.filterText, "")
        XCTAssertFalse(pane.search.showsResults)
        try await waitFor("新文件夹落地") { pane.phase == .loaded && pane.current.lastPathComponent == "notes" }
        XCTAssertEqual(pane.items.map(\.name).sorted(), ["deep", "meeting-report.md"])
    }

    func testFolderScopeFilterTextStillSurvivesNavigation() async throws {
        pane.filterText = "report"          // 当前文件夹范围：沿用旧行为（筛选词跟着窗格走）
        pane.navigate(to: work.appendingPathComponent("notes", isDirectory: true))
        XCTAssertEqual(pane.filterText, "report")
    }

    func testRevealInFolderNavigatesAndSelects() async throws {
        await search("readme")
        let hit = try XCTUnwrap(pane.displayed.first)
        browser.revealInFolder(hit.url)
        try await waitFor("进入所在文件夹并选中") { pane.current.lastPathComponent == "deep" && pane.phase == .loaded && !pane.selection.isEmpty }
        XCTAssertFalse(pane.search.showsResults, "显示所在位置 = 回到文件夹视图")
        XCTAssertEqual(pane.selectedItems.map(\.name), ["readme.md"])
    }

    func testScopeSwitchDoesNotLoseOriginalSelectionAcrossScopes() async throws {
        let file = try XCTUnwrap(pane.items.first { $0.name == "report.txt" })
        pane.selection = [file.url]
        let index = ContentIndex(databaseURL: home.appendingPathComponent("idx2/content-index.sqlite"), defaults: UserDefaults(suiteName: "PaneSearchTests-" + UUID().uuidString)!, roots: [work])
        pane.search.contentIndexProvider = { index }
        await search("report", scope: .subfolders)
        pane.search.setScope(.content)          // 结果模式内换范围：不能把「进入前的选中」覆盖成结果模式的选中
        await pane.search.waitUntilIdle()
        pane.search.exit()
        XCTAssertEqual(pane.selection.map(\.selectionKey), [file.url.selectionKey])
    }

    // MARK: 结果里的操作

    func testRenameInResultsUpdatesListAndKeepsTheRenamedItemSelected() async throws {
        await search("report")
        let hit = try XCTUnwrap(pane.displayed.first { $0.name == "meeting-report.md" })
        pane.assignSelection([hit.url])
        browser.rename(hit.url, to: "meeting-report-final.md")
        try await waitFor("改名后重搜出新名字") { pane.displayed.contains { $0.name == "meeting-report-final.md" } }
        await pane.search.waitUntilIdle()
        XCTAssertFalse(pane.displayed.contains { $0.name == "meeting-report.md" }, "旧名字不再出现")
        XCTAssertEqual(pane.selectedItems.map(\.name), ["meeting-report-final.md"], "改名后新名字保持选中")
    }

    func testRemovalAfterFileOperationDropsResultAndSelectionStaysValid() async throws {
        await search("report")
        let gone = try XCTUnwrap(pane.displayed.first { $0.name == "meeting-report.md" })
        let kept = try XCTUnwrap(pane.displayed.first { $0.name == "report.txt" })
        pane.assignSelection([gone.url, kept.url])
        try FileManager.default.removeItem(at: gone.url)   // 与移到废纸篓完成后的 softRefresh 同一条路
        browser.softRefresh()
        try await waitFor("结果刷新") { !pane.displayed.contains { $0.name == "meeting-report.md" } }
        await pane.search.waitUntilIdle()
        XCTAssertEqual(pane.selectedItems.map(\.name), ["report.txt"], "已经不在结果里的选中被丢掉")
    }

    func testSelectedFileURLsAndOpenSelectionUseResults() async throws {
        await search("readme")
        let hit = try XCTUnwrap(pane.displayed.first)
        pane.assignSelection([hit.url])
        XCTAssertEqual(pane.selectedFileURLs, [hit.url], "整理选中等基于选中项的功能在结果里也有对象")
    }

    func testFolderOnlyActionsAreRefusedInResultsWithAReason() async throws {
        XCTAssertTrue(browser.folderActionAllowed())
        await search("report")
        XCTAssertTrue(browser.inSearchResults)
        XCTAssertFalse(browser.folderActionAllowed(), "粘贴 / 新建文件夹在结果里没有明确目标")
        XCTAssertEqual(browser.status, L("搜索结果里没有「当前文件夹」，请先退出搜索或进入一个文件夹"))
        pane.search.exit()
        XCTAssertTrue(browser.folderActionAllowed())
    }

    func testResultsHaveTheirOwnSortAndNeverTouchPerFolderMemory() async throws {
        await search("report")
        XCTAssertEqual(pane.search.sortKey, .name)
        pane.applySort(.location, asc: true)      // 表头点「位置」
        XCTAssertEqual(pane.search.sortKey, .location)
        XCTAssertEqual(pane.sortKey, .name, "文件夹自己的排序不动")
        XCTAssertNotEqual(Store.shared.sortFor(work)?.sortKey, "location", "位置排序绝不写进每文件夹排序记忆")
        let parents = pane.displayed.map { $0.url.deletingLastPathComponent().path }
        XCTAssertEqual(parents, parents.sorted { $0.localizedStandardCompare($1) == .orderedAscending }, "按位置排序")
        pane.setSort(.size)                        // 菜单点排序同样走结果自己的排序
        XCTAssertEqual(pane.search.sortKey, .size)
        XCTAssertEqual(pane.sortKey, .name)
    }

    func testTruncationAndShowMoreAppendsWithoutDuplicates() async throws {
        for i in 0..<25 { try write(String(format: "bulk/item-%02d.txt", i)) }
        pane.search.recursivePageSize = 10          // 把一页压到 10 条来验上限
        pane.filterText = "item"
        pane.search.setScope(.subfolders)
        await pane.search.waitUntilIdle()
        XCTAssertEqual(pane.displayed.count, 10)
        XCTAssertTrue(pane.search.truncated, "命中超过一页：给「显示更多」")
        pane.search.showMore()
        await pane.search.waitUntilIdle()
        XCTAssertEqual(pane.displayed.count, 20); XCTAssertTrue(pane.search.truncated)
        pane.search.showMore()
        await pane.search.waitUntilIdle()
        XCTAssertEqual(pane.displayed.count, 25); XCTAssertFalse(pane.search.truncated)
        XCTAssertEqual(Set(pane.displayed.map(\.url)).count, 25, "续搜不重不漏")
        XCTAssertEqual(pane.displayed.map(\.name), pane.displayed.map(\.name).sorted { $0.localizedStandardCompare($1) == .orderedAscending }, "续搜的结果并入后仍按排序")
    }

    func testOpenSelectionNavigatesIntoAFolderResult() async throws {
        await search("deep")
        let folder = try XCTUnwrap(pane.displayed.first { $0.name == "deep" })
        pane.assignSelection([folder.url])
        browser.openSelection()   // ⌘O / ⌘↓：单个文件夹 = 进入（结果里的选中也认）
        try await waitFor("进入 deep") { pane.current.lastPathComponent == "deep" }
        XCTAssertFalse(pane.search.showsResults)
    }

    // MARK: 内容索引范围

    func testContentScopeShowsExplanationWhenIndexIsOffAndResultsWhenOn() async throws {
        let suite = "PaneSearchTests-" + UUID().uuidString
        let index = ContentIndex(databaseURL: home.appendingPathComponent("idx/content-index.sqlite"), defaults: UserDefaults(suiteName: suite)!, roots: [work])
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        pane.search.contentIndexProvider = { index }
        await search("违约金", scope: .content)
        XCTAssertTrue(pane.search.contentIndexOff, "索引没开：窗格显示开启说明（含会索引哪些目录），不是空结果")
        XCTAssertTrue(pane.displayed.isEmpty)
        XCTAssertEqual(index.roots, [work], "说明页列出的目录就是索引会覆盖的目录")

        index.enabled = true
        let maybeDB = await index.ensureDatabase()
        let db = try XCTUnwrap(maybeDB)
        let doc = try write("contracts/杭州酒店合同.txt", "杭州盈阳酒店的违约金为合同总额的百分之十。")
        try await db.upsert(ContentIndexDocument(path: doc.path, name: doc.lastPathComponent, directory: doc.deletingLastPathComponent().path,
                                                 extensionName: "txt", modified: Date(), size: 30, source: "text", text: "杭州盈阳酒店的违约金为合同总额的百分之十。"))
        pane.search.setScope(.folder)
        pane.search.setScope(.content)
        await pane.search.waitUntilIdle()
        XCTAssertFalse(pane.search.contentIndexOff)
        XCTAssertEqual(pane.displayed.map(\.name), ["杭州酒店合同.txt"])
        let url = try XCTUnwrap(pane.displayed.first?.url)
        XCTAssertTrue(pane.search.snippet(for: url)?.contains("违约金") ?? false, "内容搜索的结果带命中片段")
        XCTAssertNil(pane.search.sortKey, "内容范围默认按相关度（引擎顺序），不是名称")
        // 索引里有、磁盘上已经没了的文件不出现
        try FileManager.default.removeItem(at: doc)
        pane.search.setScope(.folder); pane.search.setScope(.content)
        await pane.search.waitUntilIdle()
        XCTAssertTrue(pane.displayed.isEmpty)
    }

    // MARK: 不卡界面

    func testLargeTreeCapsAtOnePageAndStaysResponsive() async throws {
        for d in 0..<60 { for i in 0..<200 { try write("big/d\(d)/note-\(i).txt") } }   // 12,000 个文件
        pane.filterText = "note-"
        // 主线程心跳：主 runloop 上每 10 ms 一个定时器，量相邻两次之间最长隔了多久（= 主线程最长被占用多久）
        var last = CFAbsoluteTimeGetCurrent()
        var maxGap: TimeInterval = 0
        let beat = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { _ in
            let now = CFAbsoluteTimeGetCurrent()
            maxGap = max(maxGap, now - last - 0.01)
            last = now
        }
        pane.search.setScope(.subfolders)
        await pane.search.waitUntilIdle()
        XCTAssertEqual(pane.displayed.count, 5000, "一页 5000 条，超出的不再继续枚举")
        XCTAssertTrue(pane.search.truncated)
        pane.search.showMore(); await pane.search.waitUntilIdle()
        XCTAssertEqual(pane.displayed.count, 10_000); XCTAssertTrue(pane.search.truncated)
        pane.search.showMore(); await pane.search.waitUntilIdle()
        XCTAssertEqual(pane.displayed.count, 12_000, "「显示更多」两次，全部命中"); XCTAssertFalse(pane.search.truncated)
        let stallDuringSearch = maxGap
        beat.invalidate()
        XCTAssertEqual(Set(pane.displayed.map(\.url)).count, 12_000, "续搜不重不漏")
        XCTAssertLessThan(stallDuringSearch, 0.5, "搜索期间主线程最长一次被占用 \(stallDuringSearch) 秒：枚举和匹配在后台，主线程只收批、换数组")
    }
}

// MARK: - 表格上的表现

@MainActor
final class SearchTableTests: XCTestCase {
    private var telemetryWasEnabled = true
    private var home: URL!
    private var work: URL!
    private var browser: BrowserState!
    private var pane: PaneState!
    private var window: NSWindow!
    private var table: FileNSTableView!
    private var prefsSuite = ""

    override func setUp() async throws {
        telemetryWasEnabled = Telemetry.isEnabled
        Telemetry.isEnabled = false
        prefsSuite = "SearchTableTests-prefs-" + UUID().uuidString
        FileColumnPrefs.defaults = UserDefaults(suiteName: prefsSuite)!
        home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("SearchTableTests-" + UUID().uuidString)
        work = home.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        setenv("FILEWISE_HOME", home.appendingPathComponent("support").path, 1)
        for rel in ["a-report.txt", "z/b-report.txt", "z/deep/c-report.txt", "other.txt"] {
            let u = work.appendingPathComponent(rel)
            try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: u)
        }
        browser = BrowserState()
        pane = PaneState(work, owner: browser)
        browser.panes = [pane]
        pane.go(work, record: false)
        try await waitFor("列表落地") { pane.phase == .loaded }
        let host = NSHostingView(rootView: FileListView(pane: pane).environment(browser))
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 320), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        host.frame = NSRect(x: 0, y: 0, width: 900, height: 320)
        window.layoutIfNeeded()
        await spin()
        table = try XCTUnwrap(find(in: host))
    }
    override func tearDown() async throws {
        window?.contentView = nil
        window = nil
        FileColumnPrefs.defaults.removePersistentDomain(forName: prefsSuite)
        FileColumnPrefs.defaults = .standard
        Telemetry.isEnabled = telemetryWasEnabled
        for t in browser?.allTabs ?? [] { t.shutDown() }   // 先停监听、作废列举，再删临时目录（复审 4 #1）
        pane?.shutDown(); pane = nil; browser = nil
        try? FileManager.default.removeItem(at: home)
        unsetenv("FILEWISE_HOME")
    }

    private func find(in view: NSView) -> FileNSTableView? {
        if let t = view as? FileNSTableView { return t }
        for s in view.subviews { if let t = find(in: s) { return t } }
        return nil
    }
    private func spin(_ seconds: TimeInterval = 0.3) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }
    private func waitFor(_ what: String, timeout: TimeInterval = 5, _ cond: () -> Bool) async throws {
        let t0 = Date()
        while !cond() {
            if Date().timeIntervalSince(t0) > timeout { XCTFail("等待超时：\(what)"); return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }
    private func column(_ c: FileColumn) -> NSTableColumn? { table.tableColumn(withIdentifier: .init(c.rawValue)) }
    private func text(_ c: FileColumn, row: Int) -> String? {
        (table.view(atColumn: table.column(withIdentifier: .init(c.rawValue)), row: row, makeIfNecessary: true) as? NSTableCellView)?.textField?.stringValue
    }
    private func rightClick(row: Int) -> NSEvent {
        let y = row >= 0 ? table.rect(ofRow: row).midY : table.rect(ofRow: max(0, table.numberOfRows - 1)).maxY + 100
        let pt = table.convert(NSPoint(x: 20, y: y), to: nil)
        return NSEvent.mouseEvent(with: .rightMouseDown, location: pt, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                  context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    }
    private func escape() -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                         characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)!
    }

    func testResultsReachTheTableWithLocationColumnThenFolderComesBack() async throws {
        XCTAssertTrue(column(.location)?.isHidden ?? false, "文件夹列表里没有位置列")
        XCTAssertEqual(table.numberOfRows, 3, "文件夹列表：z、a-report.txt、other.txt")
        pane.filterText = "report"
        pane.search.setScope(.subfolders)
        await pane.search.waitUntilIdle()
        await spin()
        XCTAssertEqual(table.numberOfRows, 3, "三个 report 文件经 SwiftUI 推到表格")
        XCTAssertFalse(column(.location)?.isHidden ?? true, "结果模式出现位置列")
        XCTAssertTrue(column(.snippet)?.isHidden ?? false, "匹配内容列只在文件内容范围出现")
        let ids = table.tableColumns.map(\.identifier.rawValue)
        XCTAssertEqual(ids.firstIndex(of: FileColumn.location.rawValue), (ids.firstIndex(of: FileColumn.name.rawValue) ?? -9) + 1,
                       "位置列紧跟在名称列后面，不掉到最右边的可视区外")
        let names = (0..<3).compactMap { text(.name, row: $0) }
        XCTAssertEqual(names, ["a-report.txt", "b-report.txt", "c-report.txt"])
        let deepRow = try XCTUnwrap(names.firstIndex(of: "c-report.txt"))
        XCTAssertEqual(text(.location, row: deepRow), (work.appendingPathComponent("z/deep").path as NSString).abbreviatingWithTildeInPath)
        pane.search.exit()
        await spin()
        XCTAssertEqual(table.numberOfRows, 3, "退出搜索：文件夹列表回来（a-report.txt、z、other.txt）")
        XCTAssertEqual((0..<3).compactMap { text(.name, row: $0) }, ["z", "a-report.txt", "other.txt"])
        XCTAssertTrue(column(.location)?.isHidden ?? false, "位置列随之隐藏")
    }

    func testHeaderSortOnLocationUsesSearchSortOnly() async throws {
        pane.filterText = "report"
        pane.search.setScope(.subfolders)
        await pane.search.waitUntilIdle()
        await spin()
        table.sortDescriptors = [NSSortDescriptor(key: FileColumn.location.rawValue, ascending: false)]   // 点「位置」表头（降序）
        await spin()
        XCTAssertEqual(pane.search.sortKey, .location)
        XCTAssertFalse(pane.search.sortAsc)
        XCTAssertEqual(pane.sortKey, .name, "文件夹自己的排序不被结果排序改写")
        let folders = (0..<table.numberOfRows).compactMap { text(.location, row: $0) }
        XCTAssertEqual(folders, folders.sorted { $0.localizedStandardCompare($1) == .orderedDescending })
    }

    func testEscapeInTableLeavesSearchAndRestoresFolder() async throws {
        pane.filterText = "report"
        pane.search.setScope(.subfolders)
        await pane.search.waitUntilIdle()
        await spin()
        window.makeFirstResponder(table)
        table.keyDown(with: escape())
        XCTAssertEqual(pane.search.scope, .folder, "表格里按 Esc = 退出搜索")
        XCTAssertEqual(pane.filterText, "")
        await spin()
        XCTAssertEqual(table.numberOfRows, 3)
        // 没在搜索时 Esc 不吞（交还系统）
        table.keyDown(with: escape())
        XCTAssertEqual(pane.search.scope, .folder)
    }

    func testResultContextMenuHasRevealInFolderAndNoPaste() async throws {
        pane.filterText = "report"
        pane.search.setScope(.subfolders)
        await pane.search.waitUntilIdle()
        await spin()
        let row = try XCTUnwrap((0..<table.numberOfRows).first { text(.name, row: $0) == "c-report.txt" })
        let menu = try XCTUnwrap(table.menu(for: rightClick(row: row)))
        XCTAssertEqual(menu.items.first?.title, L("显示所在位置"))
        XCTAssertFalse(menu.items.contains { $0.title == L("粘贴") }, "结果不是文件夹，没有粘贴")
        for expected in [L("打开"), L("快速查看"), L("重命名"), L("拷贝"), L("压缩"), L("拷贝路径"), L("移到废纸篓")] {
            XCTAssertTrue(menu.items.contains { $0.title == expected }, "「\(expected)」在结果里照常可用")
        }
        let reveal = try XCTUnwrap(menu.items.first { $0.title == L("显示所在位置") })
        let action = try XCTUnwrap(reveal.action)
        _ = reveal.target?.perform(action, with: reveal)
        try await waitFor("进入所在文件夹") { pane.current.lastPathComponent == "deep" && pane.phase == .loaded }
        XCTAssertEqual(pane.selectedItems.map(\.name), ["c-report.txt"])
    }

    func testBlankMenuInResultsOnlyHasResultRelatedItems() async throws {
        pane.filterText = "report"
        pane.search.setScope(.subfolders)
        await pane.search.waitUntilIdle()
        await spin()
        let menu = try XCTUnwrap(table.menu(for: rightClick(row: -1)))
        let titles = menu.items.filter { !$0.isSeparatorItem }.map(\.title)
        XCTAssertEqual(titles, [L("退出搜索"), L("显示隐藏文件"), L("刷新")], "空白处没有新建文件夹 / 粘贴等需要「当前文件夹」的项")
    }

    func testDropOntoResultsBackgroundIsRefusedButFolderRowsStillAccept() {
        XCTAssertFalse(SearchRules.dropAllowed(inResults: true, onFolderRow: false))
        XCTAssertTrue(SearchRules.dropAllowed(inResults: true, onFolderRow: true))
        XCTAssertTrue(SearchRules.dropAllowed(inResults: false, onFolderRow: false), "文件夹列表照旧：落到当前文件夹")
    }
}

// MARK: - Spotlight 冒烟

@MainActor
final class SpotlightSmokeTests: XCTestCase {
    /// 真的发一次 NSMetadataQuery（找 Finder.app）。聚焦搜索没开 / 超时就跳过，不让环境差异把测试染红。
    func testSessionStreamsResultsForAKnownApp() async throws {
        let session = SpotlightSession()
        var urls: [URL] = []
        var finished = false
        session.start(queryString: "kMDItemFSName == \"Finder.app\"cd", limit: 20) { new, done in urls += new; if done { finished = true } }
        let t0 = Date()
        while !finished, Date().timeIntervalSince(t0) < 15 { try await Task.sleep(nanoseconds: 100_000_000) }
        session.stop()
        try XCTSkipIf(!finished || urls.isEmpty, "这台机器上聚焦搜索没有给出结果（未开启索引或超时）")
        XCTAssertTrue(urls.contains { $0.lastPathComponent == "Finder.app" })
        XCTAssertTrue(session.stopped, "收尾后自己停掉，不常驻")
    }
}
