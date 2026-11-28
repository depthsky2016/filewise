import XCTest
@testable import Guiwei
import FilewiseCore

// v0.7.1 A 回归：撤销合一——持久日志是 GUI 撤销的唯一事实源 + 唯一执行源。
// 全程用 FILEWISE_HOME 指向临时目录隔离（同 CollaborationCoreTests 的手法），不碰真实
// Application Support 目录；trashAction 全程注入替身，不碰真实废纸篓（方案第二节 1 条硬性要求）。
final class UndoJournalTests: XCTestCase {
    var home: URL!
    var workDir: URL!

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("UndoJournalTests-" + UUID().uuidString)
        workDir = home.appendingPathComponent("files")
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        setenv("FILEWISE_HOME", home.path, 1)
    }

    override func tearDownWithError() throws {
        unsetenv("FILEWISE_HOME")
        try? FileManager.default.removeItem(at: home)
    }

    // MARK: 折叠状态

    func testFoldKeepsLatestEventPerID() {
        let pair = UndoPair(from: "/a", to: "/b")
        let applied = UndoJournalEntry(v: 2, id: "x", event: "applied", name: "移动", kind: .move,
                                        pairs: [pair], ts: Date(timeIntervalSince1970: 1), collabTxID: nil, skipped: nil)
        let undone = UndoJournalEntry(v: 2, id: "x", event: "undone", name: "移动", kind: .move,
                                       pairs: [pair], ts: Date(timeIntervalSince1970: 2), collabTxID: nil, skipped: nil)
        let folded = UndoJournal.fold([applied, undone])
        XCTAssertEqual(folded.count, 1)
        XCTAssertEqual(folded["x"]?.event, "undone", "同一 id 后写的事件必须覆盖先写的")
    }

    func testFoldKeepsDistinctIDsIndependent() {
        let a = UndoJournalEntry(v: 2, id: "a", event: "applied", name: "移动", kind: .move,
                                  pairs: [], ts: Date(), collabTxID: nil, skipped: nil)
        let b = UndoJournalEntry(v: 2, id: "b", event: "undone", name: "重命名", kind: .rename,
                                  pairs: [], ts: Date(), collabTxID: nil, skipped: nil)
        let folded = UndoJournal.fold([a, b])
        XCTAssertEqual(folded["a"]?.event, "applied")
        XCTAssertEqual(folded["b"]?.event, "undone")
    }

    // MARK: recordApplied / latestUndoable

    func testLatestUndoablePicksMostRecentAppliedRecord() async throws {
        let journal = await UndoJournal()
        let a = workDir.appendingPathComponent("a.txt")
        let b = workDir.appendingPathComponent("b.txt")
        let id1 = await journal.recordApplied(name: "第一步", kind: .move, pairs: [(from: a, to: a)], collabTxID: nil)
        let id2 = await journal.recordApplied(name: "第二步", kind: .move, pairs: [(from: b, to: b)], collabTxID: nil)
        await journal.flushForTesting()
        XCTAssertNotNil(id1); XCTAssertNotNil(id2)
        let latest = await journal.latestUndoable()
        XCTAssertEqual(latest?.id, id2)
        let name = await journal.undoName
        let canUndo = await journal.canUndo
        XCTAssertEqual(name, "第二步")
        XCTAssertTrue(canUndo)
    }

    func testRecordAppliedIgnoresEmptyPairs() async throws {
        let journal = await UndoJournal()
        let id = await journal.recordApplied(name: "空操作", kind: .move, pairs: [], collabTxID: nil)
        XCTAssertNil(id, "没有路径对的记录没有意义，不该写日志")
        await journal.flushForTesting()
        let canUndo = await journal.canUndo
        XCTAssertFalse(canUndo)
    }

    // MARK: move / rename / trash 反向移动

    func testPerformReverseMovesBackForMoveRenameAndTrashKinds() throws {
        for kind: UndoKind in [.move, .rename, .trash] {
            let from = workDir.appendingPathComponent("\(kind.rawValue)-orig.txt")
            let to = workDir.appendingPathComponent("\(kind.rawValue)-current.txt")
            try Data("hello".utf8).write(to: to)

            let record = UndoableRecord(id: "r-\(kind.rawValue)", name: "测试", kind: kind, pairs: [(from: from, to: to)], collabTxID: nil)
            let (done, skipped) = UndoJournal.performReverse(record, trashAction: { _ in
                XCTFail("\(kind) 不该调用 trashAction")
            })
            XCTAssertEqual(done, 1, "\(kind) 应该成功反向一对")
            XCTAssertTrue(skipped.isEmpty)
            XCTAssertTrue(FileManager.default.fileExists(atPath: from.path), "\(kind) 撤销后文件应回到 from")
            XCTAssertFalse(FileManager.default.fileExists(atPath: to.path), "\(kind) 撤销后 to 不该再有文件")
        }
    }

    // MARK: copy 走注入的 trash

    func testPerformReverseCopyUsesInjectedTrashActionNotRealTrash() throws {
        let copy = workDir.appendingPathComponent("dup.txt")
        try Data("dup".utf8).write(to: copy)
        var trashedPaths: [String] = []

        let record = UndoableRecord(id: "r-copy", name: "重复", kind: .copy,
                                     pairs: [(from: workDir.appendingPathComponent("irrelevant.txt"), to: copy)], collabTxID: nil)
        let (done, skipped) = UndoJournal.performReverse(record, trashAction: { url in
            trashedPaths.append(url.path)
            try FileManager.default.removeItem(at: url)   // 替身：模拟"进了假废纸篓"，绝不调真实 trashItem
        })
        XCTAssertEqual(done, 1)
        XCTAssertTrue(skipped.isEmpty)
        XCTAssertEqual(trashedPaths, [copy.path], "copy 的反向必须只经过注入的替身，不能真删除、也不能移回 from")
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
    }

    // MARK: 跨"重启"（新实例重新读文件后仍可撤销）

    func testUndoWorksAcrossFreshInstanceSimulatingRestart() async throws {
        let from = workDir.appendingPathComponent("orig.txt")
        let to = workDir.appendingPathComponent("renamed.txt")
        try Data("x".utf8).write(to: to)

        // 「写」的一份实例：模拟应用运行期间记下这次改名。
        let writer = await UndoJournal()
        await writer.recordApplied(name: "重命名", kind: .rename, pairs: [(from: from, to: to)], collabTxID: nil)
        await writer.flushForTesting()

        // 「读」的一份全新实例：不共享 writer 的任何内存状态，只共享磁盘上同一个 FILEWISE_HOME——
        // 这就是"进程重启后重新读文件仍可撤销"的最小复现。
        let reader = await UndoJournal()
        let readerCanUndo = await reader.canUndo
        let readerUndoName = await reader.undoName
        XCTAssertTrue(readerCanUndo)
        XCTAssertEqual(readerUndoName, "重命名")

        let (outcome, record) = await undo(reader)
        guard case .full(let count) = outcome else { return XCTFail("期望全成功，实际 \(outcome)") }
        XCTAssertEqual(count, 1)
        XCTAssertEqual(record?.name, "重命名")
        XCTAssertTrue(FileManager.default.fileExists(atPath: from.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: to.path))
    }

    // MARK: 已撤销记录不能二次撤销

    func testUndoneRecordCannotBeUndoneAgain() async throws {
        let from = workDir.appendingPathComponent("orig2.txt")
        let to = workDir.appendingPathComponent("renamed2.txt")
        try Data("y".utf8).write(to: to)

        let journal = await UndoJournal()
        await journal.recordApplied(name: "重命名", kind: .rename, pairs: [(from: from, to: to)], collabTxID: nil)
        await journal.flushForTesting()

        let (first, _) = await undo(journal)
        guard case .full = first else { return XCTFail("第一次撤销应该成功，实际 \(first)") }
        await journal.flushForTesting()

        let canUndoAfterFirst = await journal.canUndo
        XCTAssertFalse(canUndoAfterFirst, "撤销过一次之后，同一条记录不该再显示为可撤销")

        // 再点一次撤销（模拟用户手快连点两次 ⌘Z）：没有可撤销记录，直接给出「没有可撤销的操作」，
        // 绝不会去移动一个已经不在原位的文件。
        let (second, secondRecord) = await undo(journal)
        guard case .none = second else { return XCTFail("已撤销过的记录不该再被撤销，实际 \(second)") }
        XCTAssertNil(secondRecord)
    }

    // P1 回归（独立复审 2026-09-24）：performUndo 原来没有重入保护——undoLatest 不是 async，
    // 第一次调用把实际的文件移动丢给 Task.detached 后立刻返回，undone 事件要等后台移动完成才写；
    // 这段等待窗口内 canUndo/latestUndoable 仍然指向同一条记录，快速双击 ⌘Z（慢速网络卷上这个
    // 窗口更长）会对同一条记录并发跑两次 performReverse、写出两条 undone。
    // 用 async let 几乎同时发起两次 undoLatest，断言：只有一次真正执行（isUndoing 挡住另一次），
    // 日志里这条记录只留一条 undone 事件，文件也只被移动了一次。
    func testConcurrentUndoCallsDoNotDoubleExecuteOrDoubleLog() async throws {
        let from = workDir.appendingPathComponent("reentrant-orig.txt")
        let to = workDir.appendingPathComponent("reentrant-current.txt")
        try Data("x".utf8).write(to: to)

        let journal = await UndoJournal()
        let id = await journal.recordApplied(name: "重命名", kind: .rename, pairs: [(from: from, to: to)], collabTxID: nil)
        await journal.flushForTesting()
        XCTAssertNotNil(id)

        async let first = undo(journal)
        async let second = undo(journal)
        let (firstResult, secondResult) = await (first, second)
        let outcomes = [firstResult.0, secondResult.0]

        let fullCount = outcomes.filter { if case .full = $0 { return true }; return false }.count
        XCTAssertEqual(fullCount, 1, "两次几乎同时发起的撤销，只应该有一次真正执行完成")

        await journal.flushForTesting()
        let entries = await journal.readAll()
        let undoneCount = entries.filter { $0.id == id && $0.event == "undone" }.count
        XCTAssertEqual(undoneCount, 1, "被挡住的第二次调用不该再写一条 undone 记录")

        XCTAssertTrue(FileManager.default.fileExists(atPath: from.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: to.path))
    }

    // MARK: 预检失败的尽力而为（部分跳过 + skipped 记录 + 不覆盖已存在文件）

    func testPartialUndoSkipsMissingSourceAndRecordsSkippedWithoutOverwriting() async throws {
        let goodFrom = workDir.appendingPathComponent("good-orig.txt")
        let goodTo = workDir.appendingPathComponent("good-current.txt")
        try Data("good".utf8).write(to: goodTo)

        let missingFrom = workDir.appendingPathComponent("missing-orig.txt")
        let missingTo = workDir.appendingPathComponent("missing-current.txt")
        // 故意不创建 missingTo：模拟用户在撤销前手动把这个文件删了/挪走了。

        let occupiedFrom = workDir.appendingPathComponent("occupied-orig.txt")
        try Data("already here, must not be overwritten".utf8).write(to: occupiedFrom)
        let occupiedTo = workDir.appendingPathComponent("occupied-current.txt")
        try Data("would-be reverse content".utf8).write(to: occupiedTo)
        // occupiedFrom 已经被占用：撤销绝不能覆盖它。

        let journal = await UndoJournal()
        await journal.recordApplied(name: "批量移动", kind: .move, pairs: [
            (from: goodFrom, to: goodTo),
            (from: missingFrom, to: missingTo),
            (from: occupiedFrom, to: occupiedTo),
        ], collabTxID: nil)
        await journal.flushForTesting()

        let (outcome, _) = await undo(journal)
        guard case .partial(let done, let skipped, _) = outcome else { return XCTFail("期望部分成功，实际 \(outcome)") }
        XCTAssertEqual(done, 1, "只有 good 这一对能安全反向")
        XCTAssertEqual(skipped, 2, "missing（source 已不在）+ occupied（目标已被占用）各跳过一个")

        XCTAssertTrue(FileManager.default.fileExists(atPath: goodFrom.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: goodTo.path))

        XCTAssertFalse(FileManager.default.fileExists(atPath: missingFrom.path), "missing 那一对应原样跳过，不产生 from")

        // 绝不覆盖：occupiedFrom 的内容必须还是原来那份，occupiedTo 必须原样留在原地（跳过=不动它）
        let occupiedFromContent = try String(contentsOf: occupiedFrom, encoding: .utf8)
        XCTAssertEqual(occupiedFromContent, "already here, must not be overwritten")
        XCTAssertTrue(FileManager.default.fileExists(atPath: occupiedTo.path))

        // undone 事件落盘时应该带着 skipped 路径，供诊断核对
        await journal.flushForTesting()
        let entries = await journal.readAll()
        let undoneEntry = UndoJournal.fold(entries).values.first { $0.event == "undone" }
        XCTAssertEqual(undoneEntry?.skipped?.count, 2)
    }

    // MARK: 协作事务 undone 同步（用 FILEWISE_HOME 隔离）

    func testUndoSyncsCollaborationTransactionToUndoneWithoutReexecutingFileMove() async throws {
        // 建一个授权工作区，让 move 落在工作区内——只有这样 kind.collabKind 才会真的投影进
        // FilewiseCore 的事务日志（与生产代码 recordCollaborationTransaction 的判定一致）。
        let workspaceRoot = home.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: workspaceRoot, withIntermediateDirectories: true)
        let workspace = try WorkspaceRegistry.shared.add(workspaceRoot)

        let from = workspaceRoot.appendingPathComponent("orig.txt")
        let to = workspaceRoot.appendingPathComponent("renamed.txt")
        try Data("z".utf8).write(to: to)

        // 手动模拟 BrowserState.pushUndo 里对 move/rename 做的协作事务投影（不经过 BrowserState，
        // 因为 BrowserState 还依赖 UI 相关状态，这里只测 UndoJournal 自己的同步逻辑）。
        let operations = [FilewiseOperation(kind: .rename, from: "orig.txt", to: "renamed.txt")]
        let appliedTx = Transaction(planID: "gui-test", workspaceID: workspace.id, status: "applied", operations: operations)
        try FilewiseCore.record(appliedTx)

        let journal = await UndoJournal()
        await journal.recordApplied(name: "重命名", kind: .rename, pairs: [(from: from, to: to)], collabTxID: appliedTx.id)
        await journal.flushForTesting()

        let (outcome, _) = await undo(journal)
        guard case .full = outcome else { return XCTFail("期望全成功，实际 \(outcome)") }

        // 协作事务应该被追加一条同 id 的 undone 记录（append，不是再执行一次移动——文件已经在
        // GUI 这边移回 from 了，FilewiseCore.undo() 会因为「原路径已占用」报错，所以必须走 record()）。
        let history = try FilewiseCore.history()
        let collabEntries = history.filter { $0.id == appliedTx.id }
        XCTAssertEqual(collabEntries.count, 2, "应该是 applied + undone 两条，而不是 undo() 又去移动文件")
        XCTAssertEqual(collabEntries.last?.status, "undone")
        // 文件确实只被移动了一次（回到 from），FilewiseCore.undo() 若被误调用会因原路径已占用而抛错，
        // 上面 outcome 已经断言了 .full 成功，间接证明没有重复执行文件操作。
        XCTAssertTrue(FileManager.default.fileExists(atPath: from.path))
    }

    // MARK: UndoKind → collabKind 映射（trash/copy 不投影协作事务）

    func testCollabKindMappingOnlyCoversMoveAndRename() {
        XCTAssertEqual(UndoKind.move.collabKind, .move)
        XCTAssertEqual(UndoKind.rename.collabKind, .rename)
        XCTAssertNil(UndoKind.trash.collabKind)
        XCTAssertNil(UndoKind.copy.collabKind)
    }

    // MARK: 辅助：把 undoLatest 的回调 API 包成 async，方便测试直接 await

    private func undo(_ journal: UndoJournal) async -> (UndoOutcome, UndoableRecord?) {
        await withCheckedContinuation { continuation in
            Task { @MainActor in
                journal.undoLatest { outcome, record in
                    continuation.resume(returning: (outcome, record))
                }
            }
        }
    }
}
