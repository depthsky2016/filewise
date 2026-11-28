import XCTest
@testable import Guiwei
import FilewiseCore

// 独立复审后补的窗格行为测试：暂时性读取错误不回退、回退时历史可回、程序写入选中不冲掉别的窗格、
// 3000 项以上后台重排不丢、包不进批量命名、条数的英文单复数。
@MainActor
final class PaneResilienceTests: XCTestCase {
    private var telemetryWasEnabled = true
    private var root: URL!
    private var work: URL!

    override func setUpWithError() throws {
        telemetryWasEnabled = Telemetry.isEnabled
        Telemetry.isEnabled = false
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("PaneResilience-" + UUID().uuidString, isDirectory: true)
        work = root.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        setenv("FILEWISE_HOME", root.appendingPathComponent("support").path, 1)
    }
    override func tearDownWithError() throws {
        Telemetry.isEnabled = telemetryWasEnabled
        try? FileManager.default.removeItem(at: root)
        unsetenv("FILEWISE_HOME")
    }

    private func mkdir(_ rel: String) throws -> URL {
        let u = work.appendingPathComponent(rel, isDirectory: true)
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
    private func wait(_ what: String, timeout: TimeInterval = 5, _ cond: () -> Bool) async throws {
        let t0 = Date()
        while !cond() {
            if Date().timeIntervalSince(t0) > timeout { XCTFail("等待超时：\(what)"); return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }
    private func fi(_ name: String, size: Int64 = 0, dir: Bool = false, package: Bool = false) -> FileItem {
        FileItem(url: URL(fileURLWithPath: "/tmp/fw-resilience/\(name)"), name: name, isDir: dir, size: size,
                 modified: Date(timeIntervalSince1970: 0), created: Date(timeIntervalSince1970: 0), isPackage: package)
    }
    private func listing(_ err: DirectoryListError) -> @Sendable (URL, Bool, () -> Bool) -> DirectoryListing {
        { _, _, _ in DirectoryListing(items: [], error: err) }
    }

    // MARK: 暂时性读取错误（复审 #6）

    /// 网络卷抖一下：第一次进入就撞上超时，留在这个文件夹里显示「暂时无法读取」，不被踢到上层，历史也不乱
    func testTransientErrorOnEntryStaysPutAndOffersRetry() async throws {
        let sub = try mkdir("share")
        let browser = BrowserState()
        let pane = PaneState(work, owner: browser)
        browser.panes = [pane]
        pane.lister = listing(.temporarilyUnavailable)
        pane.navigate(to: sub)
        try await wait("读取失败") { if case .failed = pane.phase { return true } else { return false } }
        XCTAssertEqual(pane.phase, .failed(.temporarilyUnavailable))
        XCTAssertEqual(pane.current.selectionKey, sub.selectionKey, "暂时性错误不回退，留在原地")
        XCTAssertEqual(pane.back.map(\.selectionKey), [work.selectionKey], "历史里仍是进来之前的位置")
        XCTAssertFalse(browser.status.contains("已不存在"), "不能谎称「已不存在」：\(browser.status)")

        // 网络恢复，点「重试」（= refresh）就好了
        pane.lister = { folder, hidden, cancelled in FileLister.listing(folder, showHidden: hidden, isCancelled: cancelled) }
        try Data("x".utf8).write(to: sub.appendingPathComponent("doc.txt"))
        pane.refresh()
        try await wait("重试成功") { pane.phase == .loaded }
        XCTAssertEqual(pane.items.map(\.name), ["doc.txt"])
        XCTAssertEqual(pane.current.selectionKey, sub.selectionKey)
    }

    /// 已经列出来的文件夹，刷新时撞上暂时性错误：保留上次的内容，不清空用户眼前的列表
    func testTransientErrorOnRefreshKeepsLoadedList() async throws {
        try Data("a".utf8).write(to: work.appendingPathComponent("a.txt"))
        try Data("b".utf8).write(to: work.appendingPathComponent("b.txt"))
        let browser = BrowserState()
        let pane = PaneState(work, owner: browser)
        browser.panes = [pane]
        pane.refresh()
        try await wait("列完") { pane.phase == .loaded && pane.items.count == 2 }
        pane.selection = [pane.items[0].url]

        pane.lister = listing(.temporarilyUnavailable)
        browser.softRefresh()                              // 任何文件操作之后都会刷新所有窗格
        try await wait("状态栏提示") { !browser.status.isEmpty }
        XCTAssertEqual(pane.phase, .loaded, "列表还在")
        XCTAssertEqual(pane.items.map(\.name), ["a.txt", "b.txt"])
        XCTAssertEqual(pane.selection.count, 1, "选中也还在")
        XCTAssertEqual(pane.current.selectionKey, work.selectionKey)
    }

    /// 确定没了才回退；回退时死目录进前进栈（卷重新挂上后 ⌘] 回得去），后退栈里不留死目录
    func testFallbackKeepsHistoryReachable() async throws {
        let b = try mkdir("b")
        let browser = BrowserState()
        let pane = PaneState(work, owner: browser)
        browser.panes = [pane]
        pane.navigate(to: b)
        try await wait("b 列完") { pane.phase == .loaded && pane.current.selectionKey == b.selectionKey }

        try FileManager.default.removeItem(at: b)
        pane.refresh()
        try await wait("回退到 work") { pane.current.selectionKey == work.selectionKey && pane.phase == .loaded }
        XCTAssertEqual(pane.forward.last?.selectionKey, b.selectionKey, "原来的位置放进前进栈，用户能退回去")
        XCTAssertEqual(pane.back.last?.selectionKey, work.selectionKey)
        XCTAssertFalse(pane.back.contains { $0.selectionKey == b.selectionKey }, "后退栈里不留死目录，否则 ⌘[ 会回到它再被弹走")

        _ = try mkdir("b")   // 卷重新挂上 / 文件夹回来了
        pane.goForward()
        try await wait("回到 b") { pane.current.selectionKey == b.selectionKey && pane.phase == .loaded }
        XCTAssertEqual(pane.phase, .loaded)
    }

    func testEjectedVolumeSaysDiskUnavailable() async throws {
        let sub = try mkdir("vol")
        let browser = BrowserState()
        let pane = PaneState(work, owner: browser)
        browser.panes = [pane]
        let dead = sub.selectionKey
        pane.lister = { folder, hidden, cancelled in   // 只有这个卷读不出来，上层照常
            folder.selectionKey == dead ? DirectoryListing(items: [], error: .volumeUnavailable)
                                        : FileLister.listing(folder, showHidden: hidden, isCancelled: cancelled)
        }
        pane.navigate(to: sub)
        try await wait("回退") { pane.current.selectionKey == work.selectionKey && pane.phase == .loaded }
        XCTAssertTrue(browser.status.contains("磁盘"), "卸载的卷用「磁盘已不可用」，不是「已不存在」：\(browser.status)")
    }

    // MARK: 程序写入选中（复审 MINOR 9）

    /// 后台任务结束时写的是「当前激活窗格」，用户早已切到另一个窗格：那些 URL 不属于它，不能冲掉它自己的选中
    func testForeignSelectionWriteDoesNotClobberActivePane() throws {
        let dirA = try mkdir("A"), dirB = try mkdir("B")
        let browser = BrowserState()
        let a = PaneState(dirA, owner: browser), b = PaneState(dirB, owner: browser)
        browser.panes = [a, b]
        browser.activeIndex = 1
        let mine = dirB.appendingPathComponent("mine.txt")
        b.selection = [mine]
        let finishedInA = dirA.appendingPathComponent("copied.txt")   // 在 A 窗格里发起的拷贝，结束时写选中
        browser.selection = [finishedInA]
        XCTAssertEqual(b.selection, [mine], "用户在 B 窗格的选中不能被 A 窗格任务的结果冲掉")
        XCTAssertTrue(a.selection.isEmpty)

        let inB = dirB.appendingPathComponent("pasted.txt")
        browser.selection = [inB]
        XCTAssertEqual(b.selection, [inB], "属于 B 的结果照常选中")
        browser.selection = [inB, finishedInA]
        XCTAssertEqual(b.selection, [inB], "混着写时只收属于本窗格的")
        browser.selection = []
        XCTAssertTrue(b.selection.isEmpty, "清空选中照常")
    }

    // MARK: 3000 项以上的后台重排（复审 MINOR 10）

    func testBackgroundResortSurvivesItemsChangingMeanwhile() async throws {
        let browser = BrowserState()
        let pane = PaneState(work, owner: browser)
        browser.panes = [pane]
        pane.phase = .loaded
        // 3200 项，大小与名字顺序相反：按名称是 n0000… 在前，按大小升序则 n3199 在前
        pane.items = (0..<3200).map { fi(String(format: "n%04d", $0), size: Int64(3200 - $0)) }
        pane.sortKey = .size; pane.sortAsc = true
        pane.sortItems()                       // > 3000：后台排
        pane.items[0].suggestion = "AI 建议"    // 排序期间列表版本变了（AI 建议写回）
        try await wait("按大小排好") { pane.items.first?.size == 1 && pane.items.last?.size == 3200 }
        XCTAssertEqual(pane.items.first?.name, "n3199")
        XCTAssertTrue(pane.items.contains { $0.suggestion == "AI 建议" }, "期间写回的 AI 建议不能丢")
    }

    // MARK: 包不进批量命名（复审 MINOR 16）

    func testBatchRuleAndNamingSkipPackagesByIsPackage() {
        let browser = BrowserState()
        let pane = PaneState(work, owner: browser)
        browser.panes = [pane]
        pane.items = [fi("draft.rtfd", package: true), fi("draft.txt")]
        browser.applyBatchRule(find: "draft", replace: "final", prefix: "", addSeq: false)
        XCTAssertNil(pane.items[0].suggestion, "包（.rtfd 不在扩展名清单里）不参与批量规则改名")
        XCTAssertEqual(pane.items[1].suggestion, "final.txt")
    }

    func testNamingFilterTrustsSystemPackageFlag() throws {
        let pkg = work.appendingPathComponent("note.rtfd", isDirectory: true)
        try FileManager.default.createDirectory(at: pkg, withIntermediateDirectories: true)
        XCTAssertFalse(FileFilter.packageExt.contains("rtfd"), "前提：扩展名清单里没有 rtfd")
        let isPkg = (try? pkg.resourceValues(forKeys: [.isPackageKey]))?.isPackage == true
        try XCTSkipUnless(isPkg, "本机系统不把 .rtfd 当包")
        XCTAssertTrue(FileFilter.shouldSkipForNaming(pkg), "isPackageKey 为准，不靠扩展名清单")
        XCTAssertTrue(FileLister.listing(work, showHidden: false).items.first { $0.name == "note.rtfd" }?.isPackage ?? false)
    }

    // MARK: 条数文案（复审 MINOR 17：英文 “1 item”）

    func testCountTextUsesSingularKeyForOneItem() {
        let browser = BrowserState()
        let pane = PaneState(work, owner: browser)
        browser.panes = [pane]
        pane.items = [fi("only.txt")]
        XCTAssertEqual(pane.countText, L("共 1 项"), "1 项走单数键（英文 “1 item”）")
        pane.items = [fi("a"), fi("b")]
        XCTAssertEqual(pane.countText, L("共 %lld 项", 2))
        pane.filterText = "a"
        XCTAssertEqual(pane.countText, L("显示 %lld 项，共 %lld 项", 1, 2))
        pane.items = [fi("a")]
        pane.filterText = "zzz"
        XCTAssertEqual(pane.countText, L("显示 %lld 项，共 1 项", 0), "总数为 1 时的筛选文案也走单数键")
    }
}
