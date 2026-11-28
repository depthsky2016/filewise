import XCTest
@testable import Guiwei

// v0.7.4 F05：UndoJournal 在内存里维护「最新可撤销项」，canUndo / undoName 不再整文件读 + 解码。
// 验收：缓存与「整文件重读」的旧算法在追加 / 撤销 / 重启后结果一致；渲染路径上不再重读文件；
// 外部写入（另一个实例 / 进程）能被感知。全程 FILEWISE_HOME 指向临时目录，不碰真实数据。
final class UndoJournalCacheTests: XCTestCase {
    var home: URL!
    var workDir: URL!

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("UndoJournalCacheTests-" + UUID().uuidString)
        workDir = home.appendingPathComponent("files")
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        setenv("FILEWISE_HOME", home.path, 1)
    }

    override func tearDownWithError() throws {
        unsetenv("FILEWISE_HOME")
        try? FileManager.default.removeItem(at: home)
    }

    // MARK: 旧算法（v0.7.3 latestUndoable 原样保留作对照：每次整文件读 + 折叠）

    @MainActor
    private func legacyLatestUndoableID(_ journal: UndoJournal) -> String? {
        let all = journal.readAll()
        let folded = UndoJournal.fold(all)
        var lastAppliedIndex: [String: Int] = [:]
        for (i, e) in all.enumerated() where e.event == "applied" { lastAppliedIndex[e.id] = i }
        return lastAppliedIndex
            .filter { folded[$0.key]?.event == "applied" }
            .max(by: { $0.value < $1.value })?.key
    }

    @MainActor
    private func legacyCanUndoAndName(_ journal: UndoJournal) -> (Bool, String) {
        guard let id = legacyLatestUndoableID(journal), let e = UndoJournal.fold(journal.readAll())[id] else { return (false, "") }
        return (true, e.name)
    }

    /// 缓存答案 == 旧算法答案（id、名字、canUndo），在这一刻、对这个实例
    private func assertMatchesLegacy(_ journal: UndoJournal, _ label: String, file: StaticString = #filePath, line: UInt = #line) async {
        let cached = await journal.latestUndoable()
        let legacyID = await legacyLatestUndoableID(journal)
        let cachedCan = await journal.canUndo
        let cachedName = await journal.undoName
        let legacy = await legacyCanUndoAndName(journal)
        XCTAssertEqual(cached?.id, legacyID, "[\(label)] 最新可撤销项 id 与整文件重读不一致", file: file, line: line)
        XCTAssertEqual(cachedCan, legacy.0, "[\(label)] canUndo 不一致", file: file, line: line)
        XCTAssertEqual(cachedName, legacy.1, "[\(label)] undoName 不一致", file: file, line: line)
        // 「重启」：全新实例只从磁盘重建，答案也必须相同
        let restarted = await UndoJournal()
        let restartedID = await restarted.latestUndoable()?.id
        XCTAssertEqual(restartedID, legacyID, "[\(label)] 重启后重建的答案不一致", file: file, line: line)
    }

    private func undo(_ journal: UndoJournal) async -> UndoOutcome {
        await withCheckedContinuation { continuation in
            Task { @MainActor in journal.undoLatest { outcome, _ in continuation.resume(returning: outcome) } }
        }
    }

    /// 造一条真实可撤销的改名：to 文件存在，撤销会把它挪回 from。
    private func record(_ journal: UndoJournal, _ n: Int, name: String? = nil) async throws -> String {
        let from = workDir.appendingPathComponent("orig-\(n).txt")
        let to = workDir.appendingPathComponent("renamed-\(n).txt")
        try Data("x\(n)".utf8).write(to: to)
        let id = await journal.recordApplied(name: name ?? "操作\(n)", kind: .rename, pairs: [(from: from, to: to)], collabTxID: nil)
        return try XCTUnwrap(id)
    }

    // MARK: 一致性：追加 / 撤销 / 重启

    func testCacheMatchesFullRereadThroughAppendUndoAndRestart() async throws {
        let journal = await UndoJournal()
        await assertMatchesLegacy(journal, "空日志")

        var ids: [String] = []
        for n in 1...5 {
            ids.append(try await record(journal, n))
            await assertMatchesLegacy(journal, "追加第 \(n) 条")
        }
        let latest = await journal.latestUndoable()?.id
        XCTAssertEqual(latest, ids.last)

        // 连续撤销：每撤一条，栈顶退回上一条，直到清空
        for expectedNext in ([ids[3], ids[2], ids[1], ids[0]] as [String?]) + [nil] {
            guard case .full = await undo(journal) else { return XCTFail("撤销应成功") }
            await assertMatchesLegacy(journal, "撤销后")
            let top = await journal.latestUndoable()?.id
            XCTAssertEqual(top, expectedNext)
        }
        let canUndoWhenEmpty = await journal.canUndo
        XCTAssertFalse(canUndoWhenEmpty)
    }

    func testInterleavedAppendAndUndoKeepsWriteOrder() async throws {
        let journal = await UndoJournal()
        let a = try await record(journal, 1)
        let b = try await record(journal, 2)
        guard case .full = await undo(journal) else { return XCTFail() }   // 撤销 b
        let c = try await record(journal, 3)                               // c 写在 b 的 undone 之后
        await assertMatchesLegacy(journal, "撤销后再追加")
        var top = await journal.latestUndoable()?.id
        XCTAssertEqual(top, c)
        guard case .full = await undo(journal) else { return XCTFail() }   // 撤销 c → 退回 a（不是已撤销的 b）
        top = await journal.latestUndoable()?.id
        XCTAssertEqual(top, a, "已撤销的 b 不能因为写入位置靠后而重新冒出来")
        XCTAssertNotEqual(top, b)
        await assertMatchesLegacy(journal, "退回 a")
    }

    func testRebuildMatchesLegacyOnHandcraftedLogWithReappliedAndGarbageLines() async throws {
        // 手工构造：同一 id 先 applied、undone、又 applied（折叠后是 applied，位置取最后那条 applied）；
        // 夹一行无法解码的垃圾、一行空行；旧算法 compactMap 会跳过它们，重建也必须一样。
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        func entry(_ id: String, _ event: String, _ name: String) -> String {
            let e = UndoJournalEntry(v: 2, id: id, event: event, name: name, kind: .move,
                                      pairs: [UndoPair(from: "/tmp/a-\(id)", to: "/tmp/b-\(id)")], ts: Date(), collabTxID: nil, skipped: nil)
            return String(data: try! enc.encode(e), encoding: .utf8)!
        }
        let lines = [
            entry("x", "applied", "X1"),
            entry("y", "applied", "Y1"),
            "{ not json at all",
            entry("x", "undone", "X1"),
            "",
            entry("z", "applied", "Z1"),
            entry("x", "applied", "X2"),      // x 再次 applied，位置在 z 之后
            entry("y", "undone", "Y1"),
        ]
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try (lines.joined(separator: "\n") + "\n").write(to: home.appendingPathComponent("undo-journal.jsonl"), atomically: true, encoding: .utf8)

        let journal = await UndoJournal()
        await assertMatchesLegacy(journal, "手工日志")
        let top = await journal.latestUndoable()
        XCTAssertEqual(top?.id, "x")
        XCTAssertEqual(top?.name, "X2", "x 折叠后是最后一次 applied，名字取那一条")
        // 先摘 x → 栈顶退回 z
        let stack = UndoJournal.undoableStack(from: await journal.readAll())
        XCTAssertEqual(stack.map(\.id), ["z", "x"])
    }

    func testStaticRebuildMatchesLegacyOnRandomHistories() {
        // 随机历史（固定种子）：重建栈的栈顶 == 旧算法答案；整个栈的 id 序列 == 旧算法按位置排序的集合
        var rng = SeededRNG(seed: 20261003)
        for trial in 0..<200 {
            var entries: [UndoJournalEntry] = []
            let ids = (0..<8).map { "id\($0)" }
            for _ in 0..<Int.random(in: 0...40, using: &rng) {
                let id = ids.randomElement(using: &rng)!
                let event = Bool.random(using: &rng) ? "applied" : "undone"
                entries.append(UndoJournalEntry(v: 2, id: id, event: event, name: id, kind: .move, pairs: [], ts: Date(), collabTxID: nil, skipped: nil))
            }
            let folded = UndoJournal.fold(entries)
            var lastApplied: [String: Int] = [:]
            for (i, e) in entries.enumerated() where e.event == "applied" { lastApplied[e.id] = i }
            let expected = lastApplied.filter { folded[$0.key]?.event == "applied" }.sorted { $0.value < $1.value }.map(\.key)
            XCTAssertEqual(UndoJournal.undoableStack(from: entries).map(\.id), expected, "随机历史 #\(trial)")
        }
    }

    // MARK: 渲染路径不再读文件

    func testRenderPathDoesNotRereadTheFile() async throws {
        let journal = await UndoJournal()
        _ = try await record(journal, 1)
        _ = try await record(journal, 2)
        await journal.flushForTesting()
        var reloads = await journal.fullReloadCount
        XCTAssertLessThanOrEqual(reloads, 1, "首次对齐最多整读一次")

        for _ in 0..<200 {
            _ = await journal.canUndo
            _ = await journal.undoName
            _ = await journal.latestUndoable()
        }
        let afterRender = await journal.fullReloadCount
        XCTAssertEqual(afterRender, reloads, "200 轮 canUndo / undoName / latestUndoable 不该再整读文件")

        // 自己追加和自己撤销也是增量更新，不触发整读
        _ = try await record(journal, 3)
        guard case .full = await undo(journal) else { return XCTFail() }
        _ = await journal.canUndo
        reloads = await journal.fullReloadCount
        XCTAssertEqual(reloads, afterRender, "追加 / 撤销走增量，不整读")
    }

    // MARK: 外部写入感知

    func testExternalWriterByAnotherInstanceIsPickedUp() async throws {
        let reader = await UndoJournal()
        let before = await reader.latestUndoable()
        XCTAssertNil(before)

        let writer = await UndoJournal()   // 另一个实例（等价于另一个进程）写同一份日志
        let id = try await record(writer, 1)
        await writer.flushForTesting()

        let seen = await reader.latestUndoable()
        XCTAssertEqual(seen?.id, id, "reader 的缓存要能感知别的实例刚写入的记录")
        let reloads = await reader.fullReloadCount
        XCTAssertGreaterThanOrEqual(reloads, 2, "外部写入应触发一次重读")
        await assertMatchesLegacy(reader, "外部写入后")
    }

    func testOwnAppendAfterExternalWriteDoesNotLoseExternalRecord() async throws {
        let mine = await UndoJournal()
        _ = try await record(mine, 1)                 // 先对齐一次
        let other = await UndoJournal()
        let externalID = try await record(other, 2)   // 别人写了一条
        let ownID = try await record(mine, 3)         // 我再写：写之前必须先吃进别人那条
        await assertMatchesLegacy(mine, "交叉写入")
        let top = await mine.latestUndoable()?.id
        XCTAssertEqual(top, ownID)
        guard case .full = await undo(mine) else { return XCTFail() }
        let afterUndo = await mine.latestUndoable()?.id
        XCTAssertEqual(afterUndo, externalID, "撤掉自己那条后，栈顶应是别人写的那条（没被缓存丢掉）")
    }

    func testMissingFileThenCreatedByOtherInstance() async throws {
        let journal = await UndoJournal()
        let canUndoWhenMissing = await journal.canUndo
        XCTAssertFalse(canUndoWhenMissing)
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent("undo-journal.jsonl").path))
        let other = await UndoJournal()
        _ = try await record(other, 1)
        let canUndoAfter = await journal.canUndo
        XCTAssertTrue(canUndoAfter, "文件从无到有也要被感知")
    }

    // MARK: 耗时对比（同批交替配对；debug 构建，绝对值仅供参考）

    func testCanUndoTimingReportAgainstFullReread() async throws {
        let journal = await UndoJournal()
        let total = 2000
        for n in 0..<total {
            let from = workDir.appendingPathComponent("o\(n)"), to = workDir.appendingPathComponent("r\(n)")
            await journal.recordApplied(name: "批量重命名 \(n)", kind: .rename, pairs: [(from: from, to: to), (from: from, to: to), (from: from, to: to)], collabTxID: nil)
        }
        let fileSize = (try FileManager.default.attributesOfItem(atPath: home.appendingPathComponent("undo-journal.jsonl").path)[.size] as? Int) ?? 0

        // 冷启动：全新实例第一次对齐 = 一次整读（只在启动时发生一次）
        let coldStart = DispatchTime.now().uptimeNanoseconds
        let fresh = await UndoJournal()
        _ = await fresh.canUndo
        let coldMs = Double(DispatchTime.now().uptimeNanoseconds - coldStart) / 1e6

        func timeMs(_ body: () async -> Void) async -> Double {
            let t0 = DispatchTime.now().uptimeNanoseconds
            await body()
            return Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
        }
        let calls = 8
        var oldMs: [Double] = [], newMs: [Double] = []
        for round in 0..<5 {
            let oldBody: () async -> Void = { for _ in 0..<calls { _ = await self.legacyCanUndoAndName(journal) } }
            let newBody: () async -> Void = { for _ in 0..<calls { _ = await journal.canUndo; _ = await journal.undoName } }
            if round % 2 == 0 { oldMs.append(await timeMs(oldBody)); newMs.append(await timeMs(newBody)) }
            else { newMs.append(await timeMs(newBody)); oldMs.append(await timeMs(oldBody)) }
        }
        let om = oldMs.sorted()[2] / Double(calls), nm = newMs.sorted()[2] / Double(calls)
        print(String(format: "[F05 perf] 日志 %d 条 / %.1f MB · 每次 canUndo+undoName：旧（整读）%.2f ms · 新（缓存）%.4f ms · 旧/新 = %.0f×；冷启动首次对齐 %.1f ms（5 轮交替配对中位数，debug 构建）",
                     total, Double(fileSize) / 1_048_576, om, nm, om / max(nm, 1e-6), coldMs))
        XCTAssertLessThan(nm * 20, om, "缓存读取应比整文件重读快一个数量级以上")
    }
}

/// 固定种子的随机源，随机历史测试可复现
private struct SeededRNG: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}
