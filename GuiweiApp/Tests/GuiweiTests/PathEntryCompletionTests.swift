import XCTest
@testable import Guiwei

// 地址栏补全的复审回归：候选异步回来变短后高亮下标越界（Tab 崩溃），以及补全不必每次按键全量扫描目录。
@MainActor
final class PathEntryCompletionTests: XCTestCase {
    private var base: URL!

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("PathEntryCompletion-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: base) }

    private func mkdirs(_ names: [String]) throws {
        for n in names { try FileManager.default.createDirectory(at: base.appendingPathComponent(n), withIntermediateDirectories: true) }
    }

    /// 线程安全的计数器（补全在后台线程里数 stat / 列目录）
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func bump() { lock.lock(); n += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return n }
    }

    // MARK: 越界崩溃（原复审探针 ZZReviewPathEntryRaceTests）

    func testTabAfterCandidatesShrinkWithStaleHighlight() async throws {
        try mkdirs(["Da", "Db", "Dc", "Dd", "Zonly"])
        let m = PathEntryModel(text: "D", base: base, showHidden: false)
        m.textChanged(); await m.settle()
        XCTAssertEqual(m.candidates.count, 4)
        // 用户又敲了一个键：新候选还没回来，屏幕上仍是旧的 4 项，这时按了 3 次 ↓
        m.text = "Z"; m.textChanged()
        m.moveHighlight(1); m.moveHighlight(1); m.moveHighlight(1)
        XCTAssertEqual(m.highlight, 2)
        await m.settle()
        XCTAssertEqual(m.candidates.map(\.name), ["Zonly"])
        if let h = m.highlight { XCTAssertTrue(m.candidates.indices.contains(h), "高亮下标不能越界：\(h)") }
        m.tabComplete()   // 旧实现在这里 Fatal error: Index out of range
        XCTAssertEqual(m.text, "Zonly/")
    }

    func testHighlightFollowsItsCandidateWhenListChanges() async throws {
        try mkdirs(["Da", "Db", "Dc", "Dd"])
        let m = PathEntryModel(text: "D", base: base, showHidden: false)
        m.textChanged(); await m.settle()
        // 新一轮候选还在路上（同样的 4 项），用户在旧列表上按 ↓↓ 高亮了 "Db"
        m.textChanged()
        m.moveHighlight(1); m.moveHighlight(1)
        XCTAssertEqual(m.highlighted?.name, "Db")
        await m.settle()
        XCTAssertEqual(m.highlighted?.name, "Db", "高亮的那一项还在新列表里就跟着它走")
        // 候选变成只剩 Dc：旧列表上高亮的 Da 不在新列表里，取消高亮，Tab 补全的是新列表第一项而不是一个没选过的文件夹
        m.text = "Dc"; m.textChanged()
        m.moveHighlight(1)
        XCTAssertEqual(m.highlighted?.name, "Da")
        await m.settle()
        XCTAssertEqual(m.candidates.map(\.name), ["Dc"])
        XCTAssertNil(m.highlight)
    }

    func testHighlightOutOfRangeIsTreatedAsNoHighlight() async throws {
        try mkdirs(["Da", "Db"])
        let m = PathEntryModel(text: "D", base: base, showHidden: false)
        m.textChanged(); await m.settle()
        m.highlight = 7                              // 界面（或旧状态）给了越界值
        XCTAssertNil(m.highlighted)
        m.moveHighlight(1)                           // 不崩，从头开始
        XCTAssertEqual(m.highlight, 0)
        m.highlight = 9
        if case .notFound = m.commit() {} else { XCTFail("越界高亮不能当成选了某个候选，应按输入文本解析（这里 D 不存在）") }
    }

    // MARK: 不必每次按键全量扫描

    /// 同一个父目录只列一次；先按名字前缀过滤，再对命中的少数几项 stat，凑够 limit 就停
    func testCompletionsListDirectoryOnceAndStatOnlyPrefixMatches() throws {
        try mkdirs(["Docs", "Downloads", "Dropbox"])
        for i in 0..<2000 { try Data().write(to: base.appendingPathComponent(String(format: "file-%04d.txt", i))) }
        let listed = Counter(), statted = Counter()
        let cache = DirectoryNameCache(
            lister: { dir, hidden in
                listed.bump()
                return (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: hidden ? [] : [.skipsHiddenFiles])) ?? []
            },
            isFolder: { statted.bump(); return PathInput.isDirectory($0, includePackages: true) })
        let r1 = PathInput.completions(for: "D", relativeTo: base, cache: cache)
        let r2 = PathInput.completions(for: "Do", relativeTo: base, cache: cache)
        let r3 = PathInput.completions(for: "Dow", relativeTo: base, cache: cache)
        XCTAssertEqual(r1.map(\.name), ["Docs", "Downloads", "Dropbox"])
        XCTAssertEqual(r2.map(\.name), ["Docs", "Downloads"])
        XCTAssertEqual(r3.map(\.name), ["Downloads"])
        XCTAssertEqual(listed.value, 1, "三次按键只列一次目录")
        XCTAssertEqual(statted.value, 3 + 2 + 1, "只对前缀命中的项 stat，不是 2000 个文件都 stat 一遍")
    }

    func testCompletionsStopStattingOnceLimitIsReached() throws {
        for i in 0..<300 { try FileManager.default.createDirectory(at: base.appendingPathComponent(String(format: "d%03d", i)), withIntermediateDirectories: true) }
        let statted = Counter()
        let cache = DirectoryNameCache(isFolder: { statted.bump(); return PathInput.isDirectory($0, includePackages: true) })
        let r = PathInput.completions(for: "d", relativeTo: base, limit: 8, cache: cache)
        XCTAssertEqual(r.count, 8)
        XCTAssertEqual(r.map(\.name), (0..<8).map { String(format: "d%03d", $0) }, "仍按名称自然排序取前 8 个")
        XCTAssertEqual(statted.value, 8, "凑够 8 个就停")
    }

    func testCompletionCacheExpiresAndSeparatesHiddenMode() throws {
        try mkdirs(["Alpha"])
        let listed = Counter()
        let lister: DirectoryNameCache.Lister = { dir, hidden in
            listed.bump()
            return (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: hidden ? [] : [.skipsHiddenFiles])) ?? []
        }
        let expiring = DirectoryNameCache(ttl: 0, lister: lister)
        _ = expiring.children(of: base, showHidden: false); _ = expiring.children(of: base, showHidden: false)
        XCTAssertEqual(listed.value, 2, "过期（ttl）之后重新列")
        let cache = DirectoryNameCache(ttl: 60, lister: lister)
        _ = cache.children(of: base, showHidden: false); _ = cache.children(of: base, showHidden: false)
        XCTAssertEqual(listed.value, 3)
        _ = cache.children(of: base, showHidden: true)
        XCTAssertEqual(listed.value, 4, "含隐藏项与否是两份缓存")
    }

    /// 快速连敲：每个键都发起新一轮补全，最后展示的一定是最后一个键的结果
    func testRapidTypingEndsWithLastKeystrokesCandidates() async throws {
        try mkdirs(["Report-2025", "Report-2026", "Reading", "Notes"])
        let m = PathEntryModel(text: "", base: base, showHidden: false)
        for partial in ["R", "Re", "Rep", "Repo", "Report", "Report-2026"] {
            m.text = partial; m.textChanged()
        }
        await m.settle()
        XCTAssertEqual(m.candidates.map(\.name), ["Report-2026"])
    }
}
