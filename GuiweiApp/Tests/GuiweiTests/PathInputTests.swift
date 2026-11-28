import XCTest
@testable import Guiwei

// 地址栏 / 前往文件夹的路径解析与补全（纯函数）+ 输入框状态机。
@MainActor
final class PathInputTests: XCTestCase {
    var root: URL!       // 假 home
    var docs: URL!

    override func setUpWithError() throws {
        let fm = FileManager.default
        root = fm.temporaryDirectory.appendingPathComponent("PathInputTests-" + UUID().uuidString).standardizedFileURL
        docs = root.appendingPathComponent("Documents")
        for d in ["Documents/sub folder 中文", "Documents/.hidden", "Documents/Alpha", "Documents/alpine", "docs-archive", "Downloads", "项目 资料"] {
            try fm.createDirectory(at: root.appendingPathComponent(d), withIntermediateDirectories: true)
        }
        try Data("x".utf8).write(to: docs.appendingPathComponent("report.txt"))
        try Data("x".utf8).write(to: docs.appendingPathComponent("Alphabet.txt"))        // 文件不进补全
        try Data("x".utf8).write(to: root.appendingPathComponent("file with space.txt"))
        try fm.createSymbolicLink(at: docs.appendingPathComponent("LinkToDownloads"), withDestinationURL: root.appendingPathComponent("Downloads"))
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    // 期望值按约定构造：文件夹 URL 带结尾斜杠（与 FileLister 一致），文件 / 不存在的路径不带。
    // 不能直接用 appendingPathComponent——它会按目录当前存不存在决定要不要斜杠。
    private func dirURL(_ u: URL) -> URL { URL(fileURLWithPath: u.standardizedFileURL.path, isDirectory: true) }
    private func plainURL(_ u: URL) -> URL { URL(fileURLWithPath: u.standardizedFileURL.path, isDirectory: false) }
    private func folder(_ u: URL) -> PathResolution { .folder(dirURL(u)) }
    private func file(parent: URL, _ f: URL) -> PathResolution { .file(parent: dirURL(parent), file: plainURL(f)) }
    private func notFound(_ u: URL) -> PathResolution { .notFound(plainURL(u)) }

    private func path(_ r: PathResolution) -> String? {
        switch r {
        case .folder(let u): return u.standardizedFileURL.path
        case .file(_, let f): return f.standardizedFileURL.path
        case .notFound(let u): return u.standardizedFileURL.path
        case .empty: return nil
        }
    }

    // MARK: 解析

    func testAbsoluteFolderAndTrailingSlash() {
        XCTAssertEqual(PathInput.resolve(docs.path, relativeTo: root, home: root), folder(docs))
        XCTAssertEqual(PathInput.resolve(docs.path + "/", relativeTo: root, home: root), folder(docs), "结尾斜杠不影响")
    }

    func testTilde() {
        XCTAssertEqual(PathInput.resolve("~", relativeTo: docs, home: root), folder(root))
        XCTAssertEqual(PathInput.resolve("~/Documents", relativeTo: root, home: root), folder(docs))
        XCTAssertEqual(PathInput.resolve("~/Documents/", relativeTo: root, home: root), folder(docs))
        XCTAssertEqual(PathInput.resolve("~/项目 资料", relativeTo: docs, home: root), folder(root.appendingPathComponent("项目 资料")), "含空格与中文")
    }

    func testRelativePaths() {
        XCTAssertEqual(PathInput.resolve("Alpha", relativeTo: docs, home: root), folder(docs.appendingPathComponent("Alpha")))
        XCTAssertEqual(PathInput.resolve("./Alpha", relativeTo: docs, home: root), folder(docs.appendingPathComponent("Alpha")))
        XCTAssertEqual(PathInput.resolve("../Downloads", relativeTo: docs, home: root), folder(root.appendingPathComponent("Downloads")))
        XCTAssertEqual(PathInput.resolve("sub folder 中文/..", relativeTo: docs, home: root), folder(docs), "路径中间的 .. 也要折叠")
        XCTAssertEqual(PathInput.resolve("..", relativeTo: docs, home: root), folder(root))
        XCTAssertEqual(PathInput.resolve(".", relativeTo: docs, home: root), folder(docs))
    }

    func testFilePathResolvesToParentAndFile() {
        let f = docs.appendingPathComponent("report.txt")
        XCTAssertEqual(PathInput.resolve(f.path, relativeTo: root, home: root), file(parent: docs, f))
        XCTAssertEqual(PathInput.resolve("~/Documents/report.txt", relativeTo: root, home: root), file(parent: docs, f))
        XCTAssertEqual(PathInput.resolve("report.txt", relativeTo: docs, home: root), file(parent: docs, f), "相对当前文件夹的文件名")
        let spaced = root.appendingPathComponent("file with space.txt")
        XCTAssertEqual(PathInput.resolve(spaced.path, relativeTo: docs, home: root), file(parent: root, spaced), "文件名含空格")
    }

    func testNotFoundCarriesExpandedPath() {
        let r = PathInput.resolve("~/Nope/Never", relativeTo: docs, home: root)
        XCTAssertEqual(r, notFound(root.appendingPathComponent("Nope/Never")))
        XCTAssertEqual(path(PathInput.resolve("nothing-here", relativeTo: docs, home: root)), docs.appendingPathComponent("nothing-here").path)
    }

    func testEmptyAndWhitespace() {
        XCTAssertEqual(PathInput.resolve("", relativeTo: root, home: root), .empty)
        XCTAssertEqual(PathInput.resolve("  \n ", relativeTo: root, home: root), .empty)
        XCTAssertEqual(PathInput.resolve("  " + docs.path + "  ", relativeTo: root, home: root), folder(docs), "首尾空白忽略")
    }

    func testPastedForms() {
        XCTAssertEqual(PathInput.resolve("\"" + docs.path + "\"", relativeTo: root, home: root), folder(docs), "成对引号")
        XCTAssertEqual(PathInput.resolve("'" + docs.path + "'", relativeTo: root, home: root), folder(docs))
        XCTAssertEqual(PathInput.resolve(docs.absoluteURL.absoluteString, relativeTo: root, home: root), folder(docs), "file:// URL")
        let shellEscaped = root.path + "/项目\\ 资料"       // 终端里复制的写法
        XCTAssertEqual(PathInput.resolve(shellEscaped, relativeTo: root, home: root), folder(root.appendingPathComponent("项目 资料")))
    }

    // MARK: 补全

    private func names(_ cs: [PathCompletion]) -> [String] { cs.map { $0.name } }

    func testCompletionPrefixIsCaseInsensitiveAndFoldersOnly() {
        let cs = PathInput.completions(for: "~/Documents/al", relativeTo: root, home: root)
        XCTAssertEqual(Set(names(cs)), ["Alpha", "alpine"], "大小写不敏感；Alphabet.txt 是文件，不出现")
        XCTAssertEqual(PathInput.completions(for: "~/Documents/AL", relativeTo: root, home: root).count, 2)
    }

    func testCompletionInputKeepsUsersSpelling() {
        let c = PathInput.completions(for: "~/Documents/sub", relativeTo: root, home: root)
        XCTAssertEqual(c.map { $0.input }, ["~/Documents/sub folder 中文/"], "~ 写法保留，含空格与中文")
        XCTAssertEqual(PathInput.completions(for: docs.path + "/Alp", relativeTo: root, home: root).first?.input, docs.path + "/Alpha/")
        // 相对写法：没有斜杠时整个输入都是前缀
        XCTAssertEqual(PathInput.completions(for: "Alph", relativeTo: docs, home: root).map { $0.input }, ["Alpha/"])
        XCTAssertEqual(PathInput.completions(for: "../Down", relativeTo: docs, home: root).map { $0.input }, ["../Downloads/"])
    }

    func testCompletionHiddenFoldersOnlyWhenAsked() {
        XCTAssertFalse(names(PathInput.completions(for: "~/Documents/", relativeTo: root, home: root)).contains(".hidden"), "隐藏文件夹默认不出现")
        XCTAssertTrue(names(PathInput.completions(for: "~/Documents/.h", relativeTo: root, home: root)).contains(".hidden"), "前缀写了点才出现")
        XCTAssertTrue(names(PathInput.completions(for: "~/Documents/", relativeTo: root, home: root, showHidden: true)).contains(".hidden"), "显示隐藏文件开着时出现")
    }

    func testCompletionBareTildeAndDots() {
        XCTAssertEqual(Set(names(PathInput.completions(for: "~", relativeTo: docs, home: root))),
                       ["Documents", "docs-archive", "Downloads", "项目 资料"], "只有 ~ 视为 ~/")
        XCTAssertEqual(PathInput.completions(for: "..", relativeTo: docs, home: root).first?.input.hasPrefix("../"), true)
        XCTAssertTrue(PathInput.completions(for: "", relativeTo: docs, home: root).isEmpty)
    }

    func testCompletionFollowsSymlinkedFolderAndIsSortedAndLimited() {
        XCTAssertTrue(names(PathInput.completions(for: "~/Documents/Link", relativeTo: root, home: root)).contains("LinkToDownloads"), "符号链接指向的文件夹算文件夹")
        let all = names(PathInput.completions(for: "~/Documents/", relativeTo: root, home: root, limit: 100))
        XCTAssertEqual(all, all.sorted { $0.localizedStandardCompare($1) == .orderedAscending })
        XCTAssertEqual(PathInput.completions(for: "~/Documents/", relativeTo: root, home: root, limit: 2).count, 2)
    }

    func testCompletionNonexistentParentIsEmpty() {
        XCTAssertTrue(PathInput.completions(for: "~/Nope/x", relativeTo: root, home: root).isEmpty)
    }

    // MARK: 输入框状态机

    func testEntryModelTabCompletesAndContinues() async {
        let m = PathEntryModel(text: "~/Documents/al", base: root, showHidden: false, home: root)
        m.textChanged(); await m.settle()
        XCTAssertEqual(m.candidates.count, 2)
        m.tabComplete()          // 没有高亮 → 取第一项
        XCTAssertTrue(m.text == "~/Documents/Alpha/" || m.text == "~/Documents/alpine/")
        await m.settle()
        XCTAssertTrue(m.candidates.isEmpty, "补全后的下一层没有以空前缀匹配的子文件夹")
    }

    func testEntryModelArrowsHighlightAndReturnGoesToHighlighted() async {
        let m = PathEntryModel(text: "~/Documents/", base: root, showHidden: false, home: root)
        m.textChanged(); await m.settle()
        XCTAssertNil(m.highlight)
        m.moveHighlight(1); XCTAssertEqual(m.highlight, 0)
        m.moveHighlight(1); XCTAssertEqual(m.highlight, 1)
        m.moveHighlight(-1); m.moveHighlight(-1); m.moveHighlight(-1)
        XCTAssertEqual(m.highlight, 0, "不循环，停在第一项")
        for _ in 0..<50 { m.moveHighlight(1) }
        XCTAssertEqual(m.highlight, m.candidates.count - 1)
        let target = m.candidates[m.highlight!].url
        XCTAssertEqual(m.commit(), .folder(target), "有高亮时 Return 前往高亮项，而不是输入框里的文字")
    }

    func testEntryModelUpFromNothingSelectsLast() async {
        let m = PathEntryModel(text: "~/Documents/", base: root, showHidden: false, home: root)
        m.textChanged(); await m.settle()
        m.moveHighlight(-1)
        XCTAssertEqual(m.highlight, m.candidates.count - 1)
    }

    func testEntryModelNotFoundKeepsEditingWithInlineError() async {
        let m = PathEntryModel(text: "~/Missing", base: root, showHidden: false, home: root)
        let r = m.commit()
        XCTAssertEqual(r, notFound(root.appendingPathComponent("Missing")))
        XCTAssertNotNil(m.error, "就地提示，不是关掉再在状态栏报错")
        m.text = "~/Documents"; m.textChanged(); await m.settle()
        XCTAssertNil(m.error, "输入一变错误就清掉")
        XCTAssertEqual(m.commit(), folder(docs))
    }

    func testEntryModelDropsStaleCompletionResults() async {
        let m = PathEntryModel(text: "~/Documents/al", base: root, showHidden: false, home: root)
        m.textChanged()                     // 第一轮还没落地，用户又敲了一个键
        m.text = "~/Documents/alp"; m.textChanged()
        await m.settle()
        XCTAssertEqual(Set(m.candidates.map { $0.name }), ["Alpha", "alpine"])
        m.text = "~/Documents/zzz"; m.textChanged(); await m.settle()
        XCTAssertTrue(m.candidates.isEmpty, "最后一次输入的结果为准")
    }

    func testEntryModelClickingACandidate() {
        let m = PathEntryModel(text: "x", base: root, showHidden: false, home: root)
        let c = PathCompletion(name: "Downloads", input: "~/Downloads/", url: root.appendingPathComponent("Downloads"))
        XCTAssertEqual(m.commit(choosing: c), .folder(c.url))
    }
}
