import Foundation
import AppKit
import Observation
import SQLite3
import CoreServices
import FilewiseCore

enum ContentIndexEventRecovery {
    static let recoveryMask: UInt32 = UInt32(kFSEventStreamEventFlagMustScanSubDirs)
        | UInt32(kFSEventStreamEventFlagUserDropped)
        | UInt32(kFSEventStreamEventFlagKernelDropped)
        | UInt32(kFSEventStreamEventFlagEventIdsWrapped)
        | UInt32(kFSEventStreamEventFlagRootChanged)

    static func requiresFullRescan(_ flags: UInt32) -> Bool {
        flags & recoveryMask != 0
    }
}

// MARK: - SQLite FTS store

struct ContentIndexDocument: Sendable {
    let path: String
    let name: String
    let directory: String
    let extensionName: String
    let modified: Date
    let size: Int64
    let source: String
    let text: String
}

struct ContentIndexSearchRow: Sendable {
    let path: String
    let name: String
    let directory: String
    let modified: Date
    let size: Int64
    let source: String
    let snippet: String
}

enum ContentIndexError: LocalizedError {
    case open(String)
    case query(String)

    var errorDescription: String? {
        switch self {
        case .open(let message): return L("本地索引无法打开：%@", message)
        case .query(let message): return L("本地索引读写失败：%@", message)
        }
    }
}

/// 入库的字符数上限。索引是「找得到」的缓存，不是文件的副本：办公文档 5 万字符绰绰有余，
/// 机器生成的导出 / 日志文件（json、log、csv、xml、sql 等）只留开头 5,000 字符，体积最大的就是这一类。
enum ContentIndexLimits {
    static let maxChars = 50_000
    static let machineGeneratedMaxChars = 5_000
    static let machineGeneratedExtensions: Set<String> = [
        "json", "jsonl", "ndjson", "log", "csv", "tsv", "xml", "sql", "plist", "har"
    ]

    static func limit(forExtension ext: String) -> Int {
        machineGeneratedExtensions.contains(ext.lowercased()) ? machineGeneratedMaxChars : maxChars
    }

    static func capped(_ text: String, extensionName: String) -> String {
        let limit = limit(forExtension: extensionName)
        // utf8.count >= limit 是 O(1) 级的快速排除（字符数 ≤ 字节数）；真正超长才付 prefix 的代价
        return text.utf8.count <= limit ? text : String(text.prefix(limit))
    }
}

/// 旧库迁移的结局。
enum ContentIndexMigration: Equatable {
    case notNeeded
    case migrated(documents: Int)
    /// 迁移失败（磁盘不够 / 旧库损坏 / 写入出错）：索引只是可重建的缓存，清空后下一轮扫描重新建。
    case rebuiltEmpty(reason: String)
}

private struct ContentIndexMigrationFailure: Error, CustomStringConvertible {
    let description: String
}

/// 单 actor 独占 SQLite 连接：抽取可以异步跑，但数据库永远只有一个写入者。
///
/// schema v2（user_version = 2）：
/// - documents 带显式 `id INTEGER PRIMARY KEY`：行 id 就是 rowid，VACUUM 也不会改它，外部内容 FTS 才能靠它对齐
/// - content_fts 是外部内容表（content='documents'）：文本只存 documents 一份，FTS 里只有倒排索引，
///   删除 / 更新按 rowid，不再整表扫描（旧版每次 upsert 都要全表扫 FTS，建库是 O(N²)）
/// - auto_vacuum=INCREMENTAL：prune 删得多时可以把空闲页还给磁盘
/// 旧库（v1，FTS 自带一份文本副本）由 migrateIfNeeded() 在后台执行器上迁移。
actor ContentIndexDatabase {
    static let schemaVersion = 2
    /// prune 一次删掉的行数超过总数这个比例，就做一次增量 VACUUM。
    static let vacuumThreshold = 0.10
    /// 清理每批看多少条 / 还多少页：一批结束就让出 actor，排队的搜索最多等一批。
    static let pruneBatch = 200
    static let vacuumBatchPages = 2_000

    private var db: OpaquePointer?
    private var ftsAvailable = false
    private var legacySchema = false
    private let url: URL
    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(url: URL) throws {
        self.url = url
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let handle = try Self.openHandle(url)
        db = handle
        if try Self.tableExists(handle, "documents"), try Self.userVersion(handle) < Self.schemaVersion {
            // 旧库：schema 原样保留，等 migrateIfNeeded() 迁移（init 是同步的，可能在主线程上调用，不在这里做重活）
            legacySchema = true
        } else {
            ftsAvailable = try Self.createSchema(handle)
            // 没有待迁移的旧库：上次迁移被打断（崩溃 / 强退）留下的暂存文件已无用，清掉，别让几百 MB 白占着
            Self.removeDatabaseFiles(Self.stagingURL(for: url))
        }
    }

    deinit {
        if let db { sqlite3_close(db) }
    }

    // MARK: 打开 / 建表 / 迁移

    private static func openHandle(_ url: URL) throws -> OpaquePointer {
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(url.path, &handle,
                                 SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX,
                                 nil)
        guard rc == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? L("sqlite3_open_v2 失败")
            if let handle { sqlite3_close(handle) }
            throw ContentIndexError.open(message)
        }
        sqlite3_busy_timeout(handle, 5_000)
        // auto_vacuum 只在库里还没有任何表时生效，必须排在建表和 WAL 之前；已有表的库设它既没用又会写一个 WAL 帧，不碰
        if try !tableExists(handle, "documents") && !tableExists(handle, "content_fts") {
            try execute(handle, "PRAGMA auto_vacuum=INCREMENTAL;")
        }
        try execute(handle, """
            PRAGMA journal_mode=WAL;
            PRAGMA synchronous=NORMAL;
            """)
        return handle
    }

    private static func tableExists(_ db: OpaquePointer, _ name: String) throws -> Bool {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT 1 FROM sqlite_master WHERE name = ? LIMIT 1", -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw ContentIndexError.query(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, name, -1, sqliteTransient)
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    private static func userVersion(_ db: OpaquePointer) throws -> Int {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA user_version", -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw ContentIndexError.query(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int(stmt, 0)) : 0
    }

    /// 建 v2 表结构；返回 FTS5 是否可用。FTS5 随 macOS 的 SQLite 一起提供，仍保留 LIKE 兜底，
    /// 没有 FTS5 的系统 SQLite 变体上功能照样可用。
    private static func createSchema(_ db: OpaquePointer) throws -> Bool {
        try execute(db, """
            CREATE TABLE IF NOT EXISTS documents (
                id INTEGER PRIMARY KEY,
                path TEXT NOT NULL UNIQUE,
                name TEXT NOT NULL,
                directory TEXT NOT NULL,
                extension TEXT NOT NULL,
                modified REAL NOT NULL,
                size INTEGER NOT NULL,
                source TEXT NOT NULL,
                text TEXT NOT NULL,
                indexed_at REAL NOT NULL
            );
            CREATE INDEX IF NOT EXISTS documents_modified ON documents(modified);
            """)
        let fts = (try? execute(db, """
            CREATE VIRTUAL TABLE IF NOT EXISTS content_fts USING fts5(
                name,
                text,
                content='documents',
                content_rowid='id',
                tokenize='unicode61 remove_diacritics 2'
            );
            """)) != nil
        // 已经是 v2 的库每次打开都走到这里：版本号没变就别再写（写 user_version 会产生一个 WAL 帧）
        if try userVersion(db) < schemaVersion { try execute(db, "PRAGMA user_version = \(schemaVersion)") }
        return fts
    }

    private static func stagingURL(for url: URL) -> URL {
        url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent + ".migrating")
    }

    private static func removeDatabaseFiles(_ url: URL) {
        for suffix in ["", "-wal", "-shm", "-journal"] {
            try? FileManager.default.removeItem(atPath: url.path + suffix)
        }
    }

    private static func databaseBytes(_ url: URL) -> Int64 {
        ["", "-wal"].reduce(Int64(0)) { sum, suffix in
            let attrs = try? FileManager.default.attributesOfItem(atPath: url.path + suffix)
            return sum + ((attrs?[.size] as? NSNumber)?.int64Value ?? 0)
        }
    }

    /// 旧库（v1）→ v2：另起一个新库文件，把 documents 按 rowid 顺序拷进去、重建外部内容 FTS，再原子换位。
    /// 旧库在换位前一个字节都不动，任何一步失败都退回「清空重建」。
    /// 新文件从零写起，天然紧凑，不需要 VACUUM；documents 的行 id 重新编号，和 FTS rowid 一一对应。
    @discardableResult
    func migrateIfNeeded() throws -> ContentIndexMigration {
        guard legacySchema else { return .notNeeded }
        let fm = FileManager.default
        let staging = Self.stagingURL(for: url)
        Self.removeDatabaseFiles(staging)
        do {
            // 新库约为旧库的 6 成；磁盘余量不到旧库大小就别冒险，直接走清空重建（反而腾出空间）
            let oldBytes = Self.databaseBytes(url)
            if let free = try? url.deletingLastPathComponent()
                .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage,
               free < oldBytes {
                throw ContentIndexMigrationFailure(description: "disk space: free \(free) < \(oldBytes)")
            }
            let count = try Self.buildMigratedCopy(from: url, to: staging)
            if let handle = db { sqlite3_close(handle); db = nil }
            Self.removeDatabaseFiles(url)
            try fm.moveItem(at: staging, to: url)
            let handle = try Self.openHandle(url)
            db = handle
            ftsAvailable = try Self.tableExists(handle, "content_fts")
            legacySchema = false
            return .migrated(documents: count)
        } catch {
            Self.removeDatabaseFiles(staging)
            return try resetToEmpty(reason: String(describing: error))
        }
    }

    private static func buildMigratedCopy(from old: URL, to staging: URL) throws -> Int {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(staging.path, &handle, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let h = handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "open"
            if let handle { sqlite3_close(handle) }
            throw ContentIndexMigrationFailure(description: "open staging: \(message)")
        }
        defer { sqlite3_close(h) }
        // 新文件迁移期间不需要回滚日志：失败就整个删掉
        try execute(h, "PRAGMA auto_vacuum=INCREMENTAL; PRAGMA journal_mode=OFF; PRAGMA synchronous=OFF;")
        try execute(h, """
            CREATE TABLE documents (
                id INTEGER PRIMARY KEY,
                path TEXT NOT NULL UNIQUE,
                name TEXT NOT NULL,
                directory TEXT NOT NULL,
                extension TEXT NOT NULL,
                modified REAL NOT NULL,
                size INTEGER NOT NULL,
                source TEXT NOT NULL,
                text TEXT NOT NULL,
                indexed_at REAL NOT NULL
            );
            CREATE INDEX documents_modified ON documents(modified);
            """)
        let fts = (try? execute(h, """
            CREATE VIRTUAL TABLE content_fts USING fts5(
                name, text, content='documents', content_rowid='id', tokenize='unicode61 remove_diacritics 2'
            );
            """)) != nil

        var attach: OpaquePointer?
        guard sqlite3_prepare_v2(h, "ATTACH DATABASE ? AS legacy", -1, &attach, nil) == SQLITE_OK, let attach else {
            throw ContentIndexMigrationFailure(description: "attach prepare: \(String(cString: sqlite3_errmsg(h)))")
        }
        sqlite3_bind_text(attach, 1, old.path, -1, sqliteTransient)
        let attachRC = sqlite3_step(attach)
        sqlite3_finalize(attach)
        guard attachRC == SQLITE_DONE else {
            throw ContentIndexMigrationFailure(description: "attach: \(String(cString: sqlite3_errmsg(h)))")
        }

        try execute(h, "BEGIN")
        try execute(h, """
            INSERT INTO main.documents (path, name, directory, extension, modified, size, source, text, indexed_at)
            SELECT path, name, directory, extension, modified, size, source, text, indexed_at
            FROM legacy.documents ORDER BY rowid
            """)
        if fts { try execute(h, "INSERT INTO content_fts(content_fts) VALUES('rebuild')") }
        try execute(h, "PRAGMA user_version = \(schemaVersion)")
        try execute(h, "COMMIT")

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(h, "SELECT COUNT(*) FROM main.documents", -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw ContentIndexMigrationFailure(description: "count prepare")
        }
        defer { sqlite3_finalize(stmt) }
        let count = sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : 0
        try? execute(h, "DETACH DATABASE legacy")
        return count
    }

    private func resetToEmpty(reason: String) throws -> ContentIndexMigration {
        if let handle = db { sqlite3_close(handle); db = nil }
        Self.removeDatabaseFiles(url)
        let handle = try Self.openHandle(url)
        db = handle
        ftsAvailable = try Self.createSchema(handle)
        legacySchema = false
        return .rebuiltEmpty(reason: reason)
    }

    private func ensureMigrated() throws {
        if legacySchema { try migrateIfNeeded() }
    }

    // MARK: 读写

    func needsIndex(path: String, modified: Date, size: Int64) throws -> Bool {
        try ensureMigrated()
        let stmt = try prepare("SELECT modified, size FROM documents WHERE path = ? LIMIT 1")
        defer { sqlite3_finalize(stmt) }
        try bind(path, at: 1, to: stmt)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return true }
        let oldModified = sqlite3_column_double(stmt, 0)
        let oldSize = sqlite3_column_int64(stmt, 1)
        return abs(oldModified - modified.timeIntervalSince1970) > 0.001 || oldSize != size
    }

    func upsert(_ document: ContentIndexDocument) throws {
        try ensureMigrated()
        let text = ContentIndexLimits.capped(document.text, extensionName: document.extensionName)
        do {
            try execute("BEGIN IMMEDIATE")
            let id: Int64
            if let oldID = try existingID(path: document.path) {
                // 外部内容 FTS：趁 documents 里还是旧值，先按 rowid 把旧条目摘掉（FTS5 自己去 documents 读旧值，
                // 不再把整段旧正文拉进 Swift 内存再绑回去），再 UPDATE，再按新值插回
                if ftsAvailable { try ftsDelete(id: oldID) }
                let stmt = try prepare("""
                    UPDATE documents SET name = ?, directory = ?, extension = ?, modified = ?, size = ?,
                                         source = ?, text = ?, indexed_at = ?
                    WHERE id = ?
                    """)
                defer { sqlite3_finalize(stmt) }
                try bind(document.name, at: 1, to: stmt)
                try bind(document.directory, at: 2, to: stmt)
                try bind(document.extensionName, at: 3, to: stmt)
                sqlite3_bind_double(stmt, 4, document.modified.timeIntervalSince1970)
                sqlite3_bind_int64(stmt, 5, document.size)
                try bind(document.source, at: 6, to: stmt)
                try bind(text, at: 7, to: stmt)
                sqlite3_bind_double(stmt, 8, Date().timeIntervalSince1970)
                sqlite3_bind_int64(stmt, 9, oldID)
                try step(stmt)
                id = oldID
            } else {
                let stmt = try prepare("""
                    INSERT INTO documents
                    (path, name, directory, extension, modified, size, source, text, indexed_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """)
                defer { sqlite3_finalize(stmt) }
                try bind(document.path, at: 1, to: stmt)
                try bind(document.name, at: 2, to: stmt)
                try bind(document.directory, at: 3, to: stmt)
                try bind(document.extensionName, at: 4, to: stmt)
                sqlite3_bind_double(stmt, 5, document.modified.timeIntervalSince1970)
                sqlite3_bind_int64(stmt, 6, document.size)
                try bind(document.source, at: 7, to: stmt)
                try bind(text, at: 8, to: stmt)
                sqlite3_bind_double(stmt, 9, Date().timeIntervalSince1970)
                try step(stmt)
                id = sqlite3_last_insert_rowid(db)
            }
            if ftsAvailable { try ftsInsert(id: id, name: document.name, text: text) }
            try execute("COMMIT")
        } catch {
            _ = try? execute("ROLLBACK")
            throw error
        }
    }

    func search(_ rawQuery: String, limit: Int) throws -> [ContentIndexSearchRow] {
        // 查询在这个 actor 上串行。快速连续打字时，每次去抖后的查询都排在这里；轮到时调用方已经被新按键顶掉（任务已取消）
        // 就直接返回，不再全表扫，等待不会越积越长（复审 4 #8）
        try Task.checkCancellation()
        try ensureMigrated()
        let query = ContentIndexQuery.cleaned(rawQuery)
        guard !query.isEmpty else { return [] }
        // 正在跑的查询也能打断：SQLite 每执行一千条虚拟机指令回调一次，调用方的任务取消了就中断这条语句（中文走 LIKE 全表扫，
        // 大库要几百毫秒）。只在查询期间挂上，用完摘掉；同一连接上的写入都经过这个 actor 串行，不会被误伤。
        if let db { sqlite3_progress_handler(db, 1000, { _ in Task.isCancelled ? 1 : 0 }, nil) }
        defer { if let db { sqlite3_progress_handler(db, 0, nil, nil) } }

        // unicode61 在 macOS SQLite 上不会把 CJK 连续字符拆成可 MATCH 的 token。
        // 中文走精确 LIKE，整句无命中时再退到双字片段；否则会出现「索引里明明有违约金，却搜不到」。
        if ContentIndexQuery.containsCJK(query) {
            let exact = try fetchLike(terms: [query], limit: limit, snippetQuery: query)
            if !exact.isEmpty { return exact }
            return try fetchLike(terms: ContentIndexQuery.cjkFallbackTerms(query), limit: limit, snippetQuery: query)
        }

        if ftsAvailable {
            let expression = ContentIndexQuery.ftsExpression(query)
            if !expression.isEmpty {
                do {
                    let rows = try fetch("""
                        SELECT d.path, d.name, d.directory, d.modified, d.size, d.source,
                               snippet(content_fts, 1, '[', ']', '…', 30)
                        FROM content_fts
                        JOIN documents d ON d.id = content_fts.rowid
                        WHERE content_fts MATCH ?
                        ORDER BY rank, d.id
                        LIMIT ?
                        """, query: expression, limit: limit)
                    if !rows.isEmpty { return rows }
                } catch {
                    // Phrase/punctuation differences in Chinese text can make MATCH reject
                    // a query; the LIKE fallback below keeps search honest and usable.
                }
            }
        }

        return try fetchLike(terms: [query], limit: limit, snippetQuery: query)
    }

    func count() throws -> Int {
        try ensureMigrated()
        let stmt = try prepare("SELECT COUNT(*) FROM documents")
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { throw lastError() }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    /// 清除所有已抽取文本与搜索记录，同时压缩 SQLite/WAL，保留数据库结构以便下次启用。
    func clearAll() throws {
        try ensureMigrated()
        do {
            try execute("BEGIN IMMEDIATE")
            if ftsAvailable { try execute("INSERT INTO content_fts(content_fts) VALUES('delete-all')") }
            try execute("DELETE FROM documents")
            try execute("COMMIT")
            try execute("PRAGMA wal_checkpoint(TRUNCATE)")
            try execute("VACUUM")
        } catch {
            _ = try? execute("ROLLBACK")
            throw error
        }
    }

    /// 删掉 root 本身（文件）和 root/ 下的全部条目。路径是 BINARY 排序的 UNIQUE 索引，
    /// 「root/」到「root0」（'0' 是 '/' 的下一个字符）正好覆盖整棵子树，不再把全库路径读进内存逐个比。
    func removeUnder(root: String) throws {
        try ensureMigrated()
        while true {
            let batch = try ids(sql: """
                SELECT id FROM documents
                WHERE path = ?1 OR (path >= ?2 AND path < ?3)
                LIMIT 200
                """, binds: [root, root + "/", root + "0"])
            if batch.isEmpty { return }
            try deleteBatch(batch)
        }
    }

    func prune(roots: [String], existingPaths: Set<String>) async throws {
        try await prune(roots: roots, isStale: { !existingPaths.contains($0) })
    }

    /// 整树扫描收尾用：逐行问「这条还该留着吗」，不需要调用方先攒一份全部现存路径的集合
    ///（33 万个文件的集合约 100 MB，再加枚举结果数组，一次扫描曾占到 770 MB）。
    ///
    /// 分批做，批间让出 actor：搜索和清理在同一个 actor 上排队，一口气清完几十万条要好几分钟，
    /// 期间「文件内容」搜索会一直没有结果。每批的「读路径 → 判断 → 删」中间不让出，不会删到刚写进来的行。
    func prune(roots: [String], isStale: @Sendable (String) -> Bool) async throws {
        try ensureMigrated()
        var cursor = "", total = 0, removed = 0
        while true {
            try Task.checkCancellation()
            let page = try pathPage(after: cursor, limit: Self.pruneBatch)
            guard let last = page.last else { break }
            cursor = last.path
            total += page.count
            let stale = page.filter { row in
                roots.contains { row.path == $0 || row.path.hasPrefix($0 + "/") } && isStale(row.path)
            }
            try deleteBatch(stale.map(\.id))
            removed += stale.count
            await Task.yield()
        }
        // 一次删掉超过 10% 的行：把空闲页还给磁盘（auto_vacuum=INCREMENTAL，不重写整库），同样分批
        guard total > 0, Double(removed) / Double(total) > Self.vacuumThreshold else { return }
        try execute("PRAGMA wal_checkpoint(TRUNCATE)")
        var free = try freePages()
        while free > 0 {
            try Task.checkCancellation()
            try execute("PRAGMA incremental_vacuum(\(Self.vacuumBatchPages))")
            await Task.yield()
            let left = try freePages()
            if left >= free { break }      // 不再减少（旧库没开 auto_vacuum 等）：别空转
            free = left
        }
        try execute("PRAGMA wal_checkpoint(TRUNCATE)")
    }

    /// 按路径顺序取一页（走 path 的 UNIQUE 索引，不碰正文所在的数据页）。
    private func pathPage(after path: String, limit: Int) throws -> [(id: Int64, path: String)] {
        let stmt = try prepare("SELECT id, path FROM documents WHERE path > ?1 ORDER BY path LIMIT ?2")
        defer { sqlite3_finalize(stmt) }
        try bind(path, at: 1, to: stmt)
        sqlite3_bind_int(stmt, 2, Int32(limit))
        var out: [(id: Int64, path: String)] = []
        while sqlite3_step(stmt) == SQLITE_ROW { out.append((sqlite3_column_int64(stmt, 0), text(stmt, 1))) }
        return out
    }

    private func freePages() throws -> Int64 {
        let stmt = try prepare("PRAGMA freelist_count")
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? sqlite3_column_int64(stmt, 0) : 0
    }

    /// 把 WAL 合回主文件并截断（让磁盘上只剩一个 .sqlite；也是测量库体积的前提）。
    func checkpoint() throws {
        try execute("PRAGMA wal_checkpoint(TRUNCATE)")
    }

    /// FTS 与 documents 是否一致（外部内容表的 integrity-check 会逐条对照 documents）。测试用。
    func integrityCheck() throws -> Bool {
        try ensureMigrated()
        guard ftsAvailable else { return true }
        do { try execute("INSERT INTO content_fts(content_fts, rank) VALUES('integrity-check', 1)"); return true }
        catch { return false }
    }

    // MARK: 内部

    private func existingID(path: String) throws -> Int64? {
        try ids(sql: "SELECT id FROM documents WHERE path = ?1", binds: [path]).first
    }

    private func ids(sql: String, binds: [String]) throws -> [Int64] {
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        for (i, value) in binds.enumerated() { try bind(value, at: Int32(i + 1), to: stmt) }
        var out: [Int64] = []
        while sqlite3_step(stmt) == SQLITE_ROW { out.append(sqlite3_column_int64(stmt, 0)) }
        return out
    }

    private func deleteBatch(_ batch: [Int64]) throws {
        guard !batch.isEmpty else { return }
        do {
            try execute("BEGIN IMMEDIATE")
            for id in batch {
                // 先删 FTS（documents 里的行还在，FTS5 据此读旧值），再删 documents
                if ftsAvailable { try ftsDelete(id: id) }
                let stmt = try prepare("DELETE FROM documents WHERE id = ?")
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_int64(stmt, 1, id)
                try step(stmt)
            }
            try execute("COMMIT")
        } catch {
            _ = try? execute("ROLLBACK")
            throw error
        }
    }

    private func ftsInsert(id: Int64, name: String, text: String) throws {
        let stmt = try prepare("INSERT INTO content_fts(rowid, name, text) VALUES (?, ?, ?)")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, id)
        try bind(name, at: 2, to: stmt)
        try bind(text, at: 3, to: stmt)
        try step(stmt)
    }

    /// 外部内容 FTS 的删除：必须在 documents 里对应行还保持「当初入库的旧值」时调用，FTS5 自己去那一行读旧值、摘掉倒排条目。
    /// （此前读出旧 name / text 再走 'delete' 命令：迁移来的旧行正文最长 20 万字符，一批 500 行的瞬时内存可达数百 MB。）
    private func ftsDelete(id: Int64) throws {
        let stmt = try prepare("DELETE FROM content_fts WHERE rowid = ?")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, id)
        try step(stmt)
    }

    private func fetch(_ sql: String, query: String, limit: Int) throws -> [ContentIndexSearchRow] {
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        try bind(query, at: 1, to: stmt)
        sqlite3_bind_int(stmt, 2, Int32(limit))

        var rows: [ContentIndexSearchRow] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let path = text(stmt, 0)
            let name = text(stmt, 1)
            let directory = text(stmt, 2)
            let modified = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3))
            let size = sqlite3_column_int64(stmt, 4)
            let source = text(stmt, 5)
            let snippet = text(stmt, 6)
            rows.append(ContentIndexSearchRow(path: path, name: name, directory: directory,
                                              modified: modified, size: size, source: source, snippet: snippet))
        }
        return rows
    }

    private func fetchLike(terms: [String], limit: Int, snippetQuery: String) throws -> [ContentIndexSearchRow] {
        let usable = terms.map {
            $0.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "%", with: "\\%")
                .replacingOccurrences(of: "_", with: "\\_")
        }
            .filter { !$0.isEmpty }
        guard !usable.isEmpty else { return [] }
        let clauses = usable.map { _ in
            "(name LIKE '%' || ? || '%' ESCAPE '\\' OR text LIKE '%' || ? || '%' ESCAPE '\\')"
        }.joined(separator: " OR ")
        let stmt = try prepare("""
            SELECT path, name, directory, modified, size, source, text
            FROM documents
            WHERE \(clauses)
            ORDER BY indexed_at DESC
            LIMIT ?
            """)
        defer { sqlite3_finalize(stmt) }
        var index: Int32 = 1
        for term in usable {
            try bind(term, at: index, to: stmt); index += 1
            try bind(term, at: index, to: stmt); index += 1
        }
        sqlite3_bind_int(stmt, index, Int32(limit))

        var rows: [ContentIndexSearchRow] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let path = text(stmt, 0)
            let name = text(stmt, 1)
            let directory = text(stmt, 2)
            let modified = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3))
            let size = sqlite3_column_int64(stmt, 4)
            let source = text(stmt, 5)
            rows.append(ContentIndexSearchRow(path: path, name: name, directory: directory,
                                              modified: modified, size: size, source: source,
                                              snippet: ContentIndexQuery.snippet(in: text(stmt, 6), query: snippetQuery)))
        }
        return rows
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        guard let db else { throw ContentIndexError.open(L("数据库连接已关闭")) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw lastError()
        }
        return stmt
    }

    private func bind(_ value: String, at index: Int32, to stmt: OpaquePointer) throws {
        let rc = value.withCString { sqlite3_bind_text(stmt, index, $0, -1, Self.sqliteTransient) }
        guard rc == SQLITE_OK else { throw lastError() }
    }

    private func step(_ stmt: OpaquePointer) throws {
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw lastError() }
    }

    private static func execute(_ db: OpaquePointer, _ sql: String) throws {
        var error: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &error)
        guard rc == SQLITE_OK else {
            let message = error.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
            if let error { sqlite3_free(error) }
            throw ContentIndexError.query(message)
        }
    }

    private func execute(_ sql: String) throws {
        guard let db else { throw ContentIndexError.open(L("数据库连接已关闭")) }
        try Self.execute(db, sql)
    }

    private func lastError() -> ContentIndexError {
        let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? L("未知 SQLite 错误")
        return .query(message)
    }

    private func text(_ stmt: OpaquePointer, _ index: Int32) -> String {
        guard let c = sqlite3_column_text(stmt, index) else { return "" }
        return String(cString: c)
    }
}

// MARK: - Query and scan helpers

enum ContentIndexQuery {
    static func cleaned(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\u{0000}", with: "")
    }

    static func ftsExpression(_ value: String) -> String {
        let terms = value.split(whereSeparator: { $0.isWhitespace || $0 == "," || $0 == "，" || $0 == "、" })
        return terms.compactMap { raw in
            let term = raw.filter { $0.isLetter || $0.isNumber || isCJK($0) || $0 == "_" || $0 == "-" }
            guard !term.isEmpty else { return nil }
            let escaped = term.replacingOccurrences(of: "\"", with: "\"\"")
            if term.contains(where: isCJK) { return "\"\(escaped)\"" }
            return "\"\(escaped)\"*"
        }.joined(separator: " AND ")
    }

    static func containsCJK(_ value: String) -> Bool {
        value.contains(where: isCJK)
    }

    static func cjkFallbackTerms(_ value: String) -> [String] {
        let chars = Array(value)
        guard chars.count > 1 else { return [value] }
        var terms = [value]
        for i in 0..<(chars.count - 1) {
            let pair = String(chars[i...i + 1])
            if !pair.allSatisfy({ isCJK($0) }) { continue }
            if pair == "的" || pair == "了" || pair == "是" || pair == "在" { continue }  // loc:keep -- 中文二字模糊搜索排除的停用词，非界面文案
            terms.append(pair)
        }
        return Array(NSOrderedSet(array: terms).compactMap { $0 as? String })
    }

    static func snippet(in text: String, query: String) -> String {
        guard !text.isEmpty else { return "" }
        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init).filter { !$0.isEmpty }
        let lower = text.lowercased()
        let needle = terms.map { $0.lowercased() }.first(where: { lower.range(of: $0) != nil }) ?? ""
        guard !needle.isEmpty, let range = lower.range(of: needle) else {
            return String(text.prefix(220))
        }
        let center = lower.distance(from: lower.startIndex, to: range.lowerBound)
        let start = max(0, center - 90)
        let end = min(text.count, center + needle.count + 130)
        let startIndex = text.index(text.startIndex, offsetBy: start)
        let endIndex = text.index(text.startIndex, offsetBy: end)
        return (start > 0 ? "…" : "") + String(text[startIndex..<endIndex]) + (end < text.count ? "…" : "")
    }

    private static func isCJK(_ c: Character) -> Bool {
        c.unicodeScalars.contains { (0x2E80...0x9FFF).contains($0.value) || (0xF900...0xFAFF).contains($0.value) }
    }
}

struct IndexedFile: Sendable {
    let url: URL
    let size: Int64
    let modified: Date
}

enum ContentIndexScanner {
    static let resourceKeys: Set<URLResourceKey> = [
        .isDirectoryKey, .fileSizeKey, .totalFileAllocatedSizeKey, .contentModificationDateKey
    ]

    /// 逻辑大小优先，没有（云盘占位等）才用实际分配大小。增量路径与整树扫描共用，保证两边算出的 size 一致。
    static func size(of values: URLResourceValues?) -> Int64 {
        let logical = Int64(values?.fileSize ?? 0)
        let allocated = Int64(values?.totalFileAllocatedSize ?? 0)
        return logical > 0 ? logical : allocated
    }

    /// `excluding`：路径前缀（真实路径写法，目录带结尾的 /），命中的文件不入索引——Filewise 自己的库文件和偏好设置，见 ContentIndexEventPlanner.plan。
    /// 一次性拿全部结果，只给小子树（新建 / 改名进来的目录）和测试用；整树扫描走 Cursor 分批取。
    static func files(in roots: [URL], excluding: [String] = []) -> [IndexedFile] {
        let cursor = Cursor(roots: roots, excluding: excluding)
        var output: [IndexedFile] = []
        while let batch = cursor.next(512) { output += batch }
        return output
    }

    /// 分批枚举。整树扫描以前先把所有文件攒成一个数组再处理，枚举器给出的每个 URL 还带着属性缓存，
    /// 实测 33.8 万个文件占 670 MB；现在一批 512 个，处理完就放掉。只能在一个任务里顺序调用。
    final class Cursor: @unchecked Sendable {
        private var pending: [URL]
        private let excluding: [String]
        private var enumerator: FileManager.DirectoryEnumerator?

        init(roots: [URL], excluding: [String] = []) {
            pending = roots.reversed()
            self.excluding = excluding
        }

        /// 下一批；全部枚举完返回 nil。
        func next(_ limit: Int) -> [IndexedFile]? {
            autoreleasepool {
                var output: [IndexedFile] = []
                while output.count < limit {
                    guard let enumerator = enumerator ?? advance() else { break }
                    guard let url = enumerator.nextObject() as? URL else { self.enumerator = nil; continue }
                    if FileFilter.shouldSkipForIndexing(url) {
                        if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                            enumerator.skipDescendants()
                        }
                        continue
                    }
                    let values = try? url.resourceValues(forKeys: resourceKeys)
                    if values?.isDirectory == true { continue }
                    if excluding.contains(where: { url.path.hasPrefix($0) }) { continue }
                    // 重新造一个 URL：枚举器给的那个带着属性缓存，留着它等于把缓存也留着
                    output.append(IndexedFile(url: URL(fileURLWithPath: url.path),
                                              size: size(of: values),
                                              modified: values?.contentModificationDate ?? Date.distantPast))
                }
                return output.isEmpty && enumerator == nil && pending.isEmpty ? nil : output
            }
        }

        private func advance() -> FileManager.DirectoryEnumerator? {
            let fm = FileManager.default
            while let root = pending.popLast() {
                guard fm.fileExists(atPath: root.path) else { continue }
                // 从根的真实路径起枚举：FileManager.enumerator 对符号链接的根什么也枚举不出，
                // 而 FSEvents 和增量路径本来就用真实路径。三条路径（整树 / 增量 / prune）才落在同一种写法上。
                let base = WatchRoot.realpath(root.path).map { URL(fileURLWithPath: $0) } ?? root
                if let e = fm.enumerator(at: base, includingPropertiesForKeys: Array(resourceKeys),
                                         options: [.skipsHiddenFiles], errorHandler: { _, _ in true }) {
                    enumerator = e
                    return e
                }
            }
            return nil
        }
    }

    /// 整树扫描结束后，库里这条路径是否该清掉：文件没了、被设成隐藏、落进了不索引的目录或排除前缀。
    /// 和 Cursor 的收录条件对应，所以不必记住「这一轮见过哪些路径」。
    static func isStale(_ path: String, excluding: [String]) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0 else { return true }
        if info.st_flags & UInt32(UF_HIDDEN) != 0 { return true }
        if excluding.contains(where: { path.hasPrefix($0) }) { return true }
        return FileFilter.shouldSkipForIndexing(URL(fileURLWithPath: path))
    }
}

// MARK: - 监视事件规划（纯函数，F07）

/// 一个被监视的根目录。FSEvents 报告的是解析过符号链接的真实路径（/var → /private/var），
/// 而扫描器（FileManager.enumerator）产出的路径同样以根的 realpath 为前缀、并作为数据库的键，
/// 所以增量处理必须把事件路径落到同一种写法上，否则同一个文件会在库里出现两种拼写。
/// 注意 Foundation 的 resolvingSymlinksInPath 会把 /private/var 反向折成 /var，不能用；这里用 realpath(3)。
struct WatchRoot: Sendable {
    let path: String
    let resolved: String

    init(url: URL) {
        path = url.path
        resolved = Self.realpath(url.path) ?? url.path
    }

    static func realpath(_ path: String) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        return path.withCString { Darwin.realpath($0, &buffer) } != nil ? String(cString: buffer) : nil
    }
}

/// FSEvents 回调先过这一关：
/// - 扫描器本来就不进的目录（`.git` / `node_modules` / `build` / `DerivedData` / 应用包 / 隐藏目录……）里的事件直接丢弃，
///   不再每次都触发整树重扫（旧版：根下任何文件变动 → 2 秒后整树重扫）
/// - 其余事件按「路径 → 事件标志」合并，交给增量处理，不重扫整棵树
/// - 事件丢失 / 需要整树重扫的标志，或一批里不同路径多到 500 个以上（解压、checkout 之类的突发），才退回整树重扫
enum ContentIndexEventPlanner {
    struct Event: Sendable, Equatable {
        let path: String
        let flags: UInt32
    }

    enum Plan: Equatable {
        case none
        case fullRescan
        case incremental([String: UInt32])
    }

    static let relevantMask: UInt32 = UInt32(kFSEventStreamEventFlagItemCreated)
        | UInt32(kFSEventStreamEventFlagItemRemoved)
        | UInt32(kFSEventStreamEventFlagItemRenamed)
        | UInt32(kFSEventStreamEventFlagItemModified)
    static let burstLimit = 500

    static func plan(events: [Event], roots: [URL], excluding: [String] = []) -> Plan {
        plan(events: events, roots: roots.map(WatchRoot.init), excluding: excluding)
    }

    /// `excluding`：真实路径写法的路径前缀（目录要带结尾的 /），命中的事件一律丢弃——Filewise 自己的索引库文件（含 -wal / -shm）
    /// 和偏好设置目录。根选在家目录时，这些文件每写一次又产生一个事件，不排除就成了「写库 → 事件 → 增量 → 写库」的自激循环。
    static func plan(events: [Event], roots: [WatchRoot], excluding: [String] = []) -> Plan {
        if events.contains(where: { ContentIndexEventRecovery.requiresFullRescan($0.flags) }) { return .fullRescan }
        var merged: [String: UInt32] = [:]
        var hiddenCache: [String: Bool] = [:]
        for event in events where event.flags & relevantMask != 0 {
            guard let (mapped, relative) = map(event.path, roots) else { continue }
            // 根以下任何一级隐藏目录：扫描器用 .skipsHiddenFiles，整棵不进
            if relative.split(separator: "/").contains(where: { $0.hasPrefix(".") }) { continue }
            if FileFilter.shouldSkipForIndexing(URL(fileURLWithPath: mapped)) { continue }
            if excluding.contains(where: { mapped.hasPrefix($0) }) { continue }
            if hasHiddenFlag(below: String(mapped.dropLast(relative.count)), relative: relative, cache: &hiddenCache) { continue }
            merged[mapped, default: 0] |= event.flags
        }
        if merged.isEmpty { return .none }
        if merged.count > burstLimit { return .fullRescan }
        return .incremental(merged)
    }

    /// 根与文件之间的每一级（含文件本身）有没有带 UF_HIDDEN 标志：扫描器的 .skipsHiddenFiles 不只看「.」开头，
    /// 带这个标志的也跳过（~/Library 就带）。按路径缓存，一批事件里同一目录只查一次；已经不存在的路径（删除事件）查不到，算不隐藏。
    private static func hasHiddenFlag(below root: String, relative: String, cache: inout [String: Bool]) -> Bool {
        var current = root
        for component in relative.split(separator: "/") {
            current += "/" + component
            let hidden: Bool
            if let cached = cache[current] { hidden = cached }
            else {
                hidden = (try? URL(fileURLWithPath: current).resourceValues(forKeys: [.isHiddenKey]).isHidden) == true
                cache[current] = hidden
            }
            if hidden { return true }
        }
        return false
    }

    /// 事件路径 → (与扫描器一致的规范路径, 相对根的部分)。根本身、根之外的路径返回 nil。
    static func map(_ eventPath: String, _ roots: [WatchRoot]) -> (String, String)? {
        for root in roots {
            for base in Set([root.path, root.resolved]) where eventPath.hasPrefix(base + "/") {
                let relative = String(eventPath.dropFirst(base.count))
                return (root.resolved + relative, relative)
            }
        }
        return nil
    }
}

// MARK: - 索引流水线（不在 MainActor 上跑）

enum ContentIndexPipeline {
    struct Outcome: Sendable {
        var cancelled = false
        var error: String?
        var pruneFailed = false
        var indexedCount = 0
    }

    /// 单个文件：需要（新增 / 改过）才抽取并入库。返回是否真的写了库。
    @discardableResult
    static func indexIfNeeded(_ file: IndexedFile, db: ContentIndexDatabase, extractBudget: inout Int) async throws -> Bool {
        guard try await db.needsIndex(path: file.url.path, modified: file.modified, size: file.size) else { return false }
        let extractFlow: Telemetry.FlowTimer? = extractBudget > 0 ? Telemetry.flow(.extract) : nil
        let extracted = await Extractor.extractForIndex(file.url)
        // 取消后抽取（OCR 等）拿到的可能是空文本或只有部分页：绝不入库。needsIndex 只比 mtime 和 size，
        // 带着残缺正文入库，这个文件以后永远不会重新抽取。
        if Task.isCancelled { return false }
        if let extractFlow {
            let unsupported = extracted.source == "metadata"
            extractFlow.finish(ok: !extracted.text.isEmpty,
                               reason: extracted.text.isEmpty ? (unsupported ? .unsupported : .empty) : nil)
            extractBudget -= 1
        }
        try await db.upsert(ContentIndexDocument(path: file.url.path,
                                                 name: file.url.lastPathComponent,
                                                 directory: file.url.deletingLastPathComponent().path,
                                                 extensionName: file.url.pathExtension.lowercased(),
                                                 modified: file.modified,
                                                 size: file.size,
                                                 source: extracted.source,
                                                 text: extracted.text))
        return true
    }

    /// 判断「库里这条路径属于哪个根」要用的写法：根按用户给的写法，和它的真实路径（符号链接、/var → /private/var 都会让两者不同）。
    /// 条目在库里按真实路径存，只认其中一种写法的话，另一种写法下的条目永远不会被 prune / 移除根清掉。
    static func ownershipRoots(_ roots: [URL]) -> [String] {
        var out: [String] = []
        for root in roots {
            for path in [root.path, WatchRoot.realpath(root.path)].compactMap({ $0 }) where !out.contains(path) { out.append(path) }
        }
        return out
    }

    /// 整树扫描：枚举 → 逐个按需索引 → prune。进度回调节流（每 0.5% 或每秒一次），UI 更新由调用方切回主线程。
    static func fullScan(db: ContentIndexDatabase, roots: [URL], excluding: [String] = [], isCancelled: @Sendable () -> Bool,
                         progress: @Sendable (_ fraction: Double, _ indexedCount: Int) async -> Void) async -> Outcome {
        var outcome = Outcome()
        // 总数用库里现有条数估：不再为了算进度先把整棵树枚举一遍攒在内存里
        let estimate = (try? await db.count()) ?? 0
        let cursor = ContentIndexScanner.Cursor(roots: roots, excluding: excluding)
        var extractBudget = 200   // 洪水闸：一轮最多发 200 条单文件 extract 事件，其余只计入 index_build 汇总
        var throttle = ProgressThrottle()
        var processed = 0

        while let batch = cursor.next(512) {
            for file in batch {
                if isCancelled() { outcome.cancelled = true; return outcome }
                do { try await indexIfNeeded(file, db: db, extractBudget: &extractBudget) }
                catch { outcome.error = error.localizedDescription }
                processed += 1
                // 估的总数可能偏小（新增了很多文件）：分母至少比已处理的多一点，进度只往前走、扫完才到 1
                let fraction = Double(processed) / max(Double(estimate), Double(processed) * 1.1 + 1)
                if throttle.admit(offset: Int64(fraction * 1_000_000), total: 1_000_000, now: Date(), force: false) {
                    await progress(fraction, (try? await db.count()) ?? 0)
                }
            }
        }
        if isCancelled() { outcome.cancelled = true; return outcome }
        do {
            try await db.prune(roots: ownershipRoots(roots), isStale: { ContentIndexScanner.isStale($0, excluding: excluding) })
            outcome.indexedCount = try await db.count()
        } catch is CancellationError {
            outcome.cancelled = true      // 已删的批次各自提交过，下一轮扫描接着清
            return outcome
        } catch {
            outcome.error = error.localizedDescription
            outcome.pruneFailed = true
        }
        await progress(1, outcome.indexedCount)
        return outcome
    }

    /// 按事件路径增量处理：文件 → 按需索引；不存在了 → 删它和它名下的子树；新建 / 改名进来的目录 → 只扫这个子树。
    /// 返回 (写库的文件数, 删除的路径数, 第一条错误)。
    static func applyIncremental(_ events: [String: UInt32], db: ContentIndexDatabase) async -> (indexed: Int, removed: Int, error: String?) {
        var indexed = 0, removed = 0
        var firstError: String?
        var noBudget = 0
        let arrival = UInt32(kFSEventStreamEventFlagItemCreated) | UInt32(kFSEventStreamEventFlagItemRenamed)
        for eventPath in events.keys.sorted() {
            if Task.isCancelled { break }
            let path = eventPath
            var url = URL(fileURLWithPath: path)
            do {
                guard let values = try? url.resourceValues(forKeys: ContentIndexScanner.resourceKeys.union([.canonicalPathKey])) else {
                    try await db.removeUnder(root: path)     // 已经不存在：文件或整个目录
                    removed += 1
                    continue
                }
                // 大小写不敏感卷上只改大小写的重命名（a.pdf → A.pdf）、NFC / NFD 写法不同：旧写法的路径照样「存在」，
                // 但库里的键是旧写法，不处理就会留下一条陈旧条目（搜索出现两条）。磁盘上的真实写法与事件不同 = 旧键作废，按真实写法重新入库。
                // canonicalPathKey 给出磁盘上的真实写法，且不跟随文件符号链接（链接本身照扫描器的做法按链接路径入库）。
                if let onDisk = values.canonicalPath, onDisk != path {
                    try await db.removeUnder(root: path)
                    removed += 1
                    url = URL(fileURLWithPath: onDisk)
                }
                if values.isDirectory == true {
                    // 目录自身的属性 / 修改事件没有可做的；新建 / 改名进来的目录要把里面的文件收进来
                    guard (events[eventPath] ?? 0) & arrival != 0 else { continue }
                    for file in ContentIndexScanner.files(in: [url]) {
                        if Task.isCancelled { break }
                        if try await indexIfNeeded(file, db: db, extractBudget: &noBudget) { indexed += 1 }
                    }
                } else {
                    let file = IndexedFile(url: url,
                                           size: ContentIndexScanner.size(of: values),
                                           modified: values.contentModificationDate ?? Date.distantPast)
                    if try await indexIfNeeded(file, db: db, extractBudget: &noBudget) { indexed += 1 }
                }
            } catch {
                firstError = firstError ?? error.localizedDescription
            }
        }
        return (indexed, removed, firstError)
    }
}

// MARK: - Observable app service

@MainActor
@Observable
final class ContentIndex {
    static let shared = ContentIndex()

    struct SearchResult: Identifiable, Sendable {
        let id: String
        let url: URL
        let name: String
        let directory: String
        let modified: Date
        let size: Int64
        let source: String
        let snippet: String

        init(_ row: ContentIndexSearchRow) {
            id = row.path
            url = URL(fileURLWithPath: row.path)
            name = row.name
            directory = row.directory
            modified = row.modified
            size = row.size
            source = row.source
            snippet = row.snippet
        }
    }

    private static let enabledKey = "contentIndexEnabled"
    private static let rootsKey = "contentIndexPaths"
    private static let indexedAtKey = "contentIndexLastIndexedAt"

    var enabled: Bool
    var roots: [URL]
    private(set) var isIndexing = false
    private(set) var progress = 0.0
    private(set) var indexedCount = 0
    private(set) var lastIndexedAt: Date?
    private(set) var lastError = ""

    /// 整树扫描 / 增量批次各跑了多少次（测试据此证明「单文件变动不再整树重扫」）。
    @ObservationIgnored private(set) var fullScanCount = 0
    @ObservationIgnored private(set) var incrementalPassCount = 0

    @ObservationIgnored private var database: ContentIndexDatabase?
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var rescanTask: Task<Void, Never>?        // 事件去抖
    @ObservationIgnored private var applyTask: Task<Void, Never>?         // 增量批次
    @ObservationIgnored private var applyGeneration = 0                   // 增量批次代号：stop() 加一，过期批次的收尾一律忽略
    @ObservationIgnored private var streams: [FSEventStreamRef] = []
    @ObservationIgnored private var watchContexts: [WatchContext] = []
    @ObservationIgnored private var started = false
    @ObservationIgnored private var scanGeneration = 0
    @ObservationIgnored private var pendingPaths: [String: UInt32] = [:]
    @ObservationIgnored private var pendingFullRescan = false

    private let databaseURL: URL
    private let defaults: UserDefaults

    /// FSEvents 回调所在的队列不能碰 MainActor 状态：每个 stream 带一份创建时的根快照。
    private final class WatchContext {
        weak var index: ContentIndex?
        let root: WatchRoot
        let excluded: [String]
        init(index: ContentIndex, root: WatchRoot, excluded: [String]) { self.index = index; self.root = root; self.excluded = excluded }
    }

    /// 参数只给测试用（临时库、独立 defaults 域、指定根）；App 一律走 `shared` 的默认值。
    init(databaseURL: URL? = nil, defaults: UserDefaults = .standard, roots rootsOverride: [URL]? = nil) {
        self.defaults = defaults
        self.databaseURL = databaseURL ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Filewise", isDirectory: true)
            .appendingPathComponent("content-index.sqlite")
        enabled = defaults.object(forKey: Self.enabledKey) as? Bool ?? false
        if let rootsOverride {
            roots = rootsOverride
        } else if let paths = defaults.stringArray(forKey: Self.rootsKey) {
            roots = paths.map { URL(fileURLWithPath: $0) }
        } else {
            let home = FileManager.default.homeDirectoryForCurrentUser
            roots = [home.appendingPathComponent("Downloads"), home.appendingPathComponent("Desktop")]
                .filter { FileManager.default.fileExists(atPath: $0.path) }
        }
        lastIndexedAt = defaults.object(forKey: Self.indexedAtKey) as? Date
    }

    func setEnabled(_ value: Bool) {
        enabled = value
        defaults.set(value, forKey: Self.enabledKey)
        if value { startIfNeeded() } else { stop() }
    }

    func startIfNeeded() {
        guard enabled, !started else { return }
        started = true
        stopStreams()
        Task { @MainActor in
            // 旧库迁移可能要几十秒：期间界面显示「正在建立索引」，而不是静默卡着
            self.isIndexing = true
            guard let db = await self.ensureDatabase() else {
                // 允许用户修复权限/磁盘问题后，从设置页重新打开索引。
                self.isIndexing = false
                self.started = false
                return
            }
            guard self.enabled, self.started else { self.isIndexing = false; return }
            self.indexedCount = (try? await db.count()) ?? 0
            self.startStreams()
            self.startScan(using: db)
        }
    }

    func stop() {
        started = false
        scanGeneration += 1
        scanTask?.cancel(); scanTask = nil
        rescanTask?.cancel(); rescanTask = nil
        applyTask?.cancel(); applyTask = nil
        applyGeneration += 1
        pendingPaths = [:]
        pendingFullRescan = false
        isIndexing = false
        stopStreams()
    }

    func rebuild() {
        guard enabled else { return }
        startIfNeeded()
        Task { @MainActor in
            guard let db = await self.ensureDatabase() else { return }
            guard self.enabled else { return }
            self.startScan(using: db)
        }
    }

    /// Stops indexing and removes locally stored extracted text, paths, and search records while preserving folder choices.
    func clearStoredData() {
        let running = [scanTask, applyTask].compactMap { $0 }
        stop()
        Task { @MainActor in
            // 先等被取消的扫描 / 增量批次真正收尾：它们和 clearAll 在同一个库 actor 上交错，不等就会在清除之后又把抽取出的正文写回去
            for task in running { await task.value }
            guard let db = await self.ensureDatabase() else { return }
            do {
                try await db.clearAll()
                self.indexedCount = 0
                self.progress = 0
                self.lastIndexedAt = nil
                self.lastError = ""
                self.defaults.removeObject(forKey: Self.indexedAtKey)
            } catch {
                self.lastError = error.localizedDescription
            }
        }
    }

    func addRoot(_ url: URL) {
        let normalized = url.standardizedFileURL
        guard FileManager.default.fileExists(atPath: normalized.path),
              !roots.contains(where: { $0.path == normalized.path }) else { return }
        roots.append(normalized)
        roots.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        persistRoots()
        if enabled && started { startStreams() }   // 新根也要被监视（此前只在启动时建一次 stream）
        if enabled { rebuild() }
    }

    func removeRoot(_ url: URL) {
        roots.removeAll { $0.path == url.path }
        persistRoots()
        if enabled && started { startStreams() }
        Task { @MainActor in
            if let db = await self.ensureDatabase() {
                for path in ContentIndexPipeline.ownershipRoots([url]) { try? await db.removeUnder(root: path) }
            }
            if self.enabled { self.rebuild() }
        }
    }

    /// limit：统一搜索的「文件内容」范围一页要多少条（旧的模态搜索固定 100）
    func search(_ query: String, limit: Int = 100) async -> [SearchResult] {
        guard enabled, let db = await ensureDatabase(), !ContentIndexQuery.cleaned(query).isEmpty else { return [] }
        guard let rows = try? await db.search(query, limit: limit) else { return [] }
        return rows.map(SearchResult.init)
    }

    func reveal(_ result: SearchResult) {
        AppHooks.shared.openExternal([result.url])
    }

    func open(_ result: SearchResult) {
        NSWorkspace.shared.open(result.url)
    }

    func sourceLabel(_ source: String) -> String {
        switch source {
        case "pdf-text": return L("PDF 文本")
        case "pdf-ocr", "image-ocr": return "OCR"
        case "office": return "Office"
        case "text": return L("文本")
        case "online": return L("在线占位")
        default: return L("文件名")
        }
    }

    /// internal 而非 private：取消传播的测试要直接读库行数。
    func ensureDatabase() async -> ContentIndexDatabase? {
        if let database { return database }
        do {
            let db = try ContentIndexDatabase(url: databaseURL)
            // 先登记再迁移：并发的第二个调用方直接拿到同一个 actor，它的读写自然排在迁移之后
            database = db
            // 旧库（v1）迁移在 actor 自己的执行器上跑，不占主线程
            try await db.migrateIfNeeded()
            return db
        } catch {
            database = nil
            lastError = error.localizedDescription
            return nil
        }
    }

    // MARK: 整树扫描（循环在后台跑，只把节流后的进度切回主线程）

    private func startScan(using db: ContentIndexDatabase) {
        scanTask?.cancel()
        scanGeneration += 1
        let generation = scanGeneration
        let rootSnapshot = roots
        let excluded = excludedPaths
        fullScanCount += 1
        isIndexing = true
        progress = 0
        lastError = ""
        let previousApply = applyTask
        scanTask = Task.detached(priority: .utility) {
            // 增量批次先收尾：prune 用的「现存路径集」不能漏掉增量刚写进去的文件
            await previousApply?.value
            let buildFlow = Telemetry.flow(.indexBuild)
            let outcome = await ContentIndexPipeline.fullScan(
                db: db, roots: rootSnapshot, excluding: excluded,
                isCancelled: { Task.isCancelled },
                progress: { fraction, count in
                    await self.reportScanProgress(fraction, count: count, generation: generation)
                })
            if outcome.cancelled {
                buildFlow.finish(ok: false, reason: .cancelled)
            } else {
                buildFlow.finish(ok: !outcome.pruneFailed, reason: outcome.pruneFailed ? .internal : nil)
            }
            await self.finishScan(outcome, generation: generation)
        }
    }

    private func reportScanProgress(_ fraction: Double, count: Int, generation: Int) {
        guard scanGeneration == generation else { return }
        progress = fraction
        indexedCount = count
    }

    private func finishScan(_ outcome: ContentIndexPipeline.Outcome, generation: Int) {
        guard scanGeneration == generation else { return }   // 已被新一轮取代：状态归新一轮管
        isIndexing = false
        scanTask = nil
        if let error = outcome.error { lastError = error }
        if !outcome.cancelled && !outcome.pruneFailed {
            indexedCount = outcome.indexedCount
            lastIndexedAt = Date()
            defaults.set(lastIndexedAt, forKey: Self.indexedAtKey)
        }
        drainPending()    // 扫描期间攒下的事件
    }

    private func persistRoots() {
        defaults.set(roots.map(\.path), forKey: Self.rootsKey)
    }

    // MARK: 监视：事件 → 过滤 → 去抖 → 增量 / 整树

    /// internal 而非 private：测试直接喂「已规划好的事件」，不依赖 FSEvents 的投递时机。
    func receive(_ plan: ContentIndexEventPlanner.Plan) {
        guard enabled, started else { return }
        switch plan {
        case .none:
            return
        case .fullRescan:
            pendingFullRescan = true
            pendingPaths = [:]
        case .incremental(let events):
            guard !pendingFullRescan else { break }
            for (path, flags) in events { pendingPaths[path, default: 0] |= flags }
            if pendingPaths.count > ContentIndexEventPlanner.burstLimit {
                pendingFullRescan = true
                pendingPaths = [:]
            }
        }
        scheduleDrain()
    }

    /// 去抖 2 秒：文件还在被写（下载、导出）时不要追着每个事件处理。
    private func scheduleDrain() {
        rescanTask?.cancel()
        rescanTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self.rescanTask = nil
            self.drainPending()
        }
    }

    private func drainPending() {
        guard enabled, started else { return }
        guard scanTask == nil else { return }      // 整树扫描进行中：它结束时会回来排空
        guard applyTask == nil else { return }     // 上一批增量还没写完：写完会回来排空
        if pendingFullRescan {
            pendingFullRescan = false
            pendingPaths = [:]
            Task { @MainActor in
                guard let db = await self.ensureDatabase() else { return }
                self.startScan(using: db)
            }
            return
        }
        guard !pendingPaths.isEmpty else { return }
        let batch = pendingPaths
        pendingPaths = [:]
        incrementalPassCount += 1
        applyGeneration += 1
        let generation = applyGeneration
        // applyTask 本身就是干活的 detached 任务：stop() / clearStoredData() 对它 cancel() 才真的传得进 applyIncremental
        // （此前外层 Task 里再套一层 Task.detached，取消传不过去，关索引 / 清除之后批次还在继续写库）
        applyTask = Task.detached(priority: .utility) {
            guard let db = await self.ensureDatabase() else {
                await self.finishApply(nil, db: nil, generation: generation)
                return
            }
            let result = await ContentIndexPipeline.applyIncremental(batch, db: db)
            await self.finishApply(result, db: db, generation: generation)
        }
    }

    private func finishApply(_ result: (indexed: Int, removed: Int, error: String?)?, db: ContentIndexDatabase?, generation: Int) async {
        guard applyGeneration == generation else { return }   // stop() 之后的收尾：状态不归这一批管
        if let result {
            if let error = result.error { lastError = error }
            if let db, let count = try? await db.count(), applyGeneration == generation { indexedCount = count }
            if result.indexed > 0 || result.removed > 0 {
                lastIndexedAt = Date()
                defaults.set(lastIndexedAt, forKey: Self.indexedAtKey)
            }
        }
        guard applyGeneration == generation else { return }
        applyTask = nil
        drainPending()
    }

    /// 事件规划要丢弃的路径前缀（真实路径写法）：Filewise 自己的索引库文件（及 -wal / -shm / .migrating）和偏好设置目录。
    /// 只排除库文件本身、不排除整个目录——测试和自定义位置里，库可能和被索引的文件放在同一个目录。
    private var excludedPaths: [String] {
        func resolved(_ url: URL) -> String { WatchRoot.realpath(url.path) ?? url.path }
        let dbFile = resolved(databaseURL.deletingLastPathComponent()) + "/" + databaseURL.lastPathComponent
        let preferences = resolved(FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0].appendingPathComponent("Preferences"))
        return [dbFile, preferences + "/"]
    }

    private func startStreams() {
        stopStreams()
        for root in roots {
            guard FileManager.default.fileExists(atPath: root.path) else { continue }
            let callback: FSEventStreamCallback = { _, info, count, pathsPtr, flagsPtr, _ in
                guard let info else { return }
                let context = Unmanaged<WatchContext>.fromOpaque(info).takeUnretainedValue()
                // UseCFTypes：eventPaths 是 CFArray<CFString>
                guard let paths = unsafeBitCast(pathsPtr, to: CFArray.self) as? [String] else { return }
                let flags = UnsafeBufferPointer(start: flagsPtr, count: count)
                let events = (0..<min(count, paths.count)).map { ContentIndexEventPlanner.Event(path: paths[$0], flags: flags[$0]) }
                // 过滤在回调所在的后台队列完成：被丢弃的事件根本不会唤醒主线程
                let plan = ContentIndexEventPlanner.plan(events: events, roots: [context.root], excluding: context.excluded)
                guard plan != .none else { return }
                Task { @MainActor in context.index?.receive(plan) }
            }
            let context = WatchContext(index: self, root: WatchRoot(url: root), excluded: excludedPaths)
            watchContexts.append(context)
            // retain / release 回调让 FSEvents 自己持有 context 直到 stream 真正释放：stopStreams() 里 Invalidate 不等待已经投递的回调，
            // 回调若还在后台队列上跑，context 随 watchContexts 一起释放就会 use-after-free。
            var streamContext = FSEventStreamContext(
                version: 0, info: Unmanaged.passUnretained(context).toOpaque(),
                retain: { info in
                    guard let info else { return nil }
                    _ = Unmanaged<WatchContext>.fromOpaque(info).retain()
                    return info
                },
                release: { info in
                    guard let info else { return }
                    Unmanaged<WatchContext>.fromOpaque(info).release()
                },
                copyDescription: nil)
            // 不使用 IgnoreSelf：Filewise 自己执行的改名/移动也必须触发索引刷新。
            let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents
                | kFSEventStreamCreateFlagNoDefer
                | kFSEventStreamCreateFlagUseCFTypes)
            guard let stream = FSEventStreamCreate(nil, callback, &streamContext, [root.path] as CFArray,
                                                   FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                                                   1.0, flags) else { continue }
            FSEventStreamSetDispatchQueue(stream, DispatchQueue.global(qos: .utility))
            FSEventStreamStart(stream)
            streams.append(stream)
        }
    }

    private func stopStreams() {
        for stream in streams {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
        streams = []
        watchContexts = []
    }
}
