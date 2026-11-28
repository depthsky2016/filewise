import XCTest
import SQLite3
@testable import Guiwei

/// 索引瘦身（SZ-04 / F06 / F08）：外部内容 FTS、旧库迁移、入库上限、增量 VACUUM、写入耗时。
/// 全部用合成库 + 临时目录；作者 本机的真实索引库不碰。
final class ContentIndexSlimmingTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("FilewiseIndexSlimTests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let dir { try? FileManager.default.removeItem(at: dir) }
    }

    private func dbURL(_ name: String) -> URL { dir.appendingPathComponent(name) }

    private func bytes(_ url: URL) -> Int64 {
        ["", "-wal"].reduce(Int64(0)) { $0 + Int64(((try? FileManager.default.attributesOfItem(atPath: url.path + $1))?[.size] as? NSNumber)?.int64Value ?? 0) }
    }

    /// 直接用 sqlite3 读一个标量（独立连接，验证磁盘上的真实状态）。
    private func scalar(_ url: URL, _ sql: String) -> String? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW, let c = sqlite3_column_text(stmt, 0) else { return nil }
        return String(cString: c)
    }

    // MARK: 迁移：前后搜索结果逐条一致

    private static let queries = ["invoice", "contract meeting", "budget", "release checklist", "quarterly report", "migration", "backup policy",
                                  "customer", "token17", "token250", "warranty estimate", "inv", "dat", "违约金", "杭州盈阳酒店", "合同总额", "季度报告 采购订单",
                                  "付款条件", "供应商", "不存在的词语", "nonexistentterm", "delivery schedule", "proposal", "security"]

    private func assertSameRows(_ a: [ContentIndexSearchRow], _ b: [ContentIndexSearchRow], _ query: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(a.count, b.count, "「\(query)」命中条数前后不同", file: file, line: line)
        for (x, y) in zip(a, b) {
            XCTAssertEqual(x.path, y.path, "「\(query)」顺序 / 路径不同", file: file, line: line)
            XCTAssertEqual(x.name, y.name, file: file, line: line)
            XCTAssertEqual(x.directory, y.directory, file: file, line: line)
            XCTAssertEqual(x.modified, y.modified, file: file, line: line)
            XCTAssertEqual(x.size, y.size, file: file, line: line)
            XCTAssertEqual(x.source, y.source, file: file, line: line)
            XCTAssertEqual(x.snippet, y.snippet, "「\(query)」摘要不同：\(x.path)", file: file, line: line)
        }
    }

    func testMigrationKeepsEverySearchResultIdenticalAndShrinksTheFile() async throws {
        let url = dbURL("legacy.sqlite")
        var corpus = SyntheticCorpus()
        let legacy = try LegacyContentIndexDB(url: url)
        for i in 0..<400 { try legacy.upsert(corpus.document(index: i, words: 180)) }
        // 旧库的真实形态：有更新（同路径再写）、有删除
        for i in stride(from: 0, to: 400, by: 7) { try legacy.upsert(corpus.document(index: i, words: 150)) }
        for i in stride(from: 3, to: 400, by: 13) { try legacy.remove(path: corpus.document(index: i, words: 1).path) }

        var before: [String: [ContentIndexSearchRow]] = [:]
        for q in Self.queries { before[q] = try legacy.search(q, limit: 50) }
        XCTAssertGreaterThan(before.values.filter { !$0.isEmpty }.count, 15, "语料要有足够多的命中，对比才有意义")
        legacy.checkpointAndClose()
        let oldBytes = bytes(url)
        XCTAssertEqual(scalar(url, "PRAGMA user_version"), "0")

        let db = try ContentIndexDatabase(url: url)
        let outcome = try await db.migrateIfNeeded()
        guard case .migrated(let docs) = outcome else { return XCTFail("期望迁移成功，实际 \(outcome)") }
        let expectedDocs = 400 - (3..<400).filter { ($0 - 3) % 13 == 0 }.count
        XCTAssertEqual(docs, expectedDocs)
        let count = try await db.count()
        XCTAssertEqual(count, expectedDocs)

        for q in Self.queries {
            let after = try await db.search(q, limit: 50)
            assertSameRows(before[q] ?? [], after, q)
        }
        let consistent = try await db.integrityCheck()
        XCTAssertTrue(consistent, "迁移后 FTS 与 documents 必须一致")

        // 结构：v2、外部内容 FTS、显式 id 主键、增量 vacuum
        XCTAssertEqual(scalar(url, "PRAGMA user_version"), "2")
        XCTAssertTrue(scalar(url, "SELECT sql FROM sqlite_master WHERE name = 'content_fts'")?.contains("content='documents'") == true)
        XCTAssertTrue(scalar(url, "SELECT sql FROM sqlite_master WHERE name = 'documents'")?.contains("id INTEGER PRIMARY KEY") == true)
        XCTAssertEqual(scalar(url, "PRAGMA auto_vacuum"), "2")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path + ".migrating"), "暂存文件不能残留")

        // 迁移后的库继续可写：新增、更新都能搜到，旧词摘干净
        let fresh = ContentIndexDocument(path: "/corpus/new.txt", name: "new.txt", directory: "/corpus", extensionName: "txt",
                                         modified: .now, size: 10, source: "text", text: "brandnewterm appears here")
        try await db.upsert(fresh)
        let hit = try await db.search("brandnewterm", limit: 5)
        XCTAssertEqual(hit.map(\.path), ["/corpus/new.txt"])

        try await db.checkpoint()
        let newBytes = bytes(url)
        print("MIGRATION size legacy=\(oldBytes) migrated=\(newBytes) ratio=\(String(format: "%.3f", Double(newBytes) / Double(oldBytes))) docs=\(docs)")
        XCTAssertLessThan(Double(newBytes), Double(oldBytes) * 0.80, "迁移后体积应明显下降（旧 \(oldBytes) → 新 \(newBytes)）")
    }

    func testMigrationIsIdempotentAndInitDoesNotTouchALegacyFile() async throws {
        let url = dbURL("legacy2.sqlite")
        var corpus = SyntheticCorpus()
        let legacy = try LegacyContentIndexDB(url: url)
        for i in 0..<20 { try legacy.upsert(corpus.document(index: i, words: 40)) }
        legacy.checkpointAndClose()
        let before = try Data(contentsOf: url)

        let db = try ContentIndexDatabase(url: url)    // init 只打开，不迁移（它可能跑在主线程）
        XCTAssertEqual(scalar(url, "PRAGMA user_version"), "0")
        XCTAssertEqual(try Data(contentsOf: url).count, before.count, "init 之后旧库文件原样")

        let first = try await db.migrateIfNeeded()
        let second = try await db.migrateIfNeeded()
        XCTAssertEqual(first, .migrated(documents: 20))
        XCTAssertEqual(second, .notNeeded)
        try await db.checkpoint()

        let reopened = try ContentIndexDatabase(url: url)
        let third = try await reopened.migrateIfNeeded()
        XCTAssertEqual(third, .notNeeded, "已是 v2 的库再打开不会重复迁移")
        let n = try await reopened.count()
        XCTAssertEqual(n, 20)
    }

    func testStaleStagingFileFromAnInterruptedMigrationIsCleanedUpOnOpen() async throws {
        let url = dbURL("stale.sqlite")
        let staging = URL(fileURLWithPath: url.path + ".migrating")
        try Data(repeating: 9, count: 4096).write(to: staging)
        try Data(repeating: 9, count: 64).write(to: URL(fileURLWithPath: staging.path + "-journal"))
        let db = try ContentIndexDatabase(url: url)            // 全新库、没有待迁移的旧库
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path), "打断的迁移留下的暂存文件应被清掉")
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path + "-journal"))
        let n = try await db.count(); XCTAssertEqual(n, 0)
    }

    func testReopeningAV2DatabaseDoesNotRewriteTheVersionHeader() async throws {
        let url = dbURL("reopen.sqlite")
        let db = try ContentIndexDatabase(url: url)
        try await db.upsert(ContentIndexDocument(path: "/x.txt", name: "x.txt", directory: "/", extensionName: "txt", modified: .now, size: 1, source: "text", text: "reopen"))
        try await db.checkpoint()
        let before = try Data(contentsOf: url)
        for _ in 0..<3 { _ = try ContentIndexDatabase(url: url) }
        XCTAssertEqual(bytes(URL(fileURLWithPath: url.path + "-wal")), 0, "只读式地打开 v2 库，不该在 WAL 里写出新帧")
        XCTAssertEqual(try Data(contentsOf: url), before)
    }

    func testAnyOperationOnALegacyDatabaseMigratesItFirst() async throws {
        let url = dbURL("legacy3.sqlite")
        let legacy = try LegacyContentIndexDB(url: url)
        try legacy.upsert(ContentIndexDocument(path: "/a/x.txt", name: "x.txt", directory: "/a", extensionName: "txt", modified: .now, size: 5,
                                               source: "text", text: "lazymigration probe"))
        legacy.checkpointAndClose()
        let db = try ContentIndexDatabase(url: url)
        let rows = try await db.search("lazymigration", limit: 5)      // 没有显式 migrate，直接搜
        XCTAssertEqual(rows.map(\.path), ["/a/x.txt"])
        XCTAssertEqual(scalar(url, "PRAGMA user_version"), "2")
    }

    func testMigrationFailureFallsBackToAnEmptyButUsableIndex() async throws {
        // 造一个「迁不过去」的旧库：documents 缺 indexed_at 列，INSERT … SELECT 必然失败
        let url = dbURL("broken.sqlite")
        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &raw), SQLITE_OK)
        sqlite3_exec(raw, "CREATE TABLE documents (path TEXT PRIMARY KEY, name TEXT, directory TEXT, extension TEXT, modified REAL, size INTEGER, source TEXT, text TEXT); INSERT INTO documents VALUES ('/a','a','/','txt',0,1,'text','hello');", nil, nil, nil)
        sqlite3_close(raw)

        let db = try ContentIndexDatabase(url: url)
        let outcome = try await db.migrateIfNeeded()
        guard case .rebuiltEmpty = outcome else { return XCTFail("期望退回清空重建，实际 \(outcome)") }
        let n = try await db.count()
        XCTAssertEqual(n, 0)
        XCTAssertEqual(scalar(url, "PRAGMA user_version"), "2")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path + ".migrating"))

        try await db.upsert(ContentIndexDocument(path: "/b.txt", name: "b.txt", directory: "/", extensionName: "txt", modified: .now, size: 3,
                                                 source: "text", text: "afterfallback works"))
        let rows = try await db.search("afterfallback", limit: 5)
        XCTAssertEqual(rows.map(\.path), ["/b.txt"])
        let ok = try await db.integrityCheck()
        XCTAssertTrue(ok)
    }

    // MARK: 外部内容 FTS 的增删改一致性

    func testUpsertUpdateRemoveAndPruneKeepTheFullTextIndexConsistent() async throws {
        let db = try ContentIndexDatabase(url: dbURL("v2.sqlite"))
        func doc(_ path: String, _ text: String, name: String? = nil) -> ContentIndexDocument {
            ContentIndexDocument(path: path, name: name ?? URL(fileURLWithPath: path).lastPathComponent,
                                 directory: URL(fileURLWithPath: path).deletingLastPathComponent().path, extensionName: "txt",
                                 modified: .now, size: Int64(text.utf8.count), source: "text", text: text)
        }
        try await db.upsert(doc("/r/a/one.txt", "alpha original body"))
        try await db.upsert(doc("/r/a/two.txt", "beta shared words"))
        try await db.upsert(doc("/r/b/three.txt", "gamma shared words"))
        var consistent = try await db.integrityCheck(); XCTAssertTrue(consistent)

        // 同路径更新：旧词必须从索引里摘干净，新词可搜，条数不变
        try await db.upsert(doc("/r/a/one.txt", "delta replacement body", name: "renamed-one.txt"))
        var rows = try await db.search("alpha", limit: 10); XCTAssertTrue(rows.isEmpty, "旧内容必须摘干净")
        rows = try await db.search("delta", limit: 10); XCTAssertEqual(rows.map(\.path), ["/r/a/one.txt"])
        rows = try await db.search("renamed", limit: 10); XCTAssertEqual(rows.map(\.path), ["/r/a/one.txt"], "文件名列也要更新")
        var n = try await db.count(); XCTAssertEqual(n, 3)
        consistent = try await db.integrityCheck(); XCTAssertTrue(consistent)

        // 行 id 在更新前后不变（FTS rowid 靠它对齐）
        let id1 = scalar(dbURL("v2.sqlite"), "SELECT id FROM documents WHERE path = '/r/a/one.txt'")
        try await db.upsert(doc("/r/a/one.txt", "epsilon second replacement"))
        XCTAssertEqual(scalar(dbURL("v2.sqlite"), "SELECT id FROM documents WHERE path = '/r/a/one.txt'"), id1)

        // removeUnder：删子树，但不误删「同前缀的兄弟目录」
        try await db.upsert(doc("/r/a-sibling/four.txt", "zeta shared words"))
        try await db.removeUnder(root: "/r/a")
        rows = try await db.search("shared", limit: 10)
        XCTAssertEqual(Set(rows.map(\.path)), ["/r/b/three.txt", "/r/a-sibling/four.txt"], "/r/a 子树删掉，/r/a-sibling 与 /r/b 不动")
        n = try await db.count(); XCTAssertEqual(n, 2)
        consistent = try await db.integrityCheck(); XCTAssertTrue(consistent)

        // removeUnder 也能删单个文件路径
        try await db.removeUnder(root: "/r/b/three.txt")
        rows = try await db.search("gamma", limit: 10); XCTAssertTrue(rows.isEmpty)

        // prune：不在 existingPaths 里、且属于某个 root 的才删
        try await db.upsert(doc("/r/b/keep.txt", "eta keep me"))
        try await db.upsert(doc("/other/outside.txt", "theta outside root"))
        try await db.prune(roots: ["/r"], existingPaths: ["/r/b/keep.txt"])
        rows = try await db.search("zeta", limit: 10); XCTAssertTrue(rows.isEmpty, "/r 下不在 existing 里的被清")
        rows = try await db.search("eta", limit: 10); XCTAssertEqual(rows.map(\.path), ["/r/b/keep.txt"])
        rows = try await db.search("theta", limit: 10); XCTAssertEqual(rows.map(\.path), ["/other/outside.txt"], "root 之外的不动")
        consistent = try await db.integrityCheck(); XCTAssertTrue(consistent)

        // clearAll 之后结构还在、可继续写
        try await db.clearAll()
        n = try await db.count(); XCTAssertEqual(n, 0)
        try await db.upsert(doc("/r/z.txt", "iota after clear"))
        rows = try await db.search("iota", limit: 10); XCTAssertEqual(rows.map(\.path), ["/r/z.txt"])
        consistent = try await db.integrityCheck(); XCTAssertTrue(consistent)
    }

    /// 审查 F13：删除 / 更新走 `DELETE FROM content_fts WHERE rowid = ?`，由 FTS5 自己去 documents 读旧值，
    /// 不再把旧正文拉进 Swift 内存。旧库迁移来的行正文最长 20 万字符，是最坏情形——在这种行上做各种删改，FTS 必须始终一致。
    func testDeletingAndUpdatingHugeMigratedRowsKeepsTheFullTextIndexConsistent() async throws {
        let url = dbURL("huge.sqlite")
        let legacy = try LegacyContentIndexDB(url: url)
        var corpus = SyntheticCorpus()
        var longest = 0
        for i in 0..<12 {
            let body = corpus.text(words: 20_000) + " hugeterm\(i)x"
            longest = max(longest, body.count)
            let folder = "/huge/d\(i % 3)"
            try legacy.upsert(ContentIndexDocument(path: "\(folder)/f\(i).txt", name: "f\(i).txt", directory: folder, extensionName: "txt",
                                                   modified: .now, size: Int64(body.utf8.count), source: "text", text: body))
        }
        legacy.checkpointAndClose()
        XCTAssertGreaterThan(longest, 100_000, "测试前提：正文要够大，才是「旧库里的超大行」")

        let db = try ContentIndexDatabase(url: url)
        let outcome = try await db.migrateIfNeeded()
        guard case .migrated(let docs) = outcome else { return XCTFail("期望迁移成功，实际 \(outcome)") }
        XCTAssertEqual(docs, 12)
        var consistent = try await db.integrityCheck(); XCTAssertTrue(consistent)
        var rows = try await db.search("hugeterm4x", limit: 5); XCTAssertEqual(rows.map(\.path), ["/huge/d1/f4.txt"])

        // 更新：旧内容摘干净
        let small = ContentIndexDocument(path: "/huge/d1/f4.txt", name: "f4.txt", directory: "/huge/d1", extensionName: "txt",
                                         modified: .now, size: 20, source: "text", text: "tinyreplacement")
        try await db.upsert(small)
        rows = try await db.search("hugeterm4x", limit: 5); XCTAssertTrue(rows.isEmpty, "超大旧行被更新后，旧词必须摘干净")
        rows = try await db.search("tinyreplacement", limit: 5); XCTAssertEqual(rows.map(\.path), ["/huge/d1/f4.txt"])
        consistent = try await db.integrityCheck(); XCTAssertTrue(consistent)

        // removeUnder：整个子树
        try await db.removeUnder(root: "/huge/d0")
        for i in [0, 3, 6, 9] { rows = try await db.search("hugeterm\(i)x", limit: 5); XCTAssertTrue(rows.isEmpty, "d0 子树的 hugeterm\(i) 必须删净") }
        rows = try await db.search("hugeterm1x", limit: 5); XCTAssertEqual(rows.map(\.path), ["/huge/d1/f1.txt"], "别的子树不受影响")
        consistent = try await db.integrityCheck(); XCTAssertTrue(consistent)

        // prune：d2 整个目录已不在 existingPaths 里
        try await db.prune(roots: ["/huge"], existingPaths: ["/huge/d1/f1.txt", "/huge/d1/f4.txt", "/huge/d1/f7.txt", "/huge/d1/f10.txt"])
        for i in [2, 5, 8, 11] { rows = try await db.search("hugeterm\(i)x", limit: 5); XCTAssertTrue(rows.isEmpty) }
        let n = try await db.count(); XCTAssertEqual(n, 4)
        consistent = try await db.integrityCheck(); XCTAssertTrue(consistent)
    }

    func testRowIdsAndSearchSurviveAFullVacuum() async throws {
        let url = dbURL("vac.sqlite")
        let db = try ContentIndexDatabase(url: url)
        var corpus = SyntheticCorpus()
        for i in 0..<120 { try await db.upsert(corpus.document(index: i, words: 60)) }
        for i in stride(from: 0, to: 120, by: 3) { try await db.removeUnder(root: corpus.document(index: i, words: 1).path) }
        let before = try await db.search("invoice", limit: 100)
        let idsBefore = scalar(url, "SELECT group_concat(id || ':' || path, ',') FROM (SELECT id, path FROM documents ORDER BY id)")
        XCTAssertGreaterThan(before.count, 5)

        // 另一条连接做整库 VACUUM：没有显式 INTEGER PRIMARY KEY 的表这里会重排 rowid，外部内容 FTS 就会错位
        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &raw), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(raw, "PRAGMA wal_checkpoint(TRUNCATE); VACUUM;", nil, nil, nil), SQLITE_OK)
        sqlite3_close(raw)

        XCTAssertEqual(scalar(url, "SELECT group_concat(id || ':' || path, ',') FROM (SELECT id, path FROM documents ORDER BY id)"), idsBefore)
        let after = try await db.search("invoice", limit: 100)
        assertSameRows(before, after, "invoice")
        let ok = try await db.integrityCheck()
        XCTAssertTrue(ok)
    }

    func testBigPruneReturnsFreePagesToDiskWithIncrementalVacuum() async throws {
        let url = dbURL("prune.sqlite")
        let db = try ContentIndexDatabase(url: url)
        var corpus = SyntheticCorpus()
        var all = Set<String>()
        for i in 0..<300 {
            let d = corpus.document(index: i, words: 1_500)
            all.insert(d.path)
            try await db.upsert(d)
        }
        var raw: OpaquePointer?
        sqlite3_open(url.path, &raw); sqlite3_exec(raw, "PRAGMA wal_checkpoint(TRUNCATE)", nil, nil, nil); sqlite3_close(raw)
        let before = bytes(url)

        // 删掉 20 篇（约 6.7% < 10%）：不触发增量 vacuum，空闲页留在文件里复用
        let smallKeep = Set(all.sorted().dropFirst(20))
        try await db.prune(roots: ["/corpus"], existingPaths: smallKeep)
        let afterSmall = bytes(url)
        XCTAssertGreaterThanOrEqual(afterSmall, before - 4096, "删得少不动文件大小")

        // 再删到只剩 60 篇（> 10%）：触发增量 vacuum，文件明显缩小
        let bigKeep = Set(all.sorted().suffix(60))
        try await db.prune(roots: ["/corpus"], existingPaths: bigKeep)
        let afterBig = bytes(url)
        let n = try await db.count()
        XCTAssertEqual(n, 60)
        print("PRUNE size before=\(before) afterSmallPrune=\(afterSmall) afterBigPrune=\(afterBig)")
        XCTAssertLessThan(Double(afterBig), Double(before) * 0.5, "删掉 80% 之后文件应缩到一半以下（\(before) → \(afterBig)）")
        let ok = try await db.integrityCheck()
        XCTAssertTrue(ok)
    }

    // MARK: 入库上限

    func testDocumentTextIsCappedOnUpsertAndMachineGeneratedFilesKeepOnlyTheirHead() async throws {
        let url = dbURL("caps.sqlite")
        let db = try ContentIndexDatabase(url: url)
        func make(_ path: String, ext: String, chars: Int, marker: String = "") -> ContentIndexDocument {
            let text = String(repeating: "a", count: chars) + " " + marker
            return ContentIndexDocument(path: path, name: URL(fileURLWithPath: path).lastPathComponent, directory: "/c", extensionName: ext,
                                        modified: .now, size: Int64(text.utf8.count), source: "text", text: text)
        }
        try await db.upsert(make("/c/long.txt", ext: "txt", chars: 120_000, marker: "tailmarkerlong"))
        try await db.upsert(make("/c/short.txt", ext: "txt", chars: 40_000, marker: "tailmarkershort"))
        try await db.upsert(make("/c/export.json", ext: "json", chars: 20_000, marker: "tailmarkerjson"))
        try await db.upsert(make("/c/big.LOG", ext: "LOG", chars: 8_000, marker: "tailmarkerlog"))
        try await db.upsert(make("/c/tiny.csv", ext: "csv", chars: 100, marker: "headmarkercsv"))

        func length(_ path: String) -> Int { Int(scalar(url, "SELECT length(text) FROM documents WHERE path = '\(path)'") ?? "-1") ?? -1 }
        XCTAssertEqual(length("/c/long.txt"), 50_000, "普通文件上限 50,000 字符")
        XCTAssertEqual(length("/c/short.txt"), 40_001 + "tailmarkershort".count, "未超限的原样")
        XCTAssertEqual(length("/c/export.json"), 5_000, "json 只留前 5,000")
        XCTAssertEqual(length("/c/big.LOG"), 5_000, "扩展名大小写不敏感")
        XCTAssertEqual(length("/c/tiny.csv"), 101 + "headmarkercsv".count)

        var rows = try await db.search("tailmarkershort", limit: 5); XCTAssertEqual(rows.count, 1)
        rows = try await db.search("headmarkercsv", limit: 5); XCTAssertEqual(rows.count, 1)
        rows = try await db.search("tailmarkerlong", limit: 5); XCTAssertTrue(rows.isEmpty, "截掉的尾部不可搜（上限的代价）")
        rows = try await db.search("tailmarkerjson", limit: 5); XCTAssertTrue(rows.isEmpty)
        let ok = try await db.integrityCheck(); XCTAssertTrue(ok)
        XCTAssertEqual(Extractor.indexMax, 50_000)
        XCTAssertEqual(ContentIndexLimits.limit(forExtension: "Json"), 5_000)
        XCTAssertEqual(ContentIndexLimits.limit(forExtension: "md"), 50_000)
    }

    func testCappingCountsCharactersNotBytes() async throws {
        // 中文一个字符 3 字节：50,000 个汉字（150 KB）不能被误当成超限而截短，51,000 个才截到 50,000
        XCTAssertEqual(ContentIndexLimits.capped(String(repeating: "合", count: 50_000), extensionName: "txt").count, 50_000)
        XCTAssertEqual(ContentIndexLimits.capped(String(repeating: "合", count: 51_000), extensionName: "txt").count, 50_000)
        XCTAssertEqual(ContentIndexLimits.capped(String(repeating: "合", count: 6_000), extensionName: "json").count, 5_000)
        XCTAssertEqual(ContentIndexLimits.capped("short", extensionName: "json"), "short")
    }

    // MARK: 写入耗时：旧 vs 新（同批交替配对）

    func testWritingTwoThousandDocumentsIsFasterAndScalesLinearly() async throws {
        func legacyTime(_ n: Int, round: Int) throws -> Double {
            let db = try LegacyContentIndexDB(url: dbURL("perf-legacy-\(n)-\(round).sqlite"))
            var corpus = SyntheticCorpus(seed: UInt64(round + 1))
            let docs = (0..<n).map { corpus.document(index: $0, words: 300) }
            let t0 = Date()
            for d in docs { try db.upsert(d) }
            let t = Date().timeIntervalSince(t0)
            db.close()
            return t
        }
        func newTime(_ n: Int, round: Int) async throws -> Double {
            let db = try ContentIndexDatabase(url: dbURL("perf-new-\(n)-\(round).sqlite"))
            var corpus = SyntheticCorpus(seed: UInt64(round + 1))
            let docs = (0..<n).map { corpus.document(index: $0, words: 300) }
            let t0 = Date()
            for d in docs { try await db.upsert(d) }
            let t = Date().timeIntervalSince(t0)
            try await db.checkpoint()
            return t
        }
        // 交替配对：每轮先旧后新（再先新后旧），本机还有别的会话在跑构建，只认相对差异
        var legacy2k: [Double] = [], new2k: [Double] = []
        for round in 0..<2 {
            if round % 2 == 0 { legacy2k.append(try legacyTime(2_000, round: round)); new2k.append(try await newTime(2_000, round: round)) }
            else { new2k.append(try await newTime(2_000, round: round)); legacy2k.append(try legacyTime(2_000, round: round)) }
        }
        let l2 = legacy2k.sorted()[legacy2k.count / 2], n2 = new2k.sorted()[new2k.count / 2]
        let l4 = try legacyTime(4_000, round: 9), n4 = try await newTime(4_000, round: 9)
        print("WRITE-PERF 2000 docs: legacy=\(String(format: "%.2f", l2))s new=\(String(format: "%.2f", n2))s speedup=\(String(format: "%.1f", l2 / n2))x  | " +
              "4000 docs: legacy=\(String(format: "%.2f", l4))s new=\(String(format: "%.2f", n4))s speedup=\(String(format: "%.1f", l4 / n4))x  | " +
              "scaling 2k→4k: legacy ×\(String(format: "%.2f", l4 / l2)) new ×\(String(format: "%.2f", n4 / n2))")
        XCTAssertLessThan(n2, l2, "2,000 篇：新写入必须比旧的快")
        XCTAssertLessThan(n4 / n2, l4 / l2 + 0.5, "翻倍数据量时，新的耗时增长不该比旧的（O(N²)）更陡")
    }
}
