import XCTest
@testable import Guiwei
import FilewiseCore

// 2026-10-06 放回原处（G 线）：只有 Filewise 自己移进废纸篓的项才知道原路径（撤销日志）；
// 原位置被占用走冲突处置；原来所在的文件夹没了列为失败；不是 Filewise 删的项说明原因、不乱放。
// 废纸篓用 <临时目录>/.Trash 里的替身（登记进 FileOps.extraTrashRoots，isInTrash 才认——复审 G-10 起只认真正的废纸篓），不碰真实废纸篓。
@MainActor
final class PutBackTests: XCTestCase {
    private var telemetryWasEnabled = true
    var home: URL!
    var work: URL!
    var trash: URL!

    override func setUpWithError() throws {
        telemetryWasEnabled = Telemetry.isEnabled
        Telemetry.isEnabled = false
        home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("PutBackTests-" + UUID().uuidString)
        work = home.appendingPathComponent("work")
        trash = home.appendingPathComponent(".Trash")
        for d in [work!, trash!] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        setenv("FILEWISE_HOME", home.appendingPathComponent("support").path, 1)
        FileOps.extraTrashRoots = [trash]
    }

    override func tearDownWithError() throws {
        FileOps.extraTrashRoots = []
        Telemetry.isEnabled = telemetryWasEnabled
        unsetenv("FILEWISE_HOME")
        try? FileManager.default.removeItem(at: home)
    }

    // MARK: 小工具

    @discardableResult
    private func write(_ name: String, _ text: String = "x", in folder: URL? = nil) throws -> URL {
        let url = (folder ?? work).appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return url
    }

    private func read(_ url: URL) -> String? { (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) } }

    private func names(_ folder: URL) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }

    /// 把项目移进替身废纸篓（落点 .Trash/<名字>，重名加编号，像真的废纸篓一样）
    private func fakeTrash() -> FileOps.TrashAction {
        let t = trash!
        return { url in
            let out = FileOps.collisionFree(t, url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: out)
            return out
        }
    }

    /// 像 BrowserState.trash 那样：移进废纸篓 + 把结果记进撤销日志。返回废纸篓里的新位置。
    @discardableResult
    private func trashAndRecord(_ urls: [URL], journal: UndoJournal? = nil) throws -> [URL] {
        let out = FileOps.runTrash(urls, trash: fakeTrash())
        let p = try XCTUnwrap(FileOps.undoPayload(out.actions, preferred: .trash))
        XCTAssertNotNil((journal ?? .shared).recordApplied(name: "移到废纸篓", kind: p.kind, pairs: p.pairs, steps: p.steps, collabTxID: nil))
        return out.completed
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 5, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { XCTFail("等待超时：\(what)"); return }
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
    }

    // MARK: 认不认得出「是不是 Filewise 移进去的」

    func testIsInTrashRecognizesHomeAndExternalVolumeTrashes() {
        XCTAssertTrue(FileOps.isInTrash(URL(fileURLWithPath: "/Users/a/.Trash/x.txt")))
        XCTAssertTrue(FileOps.isInTrash(URL(fileURLWithPath: "/Users/a/.Trash/dir/y.txt")))
        XCTAssertTrue(FileOps.isInTrash(URL(fileURLWithPath: "/Volumes/U/.Trashes/501/x.txt")))
        XCTAssertFalse(FileOps.isInTrash(URL(fileURLWithPath: "/Users/a/.Trash")), "废纸篓文件夹本身不算（里面的项才算）")
        XCTAssertFalse(FileOps.isInTrash(URL(fileURLWithPath: "/Volumes/U/.Trashes")))
        // 「不能往废纸篓里新建 / 粘贴」要的判断：文件夹本身和里面都算
        XCTAssertTrue(FileOps.isTrashLocation(URL(fileURLWithPath: "/Users/a/.Trash")))
        XCTAssertTrue(FileOps.isTrashLocation(URL(fileURLWithPath: "/Volumes/U/.Trashes/501")))
        XCTAssertTrue(FileOps.isTrashLocation(URL(fileURLWithPath: "/Users/a/.Trash/dir")))
        XCTAssertFalse(FileOps.isTrashLocation(URL(fileURLWithPath: "/Users/a/Documents")))
        XCTAssertFalse(FileOps.isInTrash(URL(fileURLWithPath: "/Users/a/Documents/x.txt")))
    }

    func testOriginIsFoundForItemsFilewiseTrashedAndNotForOthers() throws {
        let journal = UndoJournal()
        let a = try write("a.txt", "A"), b = try write("b.txt", "B")
        let trashed = try trashAndRecord([a, b], journal: journal)
        let stranger = try write("别人删的.txt", in: trash)   // 访达或别的 App 放进去的

        let origins = UndoJournal.trashOrigins(in: journal.readAll(), for: trashed + [stranger])
        XCTAssertEqual(origins[trashed[0]]?.path, a.path)
        XCTAssertEqual(origins[trashed[1]]?.path, b.path)
        XCTAssertNil(origins[stranger], "记录里没有的，不知道原位置，绝不猜")
    }

    func testAnUndoneTrashRecordIsNoLongerAnOrigin() throws {
        // 撤销过的记录：废纸篓里那个路径上现在的东西已经是别的了
        let pair = UndoPair(from: work.appendingPathComponent("a.txt").path, to: trash.appendingPathComponent("a.txt").path)
        let applied = UndoJournalEntry(v: 2, id: "x", event: "applied", name: "移到废纸篓", kind: .trash, pairs: [pair], ts: Date(), collabTxID: nil, skipped: nil)
        let undone = UndoJournalEntry(v: 2, id: "x", event: "undone", name: "移到废纸篓", kind: .trash, pairs: [pair], ts: Date(), collabTxID: nil, skipped: nil)
        let url = trash.appendingPathComponent("a.txt")
        // 没有身份的旧式记录要核对放进废纸篓的时间（复审 G-6）：这里让它早于记录，只验「撤销过的不算」
        let early: (URL) -> Date? = { _ in .distantPast }
        XCTAssertEqual(UndoJournal.trashOrigins(in: [applied], for: [url], identity: { _ in nil }, addedDate: early).count, 1)
        XCTAssertTrue(UndoJournal.trashOrigins(in: [applied, undone], for: [url], identity: { _ in nil }, addedDate: early).isEmpty)
    }

    func testSameTrashPathReusedByAnotherFileIsNotMistakenForOurRecord() throws {
        // 我们移进去过 a.txt → 用户清空废纸篓 → 访达又把另一个文件夹里的 a.txt 放进同一个废纸篓路径
        let journal = UndoJournal()
        let a = try write("a.txt", "我们的")
        let trashed = try trashAndRecord([a], journal: journal)[0]
        try FileManager.default.removeItem(at: trashed)                 // 清空废纸篓
        let other = try write("a.txt", "别人的", in: home.appendingPathComponent("elsewhere"))
        try FileManager.default.moveItem(at: other, to: trashed)        // 访达放进同名文件
        XCTAssertTrue(UndoJournal.trashOrigins(in: journal.readAll(), for: [trashed]).isEmpty,
                      "身份（设备号 + inode）对不上：不能把它放到我们记录里的原位置")
    }

    func testReplacedOldFilesInCompoundRecordsAreAlsoRecoverable() throws {
        // 「替换」把旧文件移进废纸篓：复合记录里的 trash 步骤同样能查到原位置
        let dest = work.appendingPathComponent("dst")
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        let old = try write("a.txt", "旧", in: dest)
        let new = try write("a.txt", "新", in: work.appendingPathComponent("src"))
        let plan = FileOps.planTransfer([new], into: dest, mode: .copy)
        let out = FileOps.runTransfer(plan.entries, mode: .copy, resolution: ConflictResolution(applyAll: .replace), trash: fakeTrash())
        let journal = UndoJournal()
        let p = try XCTUnwrap(FileOps.undoPayload(out.actions, preferred: .copy))
        XCTAssertNotNil(p.steps, "替换是复合记录")
        journal.recordApplied(name: "粘贴", kind: p.kind, pairs: p.pairs, steps: p.steps, collabTxID: nil)
        let inTrash = try XCTUnwrap(try FileManager.default.contentsOfDirectory(at: trash, includingPropertiesForKeys: nil).first)
        XCTAssertEqual(read(inTrash), "旧")
        XCTAssertEqual(UndoJournal.trashOrigins(in: journal.readAll(), for: [inTrash])[inTrash]?.path, old.path)
    }

    func testLaterRecordWinsWhenTheSameTrashPathIsRecordedTwice() throws {
        let t = trash.appendingPathComponent("a.txt")
        func entry(_ id: String, from: String) -> UndoJournalEntry {
            UndoJournalEntry(v: 2, id: id, event: "applied", name: "移到废纸篓", kind: .trash,
                             pairs: [UndoPair(from: from, to: t.path)], ts: Date(), collabTxID: nil, skipped: nil)
        }
        let r = UndoJournal.trashOrigins(in: [entry("1", from: "/old/a.txt"), entry("2", from: "/new/a.txt")], for: [t], identity: { _ in nil },
                                         addedDate: { _ in .distantPast })
        XCTAssertEqual(r[t]?.path, "/new/a.txt")
    }

    // MARK: 规划

    func testPlanPutBackSplitsKnownMissingParentAndUnknown() throws {
        let a = try write("a.txt")
        let gone = try write("gone/b.txt")
        let trashed = try trashAndRecord([a, gone])
        let stranger = try write("c.txt", in: trash)
        try FileManager.default.removeItem(at: gone.deletingLastPathComponent())   // b 原来所在的文件夹没了
        let origins = UndoJournal.shared.originsOfTrashed(trashed + [stranger])
        let plan = FileOps.planPutBack(trashed + [stranger], origins: origins)
        XCTAssertEqual(plan.entries.map(\.destination.path), [a.path])
        XCTAssertEqual(plan.entries.first?.source, trashed[0])
        XCTAssertEqual(plan.failures.map(\.url), [trashed[1]])
        XCTAssertTrue(plan.failures[0].reason.contains("gone"), "失败原因点名那个不在了的文件夹：\(plan.failures[0].reason)")
        XCTAssertEqual(plan.unknown, [stranger])
    }

    func testPutBackMovesToTheOriginalNameNotTheNumberedTrashName() throws {
        // 废纸篓里重名会加编号（a 2.txt），放回去要用原名
        let a1 = try write("a.txt", "第一个", in: work.appendingPathComponent("p1"))
        let a2 = try write("a.txt", "第二个", in: work.appendingPathComponent("p2"))
        let trashed = try trashAndRecord([a1, a2])
        XCTAssertEqual(names(trash), ["a 2.txt", "a.txt"])
        let plan = FileOps.planPutBack(trashed, origins: UndoJournal.shared.originsOfTrashed(trashed))
        XCTAssertTrue(plan.failures.isEmpty); XCTAssertTrue(plan.unknown.isEmpty)
        let out = FileOps.runTransfer(plan.entries, mode: .move, trash: fakeTrash())
        XCTAssertTrue(out.failures.isEmpty, "\(out.failures)")
        XCTAssertEqual(read(a1), "第一个"); XCTAssertEqual(read(a2), "第二个")
        XCTAssertEqual(names(trash), [])
    }

    func testOccupiedOriginalGoesThroughConflictHandling() throws {
        let a = try write("a.txt", "旧位置的内容")
        let trashed = try trashAndRecord([a])
        try write("a.txt", "后来新放的")   // 原位置被占用
        let plan = FileOps.planPutBack(trashed, origins: UndoJournal.shared.originsOfTrashed(trashed))
        let conflicts = FileOps.scanConflicts(plan.entries)
        XCTAssertEqual(conflicts.count, 1, "原位置被占用 = 冲突窗口")
        // 保留两者：两份都在
        let out = FileOps.runTransfer(plan.entries, mode: .move, resolution: ConflictResolution(applyAll: .keepBoth), trash: fakeTrash())
        XCTAssertTrue(out.failures.isEmpty)
        XCTAssertEqual(read(work.appendingPathComponent("a.txt")), "后来新放的", "不覆盖")
        XCTAssertEqual(read(work.appendingPathComponent("a 2.txt")), "旧位置的内容")
    }

    // MARK: 命令（接线）

    func testPutBackCommandRestoresFilesAndTheMoveBackIsUndoable() async throws {
        let a = try write("a.txt", "A"), b = try write("b.txt", "B")
        let trashed = try trashAndRecord([a, b])
        let browser = BrowserState()
        let pane = PaneState(trash, owner: browser)
        browser.panes = [pane]; pane.phase = .loaded

        browser.putBack(trashed)
        await waitUntil("两个文件都放回") { FileManager.default.fileExists(atPath: a.path) && FileManager.default.fileExists(atPath: b.path) }
        XCTAssertEqual(read(a), "A"); XCTAssertEqual(read(b), "B")
        XCTAssertEqual(names(trash), [])
        await waitUntil("撤销记录") { UndoJournal.shared.latestUndoable()?.name == L("放回原处") }
        // 撤销 = 再移回废纸篓
        let rec = try XCTUnwrap(UndoJournal.shared.latestUndoable())
        XCTAssertEqual(rec.kind, .move)
        let r = UndoJournal.performReverse(rec, trashAction: { _ in XCTFail("放回原处的撤销是移回，不走废纸篓动作") })
        XCTAssertEqual(r.done, 2)
        XCTAssertEqual(names(trash), ["a.txt", "b.txt"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: a.path))
    }

    func testPutBackCommandIgnoresItemsOutsideTheTrash() async throws {
        let a = try write("a.txt")
        let browser = BrowserState()
        let pane = PaneState(work, owner: browser)
        browser.panes = [pane]; pane.phase = .loaded
        browser.putBack([a])
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(FileManager.default.fileExists(atPath: a.path), "不在废纸篓里的什么都不动")
    }

    func testPutBackReportsAMissingOriginalFolderInsteadOfRecreatingIt() async throws {
        let b = try write("gone/b.txt")
        let trashed = try trashAndRecord([b])
        try FileManager.default.removeItem(at: b.deletingLastPathComponent())
        let browser = BrowserState()
        let pane = PaneState(trash, owner: browser)
        browser.panes = [pane]; pane.phase = .loaded
        browser.putBack(trashed)
        await waitUntil("失败汇总") { browser.taskReport != nil }
        XCTAssertEqual(browser.taskReport?.failures.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: b.deletingLastPathComponent().path), "不替用户重建文件夹")
        XCTAssertEqual(names(trash), ["b.txt"], "文件还在废纸篓里")
    }
}
