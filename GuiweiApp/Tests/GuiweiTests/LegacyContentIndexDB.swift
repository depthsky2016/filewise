import Foundation
import SQLite3
@testable import Guiwei

/// v0.7.3 及以前的索引库（schema v1）的逐字复刻，只用于测试：
/// - 建旧 schema 的库（FTS 自带一份文本副本，documents 的主键是 path）
/// - upsert 用旧版的 SQL 序列（先 `DELETE FROM content_fts WHERE path = ?` 整表扫描，再 INSERT OR REPLACE）
/// - search 用旧版的查询（FTS 走 snippet(content_fts, 2…) JOIN documents ON path；中文走 LIKE）
/// 迁移测试拿它造「旧库」并产出「迁移前」的搜索结果；性能测试拿它量「写入耗时前后对比」。
final class LegacyContentIndexDB {
    private var db: OpaquePointer?
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    let url: URL

    init(url: URL) throws {
        self.url = url
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            throw NSError(domain: "LegacyContentIndexDB", code: 1)
        }
        sqlite3_busy_timeout(db, 5_000)
        try exec("""
            PRAGMA journal_mode=WAL;
            PRAGMA synchronous=NORMAL;
            CREATE TABLE IF NOT EXISTS documents (
                path TEXT PRIMARY KEY,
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
            CREATE VIRTUAL TABLE IF NOT EXISTS content_fts USING fts5(
                path UNINDEXED,
                name,
                content,
                tokenize='unicode61 remove_diacritics 2'
            );
            """)
    }

    deinit { close() }

    func close() {
        if let db { sqlite3_close(db); self.db = nil }
    }

    /// 关闭前把 WAL 合进主文件，让磁盘上只剩一个 .sqlite 文件，体积才可比。
    func checkpointAndClose() {
        if db != nil { try? exec("PRAGMA wal_checkpoint(TRUNCATE)") }
        close()
    }

    func exec(_ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(db, sql, nil, nil, &err) == SQLITE_OK else {
            let message = err.map { String(cString: $0) } ?? "sqlite error"
            sqlite3_free(err)
            throw NSError(domain: "LegacyContentIndexDB", code: 2, userInfo: [NSLocalizedDescriptionKey: message])
        }
    }

    private func run(_ sql: String, _ binds: [Any]) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw NSError(domain: "LegacyContentIndexDB", code: 3, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
        }
        defer { sqlite3_finalize(stmt) }
        for (i, value) in binds.enumerated() {
            let idx = Int32(i + 1)
            switch value {
            case let v as String: sqlite3_bind_text(stmt, idx, v, -1, Self.transient)
            case let v as Double: sqlite3_bind_double(stmt, idx, v)
            case let v as Int64: sqlite3_bind_int64(stmt, idx, v)
            default: break
            }
        }
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw NSError(domain: "LegacyContentIndexDB", code: 4, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
        }
    }

    /// 旧版 upsert 的 SQL 序列，逐句照搬。
    func upsert(_ d: ContentIndexDocument) throws {
        do {
            try exec("BEGIN IMMEDIATE")
            try run("DELETE FROM content_fts WHERE path = ?", [d.path])
            try run("DELETE FROM documents WHERE path = ?", [d.path])
            try run("""
                INSERT OR REPLACE INTO documents
                (path, name, directory, extension, modified, size, source, text, indexed_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, [d.path, d.name, d.directory, d.extensionName, d.modified.timeIntervalSince1970, d.size, d.source, d.text, Date().timeIntervalSince1970])
            try run("INSERT INTO content_fts(path, name, content) VALUES (?, ?, ?)", [d.path, d.name, d.text])
            try exec("COMMIT")
        } catch {
            _ = try? exec("ROLLBACK")
            throw error
        }
    }

    func remove(path: String) throws {
        try run("DELETE FROM content_fts WHERE path = ?", [path])
        try run("DELETE FROM documents WHERE path = ?", [path])
    }

    /// 旧版 search：英文走 FTS（snippet 取第 2 列 content），中文走 LIKE（整句，无命中再退双字片段）。
    func search(_ rawQuery: String, limit: Int) throws -> [ContentIndexSearchRow] {
        let query = ContentIndexQuery.cleaned(rawQuery)
        guard !query.isEmpty else { return [] }
        if ContentIndexQuery.containsCJK(query) {
            let exact = try fetchLike(terms: [query], limit: limit, snippetQuery: query)
            if !exact.isEmpty { return exact }
            return try fetchLike(terms: ContentIndexQuery.cjkFallbackTerms(query), limit: limit, snippetQuery: query)
        }
        let expression = ContentIndexQuery.ftsExpression(query)
        if !expression.isEmpty {
            if let rows = try? fetchFTS(expression: expression, limit: limit), !rows.isEmpty { return rows }
        }
        return try fetchLike(terms: [query], limit: limit, snippetQuery: query)
    }

    private func fetchFTS(expression: String, limit: Int) throws -> [ContentIndexSearchRow] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, """
            SELECT d.path, d.name, d.directory, d.modified, d.size, d.source,
                   snippet(content_fts, 2, '[', ']', '…', 30)
            FROM content_fts
            JOIN documents d ON d.path = content_fts.path
            WHERE content_fts MATCH ?
            ORDER BY rank
            LIMIT ?
            """, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw NSError(domain: "LegacyContentIndexDB", code: 5)
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, expression, -1, Self.transient)
        sqlite3_bind_int(stmt, 2, Int32(limit))
        return rows(stmt, snippetFromText: nil)
    }

    private func fetchLike(terms: [String], limit: Int, snippetQuery: String) throws -> [ContentIndexSearchRow] {
        let usable = terms.map {
            $0.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")
        }.filter { !$0.isEmpty }
        guard !usable.isEmpty else { return [] }
        let clauses = usable.map { _ in "(name LIKE '%' || ? || '%' ESCAPE '\\' OR text LIKE '%' || ? || '%' ESCAPE '\\')" }.joined(separator: " OR ")
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, """
            SELECT path, name, directory, modified, size, source, text
            FROM documents
            WHERE \(clauses)
            ORDER BY indexed_at DESC
            LIMIT ?
            """, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw NSError(domain: "LegacyContentIndexDB", code: 6)
        }
        defer { sqlite3_finalize(stmt) }
        var index: Int32 = 1
        for term in usable {
            sqlite3_bind_text(stmt, index, term, -1, Self.transient); index += 1
            sqlite3_bind_text(stmt, index, term, -1, Self.transient); index += 1
        }
        sqlite3_bind_int(stmt, index, Int32(limit))
        return rows(stmt, snippetFromText: snippetQuery)
    }

    private func rows(_ stmt: OpaquePointer, snippetFromText query: String?) -> [ContentIndexSearchRow] {
        func col(_ i: Int32) -> String { sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? "" }
        var out: [ContentIndexSearchRow] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let snippet = query.map { ContentIndexQuery.snippet(in: col(6), query: $0) } ?? col(6)
            out.append(ContentIndexSearchRow(path: col(0), name: col(1), directory: col(2),
                                             modified: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3)),
                                             size: sqlite3_column_int64(stmt, 4), source: col(5), snippet: snippet))
        }
        return out
    }
}

/// 合成语料：确定性（固定种子），中英混排，长度可调；用于迁移 / 性能 / 体积测试。
struct SyntheticCorpus {
    private var state: UInt64
    private static let english = ["invoice", "contract", "meeting", "budget", "release", "checklist", "customer", "proposal", "quarterly",
                                  "report", "design", "review", "schedule", "summary", "payment", "delivery", "warranty", "estimate",
                                  "network", "database", "migration", "archive", "backup", "security", "policy", "training", "roadmap"]
    private static let chinese = ["杭州盈阳酒店", "违约金", "合同总额", "百分之十", "季度报告", "采购订单", "付款条件", "交付日期",
                                  "保修期限", "会议纪要", "项目预算", "发票抬头", "验收标准", "补充协议", "供应商", "客户名单"]

    init(seed: UInt64 = 20261003) { state = seed }

    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state >> 33
    }

    mutating func text(words: Int) -> String {
        var parts: [String] = []
        parts.reserveCapacity(words)
        for i in 0..<words {
            let r = Int(next())
            if r % 5 == 0 { parts.append(Self.chinese[r / 5 % Self.chinese.count]) }
            else { parts.append(Self.english[r / 7 % Self.english.count] + (i % 11 == 0 ? "\(r % 97)" : "")) }
        }
        return parts.joined(separator: " ")
    }

    mutating func document(index: Int, words: Int, ext: String = "txt") -> ContentIndexDocument {
        let folder = "/corpus/folder-\(index % 40)"
        let name = "doc-\(index).\(ext)"
        let body = text(words: words) + " token\(index)"
        return ContentIndexDocument(path: "\(folder)/\(name)", name: name, directory: folder, extensionName: ext,
                                    modified: Date(timeIntervalSince1970: 1_700_000_000 + Double(index) * 60),
                                    size: Int64(body.utf8.count), source: "text", text: body)
    }
}
