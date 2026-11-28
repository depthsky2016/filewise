import XCTest
@testable import Guiwei
import FilewiseCore

// 2026-10-05 独立复审 A（文件操作引擎与撤销）的回归：复审探针证实过的问题，修复前红、修复后绿。
// 全部在临时目录里做真实文件操作；废纸篓注入替身；FILEWISE_HOME 指向临时目录；遥测关掉。
// 跨卷有两种做法：注入「是否同卷」在同一个盘上模拟（快、确定）；真实的第二个卷用一个 64 MB 的 APFS 磁盘镜像，
// 整个测试类共用一个，类结束时卸载删除（建不了就跳过这几个测试）。
final class FileOpsReviewFixTests: XCTestCase {
    private var telemetryWasEnabled = true
    var home: URL!
    var work: URL!
    var src: URL!
    var dst: URL!
    var trashDir: URL!
    /// 让引擎把同一个盘上的两个文件夹当成两个卷（走「拷贝 + 移除源」）
    let crossVolume: (URL, URL) -> Bool = { _, _ in false }

    override func setUpWithError() throws {
        telemetryWasEnabled = Telemetry.isEnabled
        Telemetry.isEnabled = false
        home = FileManager.default.temporaryDirectory.appendingPathComponent("FileOpsReviewFixTests-" + UUID().uuidString)
        work = home.appendingPathComponent("work")
        src = work.appendingPathComponent("src")
        dst = work.appendingPathComponent("dst")
        trashDir = home.appendingPathComponent("FakeTrash")
        for d in [src!, dst!, trashDir!] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        setenv("FILEWISE_HOME", home.path, 1)
    }

    override func tearDownWithError() throws {
        Telemetry.isEnabled = telemetryWasEnabled
        unsetenv("FILEWISE_HOME")
        Self.unlockAll(home)
        try? FileManager.default.removeItem(at: home)
    }

    override class func tearDown() {
        SecondVolume.detach()
        super.tearDown()
    }

    // MARK: 小工具

    /// 去掉上锁标志、ACL、只读权限，临时目录才删得掉
    static func unlockAll(_ url: URL) {
        _ = FileOps.runTool("/usr/bin/chflags", ["-R", "nouchg", url.path], control: nil)
        _ = FileOps.runTool("/bin/chmod", ["-RN", url.path], control: nil)
        _ = FileOps.runTool("/bin/chmod", ["-R", "u+rwx", url.path], control: nil)
    }

    @discardableResult
    private func write(_ url: URL, _ text: String) throws -> URL {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return url
    }

    private func read(_ url: URL) -> String? { (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) } }
    private func names(_ dir: URL) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted() }
    private func tree(_ dir: URL) -> [String] {
        var out: [String] = []
        if let e = FileManager.default.enumerator(atPath: dir.path) { while let p = e.nextObject() as? String { out.append(p) } }
        return out.sorted()
    }
    private func size(_ url: URL) -> Int { (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? -1 }
    private func run(_ tool: String, _ args: [String]) { XCTAssertEqual(FileOps.runTool(tool, args, control: nil).status, 0, "\(tool) \(args)") }

    private func fakeTrash(_ dir: URL? = nil) -> FileOps.TrashAction {
        let dir = dir ?? trashDir!
        return { url in
            let out = dir.appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: out)
            return out
        }
    }
    private func undoTrash(_ dir: URL? = nil) -> (URL) throws -> Void { let t = fakeTrash(dir); return { _ = try t($0) } }
    private func trashMustNotBeCalled() -> (URL) throws -> Void { { url in XCTFail("撤销不该把 \(url.path) 送进废纸篓") } }

    private func record(_ outcome: FileTaskOutcome, preferred: UndoKind) -> UndoableRecord? {
        guard let p = FileOps.undoPayload(outcome.actions, preferred: preferred) else { return nil }
        return UndoableRecord(id: UUID().uuidString, name: "t", kind: p.kind, pairs: p.pairs, collabTxID: nil,
                              steps: p.steps.map { $0.map { s in (kind: s.kind, pairs: s.pairs.map { (URL(fileURLWithPath: $0.from), URL(fileURLWithPath: $0.to)) }) } })
    }

    private func transfer(_ sources: [URL], into dir: URL, mode: TransferMode, decisions: [URL: ConflictChoice] = [:],
                          trash: FileOps.TrashAction? = nil, control: FileTaskControl = FileTaskControl(),
                          isSameVolume: ((URL, URL) -> Bool)? = nil) -> FileTaskOutcome {
        let plan = FileOps.planTransfer(sources, into: dir, mode: mode)
        let resolution = ConflictResolution(decisions: decisions.reduce(into: [:]) { $0[$1.key.standardizedFileURL] = $1.value })
        return FileOps.runTransfer(plan.entries, mode: mode, resolution: resolution, control: control, trash: trash ?? fakeTrash(),
                                   isSameVolume: isSameVolume ?? FileOps.sameVolume)
    }

    private func undo(_ journal: UndoJournal) async -> UndoOutcome {
        await withCheckedContinuation { continuation in
            Task { @MainActor in journal.undoLatest { outcome, _ in continuation.resume(returning: outcome) } }
        }
    }

    private func reason(_ outcome: UndoOutcome) -> String {
        if case .none(let r) = outcome { return r }
        return "\(outcome)"
    }

    // MARK: B2 大小写改名的撤销

    func testCaseOnlyRenameCanBeUndoneAndIsNotEaten() async throws {
        let a = try write(src.appendingPathComponent("readme.md"), "r")
        let renamed = try FileOps.renameItem(a, to: "README.md")
        XCTAssertEqual(UndoJournal.precheckReverse(from: a, to: renamed), .ok, "只改大小写：原名「被占用」是假象")

        let journal = await UndoJournal()
        _ = await journal.recordApplied(name: "重命名", kind: .rename, pairs: [(from: a, to: renamed)], collabTxID: nil)
        guard case .full = await undo(journal) else { return XCTFail("大小写改名必须能撤销") }
        XCTAssertEqual(names(src), ["readme.md"], "名字改回原来的大小写")
        XCTAssertEqual(read(src.appendingPathComponent("readme.md")), "r")
        let canUndo = await journal.canUndo
        XCTAssertFalse(canUndo)
    }

    // MARK: m6 撤销一项都没成功：不消费记录，连按第二次才放弃，而且那一下不撤更早的操作

    func testUndoThatChangesNothingKeepsRecordUntilSecondPress() async throws {
        let journal = await UndoJournal()
        let x = src.appendingPathComponent("x.txt"), y = try write(src.appendingPathComponent("y.txt"), "y")
        let earlier = await journal.recordApplied(name: "更早", kind: .rename, pairs: [(from: x, to: y)], collabTxID: nil)
        let broken = await journal.recordApplied(name: "移动", kind: .move,
                                                 pairs: [(from: src.appendingPathComponent("gone.txt"), to: dst.appendingPathComponent("gone.txt"))],
                                                 collabTxID: nil)

        let first = await undo(journal)
        guard case .none = first else { return XCTFail("\(first)") }
        var top = await journal.latestUndoable()?.id
        XCTAssertEqual(top, broken, "第一次失败不消费记录")

        let second = await undo(journal)
        guard case .none = second else { return XCTFail("\(second)") }
        XCTAssertNotEqual(reason(first), reason(second), "第二次明确告诉用户放弃了这一条")
        top = await journal.latestUndoable()?.id
        XCTAssertEqual(top, earlier, "连续第二次失败才放弃")
        XCTAssertEqual(read(y), "y", "放弃的那一下不顺手撤更早的操作")

        guard case .full = await undo(journal) else { return XCTFail() }
        XCTAssertEqual(read(x), "y")
    }

    // MARK: B1 跨卷移动：源删不干净

    func testCrossVolumeMoveRefusesUnremovableSourceWithoutTouchingIt() throws {
        // 上锁文件
        let proj = src.appendingPathComponent("Proj")
        for n in ["a.txt", "b-locked.txt", "sub/d.txt"] { try write(proj.appendingPathComponent(n), n) }
        run("/usr/bin/chflags", ["uchg", proj.appendingPathComponent("b-locked.txt").path])
        let before = tree(proj)
        var out = transfer([proj], into: dst, mode: .move, isSameVolume: crossVolume)
        XCTAssertTrue(out.actions.isEmpty, "预检不过：什么都不做，也不记撤销")
        XCTAssertTrue(out.completed.isEmpty)
        XCTAssertEqual(out.failures.count, 1)
        XCTAssertTrue(out.failures.first?.reason.contains("b-locked.txt") == true, out.failures.first?.reason ?? "")
        XCTAssertEqual(names(dst), [], "没有拷过去，也不留临时名")
        XCTAssertEqual(tree(proj), before, "源一个字节都没动")

        // 只读子文件夹（0555，比如从 DMG、压缩包里拿出来的、Go module cache）
        let ro = src.appendingPathComponent("RO")
        try write(ro.appendingPathComponent("inner/keep.txt"), "k")
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: ro.appendingPathComponent("inner").path)
        out = transfer([ro], into: dst, mode: .move, isSameVolume: crossVolume)
        XCTAssertTrue(out.actions.isEmpty)
        XCTAssertTrue(out.failures.first?.reason.contains("inner") == true, out.failures.first?.reason ?? "")
        XCTAssertEqual(read(ro.appendingPathComponent("inner/keep.txt")), "k")
        XCTAssertEqual(names(dst), [])
    }

    func testCrossVolumeMoveWithPartialRemovalNeverRecordsCopy() throws {
        // ACL「禁止删除」预检查不出来：子项都删掉了，最后删文件夹本身失败 → 源已残缺
        let proj = src.appendingPathComponent("Proj")
        for n in ["a.txt", "b.txt", "sub/c.txt"] { try write(proj.appendingPathComponent(n), n) }
        run("/bin/chmod", ["+a", "everyone deny delete", proj.path])
        let out = transfer([proj], into: dst, mode: .move, isSameVolume: crossVolume)
        let moved = dst.appendingPathComponent("Proj")
        XCTAssertEqual(tree(moved), ["a.txt", "b.txt", "sub", "sub/c.txt"], "完整的内容在目标")
        XCTAssertEqual(tree(proj), [], "源只剩一个空壳")
        XCTAssertEqual(out.actions.map(\.kind), [.move], "绝不记成「拷贝」——那样撤销会把唯一完整的副本送进废纸篓")
        XCTAssertTrue(out.completed.isEmpty, "不算完成，状态栏不会同一项既算成功又算失败")
        XCTAssertEqual(out.failures.count, 1)
        XCTAssertEqual(out.failures.first?.retryable, false, "重试只会撞上目标里那一份")
        XCTAssertTrue(out.failures.first?.reason.contains(moved.path) == true, "失败说明里写出完整内容在哪")

        let rec = try XCTUnwrap(record(out, preferred: .move))
        let r = UndoJournal.performReverse(rec, trashAction: trashMustNotBeCalled())
        XCTAssertEqual(r.done, 0, "原位置被残缺的源占着：跳过，不碰目标")
        XCTAssertEqual(tree(moved), ["a.txt", "b.txt", "sub", "sub/c.txt"])

        // 用户清掉残缺的源以后，撤销把完整的那份挪回原位
        Self.unlockAll(work)
        try FileManager.default.removeItem(at: proj)
        XCTAssertEqual(UndoJournal.performReverse(rec, trashAction: trashMustNotBeCalled()).done, 1)
        XCTAssertEqual(tree(proj), ["a.txt", "b.txt", "sub", "sub/c.txt"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: moved.path))
    }

    func testCrossVolumeMoveWithIntactSourceRecordsCopyAndUndoTouchesOnlyTheCopy() throws {
        let file = try write(src.appendingPathComponent("s.txt"), "s")
        run("/bin/chmod", ["+a", "everyone deny delete", file.path])
        let out = transfer([file], into: dst, mode: .move, isSameVolume: crossVolume)
        XCTAssertEqual(out.actions.map(\.kind), [.copy], "源一项没删：目标是一份多出来的完整拷贝")
        XCTAssertTrue(out.completed.isEmpty)
        XCTAssertEqual(out.failures.first?.retryable, false)
        XCTAssertEqual(read(file), "s", "源完好")
        XCTAssertEqual(read(dst.appendingPathComponent("s.txt")), "s")

        var trashed: [String] = []
        let rec = try XCTUnwrap(record(out, preferred: .move))
        let r = UndoJournal.performReverse(rec, trashAction: { trashed.append($0.path) })
        XCTAssertEqual(r.done, 1)
        XCTAssertEqual(trashed, [dst.appendingPathComponent("s.txt").path], "撤销只把多出来的那份拷贝移进废纸篓")
        XCTAssertEqual(read(file), "s")
    }

    // MARK: B1 / M4 真实的第二个卷

    func testCrossVolumeMoveAndUndoOnRealSecondVolume() throws {
        let vol = try SecondVolume.require()
        let target = vol.appendingPathComponent("t-" + UUID().uuidString.prefix(6))
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        defer { Self.unlockAll(target); try? FileManager.default.removeItem(at: target) }

        // 上锁文件：预检拦下，第二个卷上什么都没有，源完好（复审 P4 的场景）
        let locked = src.appendingPathComponent("Locked")
        for n in ["a.txt", "b-locked.txt", "c.txt", "sub/d.txt", "zz.txt"] { try write(locked.appendingPathComponent(n), n) }
        run("/usr/bin/chflags", ["uchg", locked.appendingPathComponent("b-locked.txt").path])
        let blocked = transfer([locked], into: target, mode: .move)
        XCTAssertTrue(blocked.actions.isEmpty)
        XCTAssertEqual(names(target), [])
        XCTAssertEqual(tree(locked), ["a.txt", "b-locked.txt", "c.txt", "sub", "sub/d.txt", "zz.txt"])

        // 正常文件夹：移过去，撤销经「临时名 → 正式名 → 移除源」挪回来
        let proj = src.appendingPathComponent("Proj")
        for n in ["a.txt", "sub/b.txt"] { try write(proj.appendingPathComponent(n), n) }
        let out = transfer([proj], into: target, mode: .move)
        XCTAssertEqual(out.actions.map(\.kind), [.move])
        XCTAssertFalse(FileManager.default.fileExists(atPath: proj.path))
        XCTAssertEqual(tree(target.appendingPathComponent("Proj")), ["a.txt", "sub", "sub/b.txt"])
        let rec = try XCTUnwrap(record(out, preferred: .move))
        XCTAssertEqual(UndoJournal.performReverse(rec, trashAction: trashMustNotBeCalled()).done, 1)
        XCTAssertEqual(tree(proj), ["a.txt", "sub", "sub/b.txt"])
        XCTAssertEqual(names(target), [])
        XCTAssertFalse(names(src).contains { $0.hasPrefix(".fw-") }, "不留临时名")
    }

    func testCancelMidFileCopyLeavesSourceIntactAndRecordsOnlyFinishedItems() throws {
        let vol = try SecondVolume.require()
        let target = vol.appendingPathComponent("c-" + UUID().uuidString.prefix(6))
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: target) }
        let bigSize = 24 * 1024 * 1024
        let a = try write(src.appendingPathComponent("a.txt"), "a")
        let big = src.appendingPathComponent("big.bin")
        XCTAssertTrue(FileManager.default.createFile(atPath: big.path, contents: Data(repeating: 0xAB, count: bigSize)))
        let c = try write(src.appendingPathComponent("c.txt"), "c")

        let control = FileTaskControl()
        var cancelledAt: Int64 = -1
        control.onBytesCopied = { n in
            if cancelledAt < 0, control.snapshot.currentName == "big.bin", n > 0, n < Int64(bigSize) { cancelledAt = n; control.cancel() }
        }
        let out = transfer([a, big, c], into: target, mode: .move, control: control)
        XCTAssertGreaterThan(cancelledAt, 0, "确实是在大文件拷到一半时取消的")
        XCTAssertTrue(out.cancelled)
        XCTAssertEqual(out.actions.map(\.kind), [.move])
        XCTAssertEqual(out.actions.map(\.from.lastPathComponent), ["a.txt"], "撤销记录只含已完成的项")
        XCTAssertEqual(names(target), ["a.txt"], "目标没有半个 big.bin，也没有隐藏临时名")
        XCTAssertEqual(size(big), bigSize, "源完好")
        XCTAssertEqual(read(c), "c", "取消之后的项没有动")
        XCTAssertFalse(FileManager.default.fileExists(atPath: a.path), "已完成的那项确实移走了")
    }

    func testCancelledCrossVolumeUndoLeavesNoTruncatedFileAtOriginalPlace() throws {
        let vol = try SecondVolume.require()
        let target = vol.appendingPathComponent("u-" + UUID().uuidString.prefix(6))
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: target) }
        let bigSize = 24 * 1024 * 1024
        let big = src.appendingPathComponent("big.bin")
        XCTAssertTrue(FileManager.default.createFile(atPath: big.path, contents: Data(repeating: 0xCD, count: bigSize)))
        let out = transfer([big], into: target, mode: .move)
        let rec = try XCTUnwrap(record(out, preferred: .move))

        let control = FileTaskControl()
        control.onBytesCopied = { n in if n > 0, n < Int64(bigSize) { control.cancel() } }
        let r = UndoJournal.reverse(rec, trashAction: trashMustNotBeCalled(), control: control)
        XCTAssertTrue(r.cancelled)
        XCTAssertEqual(r.done, 0)
        XCTAssertEqual(r.notAttempted.count, 1, "没撤成的那一步留着，可以接着撤")
        XCTAssertEqual(names(src), [], "原位置没有截断的同名文件，也没有临时名（M4）")
        XCTAssertEqual(size(target.appendingPathComponent("big.bin")), bigSize, "第二个卷上那份完好")

        XCTAssertEqual(UndoJournal.reverse(rec, trashAction: trashMustNotBeCalled()).done, 1)
        XCTAssertEqual(size(big), bigSize)
        XCTAssertEqual(names(target), [])
    }

    // MARK: M4 撤销被取消：做了的算撤销，没做的续成新记录

    func testCancelledUndoKeepsRemainingStepsUndoable() async throws {
        let pairs = try (1...3).map { i -> (from: URL, to: URL) in
            (from: src.appendingPathComponent("f\(i).txt"), to: try write(dst.appendingPathComponent("f\(i).txt"), "\(i)"))
        }
        let journal = await UndoJournal()
        _ = await journal.recordApplied(name: "移动", kind: .move, pairs: pairs, collabTxID: nil)
        let latest = await journal.latestUndoable()
        let rec = try XCTUnwrap(latest)
        let control = FileTaskControl()
        control.onItemFinished = { n in if n == 1 { control.cancel() } }
        let r = UndoJournal.reverse(rec, trashAction: trashMustNotBeCalled(), control: control)
        XCTAssertTrue(r.cancelled)
        XCTAssertEqual(r.done, 1)
        XCTAssertEqual(r.notAttempted.map(\.to.lastPathComponent), ["f2.txt", "f3.txt"])

        let outcome = await journal.finishUndo(rec, r)
        guard case .none = outcome else { return XCTFail("\(outcome)") }
        let next = await journal.latestUndoable()
        XCTAssertNotEqual(next?.id, rec.id)
        XCTAssertEqual(next?.pairs.map(\.to.lastPathComponent), ["f2.txt", "f3.txt"], "剩下的两步续成新记录")
        guard case .full(let count) = await undo(journal) else { return XCTFail() }
        XCTAssertEqual(count, 2)
        XCTAssertEqual(names(src), ["f1.txt", "f2.txt", "f3.txt"])
        XCTAssertEqual(names(dst), [])
    }

    // MARK: M1 撤销新建 / 拷贝不碰不属于这次操作的东西

    func testUndoNewFolderSkipsWhenUserPutFilesInIt() throws {
        let made = try FileOps.makeFolder(in: work) { $0 == 1 ? "New" : "New \($0)" }
        try write(made.appendingPathComponent("user-later.txt"), "precious")
        let rec = UndoableRecord(id: "c", name: "新建文件夹", kind: .create, pairs: [(from: made, to: made)], collabTxID: nil)
        let r = UndoJournal.performReverse(rec, trashAction: undoTrash())
        XCTAssertEqual(r.done, 0)
        XCTAssertEqual(r.skippedPaths.count, 1)
        XCTAssertEqual(read(made.appendingPathComponent("user-later.txt")), "precious", "用户后来放进去的文件原地不动")
        XCTAssertEqual(names(trashDir), [])

        // 只有访达的 .DS_Store：仍是本次建的空壳，照常撤
        try FileManager.default.removeItem(at: made.appendingPathComponent("user-later.txt"))
        try write(made.appendingPathComponent(".DS_Store"), "")
        XCTAssertEqual(UndoJournal.performReverse(rec, trashAction: undoTrash()).done, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: made.path))
    }

    func testUndoNewFolderWithSelectionKeepsOriginalsWhenMoveBackIsSkipped() throws {
        let a = try write(src.appendingPathComponent("a.txt"), "A-original")
        let dir = try FileOps.makeFolder(in: src) { $0 == 1 ? "新建文件夹" : "新建文件夹 \($0)" }
        var out = transfer([a], into: dir, mode: .move)
        out.actions.insert(FileAction(kind: .create, from: dir, to: dir), at: 0)   // 同 BrowserState.newFolderWithSelection
        try write(src.appendingPathComponent("a.txt"), "someone else's new a.txt")    // 原位置被重新占用
        let rec = try XCTUnwrap(record(out, preferred: .move))
        let r = UndoJournal.performReverse(rec, trashAction: undoTrash())
        XCTAssertEqual(r.done, 0, "移回被跳过，装着原件的文件夹也不能进废纸篓")
        XCTAssertEqual(read(dir.appendingPathComponent("a.txt")), "A-original")
        XCTAssertEqual(read(src.appendingPathComponent("a.txt")), "someone else's new a.txt")
        XCTAssertEqual(names(trashDir), [])
    }

    func testUndoCopySkipsWhenTheCopyWasReplacedByAnotherFile() async throws {
        let a = try write(src.appendingPathComponent("a.txt"), "a")
        let out = transfer([a], into: dst, mode: .copy)
        XCTAssertNotNil(out.actions.first?.identity, "身份在引擎里（后台）就取好了，落盘时主线程不用逐个 lstat")
        let p = try XCTUnwrap(FileOps.undoPayload(out.actions, preferred: .copy))
        XCTAssertNotNil(p.steps?.first?.pairs.first?.identity, "经 steps 带进撤销日志")
        let journal = await UndoJournal()
        _ = await journal.recordApplied(name: "拷贝", kind: p.kind, pairs: p.pairs, steps: p.steps, collabTxID: nil)
        let raw = try String(contentsOf: home.appendingPathComponent("undo-journal.jsonl"), encoding: .utf8)
        XCTAssertTrue(raw.contains("\"identity\""), "拷贝产物的身份落盘了")

        // 用户在同一位置换成了另一个文件
        let copy = dst.appendingPathComponent("a.txt")
        try FileManager.default.removeItem(at: copy)
        try write(copy, "user's new file")
        let latest = await journal.latestUndoable()
        let rec = try XCTUnwrap(latest)
        let r = UndoJournal.reverse(rec, trashAction: undoTrash())
        XCTAssertEqual(r.done, 0)
        XCTAssertEqual(r.skippedPaths, [copy.path])
        XCTAssertEqual(read(copy), "user's new file", "新文件原地不动")
        XCTAssertEqual(names(trashDir), [])
    }

    // MARK: M2 合并时子项失败，重试回到对应的那层子文件夹

    func testMergeChildFailureRetriesIntoNestedFolder() throws {
        let s = src.appendingPathComponent("D"), d = dst.appendingPathComponent("D")
        try write(s.appendingPathComponent("sub/ok.txt"), "ok")
        let secret = try write(s.appendingPathComponent("sub/secret.txt"), "s")
        try write(d.appendingPathComponent("sub/existing.txt"), "e")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: secret.path)
        guard (try? Data(contentsOf: secret)) == nil else { throw XCTSkip("以 root 运行时权限位不生效") }
        let out = transfer([s], into: dst, mode: .copy, decisions: [s: .merge])
        let failure = try XCTUnwrap(out.failures.first)
        XCTAssertEqual(failure.url.lastPathComponent, "secret.txt")
        let into = try XCTUnwrap(failure.retryInto)
        XCTAssertEqual(into.standardizedFileURL.path, d.appendingPathComponent("sub").standardizedFileURL.path,
                       "重试目标是 dst/D/sub，不是顶层的 dst")

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: secret.path)
        let retry = transfer([failure.url], into: into, mode: .copy)
        XCTAssertTrue(retry.failures.isEmpty)
        XCTAssertEqual(names(d.appendingPathComponent("sub")), ["existing.txt", "ok.txt", "secret.txt"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: dst.appendingPathComponent("secret.txt").path), "层级没有被拍平")
    }

    // MARK: M6 包不提供合并

    func testPackagesAreNeverMerged() throws {
        try write(src.appendingPathComponent("Foo.app/Contents/Info.plist"), "new")
        try write(dst.appendingPathComponent("Foo.app/Contents/Info.plist"), "old")
        let app = src.appendingPathComponent("Foo.app")
        let conflicts = FileOps.scanConflicts(FileOps.planTransfer([app], into: dst, mode: .copy).entries)
        XCTAssertEqual(conflicts.count, 1)
        XCTAssertFalse(conflicts.first?.canMerge ?? true, "包冲突只有替换 / 跳过 / 保留两者")

        // 就算决定里写了合并（旧记录、应用到全部），执行时也不进包内递归
        let out = transfer([app], into: dst, mode: .copy, decisions: [app: .merge])
        XCTAssertTrue(out.failures.isEmpty, "\(out.failures)")
        XCTAssertEqual(names(dst.appendingPathComponent("Foo.app/Contents")), ["Info.plist"], "包没有被污染")
        XCTAssertEqual(read(dst.appendingPathComponent("Foo.app/Contents/Info.plist")), "old")
        XCTAssertEqual(names(dst), ["Foo 2.app", "Foo.app"], "按保留两者处理")

        // 合并普通文件夹时遇到同名的包：也不往包里递归
        try write(src.appendingPathComponent("D/Bar.app/Contents/Info.plist"), "new")
        try write(dst.appendingPathComponent("D/Bar.app/Contents/Info.plist"), "old")
        let d = src.appendingPathComponent("D")
        _ = transfer([d], into: dst, mode: .copy, decisions: [d: .merge])
        XCTAssertEqual(names(dst.appendingPathComponent("D/Bar.app/Contents")), ["Info.plist"])
        XCTAssertEqual(names(dst.appendingPathComponent("D")), ["Bar 2.app", "Bar.app"])
    }

    // MARK: m2 合并空文件夹（移动）算完成

    func testMergingAnEmptyFolderCountsAsCompleted() throws {
        let s = src.appendingPathComponent("E")
        try FileManager.default.createDirectory(at: s, withIntermediateDirectories: true)
        try write(dst.appendingPathComponent("E/keep.txt"), "k")
        let out = transfer([s], into: dst, mode: .move, decisions: [s: .merge])
        XCTAssertFalse(FileManager.default.fileExists(atPath: s.path))
        XCTAssertEqual(out.actions.map(\.kind), [.trash])
        XCTAssertEqual(out.completed.count, 1, "源文件夹进了废纸篓，就不该报「已移动 0 项」")
    }

    // MARK: m4 指向文件夹的符号链接

    func testSymlinkToFolderIsNotTreatedAsTheFolderItself() throws {
        let link = src.appendingPathComponent("L")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: dst)
        let plan = FileOps.planTransfer([link], into: dst, mode: .move)
        XCTAssertTrue(plan.blocked.isEmpty, "\(plan.blocked.map(\.reason))")
        XCTAssertEqual(plan.entries.count, 1)

        // 反过来：把文件夹移进一个指向它自己的链接，仍然要拦
        let folder = src.appendingPathComponent("F")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let selfLink = work.appendingPathComponent("F-link")
        try FileManager.default.createSymbolicLink(at: selfLink, withDestinationURL: folder)
        XCTAssertEqual(FileOps.planTransfer([folder], into: selfLink, mode: .move).blocked.count, 1)
    }

    // MARK: M3 失败汇总的去处与退出前的收集

    @MainActor
    func testFailureReportGoesToAnOpenWindowAndIsCollectedDuringQuit() throws {
        let closed = BrowserState()   // 发起任务的窗口已经关了（从没登记 / 已注销）
        let open = BrowserState()
        let center = FileTaskCenter.shared
        center.attach(open)
        defer { center.detach(open); _ = center.endQuitWatch() }

        center.beginQuitWatch()
        var outcome = FileTaskOutcome()
        outcome.failures = [FileFailure(url: src.appendingPathComponent("card.jpg"), reason: "I/O error")]
        closed.finishFileTask(outcome, undoName: "拷贝", preferred: .copy, verb: "拷贝", select: false, success: { "\($0)" })
        XCTAssertNil(closed.taskReport, "关掉的窗口上没人看得到")
        XCTAssertEqual(open.taskReport?.failures.count, 1, "转给开着的窗口")
        XCTAssertEqual(center.endQuitWatch().map(\.url.lastPathComponent), ["card.jpg"], "退出前能拿到这批失败")
    }

    // MARK: M5 冲突窗口弹不出来时不能永远卡住

    @MainActor
    func testConflictRequestThatNeverAppearsStopsSafely() async throws {
        let old = ConflictRequest.presentTimeout
        ConflictRequest.presentTimeout = 0.3
        defer { ConflictRequest.presentTimeout = old }
        try write(dst.appendingPathComponent("a.txt"), "old")
        let a = try write(src.appendingPathComponent("a.txt"), "new")
        let conflicts = FileOps.scanConflicts(FileOps.planTransfer([a], into: dst, mode: .copy).entries)
        XCTAssertEqual(conflicts.count, 1)

        let s = BrowserState()   // 没有界面：冲突窗口永远不会出现
        async let first = s.askConflicts(conflicts, mode: .copy)
        async let second = s.askConflicts(conflicts, mode: .copy)   // 排在后面的请求也不能被堵死
        let (r1, r2) = await (first, second)
        XCTAssertNil(r1)
        XCTAssertNil(r2)
        XCTAssertNil(s.conflictRequest)
        XCTAssertEqual(s.status, L("冲突窗口没能弹出来，已停止，没有改动任何文件"))
        XCTAssertEqual(read(dst.appendingPathComponent("a.txt")), "old")
    }
}

/// 测试用的真实第二个卷：64 MB 的 APFS 磁盘镜像，第一次用到时建好并挂载，测试类结束时卸载并删掉镜像。
private enum SecondVolume {
    nonisolated(unsafe) static var base: URL?
    nonisolated(unsafe) static var mount: URL?
    nonisolated(unsafe) static var failed = false

    static func require() throws -> URL {
        if let mount { return mount }
        if failed { throw XCTSkip("建不了磁盘镜像") }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("FileOpsSecondVolume-" + UUID().uuidString)
        let image = dir.appendingPathComponent("v.dmg")
        let point = dir.appendingPathComponent("mnt")
        try FileManager.default.createDirectory(at: point, withIntermediateDirectories: true)
        base = dir
        let made = FileOps.runTool("/usr/bin/hdiutil", ["create", "-size", "64m", "-fs", "APFS", "-volname", "FWTest", "-type", "UDIF", "-quiet", image.path], control: nil)
        let attached = made.status == 0
            ? FileOps.runTool("/usr/bin/hdiutil", ["attach", image.path, "-nobrowse", "-noverify", "-noautoopen", "-mountpoint", point.path, "-quiet"], control: nil)
            : made
        guard attached.status == 0, !FileOps.sameVolume(point, dir) else {
            failed = true
            try? FileManager.default.removeItem(at: dir)
            throw XCTSkip("建不了磁盘镜像：\(attached.stderr)")
        }
        mount = point
        return point
    }

    static func detach() {
        if let mount { _ = FileOps.runTool("/usr/bin/hdiutil", ["detach", mount.path, "-force", "-quiet"], control: nil) }
        if let base { try? FileManager.default.removeItem(at: base) }
        mount = nil
        base = nil
    }
}
