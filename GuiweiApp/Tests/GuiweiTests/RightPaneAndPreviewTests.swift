import XCTest
import AppKit
import Quartz
import SwiftUI
@testable import Guiwei
import FilewiseCore

// E 线：右栏（模式 / 显隐 / 宽度 / 窗口最小尺寸）、预览策略、Quick Look 控制者链、状态栏合计与可用空间、列表「大小」列。
@MainActor
final class RightPaneAndPreviewTests: XCTestCase {
    private var telemetryWasEnabled = true
    private var suite = ""
    private var home: URL!

    override func setUpWithError() throws {
        telemetryWasEnabled = Telemetry.isEnabled
        Telemetry.isEnabled = false
        suite = "RightPaneTests-" + UUID().uuidString
        ViewPrefs.defaults = UserDefaults(suiteName: suite)!
        home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("RightPaneTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        setenv("FILEWISE_HOME", home.appendingPathComponent("support").path, 1)
        FolderSizeCache.shared.removeAll()
    }
    override func tearDownWithError() throws {
        FolderSizeCache.shared.removeAll()
        ViewPrefs.defaults.removePersistentDomain(forName: suite)
        ViewPrefs.defaults = .standard
        Telemetry.isEnabled = telemetryWasEnabled
        try? FileManager.default.removeItem(at: home)
        unsetenv("FILEWISE_HOME")
    }

    // MARK: 右栏状态

    func testDefaultsAreActionsVisibleAndIconSize84() {
        let b = BrowserState()
        XCTAssertEqual(b.rightPaneMode, .actions)
        XCTAssertTrue(b.rightPaneVisible, "默认显示右栏：动作是核心入口，不能藏")
        XCTAssertEqual(b.iconSize, 84)
        XCTAssertFalse(b.showAllSizes)
        XCTAssertEqual(b.rightPaneWidth, RightPaneLayout.defaultWidth)
    }

    func testRightPaneStatePersistsAcrossWindows() {
        let a = BrowserState()
        a.showRightPane(.preview)
        a.rightPaneVisible = false
        a.rightPaneWidth = 420
        a.iconSize = 120
        a.showAllSizes = true
        let b = BrowserState()   // 新窗口 / 下次启动
        XCTAssertEqual(b.rightPaneMode, .preview)
        XCTAssertFalse(b.rightPaneVisible)
        XCTAssertEqual(b.rightPaneWidth, 420)
        XCTAssertEqual(b.iconSize, 120)
        XCTAssertTrue(b.showAllSizes)
    }

    func testIconZoomClampsAndPersists() {
        let b = BrowserState()
        b.zoomIcons(by: 1000); XCTAssertEqual(b.iconSize, ViewPrefs.iconSizeRange.upperBound)
        b.zoomIcons(by: -1000); XCTAssertEqual(b.iconSize, ViewPrefs.iconSizeRange.lowerBound)
        b.zoomIcons(by: ViewPrefs.iconSizeStep)
        XCTAssertEqual(BrowserState().iconSize, ViewPrefs.iconSizeRange.lowerBound + ViewPrefs.iconSizeStep)
    }

    func testShowInspectorKeepsItsOldMeaning() {
        let b = BrowserState()
        XCTAssertFalse(b.showInspector)
        b.showInspector = true      // ⌘I / 右键「显示简介」
        XCTAssertEqual(b.rightPaneMode, .info); XCTAssertTrue(b.rightPaneVisible); XCTAssertTrue(b.showInspector)
        b.showInspector = false
        XCTAssertEqual(b.rightPaneMode, .actions); XCTAssertFalse(b.showInspector)
        // 右栏隐藏时 ⌘I 要把它带出来
        b.rightPaneVisible = false
        b.showInspector = true
        XCTAssertTrue(b.rightPaneVisible); XCTAssertEqual(b.rightPaneMode, .info)
        // 预览模式下 showInspector 为假，设假不动模式
        b.showRightPane(.preview)
        XCTAssertFalse(b.showInspector)
        b.showInspector = false
        XCTAssertEqual(b.rightPaneMode, .preview)
        b.toggleRightPane(); XCTAssertFalse(b.rightPaneVisible)
        b.toggleRightPane(); XCTAssertTrue(b.rightPaneVisible)
    }

    func testWindowMinimumShrinksComparedToTheOldFixedOne() {
        let shown = RightPaneLayout.windowMinWidth(rightPaneVisible: true)
        let hidden = RightPaneLayout.windowMinWidth(rightPaneVisible: false)
        XCTAssertLessThan(shown, 1100, "原来固定 1100，小屏笔记本上列表太挤")
        XCTAssertLessThan(hidden, shown, "隐藏右栏后更窄")
        XCTAssertGreaterThanOrEqual(hidden, RightPaneLayout.sidebarWidth + RightPaneLayout.mainMinWidth)
        XCTAssertLessThan(RightPaneLayout.windowMinHeight, 640)
    }

    func testEffectiveWidthLeavesRoomForTheMainArea() {
        XCTAssertEqual(RightPaneLayout.effectiveWidth(stored: 340, available: 1200), 340)
        XCTAssertEqual(RightPaneLayout.effectiveWidth(stored: 50, available: 1200), RightPaneLayout.minWidth, "不窄于最小宽度")
        XCTAssertEqual(RightPaneLayout.effectiveWidth(stored: 900, available: 2000), RightPaneLayout.maxWidth, "不宽于最大宽度")
        // 窗口很窄：右栏要把地方让给主区，但不能小于最小宽度
        let w = RightPaneLayout.effectiveWidth(stored: 500, available: 860)
        XCTAssertEqual(w, 860 - RightPaneLayout.mainMinWidth - 1)
        XCTAssertEqual(RightPaneLayout.effectiveWidth(stored: 500, available: 300), RightPaneLayout.minWidth)
    }

    // MARK: 预览策略

    private func item(_ name: String, size: Int64 = 100, dir: Bool = false, online: Bool = false, pkg: Bool = false) -> FileItem {
        var it = FileItem(url: URL(fileURLWithPath: "/tmp/pv/\(name)"), name: name, isDir: dir, size: size,
                          modified: Date(timeIntervalSince1970: 5), created: Date(timeIntervalSince1970: 5))
        it.isOnline = online; it.isPackage = pkg
        return it
    }

    func testPreviewTargets() {
        XCTAssertEqual(PreviewPolicy.target(for: []), .none)
        let a = item("a.txt")
        XCTAssertEqual(PreviewPolicy.target(for: [a]), .file(a.url))
        let many = (0..<7).map { item("m\($0).txt") }
        guard case .multiple(let n, let urls) = PreviewPolicy.target(for: many) else { return XCTFail("多选要给叠放缩略图") }
        XCTAssertEqual(n, 7); XCTAssertEqual(urls.count, 4, "叠放至多 4 张")
        let d = item("dir", dir: true)
        XCTAssertEqual(PreviewPolicy.target(for: [d]), .folder(d.url, modified: d.modified), "文件夹不交给 Quick Look")
        let pkg = item("App.app", size: 96, pkg: true)
        XCTAssertEqual(PreviewPolicy.target(for: [pkg]), .file(pkg.url), "包按文件处理")
    }

    func testOnlineFileDoesNotTriggerDownloadUntilAsked() {
        let cloud = item("cloud.pdf", size: 5_000_000, online: true)
        XCTAssertEqual(PreviewPolicy.target(for: [cloud]), .online(cloud.url), "占位 + 「下载并预览」按钮，不读文件")
        XCTAssertEqual(PreviewPolicy.target(for: [cloud], forced: [cloud.url.selectionKey]), .file(cloud.url), "点了按钮才预览")
    }

    func testLargeDocumentsAreGatedButStreamingMediaIsNot() {
        let big = item("huge.pdf", size: PreviewPolicy.largeFileLimit + 1)
        XCTAssertEqual(PreviewPolicy.target(for: [big]), .tooLarge(big.url, size: big.size))
        XCTAssertEqual(PreviewPolicy.target(for: [big], forced: [big.url.selectionKey]), .file(big.url))
        let edge = item("edge.pdf", size: PreviewPolicy.largeFileLimit)
        XCTAssertEqual(PreviewPolicy.target(for: [edge]), .file(edge.url), "恰好等于上限不拦")
        let movie = item("movie.mov", size: 4_000_000_000)
        XCTAssertEqual(PreviewPolicy.target(for: [movie]), .file(movie.url), "音视频由 Quick Look 流式处理，不按大小拦")
        XCTAssertTrue(PreviewPolicy.isStreamingMedia(URL(fileURLWithPath: "/x/a.mp3")))
        XCTAssertFalse(PreviewPolicy.isStreamingMedia(URL(fileURLWithPath: "/x/a.pdf")))
    }

    // MARK: Quick Look 控制者链

    func testQLControllerIsInstalledOnTheWindowChainAndRemoved() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        let originalNext = window.nextResponder
        var host: QLResponderView? = QLResponderView(frame: .zero)
        let controller = host!.controller
        window.contentView?.addSubview(host!)
        func inChain() -> Bool {
            var r: NSResponder? = window
            while let c = r { if c === controller { return true }; r = c.nextResponder }
            return false
        }
        XCTAssertTrue(inChain(), "宿主视图进窗口后，控制者在窗口的响应链上（面板沿链找到它）")
        XCTAssertTrue(controller.acceptsPreviewPanelControl(nil), "控制者接受面板控制")
        host!.removeFromSuperview()
        XCTAssertFalse(inChain(), "宿主视图离开窗口，控制者被摘掉，不留悬空指针")
        XCTAssertTrue(window.nextResponder === originalNext, "窗口原来的下一个响应者原样恢复")
        _ = host   // 保持到这里
        host = nil
    }

    func testInstallingTwiceDoesNotDuplicateTheController() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        let c = QLController()
        QLController.install(c, in: window)
        QLController.install(c, in: window)
        var count = 0
        var r: NSResponder? = window
        while let x = r { if x === c { count += 1 }; r = x.nextResponder }
        XCTAssertEqual(count, 1)
    }

    // MARK: 状态栏

    func testSelectionStatusText() {
        var sel = SelectionSize(); sel.total = 12_300_000
        XCTAssertEqual(sel.statusText(count: 3), L("选中 %lld 项，共 %@", 3, sizeStr(12_300_000)))
        XCTAssertEqual(sel.statusText(count: 1), L("选中 1 项，共 %@", sizeStr(12_300_000)))
        sel.unknownFolders = 2
        XCTAssertTrue(sel.statusText(count: 4).hasSuffix(L("（不含 %lld 个未计算的文件夹）", 2)), "有合计时说明不含未算的文件夹")
        sel.unknownFolders = 1
        XCTAssertTrue(sel.statusText(count: 2).hasSuffix(L("（不含 1 个未计算的文件夹）")))
        // 只选了没算出大小的文件夹：没有合计，也不唠叨
        XCTAssertEqual(SelectionSize(total: 0, unknownFolders: 2).statusText(count: 2), L("选中 %lld 项", 2))
        XCTAssertEqual(SelectionSize().statusText(count: 1), L("选中 1 项"))
    }

    func testSelectedSizeTextIncludesKnownFolderSizes() {
        let b = BrowserState()
        let pane = PaneState(home, owner: b)
        b.panes = [pane]
        var folder = FileItem(url: home.appendingPathComponent("d"), name: "d", isDir: true, size: 160, modified: Date(timeIntervalSince1970: 1), created: Date(timeIntervalSince1970: 1))
        folder.folderSize = 3_000_000
        let file = FileItem(url: home.appendingPathComponent("f.bin"), name: "f.bin", isDir: false, size: 2_000_000, modified: Date(timeIntervalSince1970: 1), created: Date(timeIntervalSince1970: 1))
        pane.items = [folder, file]
        pane.selection = [folder.url, file.url]
        XCTAssertEqual(b.selectedSizeText, sizeStr(5_000_000))
        XCTAssertEqual(b.selectionSize.unknownFolders, 0)
    }

    func testRefreshFreeSpaceWritesOnlyForTheSameFolderAndChangedText() async throws {
        let b = BrowserState()
        let pane = PaneState(home, owner: b)
        pane.freeSpace = "1 GB 可用"
        await pane.refreshFreeSpace { _ in "5 GB 可用" }
        XCTAssertEqual(pane.freeSpace, "5 GB 可用", "删大文件后补读，数字更新")
        await pane.refreshFreeSpace { _ in "" }
        XCTAssertEqual(pane.freeSpace, "5 GB 可用", "读不到不覆盖成空")
        let other = home.appendingPathComponent("elsewhere")
        let slow = Task { @MainActor in await pane.refreshFreeSpace { _ in Thread.sleep(forTimeInterval: 0.2); return "9 GB 可用" } }
        try await Task.sleep(nanoseconds: 60_000_000)
        pane.current = other   // 读的过程中窗格已经换了文件夹
        await slow.value
        XCTAssertEqual(pane.freeSpace, "5 GB 可用", "旧文件夹的结果不写到新文件夹上")
    }

    func testFreeSpaceReadsFreshValuesEachTime() {
        let a = FileLister.freeSpace(home), b = FileLister.freeSpace(home)
        XCTAssertFalse(a.isEmpty); XCTAssertEqual(a.isEmpty, b.isEmpty)
    }
}

// MARK: - 列表「大小」列

@MainActor
final class FileTableSizeColumnTests: XCTestCase {
    private var telemetryWasEnabled = true
    private var home: URL!
    private var browser: BrowserState!
    private var pane: PaneState!
    private var window: NSWindow!
    private var table: FileNSTableView!
    private var prefsSuite = "", viewSuite = ""

    override func setUp() async throws {
        telemetryWasEnabled = Telemetry.isEnabled
        Telemetry.isEnabled = false
        prefsSuite = "FileTableSizeColumnTests-prefs-" + UUID().uuidString
        viewSuite = "FileTableSizeColumnTests-view-" + UUID().uuidString
        FileColumnPrefs.defaults = UserDefaults(suiteName: prefsSuite)!
        ViewPrefs.defaults = UserDefaults(suiteName: viewSuite)!
        FolderSizeCache.shared.removeAll()
        home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("FileTableSize-" + UUID().uuidString)
        let work = home.appendingPathComponent("work", isDirectory: true)
        let sub = work.appendingPathComponent("docs", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 40_000).write(to: sub.appendingPathComponent("a.bin"))
        try Data(repeating: 1, count: 10).write(to: work.appendingPathComponent("small.txt"))
        setenv("FILEWISE_HOME", home.appendingPathComponent("support").path, 1)
        browser = BrowserState()
        pane = PaneState(work, owner: browser)
        browser.panes = [pane]
        pane.go(work, record: false)
        let host = NSHostingView(rootView: FileListView(pane: pane).environment(browser))
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 320), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        host.frame = NSRect(x: 0, y: 0, width: 900, height: 320)
        window.layoutIfNeeded()
        try await wait("列完") { self.pane.phase == .loaded && self.pane.items.count == 2 }
        table = find(in: host)
    }
    override func tearDown() async throws {
        window?.contentView = nil; window = nil
        FileColumnPrefs.defaults.removePersistentDomain(forName: prefsSuite); FileColumnPrefs.defaults = .standard
        ViewPrefs.defaults.removePersistentDomain(forName: viewSuite); ViewPrefs.defaults = .standard
        FolderSizeCache.shared.removeAll()
        for t in browser?.allTabs ?? [] { t.shutDown() }   // 先停监听、作废列举，再删临时目录（复审 4 #1）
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
    private func wait(_ what: String, timeout: TimeInterval = 5, _ cond: () -> Bool) async throws {
        let t0 = Date()
        while !cond() {
            if Date().timeIntervalSince(t0) > timeout { XCTFail("等待超时：\(what)"); return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }
    private func sizeText(_ name: String) -> String? {
        guard let row = pane.displayed.firstIndex(where: { $0.name == name }) else { return nil }
        return (table.view(atColumn: table.column(withIdentifier: .init(FileColumn.size.rawValue)), row: row, makeIfNecessary: true) as? NSTableCellView)?.textField?.stringValue
    }

    func testFolderSizeColumnShowsDashesUntilCalculateAllSizesIsOn() async throws {
        XCTAssertEqual(sizeText("docs"), "--", "默认文件夹大小显示「--」（行为与之前一致）")
        XCTAssertEqual(sizeText("small.txt"), sizeStr(10))
        browser.showAllSizes = true
        try await wait("文件夹大小算出来") { self.sizeText("docs") == sizeStr(40_000) }
        XCTAssertEqual(pane.items.first { $0.name == "docs" }?.folderSize, 40_000)
        XCTAssertEqual(sizeText("small.txt"), sizeStr(10), "文件不受影响")
        browser.showAllSizes = false
        try await wait("关掉后回到「--」") { self.sizeText("docs") == "--" }
        XCTAssertNil(pane.items.first { $0.name == "docs" }?.folderSize)
    }

    func testSizeCellTextForEachState() throws {
        let c = try XCTUnwrap(table.coordinator)
        func folder(_ size: Int64?, link: Bool = false) -> FileItem {
            var it = FileItem(url: home.appendingPathComponent("x"), name: "x", isDir: true, size: 160,
                              modified: Date(timeIntervalSince1970: 1), created: Date(timeIntervalSince1970: 1))
            it.folderSize = size; it.isSymlink = link
            return it
        }
        browser.showAllSizes = false
        XCTAssertEqual(c.sizeCellText(folder(5_000)), "--", "开关关着一律「--」")
        browser.showAllSizes = true
        XCTAssertEqual(c.sizeCellText(folder(nil)), L("计算中…"), "还没量完：计算中…")
        XCTAssertEqual(c.sizeCellText(folder(5_000)), sizeStr(5_000))
        XCTAssertEqual(c.sizeCellText(folder(0)), sizeStr(0), "空文件夹是「0 字节」，不是「--」")
        XCTAssertEqual(c.sizeCellText(folder(-1)), "--", "读不出来（无权限）显示「--」")
        XCTAssertEqual(c.sizeCellText(folder(nil, link: true)), "--", "指向文件夹的链接不量")
    }

    func testSortingBySizeUsesCalculatedFolderSizes() async throws {
        let work = pane.current
        let big = work.appendingPathComponent("big", isDirectory: true)
        try FileManager.default.createDirectory(at: big, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 900_000).write(to: big.appendingPathComponent("x.bin"))
        pane.refresh()
        try await wait("big 出现") { self.pane.items.count == 3 }
        browser.showAllSizes = true
        pane.applySort(.size, asc: false)
        try await wait("两个文件夹都量完") { self.pane.items.filter { $0.isDir }.allSatisfy { $0.folderSize != nil } }
        let folders = pane.items.filter(\.isDir).map(\.name)
        XCTAssertEqual(folders, ["big", "docs"], "按大小降序：900 KB 的在 40 KB 的前面")
    }
}
