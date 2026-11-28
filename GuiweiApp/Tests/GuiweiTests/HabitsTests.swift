import XCTest
import AppKit
import SwiftUI
@testable import Guiwei
import FilewiseCore

// 2026-10-06 「使用习惯」设置与 Dock 进度（G 线）。两条底线：
// ① 每一项的默认值都等于一直以来的行为——没碰设置的人什么都不会变；
// ② 改了设置要真的生效（列表、拖放、键盘、选中），不是只改了一个存起来没人读的值。
// 设置存在临时 UserDefaults suite 里，不碰真实偏好。
@MainActor
final class HabitsTests: XCTestCase {
    private var telemetryWasEnabled = true
    private var suite = ""
    var home: URL!
    var dir: URL!

    override func setUpWithError() throws {
        telemetryWasEnabled = Telemetry.isEnabled
        Telemetry.isEnabled = false
        suite = "HabitsTests-" + UUID().uuidString
        Habits.defaults = UserDefaults(suiteName: suite)!
        home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("HabitsTests-" + UUID().uuidString)
        dir = home.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        setenv("FILEWISE_HOME", home.appendingPathComponent("support").path, 1)
    }

    override func tearDownWithError() throws {
        Habits.defaults.removePersistentDomain(forName: suite)
        Habits.defaults = .standard
        Telemetry.isEnabled = telemetryWasEnabled
        unsetenv("FILEWISE_HOME")
        try? FileManager.default.removeItem(at: home)
    }

    private func set(_ value: Any, _ key: String) { Habits.defaults.set(value, forKey: key) }

    private func waitUntil(_ what: String, timeout: TimeInterval = 5, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { XCTFail("等待超时：\(what)"); return }
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
    }

    // MARK: 默认值 = 现行为

    func testEveryDefaultEqualsTheLongStandingBehavior() {
        XCTAssertEqual(Habits.returnKey, .rename)
        XCTAssertEqual(Habits.dropDefault, .auto)
        XCTAssertEqual(Habits.selectAfterDelete, .next)
        XCTAssertEqual(Habits.sizeUnit, .decimal)
        XCTAssertTrue(Habits.clickToRename)
        XCTAssertTrue(Habits.hideDSStore)
        XCTAssertTrue(Habits.dockProgress)
    }

    func testUnknownStoredValuesFallBackToTheDefaults() {
        set("garbage", Habits.Key.returnKey); set("x", Habits.Key.dropDefault)
        set("y", Habits.Key.selectAfterDelete); set("z", Habits.Key.sizeUnit)
        XCTAssertEqual(Habits.returnKey, .rename)
        XCTAssertEqual(Habits.dropDefault, .auto)
        XCTAssertEqual(Habits.selectAfterDelete, .next)
        XCTAssertEqual(Habits.sizeUnit, .decimal)
    }

    func testStoredValuesAreReadBack() {
        set("open", Habits.Key.returnKey); set("copy", Habits.Key.dropDefault); set("previous", Habits.Key.selectAfterDelete)
        set("1024", Habits.Key.sizeUnit); set(false, Habits.Key.clickToRename); set(false, Habits.Key.hideDSStore); set(false, Habits.Key.dockProgress)
        XCTAssertEqual(Habits.returnKey, .open)
        XCTAssertEqual(Habits.dropDefault, .copy)
        XCTAssertEqual(Habits.selectAfterDelete, .previous)
        XCTAssertEqual(Habits.sizeUnit, .binary)
        XCTAssertFalse(Habits.clickToRename); XCTAssertFalse(Habits.hideDSStore); XCTAssertFalse(Habits.dockProgress)
    }

    func testSettingsPageDefaultsMatchTheHabitsDefaults() {
        // 设置页的 @AppStorage 默认值写成了原始字符串，和 Habits 的默认必须是同一个值
        XCTAssertEqual(Habits.ReturnKey.rename.rawValue, "rename")
        XCTAssertEqual(Habits.DropDefault.auto.rawValue, "auto")
        XCTAssertEqual(Habits.SelectAfterDelete.next.rawValue, "next")
        XCTAssertEqual(Habits.SizeUnit.decimal.rawValue, "1000")
        // 设置页能搭出来、不崩
        let host = NSHostingView(rootView: HabitSettings())
        host.frame = NSRect(x: 0, y: 0, width: 660, height: 560)
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.fittingSize.height, 100)
    }

    // MARK: 拖放默认

    func testDropDefaultOnlyChangesTheNoModifierCase() throws {
        let src = dir.appendingPathComponent("a.txt"); try Data("a".utf8).write(to: src)
        let dest = dir.appendingPathComponent("sub"); try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        XCTAssertEqual(TransferOp.auto.resolved(source: src, destination: dest), .move, "同一个磁盘：移动（现行为）")
        set("copy", Habits.Key.dropDefault)
        XCTAssertEqual(TransferOp.auto.resolved(source: src, destination: dest), .copy, "总是拷贝")
        XCTAssertEqual(DropRules.dragOperation(modifiers: [], sources: [src], destination: dest), .copy, "拖动时光标上显示的操作也跟着变")
        XCTAssertEqual(TransferOp.fromModifiers(.command).resolved(source: src, destination: dest), .move, "⌘ 仍然是移动")
        XCTAssertEqual(TransferOp.fromModifiers(.option).resolved(source: src, destination: dest), .copy, "⌥ 仍然是拷贝")
        set("move", Habits.Key.dropDefault)
        XCTAssertEqual(TransferOp.auto.resolved(source: src, destination: dest), .move, "总是移动")
        XCTAssertEqual(TransferOp.fromModifiers(.option).resolved(source: src, destination: dest), .copy, "⌥ 优先于设置")
        XCTAssertEqual(TransferOp.move.resolved(source: src, destination: dest), .move)
    }

    func testDropIntoFollowsTheDefault() async throws {
        let browser = BrowserState()
        let pane = PaneState(dir, owner: browser); browser.panes = [pane]; pane.phase = .loaded
        let dest = dir.appendingPathComponent("dest"); try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        let moved = dir.appendingPathComponent("moved.txt"), copied = dir.appendingPathComponent("copied.txt")
        try Data("m".utf8).write(to: moved); try Data("c".utf8).write(to: copied)

        browser.dropInto(dest, [moved])   // 默认：同卷移动
        await waitUntil("默认拖放 = 移动") { FileManager.default.fileExists(atPath: dest.appendingPathComponent("moved.txt").path) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: moved.path), "源被移走")

        set("copy", Habits.Key.dropDefault)
        browser.dropInto(dest, [copied])
        await waitUntil("总是拷贝") { FileManager.default.fileExists(atPath: dest.appendingPathComponent("copied.txt").path) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: copied.path), "拷贝：源还在")
    }

    // MARK: 删除后选中

    func testNeighborAfterRemovingFollowsTheStyle() {
        let list = ["a", "b", "c", "d", "e"].map { URL(fileURLWithPath: "/x/\($0)") }
        func pick(_ removed: [Int], _ style: Habits.SelectAfterDelete) -> String? {
            FileOps.neighborAfterRemoving(Set(removed.map { list[$0] }), from: list, style: style)?.lastPathComponent
        }
        XCTAssertEqual(pick([2], .next), "d"); XCTAssertEqual(pick([2], .previous), "b"); XCTAssertNil(pick([2], .none))
        XCTAssertEqual(pick([0], .previous), "b", "上一项没有就退到下一项")
        XCTAssertEqual(pick([4], .next), "d", "下一项没有就退到上一项（现行为）")
        XCTAssertEqual(pick([1, 2], .next), "d"); XCTAssertEqual(pick([1, 2], .previous), "a")
        XCTAssertNil(pick([0, 1, 2, 3, 4], .next)); XCTAssertNil(pick([0, 1, 2, 3, 4], .previous))
        XCTAssertEqual(FileOps.neighborAfterRemoving([list[1]], from: list), list[2], "不传 style = 下一项，旧调用点不变")
    }

    // MARK: 文件大小单位

    func testSizeUnitSwitchesBetween1000And1024() {
        let twoMiB = Int64(2_097_152)
        let decimal = sizeStr(twoMiB)
        XCTAssertNotEqual(decimal, "2 MB", "1000 进制下 2,097,152 字节是 2.1 MB：\(decimal)")
        set("1024", Habits.Key.sizeUnit)
        XCTAssertEqual(sizeStr(twoMiB), "2 MB", "1024 进制下正好 2 MB")
        // 字节与 KB 的分界跟着走
        XCTAssertEqual(sizeStr(1000), L("%lld 字节", Int64(1000)), "1024 进制下 1000 字节还是「字节」")
        set("1000", Habits.Key.sizeUnit)
        XCTAssertNotEqual(sizeStr(1000), L("%lld 字节", Int64(1000)), "1000 进制下 1000 字节已是 1 KB")
        XCTAssertEqual(sizeStr(999), L("%lld 字节", Int64(999)))
        XCTAssertEqual(sizeStr(-1), "")
    }

    // MARK: .DS_Store

    func testDSStoreStaysHiddenEvenWhenShowingHiddenFilesUnlessTheHabitIsOff() throws {
        for n in [".DS_Store", ".hidden.txt", "a.txt"] { try Data("x".utf8).write(to: dir.appendingPathComponent(n)) }
        func listed(showHidden: Bool) -> [String] { FileLister.listing(dir, showHidden: showHidden).items.map(\.name).sorted() }
        XCTAssertEqual(listed(showHidden: false), ["a.txt"])
        XCTAssertEqual(listed(showHidden: true), [".hidden.txt", "a.txt"], "显示隐藏文件：其他隐藏文件都在，只藏 .DS_Store")
        set(false, Habits.Key.hideDSStore)
        XCTAssertEqual(listed(showHidden: true), [".DS_Store", ".hidden.txt", "a.txt"], "关掉这个习惯：全部显示")
        XCTAssertEqual(listed(showHidden: false), ["a.txt"], "不显示隐藏文件时与这个设置无关")
    }

    // MARK: Dock 进度

    private func progress(done: Int64 = 0, total: Int64 = 0, items: Int = 0, of itemsTotal: Int = 0) -> FileTaskProgress {
        var p = FileTaskProgress(); p.bytesDone = done; p.bytesTotal = total; p.itemsDone = items; p.itemsTotal = itemsTotal
        return p
    }

    func testDockLabelCombinesBytesThenFallsBackToItemFractions() {
        XCTAssertNil(DockProgress.label(for: []))
        XCTAssertEqual(DockProgress.label(for: [progress(done: 25, total: 100)]), "25%")
        XCTAssertEqual(DockProgress.label(for: [progress(done: 100, total: 100), progress(done: 0, total: 300)]), "25%", "按字节合算")
        XCTAssertEqual(DockProgress.label(for: [progress(items: 1, of: 4)]), "25%", "没有字节总量按项数")
        XCTAssertNil(DockProgress.label(for: [progress()]), "压缩 / 解压这类不定进度不显示")
        XCTAssertEqual(DockProgress.label(for: [progress(done: 150, total: 100)]), "100%", "不会超过 100%")
        XCTAssertEqual(DockProgress.label(for: [progress(done: 999, total: 1000)]), "99%", "向下取整：没完成不显示 100%")
    }

    func testDockRefreshWritesOnlyChangesAndHonorsTheHabit() {
        var written: [String?] = []
        let original = DockProgress.apply
        DockProgress.apply = { written.append($0) }
        defer { DockProgress.apply = original; DockProgress.refresh(visible: []) }
        DockProgress.refresh(visible: [])   // 先对齐到「没有角标」
        written.removeAll()

        DockProgress.refresh(visible: [progress(done: 10, total: 100)])
        DockProgress.refresh(visible: [progress(done: 10, total: 100)])
        DockProgress.refresh(visible: [progress(done: 60, total: 100)])
        DockProgress.refresh(visible: [])
        XCTAssertEqual(written.map { $0 ?? "nil" }, ["10%", "60%", "nil"], "同样的值不重复写，任务结束清掉角标")

        set(false, Habits.Key.dockProgress)
        written.removeAll()
        DockProgress.refresh(visible: [progress(done: 10, total: 100)])
        XCTAssertTrue(written.isEmpty, "习惯里关了就不显示")
    }

    func testFileTaskCenterDrivesTheDockBadgeWhileATaskRunsAndClearsIt() async throws {
        var written: [String?] = []
        let original = DockProgress.apply
        DockProgress.apply = { written.append($0) }
        defer { DockProgress.apply = original }
        DockProgress.refresh(visible: [])
        written.removeAll()

        FileTaskCenter.shared.run(title: "测试任务", work: { control in
            control.update { $0.itemsTotal = 10; $0.itemsDone = 5 }
            Thread.sleep(forTimeInterval: 1.0)   // 跑满 0.5 秒才算「显示出来」
            return 0
        }, completion: { _ in })
        await waitUntil("角标出现") { written.contains("50%") }
        await waitUntil("任务结束后角标清掉") { written.last == .some(nil) }
        XCTAssertEqual(written.compactMap { $0 }.first, "50%")
    }

    // MARK: 键盘与单击改名（真表格）

    @MainActor private final class Fixture {
        let browser: BrowserState
        let pane: PaneState
        let window: NSWindow
        let table: FileNSTableView
        init(browser: BrowserState, pane: PaneState, window: NSWindow, table: FileNSTableView) {
            self.browser = browser; self.pane = pane; self.window = window; self.table = table
        }
        func row(_ name: String) -> Int { pane.displayed.firstIndex { $0.name == name }! }
    }

    /// 在磁盘上建好这些文件 / 文件夹（习惯改了会触发重新列目录，列出来的必须和表格里的一致），再搭一张真表格
    private func hostedTable(files: [(String, Int)] = [], folders: [String] = []) async throws -> Fixture {
        for (name, size) in files { try Data(count: size).write(to: dir.appendingPathComponent(name)) }
        for name in folders { try FileManager.default.createDirectory(at: dir.appendingPathComponent(name), withIntermediateDirectories: true) }
        let browser = BrowserState()
        let pane = PaneState(dir, owner: browser)
        browser.panes = [pane]; pane.phase = .loaded
        FileColumnPrefs.defaults = UserDefaults(suiteName: suite + "-cols")!
        let host = NSHostingView(rootView: FileListView(pane: pane).environment(browser))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 320), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        host.frame = NSRect(x: 0, y: 0, width: 900, height: 320)
        window.layoutIfNeeded()
        pane.rebuild(preserveSelection: false)
        let visible = files.filter { !$0.0.hasPrefix(".") }.count + folders.count   // 隐藏文件默认不显示
        await waitUntil("列表落地") { pane.phase == .loaded && pane.items.count == visible }
        try await Task.sleep(nanoseconds: 200_000_000)
        func find(in v: NSView) -> FileNSTableView? { if let t = v as? FileNSTableView { return t }; for s in v.subviews { if let t = find(in: s) { return t } }; return nil }
        let table = try XCTUnwrap(find(in: host))
        return Fixture(browser: browser, pane: pane, window: window, table: table)
    }

    private func tearDownTable(_ f: Fixture) {
        f.window.contentView = nil
        FileColumnPrefs.defaults.removePersistentDomain(forName: suite + "-cols")
        FileColumnPrefs.defaults = .standard
    }

    private func url(_ name: String) -> URL { dir.appendingPathComponent(name) }

    private func key(_ code: UInt16, _ chars: String, in window: NSWindow) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                         windowNumber: window.windowNumber, context: nil, characters: chars, charactersIgnoringModifiers: chars,
                         isARepeat: false, keyCode: code)!
    }

    func testReturnRenamesByDefaultAndOpensWhenTheHabitSaysSo() async throws {
        let f = try await hostedTable(files: [("a.txt", 1)], folders: ["子文件夹"])
        defer { tearDownTable(f) }

        // 默认：Return = 重命名
        f.table.selectRowIndexes([f.row("a.txt")], byExtendingSelection: false)
        f.table.keyDown(with: key(36, "\r", in: f.window))
        XCTAssertEqual(f.browser.editingRename?.selectionKey, url("a.txt").selectionKey)
        f.window.makeFirstResponder(f.table)
        try await Task.sleep(nanoseconds: 100_000_000)
        f.browser.editingRename = nil

        // 习惯改成「打开」：Return 进入文件夹，不再重命名
        set("open", Habits.Key.returnKey)
        f.table.selectRowIndexes([f.row("子文件夹")], byExtendingSelection: false)
        f.table.keyDown(with: key(36, "\r", in: f.window))
        XCTAssertEqual(f.pane.current.selectionKey, url("子文件夹").selectionKey, "Return = 打开：进入了文件夹")
        XCTAssertNil(f.browser.editingRename, "没有进入重命名")
    }

    func testF2RenamesWhicheverWayReturnIsConfigured() async throws {
        let f = try await hostedTable(files: [("a.txt", 1)])
        defer { tearDownTable(f) }
        set("open", Habits.Key.returnKey)
        f.table.selectRowIndexes([f.row("a.txt")], byExtendingSelection: false)
        f.table.keyDown(with: key(120, "\u{F705}", in: f.window))
        XCTAssertEqual(f.browser.editingRename?.selectionKey, url("a.txt").selectionKey, "Return 改成打开之后，F2 是重命名的入口")
    }

    func testClickToRenameHabitControlsWhetherNameCellsAreEditableAtRest() async throws {
        let f = try await hostedTable(files: [("a.txt", 1), ("b.txt", 1)])
        defer { tearDownTable(f) }
        let col = f.table.column(withIdentifier: .init(FileColumn.name.rawValue))
        func nameField(_ name: String) -> NSTextField? {
            (f.table.view(atColumn: col, row: f.row(name), makeIfNecessary: true) as? NameCellView)?.textField
        }
        XCTAssertEqual(nameField("a.txt")?.isEditable, true, "默认开：名称格子可编辑——AppKit 自带「点已选中项的名称进入编辑」")

        set(false, Habits.Key.clickToRename)
        Habits.notifyChanged(Habits.Key.clickToRename)
        await waitUntil("格子关成不可编辑") { nameField("a.txt")?.isEditable == false }
        XCTAssertEqual(nameField("a.txt")?.isSelectable, false, "也不可选（否则点文字会选中一段）")

        // 关着的时候 Return / F2 / 菜单仍然能改名：进入编辑前临时打开
        f.table.selectRowIndexes([f.row("b.txt")], byExtendingSelection: false)
        f.table.keyDown(with: key(36, "\r", in: f.window))
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(f.browser.editingRename?.selectionKey, url("b.txt").selectionKey)
        XCTAssertTrue(f.window.firstResponder is NSTextView, "真的进入了编辑")
        XCTAssertEqual(nameField("b.txt")?.isEditable, true)

        // 结束编辑后关回去
        f.window.makeFirstResponder(f.table)
        await waitUntil("编辑结束后格子关回不可编辑") { nameField("b.txt")?.isEditable == false }

        set(true, Habits.Key.clickToRename)
        Habits.notifyChanged(Habits.Key.clickToRename)
        await waitUntil("重新打开") { nameField("a.txt")?.isEditable == true && nameField("b.txt")?.isEditable == true }
    }

    func testSizeColumnRedrawsWhenTheUnitHabitChanges() async throws {
        let f = try await hostedTable(files: [("big.bin", 2_097_152)])
        defer { tearDownTable(f) }
        let col = f.table.column(withIdentifier: .init(FileColumn.size.rawValue))
        func text() -> String? { (f.table.view(atColumn: col, row: 0, makeIfNecessary: true) as? NSTableCellView)?.textField?.stringValue }
        let before = text()
        XCTAssertNotEqual(before, "2 MB", "默认 1000 进制：2.1 MB")
        set("1024", Habits.Key.sizeUnit)
        Habits.notifyChanged(Habits.Key.sizeUnit)
        await waitUntil("大小列重画") { text() == "2 MB" }
    }

    func testHiddenFileHabitsRelistTheFolderWhenChanged() async throws {
        let f = try await hostedTable(files: [("a.txt", 1), (".DS_Store", 1)])
        defer { tearDownTable(f) }
        f.browser.setShowHidden(true)
        defer { f.browser.setShowHidden(false) }   // 写的是 Habits 之外的全局键 showHiddenFiles：还原
        await waitUntil("显示隐藏文件后仍不见 .DS_Store") { f.pane.phase == .loaded && f.pane.items.map(\.name) == ["a.txt"] }
        set(false, Habits.Key.hideDSStore)
        // 直接调这张表的处理函数，不发全局通知：整套测试里别的测试遗留的窗格也会跟着重新列目录（有的是上万项的大目录）
        f.table.coordinator?.habitsChanged(Habits.Key.hideDSStore)
        await waitUntil("关掉习惯后 .DS_Store 出现") { f.pane.items.map(\.name).sorted() == [".DS_Store", "a.txt"] }
    }
}
