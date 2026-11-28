import XCTest
@testable import Guiwei

// 地址栏 / 前往文件夹落到窗格导航上的行为：文件路径 → 父文件夹 + 选中；不存在 → 不动；同夹不重复记历史。
@MainActor
final class AddressNavigationTests: XCTestCase {
    var home: URL!
    var folder: URL!
    var s: BrowserState!

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("AddressNavigationTests-" + UUID().uuidString)
        folder = home.appendingPathComponent("folder")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("sub"), withIntermediateDirectories: true)
        for n in ["a.txt", "b 中文.txt"] { try Data("x".utf8).write(to: folder.appendingPathComponent(n)) }
        setenv("FILEWISE_HOME", home.appendingPathComponent("support").path, 1)   // 收藏 / 最近访问不碰真实数据
        s = BrowserState()
        s.panes = [PaneState(home, owner: s)]
    }
    override func tearDownWithError() throws {
        for t in s?.allTabs ?? [] { t.shutDown() }   // 先停监听、作废列举，再删临时目录：泄漏的窗格会回退到系统临时目录并一直监听它（复审 4 #1）
        s = nil
        try? FileManager.default.removeItem(at: home)
        unsetenv("FILEWISE_HOME")
    }

    private func waitListed(_ pane: PaneState, count: Int) async throws {
        for _ in 0..<200 where pane.items.count != count { try await Task.sleep(nanoseconds: 10_000_000) }
    }

    func testFilePathGoesToParentAndSelectsIt() async throws {
        let file = folder.appendingPathComponent("b 中文.txt")
        XCTAssertTrue(s.goToPath(file.path))
        try await waitListed(s.activePane, count: 3)
        XCTAssertEqual(s.activePane.current.path, folder.path)
        XCTAssertEqual(s.selection.map { $0.lastPathComponent }, ["b 中文.txt"])
    }

    func testRelativeFolderAndHistory() async throws {
        XCTAssertTrue(s.goToPath(folder.path))
        try await waitListed(s.activePane, count: 3)
        XCTAssertTrue(s.goToPath("sub"))                      // 相对当前文件夹
        XCTAssertEqual(s.activePane.current.lastPathComponent, "sub")
        XCTAssertTrue(s.goToPath(".."))
        XCTAssertEqual(s.activePane.current.path, folder.path)
        XCTAssertEqual(s.activePane.back.count, 3, "home → folder → sub → folder，三条后退历史")
    }

    func testGoingToCurrentFolderDoesNotDuplicateHistory() async throws {
        XCTAssertTrue(s.goToPath(folder.path))
        let before = s.activePane.back.count
        XCTAssertTrue(s.goToPath(folder.path + "/"))          // 带结尾斜杠
        XCTAssertTrue(s.goToPath("."))
        XCTAssertEqual(s.activePane.back.count, before, "回车前往当前所在文件夹不该多记历史")
    }

    func testNotFoundStaysPut() throws {
        XCTAssertTrue(s.goToPath(folder.path))
        let cur = s.activePane.current
        XCTAssertFalse(s.goToPath(folder.path + "/不存在"))
        XCTAssertEqual(s.activePane.current, cur)
        XCTAssertFalse(s.status.isEmpty, "失败要在状态栏留一句话（语言随系统，不比对文案）")
        XCTAssertFalse(s.goTo(.empty))
    }

    func testGoToTargetsGivenPane() async throws {
        s.panes.append(PaneState(home, owner: s))
        let second = s.panes[1]
        XCTAssertTrue(s.goTo(.folder(folder), in: second))
        try await waitListed(second, count: 3)
        XCTAssertEqual(second.current.path, folder.path)
        XCTAssertEqual(s.panes[0].current.path, home.standardizedFileURL.path, "只动指定的窗格")
    }

    func testShowHiddenIsPersisted() {
        let key = kShowHiddenKey
        let saved = UserDefaults.standard.object(forKey: key)
        defer { if let saved { UserDefaults.standard.set(saved, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) } }
        s.setShowHidden(true)
        XCTAssertTrue(s.showHidden)
        XCTAssertTrue(UserDefaults.standard.bool(forKey: key))
        s.setShowHidden(false)
        XCTAssertFalse(UserDefaults.standard.bool(forKey: key))
    }
}
