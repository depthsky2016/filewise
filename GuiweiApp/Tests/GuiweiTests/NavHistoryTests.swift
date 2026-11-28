import XCTest
@testable import Guiwei

// 后退 / 前进历史菜单：跳多步后 back / forward 栈要和「连按 N 次后退」完全一致。
@MainActor
final class NavHistoryTests: XCTestCase {
    private func u(_ n: String) -> URL { URL(fileURLWithPath: "/t/" + n) }

    func testJumpBackOneStepEqualsNormalGoBack() {
        var h = NavHistory(back: [u("a"), u("b")], forward: [])
        XCTAssertEqual(h.jumpBack(1, from: u("c")), u("b"))
        XCTAssertEqual(h.back, [u("a")])
        XCTAssertEqual(h.forward, [u("c")])
    }

    func testJumpBackManyStepsKeepsSkippedItemsForwardInOrder() {
        // 访问顺序 a b c d，当前在 e
        var h = NavHistory(back: [u("a"), u("b"), u("c"), u("d")], forward: [])
        XCTAssertEqual(h.jumpBack(3, from: u("e")), u("b"))
        XCTAssertEqual(h.back, [u("a")])
        // 栈顶是离新位置最近的 c，再往前依次 d、e
        XCTAssertEqual(h.forward, [u("e"), u("d"), u("c")])
        // 之后连续「前进」要依次回到 c、d、e
        XCTAssertEqual(h.jumpForward(1, from: u("b")), u("c"))
        XCTAssertEqual(h.jumpForward(1, from: u("c")), u("d"))
        XCTAssertEqual(h.jumpForward(1, from: u("d")), u("e"))
        XCTAssertEqual(h.back, [u("a"), u("b"), u("c"), u("d")], "走回终点后 back 与最初完全一致")
        XCTAssertTrue(h.forward.isEmpty)
    }

    func testJumpForwardManySteps() {
        // 当前在 a，前进栈（栈顶最近）：d c b → 依次可前进到 b c d
        var h = NavHistory(back: [], forward: [u("d"), u("c"), u("b")])
        XCTAssertEqual(h.jumpForward(3, from: u("a")), u("d"))
        XCTAssertEqual(h.back, [u("a"), u("b"), u("c")])
        XCTAssertTrue(h.forward.isEmpty)
        // 再连按后退：c b a
        XCTAssertEqual(h.jumpBack(1, from: u("d")), u("c"))
        XCTAssertEqual(h.jumpBack(1, from: u("c")), u("b"))
        XCTAssertEqual(h.jumpBack(1, from: u("b")), u("a"))
    }

    func testJumpOutOfRangeDoesNothing() {
        var h = NavHistory(back: [u("a")], forward: [u("z")])
        XCTAssertNil(h.jumpBack(0, from: u("c")))
        XCTAssertNil(h.jumpBack(2, from: u("c")))
        XCTAssertNil(h.jumpForward(2, from: u("c")))
        XCTAssertEqual(h, NavHistory(back: [u("a")], forward: [u("z")]))
    }

    func testMenuListsMostRecentFirstAndCapsAt15() {
        let back = (0..<20).map { u("f\($0)") }
        let h = NavHistory(back: back, forward: [u("x"), u("y")])
        XCTAssertEqual(h.backMenu.count, 15)
        XCTAssertEqual(h.backMenu.first, u("f19"))
        XCTAssertEqual(h.backMenu.last, u("f5"))
        XCTAssertEqual(h.forwardMenu, [u("y"), u("x")])
        // 菜单第 i 项 = jumpBack(i)
        var g = h
        XCTAssertEqual(g.jumpBack(15, from: u("cur")), h.backMenu[14])
    }

    // 接到真实 PaneState：跳转后 current / back / forward 正确
    func testPaneStateJumpBackAndForward() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("NavHistoryTests-" + UUID().uuidString)
        setenv("FILEWISE_HOME", home.appendingPathComponent("support").path, 1)
        defer { unsetenv("FILEWISE_HOME"); try? FileManager.default.removeItem(at: home) }
        let names = ["a", "b", "c", "d"]
        for n in names { try FileManager.default.createDirectory(at: home.appendingPathComponent(n), withIntermediateDirectories: true) }
        let pane = PaneState(home, owner: nil)
        for n in names { pane.navigate(to: home.appendingPathComponent(n)) }     // home → a → b → c → d
        XCTAssertEqual(pane.current.lastPathComponent, "d")
        XCTAssertEqual(pane.back.map { $0.lastPathComponent }.suffix(3), ["a", "b", "c"])

        pane.jumpBack(3)                                                         // 一步跳回 a
        XCTAssertEqual(pane.current.lastPathComponent, "a")
        XCTAssertEqual(pane.forward.map { $0.lastPathComponent }, ["d", "c", "b"])
        XCTAssertTrue(pane.canForward)

        pane.goForward()                                                         // 普通前进走到 b
        XCTAssertEqual(pane.current.lastPathComponent, "b")
        pane.jumpForward(2)                                                      // 再一步跳到 d
        XCTAssertEqual(pane.current.lastPathComponent, "d")
        XCTAssertTrue(pane.forward.isEmpty)
        XCTAssertEqual(pane.back.map { $0.lastPathComponent }.suffix(3), ["a", "b", "c"], "跳过的 c 回到 back 栈顶")
    }

    // MARK: 全选 / 反向选择

    func testSelectAllAndInvertRespectFilter() {
        let pane = PaneState(URL(fileURLWithPath: "/t"), owner: nil)
        func item(_ n: String) -> FileItem {
            FileItem(url: URL(fileURLWithPath: "/t/" + n), name: n, isDir: false, size: 1, modified: Date(), created: Date())
        }
        pane.items = [item("a.txt"), item("b.txt"), item("c.png")]
        pane.selectAll()
        XCTAssertEqual(pane.selection.count, 3)
        pane.selection = [URL(fileURLWithPath: "/t/a.txt")]
        pane.invertSelection()
        XCTAssertEqual(Set(pane.selection.map { $0.lastPathComponent }), ["b.txt", "c.png"])
        pane.invertSelection()
        XCTAssertEqual(Set(pane.selection.map { $0.lastPathComponent }), ["a.txt"])
        // 筛选后只对看得见的条目生效
        pane.filterText = ".txt"
        pane.selectAll()
        XCTAssertEqual(Set(pane.selection.map { $0.lastPathComponent }), ["a.txt", "b.txt"])
    }
}
