import XCTest
import AppKit
@testable import Guiwei
import FilewiseCore

// 真表格（不经 SwiftUI）上验行为：单元格里没有装饰、刷新按行更新、程序选中会滚动而用户点选不会、
// 表头排序与窗格排序同步、拼音键入跳转、行内改名（只选主名、Esc 还原、输入法回车、编辑期间推迟刷新）。
@MainActor
final class FileTableViewFMTests: XCTestCase {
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
        // 列显隐 / 列宽列序的持久化指向临时 suite，测试之间互不污染，也不写用户真实偏好
        prefsSuite = "FileTableViewFMTests-prefs-" + UUID().uuidString
        FileColumnPrefs.defaults = UserDefaults(suiteName: prefsSuite)!
        home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("FileTableViewFMTests-" + UUID().uuidString)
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

    private func item(_ name: String, dir: Bool = false, size: Int64 = 10, online: Bool = false, tags: [String] = [], alias: Bool = false, symlink: Bool = false) -> FileItem {
        FileItem(url: home.appendingPathComponent(name), name: name, isDir: dir, size: size,
                 modified: Date(timeIntervalSince1970: 1_000_000), created: Date(timeIntervalSince1970: 1_000_000),
                 tags: tags, isAlias: alias, isOnline: online, isSymlink: symlink)
    }
    private func load(_ items: [FileItem]) {
        pane.items = items
        c.apply()
    }
    private func cell(_ col: FileColumn, row: Int) -> NSTableCellView? {
        table.view(atColumn: table.column(withIdentifier: .init(col.rawValue)), row: row, makeIfNecessary: true) as? NSTableCellView
    }
    private func spin(_ seconds: TimeInterval = 0.1) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

    // MARK: 单元格

    func testNameCellContainsOnlyTheRealFileName() {
        load([item("report.pdf", online: true, tags: ["Red"]), item("link", dir: true, alias: true), item("plain.txt")])
        for (row, name) in ["report.pdf", "link", "plain.txt"].enumerated() {
            let tf = cell(.name, row: row)?.textField
            XCTAssertEqual(tf?.stringValue, name, "名称格的文本只能是真实文件名：云端「☁︎」等装饰改成独立小图标")
            XCTAssertFalse(tf?.stringValue.contains("☁︎") ?? true)
        }
    }

    func testHiddenFilesAreSemiTransparentInList() {
        var hidden = item(".secret"); hidden.isHidden = true
        load([hidden, item("shown.txt")])
        XCTAssertEqual(cell(.name, row: 0)?.alphaValue ?? 1, 0.5, accuracy: 0.001)
        XCTAssertEqual(cell(.name, row: 1)?.alphaValue ?? 0, 1, accuracy: 0.001)
    }

    func testSizeAndDateColumns() {
        var pkg = item("Foo.app", size: 96); pkg.isPackage = true
        load([item("zero.txt", size: 0), item("big.bin", size: 1_500_000), item("folder", dir: true, size: 96), pkg])
        XCTAssertEqual(cell(.size, row: 0)?.textField?.stringValue, L("%lld 字节", 0))
        XCTAssertTrue(cell(.size, row: 1)?.textField?.stringValue.contains("MB") ?? false)
        XCTAssertEqual(cell(.size, row: 2)?.textField?.stringValue, "--", "文件夹仍显示 --")
        XCTAssertEqual(cell(.size, row: 3)?.textField?.stringValue, "--", "包的目录项大小没有意义")
        XCTAssertFalse(cell(.modified, row: 0)?.textField?.stringValue.isEmpty ?? true, "修改日期列有内容")
        XCTAssertEqual(cell(.modified, row: 0)?.textField?.stringValue, dateStr(Date(timeIntervalSince1970: 1_000_000)))
    }

    func testDefaultColumnVisibility() {
        func hidden(_ col: FileColumn) -> Bool? { table.tableColumn(withIdentifier: .init(col.rawValue))?.isHidden }
        XCTAssertEqual(hidden(.modified), false, "修改日期列默认显示")
        XCTAssertEqual(hidden(.added), true, "添加日期默认隐藏")
        XCTAssertEqual(hidden(.tags), true, "标签默认隐藏")
        XCTAssertEqual(hidden(.date), true)
        XCTAssertEqual(hidden(.suggestion), true, "没有 AI 建议时建议列自动隐藏")
        var withSug = item("a.pdf"); withSug.suggestion = "发票"
        load([withSug])
        XCTAssertEqual(hidden(.suggestion), false)
    }

    /// 列宽 / 列序 / 显隐重开后还在。刻意不用 NSTableView 的 autosave：它连排序一起存，
    /// 新建表格时恢复上次排序并经代理写进窗格，会盖掉每文件夹排序记忆。
    func testColumnWidthOrderAndVisibilityPersistAcrossTables() throws {
        // 第一张表：调宽「大小」、把「类型」拖到「大小」前面、显示「标签」列
        // （落盘只认用户拖表头引起的变化，并去抖——这里用替身声明「这是用户在拖」，见 FileTableReviewFixTests 的去抖测试）
        c.isUserAdjustingColumns = { true }
        c.layoutSaveDelay = 0.05
        let sizeCol = try XCTUnwrap(table.tableColumn(withIdentifier: .init("size")))
        sizeCol.width = 133
        let kindIdx = table.column(withIdentifier: .init("kind")), sizeIdx = table.column(withIdentifier: .init("size"))
        XCTAssertLessThan(sizeIdx, kindIdx)
        table.moveColumn(kindIdx, toColumn: sizeIdx)
        FileColumnPrefs.set(.tags, visible: true)
        // 保存是在通知里异步进主线程的，这里等一轮
        let exp = expectation(description: "layout saved")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { exp.fulfill() }
        wait(for: [exp], timeout: 2)
        let layout = FileColumnPrefs.layout()
        XCTAssertEqual(layout.widths["size"] ?? 0, 133, accuracy: 0.5)
        XCTAssertLessThan(layout.order.firstIndex(of: "kind") ?? 99, layout.order.firstIndex(of: "size") ?? 0)

        // 第二张表（模拟重开 / 另一个窗格）：套用上次的列宽、列序、显隐
        let c2 = FileTableView.Coordinator(pane: pane, state: browser)
        _ = FileTableView.build(coordinator: c2, pane: pane)
        let t2 = try XCTUnwrap(c2.table)
        XCTAssertEqual(t2.tableColumn(withIdentifier: .init("size"))?.width ?? 0, 133, accuracy: 0.5, "列宽恢复")
        XCTAssertLessThan(t2.column(withIdentifier: .init("kind")), t2.column(withIdentifier: .init("size")), "列序恢复")
        XCTAssertEqual(t2.tableColumn(withIdentifier: .init("tags"))?.isHidden, false, "显隐恢复")
        XCTAssertEqual(t2.tableColumn(withIdentifier: .init("added"))?.isHidden, true)
        XCTAssertTrue(t2.sortDescriptors.isEmpty, "建表时不会带出任何旧排序（排序只来自窗格自己的状态）")
    }

    func testHeaderMenuListsToggleableColumnsWithCheckmarks() {
        let menu = table.headerView!.menu!
        c.menuNeedsUpdate(menu)
        let titles = menu.items.map(\.title)
        XCTAssertEqual(titles, [FileColumn.size, .kind, .modified, .date, .added, .tags].map(\.title))
        XCTAssertEqual(menu.items[2].state, .on, "修改日期默认勾选")
        XCTAssertEqual(menu.items[4].state, .off, "添加日期默认不勾")
    }

    // MARK: 刷新

    func testRefreshUpdatesSizeCellInPlace() {
        load([item("a.txt", size: 10), item("b.txt", size: 20)])
        XCTAssertEqual(cell(.size, row: 0)?.textField?.stringValue, L("%lld 字节", 10))
        var changed = pane.items
        changed[0] = FileItem(url: changed[0].url, name: "a.txt", isDir: false, size: 2_000_000,
                              modified: Date(timeIntervalSince1970: 2_000_000), created: changed[0].created)
        pane.items = changed
        c.apply()
        XCTAssertEqual(table.numberOfRows, 2)
        XCTAssertTrue(cell(.size, row: 0)?.textField?.stringValue.contains("MB") ?? false, "大小变了，格子要跟着变（旧版签名不含大小，永远刷不出来）")
        XCTAssertEqual(cell(.modified, row: 0)?.textField?.stringValue, dateStr(Date(timeIntervalSince1970: 2_000_000)))
    }

    func testFullReloadKeepsScrollAnchorWhenRowsInsertedAbove() {
        let many = (0..<400).map { item(String(format: "f%03d.txt", $0)) }
        load(many)
        table.scrollRowToVisible(300)
        let anchorURL = c.items[300].url
        let before = table.rect(ofRow: 300).minY - table.visibleRect.minY
        // 在最前面插入 20 行：同一个文件应该还在原来的屏幕位置
        let inserted = (0..<20).map { item(String(format: "a%02d.txt", $0)) }
        load(inserted + many)
        let row = c.row(for: anchorURL)!
        let after = table.rect(ofRow: row).minY - table.visibleRect.minY
        XCTAssertEqual(row, 320)
        XCTAssertEqual(after, before, accuracy: 30, "整表刷新后可见内容不跳（偏差在一行高度内）")
    }

    // MARK: 选中与滚动

    func testProgrammaticSelectionSelectsAndScrollsToVisible() {
        let many = (0..<500).map { item(String(format: "f%03d.txt", $0)) }
        load(many)
        XCTAssertFalse(table.visibleRect.intersects(table.rect(ofRow: 450)))
        pane.selection = [many[450].url]   // 粘贴 / 改名 / 新建 / 删除后选中下一项 都是这样程序设置的
        c.apply()
        XCTAssertEqual(table.selectedRowIndexes, IndexSet(integer: 450), "程序设置的选中同步到表格")
        XCTAssertTrue(table.visibleRect.intersects(table.rect(ofRow: 450)), "并滚动到可见")
    }

    func testSelectionSetBeforeRowExistsScrollsWhenRowArrives() {
        let many = (0..<500).map { item(String(format: "f%03d.txt", $0)) }
        load(Array(many.prefix(100)))
        pane.selection = [many[450].url]   // 改名 / 粘贴：先设选中，列表晚一步才刷出新行
        c.apply()
        XCTAssertTrue(table.selectedRowIndexes.isEmpty)
        load(many)
        XCTAssertEqual(table.selectedRowIndexes, IndexSet(integer: 450))
        XCTAssertTrue(table.visibleRect.intersects(table.rect(ofRow: 450)), "行出现后再兑现滚动")
    }

    func testUserClickSelectionDoesNotScroll() {
        let many = (0..<500).map { item(String(format: "f%03d.txt", $0)) }
        load(many)
        table.scrollRowToVisible(100)
        let y = table.visibleRect.minY
        table.selectRowIndexes(IndexSet(integer: 105), byExtendingSelection: false)   // 用户在可见区里点选
        c.apply()
        XCTAssertEqual(pane.selection, [many[105].url])
        XCTAssertEqual(table.visibleRect.minY, y, accuracy: 0.5, "用户自己点选不滚动")
    }

    func testRefreshKeepsSelectionByURLWhenRowsShift() {
        let base = (0..<30).map { item(String(format: "f%02d.txt", $0)) }
        load(base)
        pane.selection = [base[10].url]; c.apply()
        load([item("a-new.txt")] + base)
        XCTAssertEqual(table.selectedRowIndexes, IndexSet(integer: 11), "行号变了，选中仍按 URL 对齐到同一个文件")
    }

    // MARK: 排序

    func testSortIndicatorFollowsPaneSort() {
        load([item("a")])
        pane.sortKey = .added; pane.sortAsc = false
        c.apply()
        XCTAssertEqual(table.sortDescriptors.first?.key, "added")
        XCTAssertEqual(table.sortDescriptors.first?.ascending, false, "菜单排序要同步到表头箭头")
    }

    func testHeaderSortDescriptorChangeUpdatesPaneAndMemory() {
        load([item("a"), item("b")])
        table.sortDescriptors = [NSSortDescriptor(key: "modified", ascending: false)]   // 等价于点表头
        XCTAssertEqual(pane.sortKey, .modified)
        XCTAssertFalse(pane.sortAsc)
        XCTAssertEqual(Store.shared.sortFor(pane.current)?.sortKey, "modified", "点表头排序写进每文件夹排序记忆")
        c.apply()
        XCTAssertEqual(table.sortDescriptors.first?.key, "modified", "同步回表头时不递归")
    }

    // MARK: 键入跳转

    func testTypeSelectByPinyinInitialsAndFullPinyin() {
        load([item("alpha.txt"), item("中国报告.pdf"), item("中山.txt"), item("beta.txt")])
        c.typeSelect("z", at: 10.0); c.typeSelect("g", at: 10.3)
        XCTAssertEqual(table.selectedRow, 1, "zg → 中国报告")
        c.typeSelect("z", at: 20.0); c.typeSelect("h", at: 20.2); c.typeSelect("o", at: 20.4); c.typeSelect("n", at: 20.6); c.typeSelect("g", at: 20.8); c.typeSelect("s", at: 20.9)
        XCTAssertEqual(table.selectedRow, 2, "zhongs → 中山")
        c.typeSelect("b", at: 40.0)
        XCTAssertEqual(table.selectedRow, 3, "普通字母前缀；停顿超过 1 秒缓冲已重置")
    }

    // MARK: 行内改名

    func testReturnRenameSelectsOnlyMainNameAndSetsEditingRename() async throws {
        load([item("report.final.pdf"), item("folder.v2", dir: true)])
        c.beginRename(row: 0)
        XCTAssertTrue(c.isEditing)
        XCTAssertEqual(browser.editingRename, pane.items[0].url, "改名期间 editingRename 指向该行（⌘⌫ 守卫据此知道）")
        let tf = try XCTUnwrap(cell(.name, row: 0)?.textField)
        XCTAssertEqual(tf.currentEditor()?.selectedRange, NSRange(location: 0, length: 12), "只选主名，不含 .pdf")
        window.makeFirstResponder(table)   // 结束编辑
        await spin()
        XCTAssertFalse(c.isEditing)
        XCTAssertNil(browser.editingRename, "编辑结束清空 editingRename")
        XCTAssertEqual(browser.status, "", "没改名字不弹任何提示（不再是「已经是这个名字了」）")

        c.beginRename(row: 1)
        XCTAssertEqual(cell(.name, row: 1)?.textField?.currentEditor()?.selectedRange, NSRange(location: 0, length: 9), "文件夹全选")
        window.makeFirstResponder(table); await spin()
    }

    func testEscapeRestoresOriginalNameAndShowsNoMessage() async throws {
        load([item("keep.txt")])
        c.beginRename(row: 0)
        let tf = try XCTUnwrap(cell(.name, row: 0)?.textField)
        let editor = try XCTUnwrap(tf.currentEditor() as? NSTextView)
        editor.string = "changed-but-cancelled.txt"
        XCTAssertTrue(c.control(tf, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        await spin(0.2)
        XCTAssertEqual(tf.stringValue, "keep.txt", "Esc 还原原名")
        XCTAssertEqual(browser.status, "", "Esc 取消不出任何状态提示")
        XCTAssertNil(browser.editingRename)
        XCTAssertFalse(c.isEditing)
        XCTAssertTrue(FileManager.default.fileExists(atPath: home.path), "没有任何文件系统副作用")
    }

    func testReturnDuringMarkedTextDoesNotCommit() async throws {
        load([item("pinyin.txt")])
        c.beginRename(row: 0)
        let tf = try XCTUnwrap(cell(.name, row: 0)?.textField)
        let editor = try XCTUnwrap(tf.currentEditor() as? NSTextView)
        editor.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0), replacementRange: NSRange(location: 0, length: 0))
        XCTAssertTrue(editor.hasMarkedText())
        let handled = c.control(tf, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:)))
        XCTAssertTrue(handled, "组字中的 Return 只上屏，由我们吞掉，不走提交")
        XCTAssertFalse(editor.hasMarkedText(), "候选已上屏")
        XCTAssertTrue(c.isEditing, "编辑还在继续，没有提交改名")
        XCTAssertNotNil(browser.editingRename)
        // 没有组字时 Return 交给默认处理（提交）
        XCTAssertFalse(c.control(tf, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        editor.string = "pinyin.txt"
        window.makeFirstResponder(table); await spin()
    }

    func testExternalRefreshIsDeferredWhileEditing() async throws {
        load([item("a.txt", size: 10), item("b.txt", size: 20)])
        c.beginRename(row: 0)
        XCTAssertTrue(c.isEditing)
        // 编辑期间目录发生变化（比如下载在写）：表格不能 reload，否则会打断输入
        load([item("a.txt", size: 10), item("b.txt", size: 20), item("new-download.part", size: 1)])
        XCTAssertEqual(table.numberOfRows, 2, "编辑中推迟刷新")
        XCTAssertTrue(c.isEditing, "编辑没被打断")
        window.makeFirstResponder(table)   // 编辑结束（没改名）
        await spin(0.3)
        XCTAssertEqual(table.numberOfRows, 3, "编辑结束后补上推迟的刷新")
    }

    func testRenameRequestFromStateStartsEditingWhenRowAppears() async throws {
        // 新建文件夹：editingRename 先设，列表晚一步才出现该行
        let folder = item("未命名文件夹", dir: true)
        load([item("a.txt")])
        browser.editingRename = folder.url
        c.apply()
        XCTAssertFalse(c.isEditing)
        load([item("a.txt"), folder])
        await spin()   // 进入编辑被排到下一轮 runloop（不在 SwiftUI 更新过程中改状态）
        XCTAssertTrue(c.isEditing, "行一出现就进入编辑")
        XCTAssertEqual(table.selectedRow, 1, "并选中该行")
        XCTAssertEqual(cell(.name, row: 1)?.textField?.currentEditor()?.selectedRange, NSRange(location: 0, length: 6), "文件夹全选")
        window.makeFirstResponder(table); await spin()
        XCTAssertNil(browser.editingRename)
    }

    func testRenameRequestForAnotherPaneIsIgnored() {
        let other = PaneState(home, owner: browser)
        browser.panes = [pane, other]
        browser.activeIndex = 1
        load([item("a.txt")])
        browser.editingRename = pane.items[0].url
        c.apply()
        XCTAssertFalse(c.isEditing, "不是激活窗格的表格不接管改名请求")
    }

    func testTabSwitchesBetweenPanesAndIsNoOpWhenSingle() {
        load([item("a.txt")])
        c.switchPane(reverse: false)
        XCTAssertEqual(browser.activeIndex, 0, "单栏时 Tab 不做事")
        let other = PaneState(home, owner: browser)
        browser.panes = [pane, other]
        browser.activeIndex = 0
        c.switchPane(reverse: false)
        XCTAssertEqual(browser.activeIndex, 1)
        c.switchPane(reverse: true)
        XCTAssertEqual(browser.activeIndex, 0, "⇧Tab 反向")
    }

    // MARK: 右键菜单（列表视图）

    func testContextMenuSelectionRulesAndBlankMenu() throws {
        load([item("a.txt"), item("b.txt"), item("c.txt")])
        table.selectRowIndexes([0, 1], byExtendingSelection: false)
        func event(atRow row: Int) -> NSEvent {
            let pt = table.convert(NSPoint(x: 20, y: table.rect(ofRow: row).midY), to: nil)
            return NSEvent.mouseEvent(with: .rightMouseDown, location: pt, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                      context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        // 点在已选中的多项之一：保持多选，菜单是多选版本
        var menu = try XCTUnwrap(table.menu(for: event(atRow: 1)))
        XCTAssertEqual(table.selectedRowIndexes, IndexSet([0, 1]))
        XCTAssertFalse(menu.items.contains { $0.title == L("重命名") }, "多选不出单项重命名")
        XCTAssertTrue(menu.items.contains { $0.title == L("拷贝") })
        // 点在未选中的行：先选中该行
        menu = try XCTUnwrap(table.menu(for: event(atRow: 2)))
        XCTAssertEqual(table.selectedRowIndexes, IndexSet(integer: 2))
        XCTAssertTrue(menu.items.contains { $0.title == L("重命名") })
        XCTAssertTrue(menu.items.contains { $0.title == L("压缩") })
        XCTAssertTrue(menu.items.contains { $0.title == L("标签") && $0.submenu != nil })
        XCTAssertTrue(menu.items.contains { $0.title == L("打开方式") && $0.submenu != nil })
        // 空白处：不再返回 nil，给出空白菜单并取消选中
        let blankPoint = table.convert(NSPoint(x: 20, y: table.rect(ofRow: 2).maxY + 100), to: nil)
        let blank = NSEvent.mouseEvent(with: .rightMouseDown, location: blankPoint, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                       context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        menu = try XCTUnwrap(table.menu(for: blank), "空白处右键必须有菜单")
        XCTAssertEqual(menu.items.filter { !$0.isSeparatorItem }.map(\.title),
                       [L("新建文件夹"), L("新建文件"), L("粘贴"), L("显示简介"), L("排序方式"), L("显示隐藏文件"), L("刷新"), L("在访达中打开当前文件夹"), L("在终端打开当前文件夹")])
        XCTAssertTrue(table.selectedRowIndexes.isEmpty)
        let sort = try XCTUnwrap(menu.items.first { $0.title == L("排序方式") }?.submenu)
        XCTAssertEqual(sort.items.map(\.title), [L("名称"), L("大小"), L("类型"), L("修改日期"), L("创建日期"), L("添加日期")])
        XCTAssertEqual(sort.items.filter { $0.state == .on }.count, 1, "当前排序键有勾")
    }

    // MARK: 性能底线（1 万项）

    func testSelectionChangesAreCheapOnTenThousandRows() {
        let many = (0..<10_000).map { item(String(format: "f%05d.txt", $0)) }
        let t0 = Date()
        load(many)   // 首次 reload
        let firstLoad = Date().timeIntervalSince(t0) * 1000
        let stampBefore = pane.displayedStamp
        func ms(_ body: () -> Void) -> Double { let t = Date(); body(); return Date().timeIntervalSince(t) * 1000 }
        // 方向键逐项移动 = 每步一次选中变化 → 一次 SwiftUI 更新 → apply()。旧版每步对全表重算签名（1 万 14 ms / 5 万 87 ms）。
        var steps: [Double] = []
        for i in 0..<60 {
            table.selectRowIndexes(IndexSet(integer: 100 + i), byExtendingSelection: false)   // 触发 tableViewSelectionDidChange
            steps.append(ms { c.apply() })
        }
        let avg = steps.reduce(0, +) / Double(steps.count)
        print(String(format: "[B perf] 1 万行 首次载入 %.1f ms · 选中变化后 apply() 平均 %.3f ms（最大 %.3f）", firstLoad, avg, steps.max() ?? 0))
        XCTAssertLessThan(avg, 3, "选中变化不能再对全表重算（debug 构建下 1 万行均值应远小于 3 ms）")
        XCTAssertEqual(pane.displayedStamp, stampBefore, "60 次选中变化没有触发任何列表重算")
    }

    func testTenThousandRowListingAndSortStayOffTheMainThreadBudget() async throws {
        let dir = home.appendingPathComponent("tenk", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for i in 0..<10_000 { FileManager.default.createFile(atPath: dir.appendingPathComponent("file\(i).txt").path, contents: Data()) }
        let p = PaneState(dir, owner: browser)
        defer { p.shutDown() }
        // 主线程拖延用挂在主队列上的 5 ms 定时器量：两次触发的间隔超出 5 ms 的部分 = 主线程被占住的时间。
        // 不用 Task.sleep 量——它的唤醒还要排协作线程池，池子被别处占满时会把排队时间也算成「主线程被拖延」（复审 4 #1）。
        final class Stall { var last = DispatchTime.now(); var worst = 0.0 }
        let stall = Stall()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + .milliseconds(5), repeating: .milliseconds(5), leeway: .milliseconds(1))
        timer.setEventHandler {
            let now = DispatchTime.now()
            stall.worst = max(stall.worst, Double(now.uptimeNanoseconds - stall.last.uptimeNanoseconds) / 1e6 - 5)
            stall.last = now
        }
        p.go(dir, record: false)
        let t0 = Date()
        stall.last = .now()
        timer.resume()
        defer { timer.cancel() }
        while p.phase != .loaded {
            try await Task.sleep(nanoseconds: 5_000_000)
            if Date().timeIntervalSince(t0) > 20 { XCTFail("1 万项目录 20 秒没列完"); return }
        }
        let worstMainStall = stall.worst
        print(String(format: "[B perf] 1 万项列举+后台排序+落地 %.0f ms · 期间主线程最长一次被拖延 %.1f ms", Date().timeIntervalSince(t0) * 1000, worstMainStall))
        XCTAssertEqual(p.items.count, 10_000)
        XCTAssertLessThan(worstMainStall, 50, "列举与排序在后台，主线程不应被拖延超过 50 ms")
    }
}
