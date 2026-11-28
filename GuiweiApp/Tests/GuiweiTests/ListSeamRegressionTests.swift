import XCTest
import AppKit
import SwiftUI
@testable import Guiwei
import FilewiseCore

// 独立复审（B 列表 / C 导航 / 三线接缝）发现的缺陷，在真实文件系统 + 真实 NSHostingView 下的回归测试。
// 复审探针原先放在 scratchpad，现正式入库；修复前这些用例都是红的（见 docs/qa/2026-10-05-fm-b-list-自查.md「复审修复」）。
//
// 共同点：文件夹 URL 有没有结尾斜杠取决于是谁拼出来的——contentsOfDirectory 给的带 `/`，文件操作引擎在文件夹还不存在时
// 拼出来的不带——而 URL 的 == 区分这个差别。合成的 FileItem 测不出来，所以这里全部走真实目录和真实引擎。
@MainActor
final class ListSeamRegressionTests: XCTestCase {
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
        prefsSuite = "ListSeamRegressionTests-prefs-" + UUID().uuidString
        FileColumnPrefs.defaults = UserDefaults(suiteName: prefsSuite)!
        home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("ListSeam-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: home.appendingPathComponent("a.txt"))
        try FileManager.default.createDirectory(at: home.appendingPathComponent("old"), withIntermediateDirectories: true)
        setenv("FILEWISE_HOME", home.appendingPathComponent("support").path, 1)
        browser = BrowserState()
        pane = PaneState(home, owner: browser)
        browser.panes = [pane]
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

    // MARK: 工具

    /// 把若干视图竖着摆进同一个窗口（不显示、不启动 App）
    private func host(_ views: [NSView]) {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        var y: CGFloat = 0
        for v in views { v.frame = NSRect(x: 0, y: y, width: 900, height: 280); container.addSubview(v); y += 290 }
        window.contentView = container
        window.layoutIfNeeded()
    }
    private func find(in view: NSView) -> FileNSTableView? {
        if let t = view as? FileNSTableView { return t }
        for s in view.subviews { if let t = find(in: s) { return t } }
        return nil
    }
    private func spin(_ s: TimeInterval = 0.25) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
    private func wait(_ timeout: TimeInterval = 5, _ cond: () -> Bool) async -> Bool {
        let t0 = Date()
        while !cond() { if Date().timeIntervalSince(t0) > timeout { return false }; await spin(0.05) }
        return true
    }
    private func loadSingle() async throws {
        let h = NSHostingView(rootView: FileListView(pane: pane).environment(browser))
        host([h])
        pane.refresh()
        _ = await wait { self.pane.phase == .loaded && self.pane.items.count == 2 }
        await spin()
        table = try XCTUnwrap(find(in: h))
        window.makeFirstResponder(table)
    }
    private func cmdKey(_ ch: String) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber,
                         context: nil, characters: ch, charactersIgnoringModifiers: ch, isARepeat: false, keyCode: 0)!
    }

    // MARK: BLOCKER：文件夹 URL 结尾斜杠

    /// 新建文件夹：引擎返回的 URL 不带斜杠，列表里的带——表格要认得它是同一个文件夹，选中并进入行内改名
    func testNewFolderSelectsAndEntersInlineRename() async throws {
        try await loadSingle()
        browser.newFolder()
        let appeared = await wait { self.pane.items.contains { $0.name == "未命名文件夹" } }
        XCTAssertTrue(appeared, "新文件夹出现在列表里")
        await spin(0.6)
        XCTAssertTrue(table.window?.firstResponder is NSTextView, "新建后应进入行内改名")
        XCTAssertEqual(pane.selection.count, 1, "新建后应选中新文件夹")
        XCTAssertEqual(pane.selection.first?.lastPathComponent, "未命名文件夹")
        XCTAssertEqual(table.selectedRowIndexes.count, 1)
        // 3 秒的放弃计时不能把正在进行的编辑清掉
        await spin(3.2)
        XCTAssertTrue(table.window?.firstResponder is NSTextView, "改名框不能被超时清掉")
        window.makeFirstResponder(table)
        await spin()
        XCTAssertNil(browser.editingRename)
    }

    func testRenameFolderKeepsSelection() async throws {
        try await loadSingle()
        let old = try XCTUnwrap(pane.items.first { $0.name == "old" })
        pane.selection = [old.url]
        await spin()
        browser.rename(old.url, to: "new")
        _ = await wait { self.pane.items.contains { $0.name == "new" } }
        await spin(0.5)
        XCTAssertEqual(pane.selection.count, 1, "文件夹改名后应仍选中它")
        XCTAssertEqual(pane.selection.first?.lastPathComponent, "new")
        XCTAssertGreaterThanOrEqual(table.selectedRow, 0, "表格里也要选中")
    }

    func testDuplicateFolderSelectsResult() async throws {
        try await loadSingle()
        let old = try XCTUnwrap(pane.items.first { $0.name == "old" })
        pane.selection = [old.url]
        await spin()
        browser.duplicateSel()
        _ = await wait { self.pane.items.count == 3 }
        await spin(0.5)
        XCTAssertEqual(pane.selection.count, 1, "重复后应选中副本")
        XCTAssertGreaterThanOrEqual(table.selectedRow, 0)
    }

    func testNewFolderWithSelectionSelectsAndRenamesTheNewFolder() async throws {
        try await loadSingle()
        let a = try XCTUnwrap(pane.items.first { $0.name == "a.txt" })
        pane.selection = [a.url]
        await spin()
        browser.newFolderWithSelection()
        let appeared = await wait { self.pane.items.contains { $0.name == "新建文件夹" } }
        XCTAssertTrue(appeared)
        await spin(0.6)
        XCTAssertEqual(pane.selection.first?.lastPathComponent, "新建文件夹", "以所选项新建文件夹后选中它")
        XCTAssertTrue(table.window?.firstResponder is NSTextView, "并进入改名")
        window.makeFirstResponder(table)
        await spin()
    }

    /// 单元：带 / 不带结尾斜杠的两个 URL 对齐到列表里的那一个，列表里没有的丢掉
    func testAlignSelectionIgnoresTrailingSlash() {
        let dir = home.appendingPathComponent("old", isDirectory: true)   // 带斜杠
        XCTAssertTrue(dir.absoluteString.hasSuffix("/"))
        let bare = URL(fileURLWithPath: dir.path, isDirectory: false)      // 不带
        XCTAssertNotEqual(dir, bare, "前提：URL == 区分结尾斜杠")
        let list = [FileItem(url: dir, name: "old", isDir: true, size: 0, modified: .distantPast, created: .distantPast),
                    FileItem(url: home.appendingPathComponent("a.txt"), name: "a.txt", isDir: false, size: 1, modified: .distantPast, created: .distantPast)]
        let ghost = home.appendingPathComponent("ghost")
        let aligned = PaneState.align([bare, ghost], to: list)
        XCTAssertEqual(aligned, [dir], "对齐到列表里的实例，不存在的丢掉")
        XCTAssertEqual(dir.selectionKey, bare.selectionKey)
    }

    /// 比较键同时抹平结尾斜杠和 /private 前缀（窗格 current 是 /var/…，目录列出来的子项是 /private/var/…）
    func testSelectionKeyFoldsTrailingSlashAndPrivateAlias() {
        func key(_ s: String, dir: Bool = false) -> String { URL(fileURLWithPath: s, isDirectory: dir).selectionKey }
        XCTAssertEqual(key("/Users/x/a", dir: true), key("/Users/x/a"))
        XCTAssertEqual(key("/private/var/folders/ab/T/x", dir: true), key("/var/folders/ab/T/x"))
        XCTAssertEqual(key("/private/tmp/x"), "/tmp/x")
        XCTAssertEqual(key("/private/etc/hosts"), "/etc/hosts")
        XCTAssertEqual(key("/private/var"), "/var")
        XCTAssertEqual(key("/private/varnish/x"), "/private/varnish/x", "只折叠整段匹配的 var / tmp / etc")
        XCTAssertEqual(key("/private/other/x"), "/private/other/x")
        XCTAssertEqual(key("/"), "/")
    }

    // MARK: MAJOR：⌘A / ⌘C / ⌘R 只属于有焦点的表格

    func testCmdAInOtherTextFieldIsNotHijackedByTable() async throws {
        let h = NSHostingView(rootView: FileListView(pane: pane).environment(browser))
        let tf = NSTextField(string: "hello filter")
        host([h, tf])
        pane.refresh()
        _ = await wait { self.pane.phase == .loaded && self.pane.items.count == 2 }
        await spin()
        table = try XCTUnwrap(find(in: h))
        window.makeFirstResponder(tf)
        await spin(0.1)
        XCTAssertTrue(window.firstResponder is NSTextView, "文本框在编辑")
        for ch in ["a", "c", "r"] {
            XCTAssertFalse(window.performKeyEquivalent(with: cmdKey(ch)), "文本框聚焦时 ⌘\(ch) 不该被表格吃掉（应落到菜单 → 文本框）")
        }
        await spin()
        XCTAssertEqual(pane.selection.count, 0, "文本框聚焦时 ⌘A 不该全选文件")
    }

    func testCmdAFocusedTableStillSelectsAll() async throws {
        try await loadSingle()
        XCTAssertTrue(window.firstResponder === table)
        XCTAssertTrue(window.performKeyEquivalent(with: cmdKey("a")), "焦点在表格上时 ⌘A 仍由表格处理")
        await spin()
        XCTAssertEqual(pane.selection.count, 2)
    }

    func testCmdADualPaneOnlyFocusedTableHandles() async throws {
        let other = home.appendingPathComponent("old")
        try Data("y".utf8).write(to: other.appendingPathComponent("b.txt"))
        let right = PaneState(other, owner: browser)
        browser.panes = [pane, right]
        let h1 = NSHostingView(rootView: FileListView(pane: pane).environment(browser))
        let h2 = NSHostingView(rootView: FileListView(pane: right).environment(browser))
        host([h1, h2])
        pane.refresh(); right.refresh()
        _ = await wait { self.pane.phase == .loaded && right.phase == .loaded && self.pane.items.count == 2 && right.items.count == 1 }
        await spin()
        let t2 = try XCTUnwrap(find(in: h2))
        browser.activeIndex = 1
        window.makeFirstResponder(t2)
        await spin(0.1)
        _ = window.performKeyEquivalent(with: cmdKey("a"))
        await spin()
        XCTAssertEqual(right.selection.count, 1, "右栏聚焦时 ⌘A 应全选右栏")
        XCTAssertEqual(pane.selection.count, 0, "左栏不该被全选")
        XCTAssertEqual(browser.activeIndex, 1, "激活窗格不应被翻到左栏")
    }

    /// 右栏聚焦：⌘R 刷新的是右栏（左栏的列表不动）
    func testCmdRDualPaneRefreshesFocusedPaneOnly() async throws {
        let other = home.appendingPathComponent("old")
        let right = PaneState(other, owner: browser)
        browser.panes = [pane, right]
        let h1 = NSHostingView(rootView: FileListView(pane: pane).environment(browser))
        let h2 = NSHostingView(rootView: FileListView(pane: right).environment(browser))
        host([h1, h2])
        pane.refresh(); right.refresh()
        _ = await wait { self.pane.phase == .loaded && right.phase == .loaded }
        await spin()
        let t2 = try XCTUnwrap(find(in: h2))
        browser.activeIndex = 1
        window.makeFirstResponder(t2)
        await spin(0.1)
        try Data("z".utf8).write(to: other.appendingPathComponent("new-in-right.txt"))
        try Data("z".utf8).write(to: home.appendingPathComponent("new-in-left.txt"))
        XCTAssertTrue(window.performKeyEquivalent(with: cmdKey("r")))
        let rightUpdated = await wait { right.items.contains { $0.name == "new-in-right.txt" } }
        XCTAssertTrue(rightUpdated, "右栏被刷新")
        await spin(0.3)
        XCTAssertFalse(pane.items.contains { $0.name == "new-in-left.txt" }, "左栏没被刷新")
    }

    // MARK: MAJOR：右栏「进入并 AI 整理」

    func testEnterAndOrganizeSeesTheNewFolderListing() async throws {
        let sub = home.appendingPathComponent("old")
        for i in 0..<5 { try Data("z".utf8).write(to: sub.appendingPathComponent("f\(i).pdf")) }
        pane.refresh()
        _ = await wait { self.pane.phase == .loaded }
        var seen: Int?
        browser.enterAndOrganize(sub) { state in seen = state.items.filter { !$0.isDir }.count }
        let ran = await wait { seen != nil }
        XCTAssertTrue(ran, "列表落地后才整理")
        XCTAssertEqual(seen, 5, "整理时应看到新文件夹里的 5 个文件（旧实现立刻整理，读到 0 个）")
        XCTAssertEqual(browser.current.lastPathComponent, "old")
    }

    func testEnterAndOrganizeIsDroppedWhenFolderCannotBeListed() async throws {
        pane.refresh()
        _ = await wait { self.pane.phase == .loaded }
        var ran = false
        browser.enterAndOrganize(home.appendingPathComponent("no-such-folder")) { _ in ran = true }
        _ = await wait { self.pane.current.lastPathComponent != "no-such-folder" }   // 不存在 → 回退到上层
        await spin(0.3)
        XCTAssertFalse(ran, "目录读不出来 / 回退到别处时，不能在错误的文件夹上整理")
    }

    // MARK: MINOR：右键「显示隐藏文件」走持久化开关

    func testContextMenuToggleHiddenPersists() async throws {
        let before = UserDefaults.standard.object(forKey: kShowHiddenKey)
        defer { if let before { UserDefaults.standard.set(before, forKey: kShowHiddenKey) } else { UserDefaults.standard.removeObject(forKey: kShowHiddenKey) } }
        UserDefaults.standard.set(false, forKey: kShowHiddenKey)
        browser.showHidden = false
        FileMenuActions.perform(.toggleHidden, FileMenuContext(state: browser, pane: pane, items: []))
        XCTAssertTrue(browser.showHidden)
        XCTAssertEqual(UserDefaults.standard.bool(forKey: kShowHiddenKey), true, "右键切换应与菜单一样持久化")
    }

    // MARK: MINOR：右键菜单收藏状态

    func testFolderMenuOffersRemoveWhenAlreadyFavorite() {
        let folder = FileItem(url: home.appendingPathComponent("old", isDirectory: true), name: "old", isDir: true, size: 0,
                              modified: .distantPast, created: .distantPast)
        let plain = FileMenuModel.entries(for: [folder])
        XCTAssertTrue(plain.contains(.action(.addToFavorites)))
        let fav = FileMenuModel.entries(for: [folder], isFavorite: { _ in true })
        XCTAssertTrue(fav.contains(.action(.removeFromFavorites)))
        XCTAssertFalse(fav.contains(.action(.addToFavorites)), "已收藏的文件夹不再显示点了没反应的「添加到收藏」")
    }

    // MARK: MINOR：地址栏不改路径直接回车

    func testGoToCurrentFolderKeepsSelection() async throws {
        try await loadSingle()
        let a = try XCTUnwrap(pane.items.first { $0.name == "a.txt" })
        pane.selection = [a.url]
        await spin()
        XCTAssertTrue(browser.goTo(.folder(URL(fileURLWithPath: home.path, isDirectory: true)), in: pane))   // ⌘L 后没改路径，Return
        await spin(0.5)
        XCTAssertEqual(pane.selection, [a.url], "前往当前文件夹等于刷新，选中不能丢")
        XCTAssertTrue(pane.back.isEmpty, "也不该多记一条历史")
    }
}
