import XCTest
import FilewiseCore
@testable import Guiwei

// v0.7.4 F05：transactions.jsonl 的尾部读取。与整文件 history() 的结果必须一致，
// 且跨过 64 KB 读块边界、坏行、无结尾换行等情形都正确。FILEWISE_HOME 指向临时目录。
final class TransactionTailTests: XCTestCase {
    var home: URL!

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("TransactionTailTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        setenv("FILEWISE_HOME", home.path, 1)
    }

    override func tearDownWithError() throws {
        unsetenv("FILEWISE_HOME")
        try? FileManager.default.removeItem(at: home)
    }

    private func tx(_ id: String, _ status: String, _ n: Int) -> Transaction {
        Transaction(id: id, planID: "plan-\(n)", workspaceID: "ws", status: status,
                    operations: [FilewiseOperation(kind: .rename, from: "dir/文件-\(n)-原名.txt", to: "dir/文件-\(n)-新名字-带一些长度.txt")])
    }

    /// 写 count 条事务；每第 7 条是「对前面某条的 undone」（同 id 再记一次），模拟真实日志里的 applied / undone 成对
    @discardableResult
    private func seed(count: Int) throws -> [String] {
        var ids: [String] = []
        for n in 0..<count {
            if n % 7 == 6, let earlier = ids.dropLast().last { try FilewiseCore.record(tx(earlier, "undone", n)); ids.append(earlier); continue }
            let id = "tx-\(n)"
            try FilewiseCore.record(tx(id, "applied", n))
            ids.append(id)
        }
        return ids
    }

    private func journalURL() -> URL { FilewisePaths.journal }

    func testRecentHistoryEqualsFullHistorySuffixAcrossChunkBoundaries() throws {
        try seed(count: 1500)   // 约 600 B 一行 → 近 1 MB，远超 64 KB 一块
        let size = (try FileManager.default.attributesOfItem(atPath: journalURL().path)[.size] as? Int) ?? 0
        XCTAssertGreaterThan(size, 5 * 64 * 1024, "测试数据应跨越多个读块")
        let full = try FilewiseCore.history()
        XCTAssertEqual(full.count, 1500)
        for limit in [1, 2, 30, 99, 100, 101, 1499, 1500, 5000] {
            let tail = try FilewiseCore.recentHistory(limit: limit)
            let expected = Array(full.suffix(limit))
            XCTAssertEqual(tail.map(\.id), expected.map(\.id), "limit=\(limit) id 序列")
            XCTAssertEqual(tail.map(\.status), expected.map(\.status), "limit=\(limit) status 序列")
            XCTAssertEqual(tail.map(\.planID), expected.map(\.planID), "limit=\(limit) planID 序列")
        }
        XCTAssertTrue(try FilewiseCore.recentHistory(limit: 0).isEmpty)
        XCTAssertTrue(try FilewiseCore.recentHistory(limit: -3).isEmpty)
    }

    func testLatestTransactionEqualsLastWhereInFullHistory() throws {
        let ids = try seed(count: 1500)
        let full = try FilewiseCore.history()
        // 首条、中间、末尾、有 undone 覆盖的、不存在的
        var probes = [ids.first!, ids[700], ids.last!, "tx-6", "tx-5", "不存在的事务"]
        probes += full.filter { $0.status == "undone" }.prefix(5).map(\.id)
        for id in probes {
            let expected = full.last(where: { $0.id == id })
            let got = try FilewiseCore.latestTransaction(id: id)
            XCTAssertEqual(got?.id, expected?.id, "id=\(id)")
            XCTAssertEqual(got?.status, expected?.status, "id=\(id) 必须取最新那条（undone 覆盖 applied）")
            XCTAssertEqual(got?.planID, expected?.planID, "id=\(id)")
        }
    }

    func testMissingOrEmptyJournal() throws {
        XCTAssertFalse(FileManager.default.fileExists(atPath: journalURL().path))
        XCTAssertTrue(try FilewiseCore.recentHistory(limit: 30).isEmpty)
        XCTAssertNil(try FilewiseCore.latestTransaction(id: "x"))
        try Data().write(to: journalURL())
        XCTAssertTrue(try FilewiseCore.recentHistory(limit: 30).isEmpty)
        XCTAssertNil(try FilewiseCore.latestTransaction(id: "x"))
    }

    func testSingleLineAndNoTrailingNewline() throws {
        try FilewiseCore.record(tx("only", "applied", 1))
        XCTAssertEqual(try FilewiseCore.recentHistory(limit: 30).map(\.id), ["only"])
        // 去掉结尾换行：最后一行没有换行符也要被读到
        var data = try Data(contentsOf: journalURL())
        XCTAssertEqual(data.last, 10)
        data.removeLast()
        try data.write(to: journalURL())
        XCTAssertEqual(try FilewiseCore.recentHistory(limit: 30).map(\.id), ["only"])
        XCTAssertEqual(try FilewiseCore.latestTransaction(id: "only")?.status, "applied")
    }

    func testCorruptLinesInTailAreSkippedNotFatal() throws {
        try FilewiseCore.record(tx("a", "applied", 1))
        let handle = try FileHandle(forWritingTo: journalURL())
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{ this line is corrupt\n".utf8))
        try handle.close()
        try FilewiseCore.record(tx("b", "applied", 2))
        XCTAssertThrowsError(try FilewiseCore.history(), "整份 history() 遇坏行照旧整体失败（行为未改）")
        XCTAssertEqual(try FilewiseCore.recentHistory(limit: 30).map(\.id), ["a", "b"], "尾部读取跳过坏行，其余照常")
        XCTAssertEqual(try FilewiseCore.latestTransaction(id: "a")?.id, "a")
    }

    func testLineLongerThanOneChunkIsReadWhole() throws {
        // 一行 > 64 KB（一次操作带很多文件）：块边界落在行中间也要拼回完整
        let ops = (0..<900).map { FilewiseOperation(kind: .move, from: "d/来源文件名很长-\($0).txt", to: "d/目标文件名也很长-\($0).txt") }
        let big = Transaction(id: "big", planID: "p", workspaceID: "ws", status: "applied", operations: ops)
        try FilewiseCore.record(tx("before", "applied", 0))
        try FilewiseCore.record(big)
        try FilewiseCore.record(tx("after", "applied", 2))
        let line = try JSONEncoder().encode(big).count
        XCTAssertGreaterThan(line, 64 * 1024, "测试数据应让单行超过一块")
        let tail = try FilewiseCore.recentHistory(limit: 30)
        XCTAssertEqual(tail.map(\.id), ["before", "big", "after"])
        XCTAssertEqual(tail[1].operations.count, 900)
        XCTAssertEqual(try FilewiseCore.latestTransaction(id: "big")?.operations.count, 900)
        XCTAssertEqual(try FilewiseCore.latestTransaction(id: "before")?.id, "before", "要能越过超长行读到更早的记录")
    }

    func testTailReadIsMuchFasterThanFullHistoryOnLargeJournal() throws {
        try seed(count: 3000)
        func timeMs(_ body: () throws -> Void) rethrows -> Double {
            let t0 = DispatchTime.now().uptimeNanoseconds
            try body()
            return Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
        }
        let size = (try FileManager.default.attributesOfItem(atPath: journalURL().path)[.size] as? Int) ?? 0
        var oldMs: [Double] = [], newMs: [Double] = []
        for round in 0..<5 {
            let oldBody = { _ = Array(try FilewiseCore.history().suffix(30).reversed()) }
            let newBody = { _ = Array(try FilewiseCore.recentHistory(limit: 30).reversed()) }
            if round % 2 == 0 { oldMs.append(try timeMs(oldBody)); newMs.append(try timeMs(newBody)) }
            else { newMs.append(try timeMs(newBody)); oldMs.append(try timeMs(oldBody)) }
        }
        let om = oldMs.sorted()[2], nm = newMs.sorted()[2]
        print(String(format: "[F05 perf] transactions.jsonl %d 条 / %.1f MB · 协作面板取最近 30 条：旧（整读）%.1f ms · 新（读尾部）%.2f ms · 旧/新 = %.0f×（5 轮交替配对中位数，debug 构建）",
                     3000, Double(size) / 1_048_576, om, nm, om / max(nm, 1e-6)))
        XCTAssertLessThan(nm * 10, om)
    }
}
