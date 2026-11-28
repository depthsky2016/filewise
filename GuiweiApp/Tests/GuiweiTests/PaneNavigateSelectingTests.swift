import XCTest
@testable import Guiwei

// 「导航并选中」：navigate 会异步重列目录并清空选中，待选中项必须等列表落地后再应用。
// 修复前「定位」/「在访达中显示」进到父目录后文件没被选中（审计 9.4）。
@MainActor
final class PaneNavigateSelectingTests: XCTestCase {
    var home: URL!

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("PaneNavigateSelectingTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: home.appendingPathComponent("folder"), withIntermediateDirectories: true)
        setenv("FILEWISE_HOME", home.appendingPathComponent("support").path, 1)
    }
    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: home)
        unsetenv("FILEWISE_HOME")
    }

    func testNavigateSelectingAppliesAfterListing() async throws {
        let folder = home.appendingPathComponent("folder")
        let target = folder.appendingPathComponent("b.txt")
        for n in ["a.txt", "b.txt", "c.txt"] { try Data("x".utf8).write(to: folder.appendingPathComponent(n)) }
        let pane = PaneState(home, owner: nil)
        pane.navigate(to: folder, selecting: [target])
        for _ in 0..<100 where pane.items.isEmpty { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(pane.items.count, 3)
        XCTAssertEqual(pane.selection.map { $0.lastPathComponent }, ["b.txt"])
        XCTAssertTrue(pane.pendingSelection.isEmpty)
    }

    /// 外部交来的 URL 是 /private/var/… 的写法、列表里是 /var/…（或反过来）：按路径键匹配，照样选中
    func testNavigateSelectingMatchesPrivateAliasPaths() async throws {
        let folder = home.appendingPathComponent("folder")
        try Data("x".utf8).write(to: folder.appendingPathComponent("b.txt"))
        let resolved = folder.resolvingSymlinksInPath()
        try XCTSkipIf(resolved.path == folder.path, "临时目录不经符号链接，本机构造不出两种写法")
        let pane = PaneState(home, owner: nil)
        pane.navigate(to: folder, selecting: [resolved.appendingPathComponent("b.txt")])
        for _ in 0..<100 where pane.items.isEmpty { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(pane.selection.map { $0.lastPathComponent }, ["b.txt"])
    }

    /// 已经在这个文件夹、文件就在列表里：locate 直接选中，不重列（phase 仍是 loaded、items 原样）
    func testLocateInCurrentFolderSelectsWithoutRelisting() async throws {
        let folder = home.appendingPathComponent("folder")
        for n in ["a.txt", "b.txt"] { try Data("x".utf8).write(to: folder.appendingPathComponent(n)) }
        let b = BrowserState()
        let pane = PaneState(home, owner: b)
        b.panes = [pane]
        pane.navigate(to: folder)
        for _ in 0..<100 where pane.items.isEmpty { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(pane.items.count, 2)
        let before = pane.items
        b.locate([folder.appendingPathComponent("b.txt")], in: folder)
        XCTAssertEqual(pane.selection.map { $0.lastPathComponent }, ["b.txt"])
        XCTAssertEqual(pane.items, before, "不该重列")
        XCTAssertTrue(pane.pendingSelection.isEmpty)
    }

    /// 文件还不在列表里（刚下载完就被「在访达中显示」）：locate 走重列，列表落地后选中
    func testLocateMissingItemRelistsThenSelects() async throws {
        let folder = home.appendingPathComponent("folder")
        try Data("x".utf8).write(to: folder.appendingPathComponent("a.txt"))
        let b = BrowserState()
        let pane = PaneState(home, owner: b)
        b.panes = [pane]
        pane.navigate(to: folder)
        for _ in 0..<100 where pane.items.isEmpty { try await Task.sleep(nanoseconds: 20_000_000) }
        let fresh = folder.appendingPathComponent("new.txt")
        try Data("x".utf8).write(to: fresh)
        b.locate([fresh], in: folder)
        for _ in 0..<100 where pane.selection.isEmpty { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(pane.selection.map { $0.lastPathComponent }, ["new.txt"])
    }
}
