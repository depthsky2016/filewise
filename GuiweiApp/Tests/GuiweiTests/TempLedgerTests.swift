import XCTest
@testable import Guiwei
import FilewiseCore

// 2026-10-06 暂存台账（G 线第 9 项，第一批复审 m1 遗留）：替换 / 大小写改名会先把原件挪到隐藏临时名，
// 崩溃、强退、断电落在两次改名之间时，原件会留在隐藏名下。台账让下次启动能发现并恢复。
// 这里验：台账本身的读写与状态判断、恢复不覆盖、引擎正常结束 / 失败回滚都销账、「被打断」的现场能被找回。
final class TempLedgerTests: XCTestCase {
    var home: URL!
    var work: URL!
    var trashDir: URL!

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("TempLedgerTests-" + UUID().uuidString)
        work = home.appendingPathComponent("work")
        trashDir = home.appendingPathComponent("FakeTrash")
        for d in [work!, trashDir!] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        setenv("FILEWISE_HOME", home.appendingPathComponent("support").path, 1)
    }

    override func tearDownWithError() throws {
        unsetenv("FILEWISE_HOME")
        try? FileManager.default.removeItem(at: home)
    }

    @discardableResult
    private func write(_ name: String, _ text: String = "x") throws -> URL {
        let url = work.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }

    private func read(_ url: URL) -> String? { (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) } }

    private func fakeTrash(fail: Bool = false) -> FileOps.TrashAction {
        let t = trashDir!
        return { url in
            if fail { throw FileOpError.failed("injected trash failure") }
            let out = t.appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: out)
            return out
        }
    }

    // MARK: 台账本身

    func testBeginAndEndRoundTripThroughTheFile() {
        XCTAssertTrue(TempLedger.pending().isEmpty)
        let a = TempLedger.begin(temp: URL(fileURLWithPath: "/x/.fw-replace-1"), original: URL(fileURLWithPath: "/x/a.txt"))
        let b = TempLedger.begin(temp: URL(fileURLWithPath: "/y/.fw-rename-2"), original: URL(fileURLWithPath: "/y/b.txt"))
        XCTAssertEqual(TempLedger.pending().map(\.original), ["/x/a.txt", "/y/b.txt"], "落盘、按登记顺序")
        TempLedger.end(a)
        XCTAssertEqual(TempLedger.pending().map(\.id), [b])
        TempLedger.end(nil); TempLedger.end("不存在的 id")
        XCTAssertEqual(TempLedger.pending().map(\.id), [b], "销一个不存在的 / nil 什么都不动")
        TempLedger.end(b)
        XCTAssertTrue(TempLedger.pending().isEmpty)
    }

    func testStateDistinguishesRestorableBlockedAndStale() throws {
        let tmp = work.appendingPathComponent(".fw-replace-x"), orig = work.appendingPathComponent("a.txt")
        func entry() -> TempLedgerEntry { TempLedgerEntry(id: "1", temp: tmp.path, original: orig.path, ts: Date()) }
        XCTAssertEqual(TempLedger.state(of: entry()), .stale, "临时名已经不在：条目作废")
        try Data("原件".utf8).write(to: tmp)
        XCTAssertEqual(TempLedger.state(of: entry()), .restorable, "临时名在、原路径空着")
        try Data("后来放的".utf8).write(to: orig)
        XCTAssertEqual(TempLedger.state(of: entry()), .blocked, "原路径被占用：不能自动恢复")
    }

    func testRestoreMovesTheOriginalBackAndNeverOverwrites() throws {
        let tmp = work.appendingPathComponent(".fw-replace-x"), orig = work.appendingPathComponent("a.txt")
        try Data("我的原件".utf8).write(to: tmp)
        let id = TempLedger.begin(temp: tmp, original: orig)
        let entry = try XCTUnwrap(TempLedger.pending().first { $0.id == id })

        // 原路径被占了：恢复失败、两边文件都不动、条目留着
        try Data("别人放的".utf8).write(to: orig)
        guard case .failure = TempLedger.restore(entry) else { return XCTFail("占用时不能恢复") }
        XCTAssertEqual(read(orig), "别人放的"); XCTAssertEqual(read(tmp), "我的原件")
        XCTAssertEqual(TempLedger.pending().count, 1)

        // 腾出来再恢复：移回、销账
        try FileManager.default.removeItem(at: orig)
        guard case .success(let back) = TempLedger.restore(entry) else { return XCTFail("应该恢复成功") }
        XCTAssertEqual(back.path, orig.path)
        XCTAssertEqual(read(orig), "我的原件")
        XCTAssertFalse(FileManager.default.fileExists(atPath: tmp.path))
        XCTAssertTrue(TempLedger.pending().isEmpty)
    }

    // MARK: 引擎：正常结束 / 回滚都销账

    func testReplaceByRenameLeavesNoLedgerEntryAfterSuccess() throws {
        let dst = work.appendingPathComponent("dst"), src = work.appendingPathComponent("src")
        for d in [dst, src] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        try Data("旧".utf8).write(to: dst.appendingPathComponent("a.txt"))
        let new = src.appendingPathComponent("a.txt"); try Data("新".utf8).write(to: new)
        let plan = FileOps.planTransfer([new], into: dst, mode: .move)
        let out = FileOps.runTransfer(plan.entries, mode: .move, resolution: ConflictResolution(applyAll: .replace), trash: fakeTrash())
        XCTAssertTrue(out.failures.isEmpty, "\(out.failures)")
        XCTAssertEqual(read(dst.appendingPathComponent("a.txt")), "新")
        XCTAssertTrue(TempLedger.pending().isEmpty, "同卷移动替换走完：台账里没有残留")
    }

    func testReplaceThatRollsBackAlsoClearsTheLedger() throws {
        let dst = work.appendingPathComponent("dst"), src = work.appendingPathComponent("src")
        for d in [dst, src] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        let old = dst.appendingPathComponent("a.txt"); try Data("旧".utf8).write(to: old)
        let new = src.appendingPathComponent("a.txt"); try Data("新".utf8).write(to: new)
        let plan = FileOps.planTransfer([new], into: dst, mode: .move)
        let out = FileOps.runTransfer(plan.entries, mode: .move, resolution: ConflictResolution(applyAll: .replace), trash: fakeTrash(fail: true))
        XCTAssertEqual(out.failures.count, 1, "废纸篓失败：整项失败")
        XCTAssertEqual(read(new), "新", "回滚：源回到原位")
        XCTAssertEqual(read(old), "旧")
        XCTAssertTrue(TempLedger.pending().isEmpty, "回滚成功就销账")
    }

    func testCaseOnlyRenameLeavesNoLedgerEntry() throws {
        let f = try write("readme.md")
        _ = try FileOps.renameItem(f, to: "README.md")
        XCTAssertTrue(TempLedger.pending().isEmpty)
    }

    // MARK: 「被打断」的现场能被找回

    func testAnInterruptedReplaceCanBeRecoveredFromTheLedger() throws {
        // 模拟 replace 在「原件已暂存、还没换位」时进程被杀：台账里有条目，原件在隐藏名下，原路径是空的
        let src = try write("要替换进去的.txt", "我的原件")
        let tmp = work.appendingPathComponent(".fw-replace-" + UUID().uuidString)
        TempLedger.begin(temp: tmp, original: src)
        try FileOps.moveNoClobber(src, tmp)
        XCTAssertFalse(FileManager.default.fileExists(atPath: src.path), "用户眼里文件不见了")

        // 「下次启动」：只靠台账 + 磁盘现状就能判断并恢复
        let entry = try XCTUnwrap(TempLedger.pending().first)
        XCTAssertEqual(TempLedger.state(of: entry), .restorable)
        guard case .success = TempLedger.restore(entry) else { return XCTFail("应当恢复") }
        XCTAssertEqual(read(src), "我的原件", "原件完整地回到了原路径")
        XCTAssertTrue(TempLedger.pending().isEmpty)
    }
}
