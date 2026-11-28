import XCTest
@testable import Guiwei
import FilewiseCore

// 2026-10-05 文件操作任务化（A 线）回归：全部在临时目录里做真实文件操作。
// 废纸篓全程注入替身（移进临时目录里的 FakeTrash），绝不碰真实废纸篓；FILEWISE_HOME 指向临时目录，
// 撤销日志写在那里；遥测关掉。
final class FileOperationsTests: XCTestCase {
    private var telemetryWasEnabled = true
    var home: URL!
    var work: URL!
    var src: URL!
    var dst: URL!
    var trashDir: URL!

    override func setUpWithError() throws {
        telemetryWasEnabled = Telemetry.isEnabled
        Telemetry.isEnabled = false
        home = FileManager.default.temporaryDirectory.appendingPathComponent("FileOperationsTests-" + UUID().uuidString)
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
        try? FileManager.default.removeItem(at: home)
    }

    // MARK: 小工具

    @discardableResult
    private func write(_ url: URL, _ text: String, mtime: Date? = nil) throws -> URL {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        if let mtime { try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: url.path) }
        return url
    }

    private func read(_ url: URL) -> String? {
        (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) }
    }

    private func names(_ dir: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
    }

    /// 废纸篓替身：移进 FakeTrash，返回落点；fail = 一律失败（模拟网络卷没有废纸篓 / 权限不足）
    private func fakeTrash(fail: Bool = false) -> FileOps.TrashAction {
        let dir = trashDir!
        return { url in
            if fail { throw FileOpError.failed("injected trash failure") }
            let out = dir.appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: out)
            return out
        }
    }

    private func undoTrash() -> (URL) throws -> Void {
        let t = fakeTrash()
        return { _ = try t($0) }
    }

    /// 把一次任务结果按 BrowserState.finishFileTask 的同款形状变成撤销记录
    private func record(_ outcome: FileTaskOutcome, preferred: UndoKind) -> UndoableRecord? {
        guard let p = FileOps.undoPayload(outcome.actions, preferred: preferred) else { return nil }
        return UndoableRecord(id: UUID().uuidString, name: "t", kind: p.kind, pairs: p.pairs, collabTxID: nil,
                              steps: p.steps.map { $0.map { s in (kind: s.kind, pairs: s.pairs.map { (URL(fileURLWithPath: $0.from), URL(fileURLWithPath: $0.to)) }) } })
    }

    private func transfer(_ sources: [URL], into dir: URL, mode: TransferMode, decisions: [URL: ConflictChoice] = [:],
                          applyAll: ConflictChoice? = nil, trash: FileOps.TrashAction? = nil,
                          control: FileTaskControl = FileTaskControl()) -> FileTaskOutcome {
        let plan = FileOps.planTransfer(sources, into: dir, mode: mode)
        let resolution = ConflictResolution(decisions: decisions.reduce(into: [:]) { $0[$1.key.standardizedFileURL] = $1.value }, applyAll: applyAll)
        return FileOps.runTransfer(plan.entries, mode: mode, resolution: resolution, control: control, trash: trash ?? fakeTrash())
    }

    // MARK: 冲突四种策略

    func testConflictIsDetectedWithAgeComparison() throws {
        let old = Date(timeIntervalSince1970: 1_600_000_000)
        try write(dst.appendingPathComponent("a.txt"), "old", mtime: old)
        let a = try write(src.appendingPathComponent("a.txt"), "new-longer", mtime: old.addingTimeInterval(3600))
        let plan = FileOps.planTransfer([a], into: dst, mode: .copy)
        let conflicts = FileOps.scanConflicts(plan.entries)
        XCTAssertEqual(conflicts.count, 1)
        XCTAssertEqual(conflicts.first?.sourceAge, .newer)
        XCTAssertEqual(conflicts.first?.sourceSize, 10)
        XCTAssertEqual(conflicts.first?.destinationSize, 3)
        XCTAssertFalse(conflicts.first?.canMerge ?? true)
    }

    func testConflictReplaceTrashesOldAndUndoRestoresIt() throws {
        let old = try write(dst.appendingPathComponent("a.txt"), "old")
        let a = try write(src.appendingPathComponent("a.txt"), "new")
        let out = transfer([a], into: dst, mode: .copy, decisions: [a: .replace])
        XCTAssertTrue(out.failures.isEmpty, "\(out.failures)")
        XCTAssertEqual(read(old), "new", "替换后目标位置是新内容")
        XCTAssertEqual(read(a), "new", "拷贝不动源")
        XCTAssertEqual(out.actions.map(\.kind), [.trash, .copy], "复合动作：旧文件进废纸篓 → 新文件就位")
        XCTAssertEqual(names(trashDir).count, 1, "旧文件在废纸篓里，没有被删除")
        XCTAssertFalse(names(dst).contains { $0.hasPrefix(".fw-") }, "不留临时文件")

        let rec = try XCTUnwrap(record(out, preferred: .copy))
        XCTAssertNotNil(rec.steps)
        let r = UndoJournal.performReverse(rec, trashAction: undoTrash())
        XCTAssertEqual(r.done, 2); XCTAssertTrue(r.skippedPaths.isEmpty)
        XCTAssertEqual(read(old), "old", "撤销后旧文件从废纸篓回到原位")
    }

    func testConflictSkipLeavesDestinationUntouched() throws {
        let old = try write(dst.appendingPathComponent("a.txt"), "old")
        let a = try write(src.appendingPathComponent("a.txt"), "new")
        let out = transfer([a], into: dst, mode: .move, decisions: [a: .skip])
        XCTAssertEqual(out.skipped.count, 1)
        XCTAssertTrue(out.actions.isEmpty)
        XCTAssertEqual(read(old), "old")
        XCTAssertEqual(read(a), "new", "跳过的源留在原处")
    }

    func testConflictKeepBothNumbersNewCopy() throws {
        try write(dst.appendingPathComponent("a.txt"), "old")
        let a = try write(src.appendingPathComponent("a.txt"), "new")
        let out = transfer([a], into: dst, mode: .copy, decisions: [a: .keepBoth])
        XCTAssertEqual(names(dst), ["a 2.txt", "a.txt"])
        XCTAssertEqual(read(dst.appendingPathComponent("a 2.txt")), "new")
        XCTAssertEqual(read(dst.appendingPathComponent("a.txt")), "old")
        XCTAssertEqual(out.completed.map(\.lastPathComponent), ["a 2.txt"])
    }

    func testConflictMergeCombinesFoldersRecursively() throws {
        let s = src.appendingPathComponent("D"), d = dst.appendingPathComponent("D")
        try write(s.appendingPathComponent("x.txt"), "x-new")
        try write(s.appendingPathComponent("sub/y.txt"), "y")
        try write(d.appendingPathComponent("x.txt"), "x-old")
        try write(d.appendingPathComponent("z.txt"), "z")
        try write(d.appendingPathComponent("sub/w.txt"), "w")
        let out = transfer([s], into: dst, mode: .copy, decisions: [s: .merge])
        XCTAssertTrue(out.failures.isEmpty, "\(out.failures)")
        XCTAssertEqual(names(d), ["sub", "x 2.txt", "x.txt", "z.txt"], "子文件冲突未指定策略时保留两者")
        XCTAssertEqual(names(d.appendingPathComponent("sub")), ["w.txt", "y.txt"], "子文件夹递归合并")
        XCTAssertEqual(read(d.appendingPathComponent("x.txt")), "x-old")
        XCTAssertEqual(names(s), ["sub", "x.txt"], "拷贝合并不动源")
    }

    func testMergeSubConflictsFollowApplyAllPolicy() throws {
        let s = src.appendingPathComponent("D"), d = dst.appendingPathComponent("D")
        try write(s.appendingPathComponent("x.txt"), "x-new")
        try write(d.appendingPathComponent("x.txt"), "x-old")
        let out = transfer([s], into: dst, mode: .copy, decisions: [s: .merge], applyAll: .skip)
        XCTAssertEqual(names(d), ["x.txt"])
        XCTAssertEqual(read(d.appendingPathComponent("x.txt")), "x-old")
        XCTAssertEqual(out.skipped.map(\.lastPathComponent), ["x.txt"])
    }

    func testMoveMergeTrashesEmptiedSourceAndUndoRestoresEverything() throws {
        let s = src.appendingPathComponent("D"), d = dst.appendingPathComponent("D")
        try write(s.appendingPathComponent("x.txt"), "x-new")
        try write(s.appendingPathComponent("sub/y.txt"), "y")
        try write(d.appendingPathComponent("x.txt"), "x-old")
        try write(d.appendingPathComponent("sub/w.txt"), "w")
        let out = transfer([s], into: dst, mode: .move, decisions: [s: .merge])
        XCTAssertTrue(out.failures.isEmpty, "\(out.failures)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: s.path), "清空后的源文件夹进了废纸篓")
        XCTAssertEqual(names(d), ["sub", "x 2.txt", "x.txt"])
        XCTAssertEqual(names(d.appendingPathComponent("sub")), ["w.txt", "y.txt"])

        let rec = try XCTUnwrap(record(out, preferred: .move))
        let r = UndoJournal.performReverse(rec, trashAction: undoTrash())
        XCTAssertTrue(r.skippedPaths.isEmpty, "\(r.skippedPaths)")
        XCTAssertEqual(read(s.appendingPathComponent("x.txt")), "x-new")
        XCTAssertEqual(read(s.appendingPathComponent("sub/y.txt")), "y")
        XCTAssertEqual(names(d), ["sub", "x.txt"])
        XCTAssertEqual(names(d.appendingPathComponent("sub")), ["w.txt"])
    }

    // MARK: 替换中途失败

    func testReplaceFailureLeavesOldFileInPlace() throws {
        let old = try write(dst.appendingPathComponent("a.txt"), "old")
        let a = try write(src.appendingPathComponent("a.txt"), "new")
        let out = transfer([a], into: dst, mode: .copy, decisions: [a: .replace], trash: fakeTrash(fail: true))
        XCTAssertEqual(out.failures.count, 1)
        XCTAssertTrue(out.actions.isEmpty, "失败的替换不留任何撤销动作")
        XCTAssertEqual(read(old), "old", "旧文件原样在原处")
        XCTAssertEqual(names(dst), ["a.txt"], "临时副本已清理")
    }

    func testReplaceByMoveFailureRestoresSource() throws {
        let old = try write(dst.appendingPathComponent("a.txt"), "old")
        let a = try write(src.appendingPathComponent("a.txt"), "new")
        let out = transfer([a], into: dst, mode: .move, decisions: [a: .replace], trash: fakeTrash(fail: true))
        XCTAssertEqual(out.failures.count, 1)
        XCTAssertEqual(read(old), "old")
        XCTAssertEqual(read(a), "new", "同卷移动先改名到临时名，失败后改回源位置")
        XCTAssertEqual(names(dst), ["a.txt"])
    }

    func testReplacingFolderWithItsOwnChildIsRefused() throws {
        let folder = dst.appendingPathComponent("A")
        let child = try write(folder.appendingPathComponent("A"), "inner")
        let out = transfer([child], into: dst, mode: .move, decisions: [child.standardizedFileURL: .replace])
        XCTAssertEqual(out.failures.count, 1)
        XCTAssertEqual(read(child), "inner", "源和它所在的文件夹都不能动")
    }

    // MARK: 部分失败

    func testPartialFailureRecordsOnlyCompletedItemsAndUndoes() async throws {
        let a = try write(src.appendingPathComponent("a.txt"), "a")
        let b = try write(src.appendingPathComponent("b.txt"), "b")
        let c = try write(src.appendingPathComponent("c.txt"), "c")
        let plan = FileOps.planTransfer([a, b, c], into: dst, mode: .copy)
        try FileManager.default.removeItem(at: b)   // 规划之后、执行之前消失
        let out = FileOps.runTransfer(plan.entries, mode: .copy, trash: fakeTrash())
        XCTAssertEqual(out.completed.map(\.lastPathComponent), ["a.txt", "c.txt"], "单项失败不中止整批")
        XCTAssertEqual(out.failures.map(\.url.lastPathComponent), ["b.txt"])
        let payload = try XCTUnwrap(FileOps.undoPayload(out.actions, preferred: .copy))
        XCTAssertEqual(payload.pairs.count, 2, "撤销记录只含实际完成的项")

        let journal = await UndoJournal()
        let id = await journal.recordApplied(name: "拷贝", kind: payload.kind, pairs: payload.pairs, steps: payload.steps, collabTxID: nil)
        XCTAssertNotNil(id)
        let latest = await journal.latestUndoable()
        let rec = try XCTUnwrap(latest)
        let r = UndoJournal.performReverse(rec, trashAction: undoTrash())
        XCTAssertEqual(r.done, 2)
        XCTAssertEqual(names(dst), [], "两份拷贝都撤回（进替身废纸篓）")
        XCTAssertEqual(read(a), "a")
    }

    // MARK: 同夹粘贴语义 / 拦截自身

    func testMoveIntoOwnFolderIsNoopNotRename() throws {
        let a = try write(src.appendingPathComponent("doc.txt"), "x")
        let plan = FileOps.planTransfer([a], into: src, mode: .move)
        XCTAssertTrue(plan.entries.isEmpty)
        XCTAssertEqual(plan.alreadyThere.map(\.lastPathComponent), ["doc.txt"])
        _ = FileOps.runTransfer(plan.entries, mode: .move, trash: fakeTrash())
        XCTAssertEqual(names(src), ["doc.txt"], "旧版会变成 doc 2.txt")
    }

    func testCopyIntoOwnFolderMakesDuplicateName() throws {
        let a = try write(src.appendingPathComponent("doc.txt"), "x")
        let out = transfer([a], into: src, mode: .copy)
        let expected = L("%@ 副本.%@", "doc", "txt")
        XCTAssertEqual(out.completed.map(\.lastPathComponent), [expected])
        XCTAssertEqual(names(src), [expected, "doc.txt"].sorted())
        let again = transfer([a], into: src, mode: .copy)
        XCTAssertEqual(again.completed.map(\.lastPathComponent), [L("%@ 副本 %lld.%@", "doc", Int64(2), "txt")])
    }

    func testMovingFolderIntoItselfOrSubfolderIsBlocked() throws {
        let folder = src.appendingPathComponent("F")
        try write(folder.appendingPathComponent("sub/inner.txt"), "i")
        for target in [folder, folder.appendingPathComponent("sub")] {
            for mode in [TransferMode.move, .copy] {
                let plan = FileOps.planTransfer([folder], into: target, mode: mode)
                XCTAssertTrue(plan.entries.isEmpty, "\(target.lastPathComponent) \(mode)")
                XCTAssertEqual(plan.blocked.count, 1)
            }
        }
        XCTAssertEqual(read(folder.appendingPathComponent("sub/inner.txt")), "i")
        // 名字相近的兄弟文件夹不算「子文件夹」
        let sibling = src.appendingPathComponent("F2")
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        XCTAssertEqual(FileOps.planTransfer([folder], into: sibling, mode: .move).entries.count, 1)
    }

    // MARK: 拷贝保真 / 不嵌套

    func testCopyPreservesTagsAndModificationDate() throws {
        let mtime = Date(timeIntervalSince1970: 1_500_000_000)
        let a = try write(src.appendingPathComponent("tagged.txt"), "t", mtime: mtime)
        try (a as NSURL).setResourceValue(["Red"], forKey: .tagNamesKey)
        try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: a.path)
        let out = transfer([a], into: dst, mode: .copy)
        let copy = try XCTUnwrap(out.completed.first)
        let v = try URL(fileURLWithPath: copy.path).resourceValues(forKeys: [.tagNamesKey, .contentModificationDateKey])
        XCTAssertEqual(v.tagNames, ["Red"])
        XCTAssertEqual(v.contentModificationDate?.timeIntervalSince1970 ?? 0, mtime.timeIntervalSince1970, accuracy: 1)
    }

    func testCopyItemNeverNestsIntoAnExistingFolder() throws {
        // copyfile 递归拷贝时目标若已是文件夹会把源拷「进去」并返回成功；copyItem 必须拒绝而不是嵌套
        let folder = src.appendingPathComponent("F")
        try write(folder.appendingPathComponent("a.txt"), "a")
        let existing = dst.appendingPathComponent("F")
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)
        XCTAssertThrowsError(try FileOps.copyItem(folder, to: existing))
        XCTAssertEqual(names(existing), [], "没有嵌套出 F/F")
        XCTAssertEqual(names(dst), ["F"], "临时副本已清理")
    }

    func testFolderCopyFailingMidwayLeavesNoPartialAndOthersStillCopy() throws {
        // 文件夹里有一个读不了的文件：copyfile 中途出错 → 整项失败、半成品清掉；同批的其它项照常完成
        let folder = src.appendingPathComponent("Locked")
        try write(folder.appendingPathComponent("ok.txt"), "ok")
        let secret = try write(folder.appendingPathComponent("secret.txt"), "s")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: secret.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: secret.path) }
        guard (try? Data(contentsOf: secret)) == nil else { throw XCTSkip("以 root 运行时权限位不生效") }
        let other = try write(src.appendingPathComponent("other.txt"), "o")
        let out = transfer([folder, other], into: dst, mode: .copy)
        XCTAssertEqual(out.failures.map(\.url.lastPathComponent), ["Locked"])
        XCTAssertEqual(out.completed.map(\.lastPathComponent), ["other.txt"])
        XCTAssertEqual(names(dst), ["other.txt"], "失败项不留半个文件夹，也不留隐藏临时目录")
    }

    // MARK: 取消

    func testCancelMidBatchStopsAndKeepsUndoForCompletedPart() throws {
        let files = try (1...5).map { try write(src.appendingPathComponent("f\($0).txt"), "\($0)") }
        let control = FileTaskControl()
        control.onItemFinished = { n in if n == 2 { control.cancel() } }
        let out = transfer(files, into: dst, mode: .copy, control: control)
        XCTAssertTrue(out.cancelled)
        XCTAssertEqual(out.completed.count, 2)
        XCTAssertEqual(names(dst), ["f1.txt", "f2.txt"], "取消后剩下的不再处理")
        let rec = try XCTUnwrap(record(out, preferred: .copy))
        XCTAssertEqual(rec.pairs.count, 2, "已完成部分有撤销记录")
        XCTAssertEqual(UndoJournal.performReverse(rec, trashAction: undoTrash()).done, 2)
        XCTAssertEqual(names(dst), [])
    }

    func testCancelledCopyLeavesNoPartialOutput() throws {
        let folder = src.appendingPathComponent("Big")
        for i in 1...30 { try write(folder.appendingPathComponent("f\(i).txt"), String(repeating: "x", count: 1000)) }
        let control = FileTaskControl()
        control.cancel()   // 一开始就取消：引擎不该动任何东西
        let out = transfer([folder], into: dst, mode: .copy, control: control)
        XCTAssertTrue(out.cancelled)
        XCTAssertEqual(names(dst), [])
    }

    // MARK: 废纸篓任务

    func testTrashTaskReportsPerItemFailuresAndActualCount() throws {
        let a = try write(src.appendingPathComponent("a.txt"), "a")
        let ghost = src.appendingPathComponent("ghost.txt")
        let out = FileOps.runTrash([a, ghost], trash: fakeTrash())
        XCTAssertEqual(out.completed.count, 1, "按实际成功数报告")
        XCTAssertEqual(out.failures.map(\.url.lastPathComponent), ["ghost.txt"])
        XCTAssertEqual(out.actions.map(\.kind), [.trash])
        let failing = FileOps.runTrash([try write(src.appendingPathComponent("b.txt"), "b")], trash: fakeTrash(fail: true))
        XCTAssertEqual(failing.completed.count, 0)
        XCTAssertEqual(failing.failures.count, 1, "全部失败不再报「已移到废纸篓 N 项」")
    }

    func testNeighborAfterTrashPicksNextThenPrevious() {
        let u = (0..<5).map { URL(fileURLWithPath: "/tmp/n\($0)") }
        XCTAssertEqual(FileOps.neighborAfterRemoving([u[1], u[2]], from: u), u[3])
        XCTAssertEqual(FileOps.neighborAfterRemoving([u[4]], from: u), u[3], "没有下一项就选上一项")
        XCTAssertNil(FileOps.neighborAfterRemoving(Set(u), from: u))
    }

    // MARK: 重命名

    func testCaseOnlyRenameSucceeds() throws {
        let a = try write(src.appendingPathComponent("readme.md"), "r")
        let out = try FileOps.renameItem(a, to: "README.md")
        XCTAssertEqual(out.lastPathComponent, "README.md")
        XCTAssertEqual(names(src), ["README.md"], "列表里只有改过大小写的一项")
        XCTAssertEqual(read(out), "r")
    }

    func testRenameRefusesRealCollisionAndMissingSource() throws {
        let a = try write(src.appendingPathComponent("a.txt"), "a")
        try write(src.appendingPathComponent("b.txt"), "b")
        guard case .failure(.exists) = FileOps.renameResult(a, to: "b.txt") else { return XCTFail("同名不同文件必须拒绝") }
        guard case .failure(.missing) = FileOps.renameResult(src.appendingPathComponent("nope.txt"), to: "x.txt") else { return XCTFail() }
        XCTAssertEqual(read(src.appendingPathComponent("b.txt")), "b")
    }

    // MARK: 压缩 / 解压

    func testArchiveKindNaming() {
        func k(_ n: String) -> String? { FileOps.archiveKind(of: URL(fileURLWithPath: "/tmp/" + n))?.base }
        XCTAssertEqual(k("x.tar.gz"), "x")
        XCTAssertEqual(k("x.TGZ"), "x")
        XCTAssertEqual(k("Pack.ZIP"), "Pack")
        XCTAssertEqual(k("data.csv.gz"), "data.csv")
        XCTAssertEqual(FileOps.archiveKind(of: URL(fileURLWithPath: "/tmp/data.csv.gz"))?.kind, .gzipFile)
        XCTAssertEqual(FileOps.archiveKind(of: URL(fileURLWithPath: "/tmp/x.tar.gz"))?.kind, .tar)
        XCTAssertNil(k(".gz"))
        XCTAssertNil(k("notes.txt"))
    }

    func testExtractFailureReportsErrorAndLeavesNoFolder() throws {
        let bad = try write(src.appendingPathComponent("broken.zip"), "this is not a zip")
        XCTAssertThrowsError(try FileOps.extract(bad))
        XCTAssertEqual(names(src), ["broken.zip"], "不留空文件夹、不留临时目录")
    }

    func testTarGzExtractsToBaseName() throws {
        let payload = home.appendingPathComponent("payload")
        try write(payload.appendingPathComponent("one.txt"), "1")
        try write(payload.appendingPathComponent("two.txt"), "2")
        let archive = src.appendingPathComponent("x.tar.gz")
        let r = FileOps.runTool("/usr/bin/tar", ["-czf", archive.path, "-C", payload.path, "one.txt", "two.txt"], control: nil)
        XCTAssertEqual(r.status, 0)
        let out = try FileOps.extract(archive)
        XCTAssertEqual(out.lastPathComponent, "x", "x.tar.gz 解到 x，不是 x.tar")
        XCTAssertEqual(names(out), ["one.txt", "two.txt"])
    }

    func testSingleGzipFileIsGunzipped() throws {
        let plain = home.appendingPathComponent("notes.txt")
        try write(plain, "hello gzip")
        let gz = src.appendingPathComponent("notes.txt.gz")
        FileManager.default.createFile(atPath: gz.path, contents: nil)
        let h = try FileHandle(forWritingTo: gz)
        let r = FileOps.runTool("/usr/bin/gzip", ["-c", plain.path], stdout: h, control: nil)
        try h.close()
        XCTAssertEqual(r.status, 0)
        let out = try FileOps.extract(gz)
        XCTAssertEqual(out.lastPathComponent, "notes.txt")
        XCTAssertEqual(read(out), "hello gzip")
    }

    func testUppercaseZipIsRecognizedAndCompressRoundTrips() throws {
        let a = try write(src.appendingPathComponent("a.txt"), "a")
        let b = try write(src.appendingPathComponent("-dash.txt"), "b")
        let zip = try FileOps.compress([a, b])
        XCTAssertEqual(zip.lastPathComponent, L("归档.zip"))
        XCTAssertFalse(names(src).contains { $0.hasPrefix(".fw-") }, "多项压缩不留临时文件")
        let upper = src.appendingPathComponent("PACK.ZIP")
        try FileManager.default.moveItem(at: zip, to: upper)
        let out = try FileOps.extract(upper)
        XCTAssertEqual(out.lastPathComponent, "PACK")
        XCTAssertEqual(names(out), ["-dash.txt", "a.txt"], "以「-」开头的文件名也压进去了")
    }

    func testCompressFailsHonestlyWhenAnItemIsMissing() throws {
        let a = try write(src.appendingPathComponent("a.txt"), "a")
        XCTAssertThrowsError(try FileOps.compress([a, src.appendingPathComponent("ghost.txt")]))
        XCTAssertEqual(names(src), ["a.txt"], "不产出缺项的压缩包")
        let single = try FileOps.compress([a])
        XCTAssertEqual(single.lastPathComponent, "a.zip")
        XCTAssertTrue(FileManager.default.fileExists(atPath: single.path), "成功时返回的文件真实存在")
    }

    // MARK: 撤销日志：复合记录往返 + 旧格式兼容

    func testUndoPayloadGroupsStepsInExecutionOrder() {
        let u = { (n: String) in URL(fileURLWithPath: "/tmp/" + n) }
        let actions = [FileAction(kind: .trash, from: u("d/a"), to: u("T/a")), FileAction(kind: .copy, from: u("s/a"), to: u("d/a")),
                       FileAction(kind: .copy, from: u("s/b"), to: u("d/b"))]
        let p = FileOps.undoPayload(actions, preferred: .copy)
        XCTAssertEqual(p?.kind, .copy)
        XCTAssertEqual(p?.pairs.count, 2)
        XCTAssertEqual(p?.steps?.map(\.kind), [.trash, .copy])
        XCTAssertEqual(p?.steps?.last?.pairs.count, 2)
        XCTAssertNil(FileOps.undoPayload([actions[1]], preferred: .copy)?.steps, "单一种动作就是普通单步记录")
        XCTAssertEqual(FileOps.undoPayload([FileAction(kind: .create, from: u("n"), to: u("n"))], preferred: .move)?.kind, .create,
                       "首选 kind 一个都没有时取第一个动作的 kind，记录不会因此丢掉")
    }

    func testCompoundUndoRecordRoundTripsThroughJournal() async throws {
        let old = try write(dst.appendingPathComponent("a.txt"), "old")
        let a = try write(src.appendingPathComponent("a.txt"), "new")
        let out = transfer([a], into: dst, mode: .copy, decisions: [a: .replace])
        let p = try XCTUnwrap(FileOps.undoPayload(out.actions, preferred: .copy))
        let writer = await UndoJournal()
        _ = await writer.recordApplied(name: "粘贴", kind: p.kind, pairs: p.pairs, steps: p.steps, collabTxID: nil)
        // 模拟重启：新实例从磁盘读
        let reader = await UndoJournal()
        let latest = await reader.latestUndoable()
        let rec = try XCTUnwrap(latest)
        XCTAssertEqual(rec.kind, .copy)
        XCTAssertEqual(rec.steps?.map(\.kind), [.trash, .copy])
        let raw = try String(contentsOf: home.appendingPathComponent("undo-journal.jsonl"), encoding: .utf8)
        XCTAssertTrue(raw.contains("\"v\":3"), "复合记录写成 v3")
        let r = UndoJournal.performReverse(rec, trashAction: undoTrash())
        XCTAssertEqual(r.done, 2)
        XCTAssertEqual(read(old), "old")
    }

    func testLegacyV2JournalLineStillReadable() async throws {
        let from = work.appendingPathComponent("orig.txt")
        let to = try write(work.appendingPathComponent("moved.txt"), "m")
        // 旧版本（v0.7.1～）原样写出的一行：没有 steps 键
        let line = #"{"v":2,"id":"legacy-1","event":"applied","name":"移动","kind":"move","pairs":[{"from":"\#(from.path)","to":"\#(to.path)"}],"ts":"2026-09-30T08:00:00Z"}"#
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try Data((line + "\n").utf8).write(to: home.appendingPathComponent("undo-journal.jsonl"))
        let journal = await UndoJournal()
        let latest = await journal.latestUndoable()
        let rec = try XCTUnwrap(latest)
        XCTAssertEqual(rec.id, "legacy-1")
        XCTAssertEqual(rec.kind, .move)
        XCTAssertNil(rec.steps)
        let r = UndoJournal.performReverse(rec, trashAction: undoTrash())
        XCTAssertEqual(r.done, 1)
        XCTAssertEqual(read(from), "m")
    }

    func testCreateKindUndoTrashesCreatedFolder() throws {
        let made = try FileOps.makeFolder(in: work) { $0 == 1 ? "New" : "New \($0)" }
        let second = try FileOps.makeFolder(in: work) { $0 == 1 ? "New" : "New \($0)" }
        XCTAssertEqual(second.lastPathComponent, "New 2")
        let rec = UndoableRecord(id: "c", name: "新建文件夹", kind: .create, pairs: [(from: made, to: made)], collabTxID: nil)
        XCTAssertEqual(UndoJournal.performReverse(rec, trashAction: undoTrash()).done, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: made.path))
        XCTAssertEqual(names(trashDir).count, 1, "撤销新建 = 进废纸篓，不是删除")
    }
}
