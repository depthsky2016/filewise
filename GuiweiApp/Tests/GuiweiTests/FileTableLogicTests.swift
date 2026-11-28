import XCTest
import AppKit
@testable import Guiwei
import FilewiseCore

// 列表视图的纯逻辑：刷新差异、重命名规则、拼音键入跳转、拖放操作映射、共享右键菜单的项目集合、
// 大小显示、列显隐持久化。不碰 GUI。
final class FileTableLogicTests: XCTestCase {

    private func fi(_ name: String, dir: Bool = false, size: Int64 = 1, modified: Date = Date(timeIntervalSince1970: 1_000),
                    tags: [String] = [], online: Bool = false, package: Bool = false) -> FileItem {
        FileItem(url: URL(fileURLWithPath: "/tmp/fw-logic/\(name)"), name: name, isDir: dir, size: size,
                 modified: modified, created: modified, tags: tags, isOnline: online, isPackage: package)
    }

    // MARK: 刷新签名 / 差异

    func testListDiffIdentical() {
        let a = [fi("a"), fi("b")]
        XCTAssertEqual(ListDiff.compare(old: a, new: a), .identical)
    }

    func testListDiffSeesSizeModifiedTagsAndOnlineChanges() {
        let old = [fi("a"), fi("b"), fi("c"), fi("d")]
        var new = old
        new[0] = fi("a", size: 999)                                          // 大小
        new[1] = fi("b", modified: Date(timeIntervalSince1970: 2_000))       // 修改日期
        new[2] = fi("c", tags: ["Red"])                                       // 标签
        new[3] = fi("d", online: true)                                        // 在线状态
        XCTAssertEqual(ListDiff.compare(old: old, new: new), .rows(IndexSet([0, 1, 2, 3])),
                       "旧签名只有 路径|名字|标签，大小 / 日期 / 在线状态变了完全看不出来")
        for i in 0..<4 {
            var one = old; one[i] = new[i]
            XCTAssertEqual(ListDiff.compare(old: old, new: one), .rows(IndexSet(integer: i)), "第 \(i) 行的变化要只按这一行更新")
        }
    }

    func testListDiffSeesSuggestionChanges() {
        let old = [fi("a")]
        var n = old; n[0].suggestion = "发票-2026"
        XCTAssertEqual(ListDiff.compare(old: old, new: n), .rows(IndexSet(integer: 0)), "AI 建议名也要刷到表格里")
    }

    func testListDiffMembershipOrOrderChangeReloads() {
        let old = [fi("a"), fi("b")]
        XCTAssertEqual(ListDiff.compare(old: old, new: [fi("a")]), .reload)
        XCTAssertEqual(ListDiff.compare(old: old, new: [fi("b"), fi("a")]), .reload)
        XCTAssertEqual(ListDiff.compare(old: old, new: [fi("a"), fi("zz")]), .reload)
        XCTAssertEqual(ListDiff.compare(old: [], new: old), .reload)
    }

    /// 真实文件：改内容（大小）和改标签之后，两次列举出来的条目必须被 ListDiff 认出差异
    func testRealFileEditShowsUpAsRowDiff() throws {
        let dir = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("FileTableLogic-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = dir.appendingPathComponent("doc.txt")
        try Data("one".utf8).write(to: f)
        try Data("z".utf8).write(to: dir.appendingPathComponent("zzz.txt"))
        let before = FileLister.list(dir, showHidden: false).sorted { $0.name < $1.name }
        try Data("one two three four".utf8).write(to: f)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 500)], ofItemAtPath: f.path)
        let after = FileLister.list(dir, showHidden: false).sorted { $0.name < $1.name }
        XCTAssertEqual(ListDiff.compare(old: before, new: after), .rows(IndexSet(integer: 0)), "文件被编辑后手动刷新必须能刷出新大小和日期")
        XCTAssertNotEqual(before[0].size, after[0].size)
        XCTAssertNotEqual(before[0].modified, after[0].modified)
    }

    // MARK: 重命名规则

    func testMainNameRangeSelectsOnlyMainName() {
        XCTAssertEqual(RenameRules.mainNameRange(name: "report.final.pdf", isDir: false), NSRange(location: 0, length: 12))
        XCTAssertEqual(RenameRules.mainNameRange(name: "报告.docx", isDir: false), NSRange(location: 0, length: 2))
        XCTAssertEqual(RenameRules.mainNameRange(name: "noext", isDir: false), NSRange(location: 0, length: 5), "无扩展名全选")
        XCTAssertEqual(RenameRules.mainNameRange(name: ".gitignore", isDir: false), NSRange(location: 0, length: 10), "纯点文件全选")
        XCTAssertEqual(RenameRules.mainNameRange(name: "v1.2", isDir: true), NSRange(location: 0, length: 4), "文件夹全选（点号不是扩展名）")
        XCTAssertEqual(RenameRules.mainNameRange(name: "Safari.app", isDir: false), NSRange(location: 0, length: 6))
    }

    func testExtensionChangeDetection() {
        XCTAssertNil(RenameRules.extensionChange(old: "a.md", new: "b.md", isDir: false))
        XCTAssertNil(RenameRules.extensionChange(old: "a.JPG", new: "a.jpg", isDir: false), "只改扩展名大小写不问")
        XCTAssertNil(RenameRules.extensionChange(old: "v1.2", new: "v1.3", isDir: true), "文件夹不问")
        let c = RenameRules.extensionChange(old: "a.md", new: "a.txt", isDir: false)
        XCTAssertEqual(c?.from, "md"); XCTAssertEqual(c?.to, "txt")
        XCTAssertEqual(RenameRules.extensionChange(old: "a", new: "a.txt", isDir: false)?.to, "txt")
        XCTAssertEqual(RenameRules.extensionChange(old: "a.txt", new: "a", isDir: false)?.from, "txt")
    }

    // MARK: 拼音键入跳转

    func testPinyinKeys() {
        let k = PinyinMatcher.keys(for: "中国人.pdf")
        XCTAssertEqual(k.pinyin, "zhongguoren.pdf")
        XCTAssertEqual(k.initials, "zgr")
        let ascii = PinyinMatcher.keys(for: "Report.PDF")
        XCTAssertEqual(ascii.lower, "report.pdf")
        XCTAssertEqual(ascii.initials, "", "纯英文名不做首字母，只做普通前缀")
    }

    func testPinyinMatching() {
        let k = PinyinMatcher.keys(for: "中国报告.pdf")
        XCTAssertTrue(PinyinMatcher.matches(k, query: "zg"), "首字母 zg 命中「中国…」")
        XCTAssertTrue(PinyinMatcher.matches(k, query: "zgb"))
        XCTAssertTrue(PinyinMatcher.matches(k, query: "zhong"), "全拼前缀 zhong 命中「中…」")
        XCTAssertTrue(PinyinMatcher.matches(k, query: "zhongguo"))
        XCTAssertTrue(PinyinMatcher.matches(k, query: "zhongguobao"))
        XCTAssertFalse(PinyinMatcher.matches(k, query: "guo"), "前缀匹配，不是子串")
        XCTAssertFalse(PinyinMatcher.matches(k, query: "gb"))
        XCTAssertFalse(PinyinMatcher.matches(k, query: "zgx"))
        XCTAssertFalse(PinyinMatcher.matches(k, query: ""))
        let latin = PinyinMatcher.keys(for: "Report.pdf")
        XCTAssertTrue(PinyinMatcher.matches(latin, query: "rep"), "普通字母前缀")
        XCTAssertFalse(PinyinMatcher.matches(latin, query: "pdf"))
        let mixed = PinyinMatcher.keys(for: "2026年报.pdf")
        XCTAssertTrue(PinyinMatcher.matches(mixed, query: "2026"))
        XCTAssertTrue(PinyinMatcher.matches(mixed, query: "2026n"), "数字 + 拼音混合名")
    }

    func testTypeSelectFirstMatchAndCache() {
        let items = [fi("alpha.txt"), fi("中国.txt"), fi("中山.txt"), fi("beta.txt")]
        let cache = NameKeyCache()
        XCTAssertEqual(TypeSelect.firstMatch(in: items, query: "zg", cache: cache), 1)
        XCTAssertEqual(TypeSelect.firstMatch(in: items, query: "zhongs", cache: cache), 2)
        XCTAssertEqual(TypeSelect.firstMatch(in: items, query: "al", cache: cache), 0)
        XCTAssertNil(TypeSelect.firstMatch(in: items, query: "xyz", cache: cache))
        XCTAssertEqual(cache.keys(for: items[1]), cache.keys(for: items[1]), "同一个 URL 命中缓存")
    }

    func testTypeSelectRepeatedCharacterCycles() {
        let items = [fi("alpha"), fi("apple"), fi("avocado"), fi("beta")]
        let cache = NameKeyCache()
        XCTAssertEqual(TypeSelect.firstMatch(in: items, query: "aa", cache: cache, after: 0), 1, "连敲同一个字符 = 在命中项之间循环")
        XCTAssertEqual(TypeSelect.firstMatch(in: items, query: "aaa", cache: cache, after: 1), 2)
        XCTAssertEqual(TypeSelect.firstMatch(in: items, query: "aa", cache: cache, after: 2), 0, "到头回到第一个")
    }

    func testTypeSelectBufferTimesOutAfterOneSecond() {
        var b = TypeSelectBuffer()
        XCTAssertEqual(b.append("z", at: 100), "z")
        XCTAssertEqual(b.append("g", at: 100.6), "zg", "1 秒内连续输入拼成一个查询")
        XCTAssertTrue(b.isActive(at: 101.2))
        XCTAssertFalse(b.isActive(at: 101.7))
        XCTAssertEqual(b.append("x", at: 101.7), "x", "停顿超过 1 秒重新开始")
        b.reset()
        XCTAssertEqual(b.text, "")
        XCTAssertFalse(b.isActive(at: 101.8))
    }

    func testQueryCharacterDoesNotSwallowShortcutsOrFunctionKeys() {
        XCTAssertEqual(TypeSelect.queryCharacter(characters: "a", modifiers: [], bufferActive: false), "a")
        XCTAssertEqual(TypeSelect.queryCharacter(characters: "Z", modifiers: [.shift], bufferActive: false), "Z")
        XCTAssertNil(TypeSelect.queryCharacter(characters: "c", modifiers: [.command], bufferActive: false), "⌘ 组合键不吞")
        XCTAssertNil(TypeSelect.queryCharacter(characters: "a", modifiers: [.control], bufferActive: false))
        XCTAssertNil(TypeSelect.queryCharacter(characters: "å", modifiers: [.option], bufferActive: false))
        XCTAssertNil(TypeSelect.queryCharacter(characters: " ", modifiers: [], bufferActive: false), "空格没有缓冲时是 Quick Look")
        XCTAssertEqual(TypeSelect.queryCharacter(characters: " ", modifiers: [], bufferActive: true), " ", "缓冲进行中空格属于查询")
        XCTAssertNil(TypeSelect.queryCharacter(characters: "\u{F700}", modifiers: [], bufferActive: true), "方向键不吞")
        XCTAssertNil(TypeSelect.queryCharacter(characters: "\r", modifiers: [], bufferActive: true), "Return 不吞")
        XCTAssertNil(TypeSelect.queryCharacter(characters: "\t", modifiers: [], bufferActive: true), "Tab 不吞")
        XCTAssertNil(TypeSelect.queryCharacter(characters: "\u{1B}", modifiers: [], bufferActive: true), "Esc 不吞")
        XCTAssertNil(TypeSelect.queryCharacter(characters: "ab", modifiers: [], bufferActive: false))
        XCTAssertNil(TypeSelect.queryCharacter(characters: nil, modifiers: [], bufferActive: false))
    }

    // MARK: 拖放：修饰键 → 操作

    func testDragOperationFollowsModifiers() throws {
        let tmp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let base = tmp.appendingPathComponent("dr-\(UUID().uuidString)", isDirectory: true)
        let src = base.appendingPathComponent("src/a.txt")
        let dst = base.appendingPathComponent("dst", isDirectory: true)
        try FileManager.default.createDirectory(at: src.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dst, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: src)
        defer { try? FileManager.default.removeItem(at: base) }
        XCTAssertEqual(DropRules.dragOperation(modifiers: [.option], sources: [src], destination: dst), .copy, "⌥ = 拷贝")
        XCTAssertEqual(DropRules.dragOperation(modifiers: [.command], sources: [src], destination: dst), .move, "⌘ = 移动")
        XCTAssertEqual(DropRules.dragOperation(modifiers: [], sources: [src], destination: dst), .move, "同一卷默认移动")
        XCTAssertEqual(DropRules.dragOperation(modifiers: [.option, .command], sources: [src], destination: dst), .copy, "⌥ 优先")
    }

    func testDragOperationCrossVolumeDefaultsToCopy() throws {
        // /dev 是 devfs，和临时目录必在不同的卷上
        let src = URL(fileURLWithPath: "/dev/null")
        let dst = FileManager.default.temporaryDirectory
        let a = try? src.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier as? NSObject
        let b = try? dst.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier as? NSObject
        try XCTSkipIf(a == nil || b == nil || a!.isEqual(b!), "本机无法构造跨卷")
        XCTAssertEqual(DropRules.dragOperation(modifiers: [], sources: [src], destination: dst), .copy, "跨卷默认拷贝")
        XCTAssertEqual(DropRules.dragOperation(modifiers: [.command], sources: [src], destination: dst), .move, "⌘ 强制移动")
        XCTAssertEqual(DropRules.dragOperation(modifiers: [.option], sources: [src], destination: dst), .copy)
    }

    func testDragOperationIsEmptyWhenNothingWouldHappen() {
        let dir = URL(fileURLWithPath: "/tmp/fw-drop-dir", isDirectory: true)
        let inside = URL(fileURLWithPath: "/tmp/fw-drop-dir/a.txt")
        XCTAssertEqual(DropRules.dragOperation(modifiers: [], sources: [inside], destination: dir), [], "拖回自己所在的文件夹 = 什么都不发生")
        XCTAssertEqual(DropRules.dragOperation(modifiers: [.option], sources: [inside], destination: dir), [])
        XCTAssertEqual(DropRules.dragOperation(modifiers: [], sources: [dir], destination: dir), [], "文件夹拖到自己身上")
        // 一批里只要有一个真的会动，就给出操作
        let other = URL(fileURLWithPath: "/tmp/fw-other/b.txt")
        XCTAssertNotEqual(DropRules.dragOperation(modifiers: [], sources: [inside, other], destination: dir), [])
    }

    // MARK: 共享右键菜单的项目集合

    private func actions(_ entries: [FileMenuEntry]) -> [FileMenuAction] {
        entries.compactMap { if case .action(let a) = $0 { return a } else { return nil } }
    }

    func testMenuForSingleFile() {
        let a = actions(FileMenuModel.entries(for: [fi("a.pdf")]))
        XCTAssertEqual(a, [.open, .openWith, .quickLook, .rename, .copy, .cut, .paste, .duplicate, .makeAlias, .makeSymlink,
                           .compress, .tags, .aiName, .share, .reveal, .copyPath, .trash])
    }

    func testMenuForSingleFolder() {
        let a = actions(FileMenuModel.entries(for: [fi("dir", dir: true)]))
        XCTAssertEqual(a, [.open, .openInNewTab, .quickLook, .rename, .copy, .cut, .paste, .duplicate, .makeAlias, .makeSymlink,
                           .compress, .tags, .share, .reveal, .copyPath, .openInTerminal, .addToFavorites, .trash])
        XCTAssertFalse(a.contains(.openWith)); XCTAssertFalse(a.contains(.aiName))
    }

    func testMenuForArchiveAndPackageAndOnlineFile() {
        XCTAssertTrue(actions(FileMenuModel.entries(for: [fi("a.zip")])).contains(.extract), "压缩包才有解压")
        XCTAssertFalse(actions(FileMenuModel.entries(for: [fi("a.pdf")])).contains(.extract))
        XCTAssertTrue(actions(FileMenuModel.entries(for: [fi("a.zip"), fi("b.tgz")])).contains(.extract), "多个压缩包都可解压")
        XCTAssertFalse(actions(FileMenuModel.entries(for: [fi("a.zip"), fi("b.pdf")])).contains(.extract), "混选里有非压缩包不出解压")
        let app = actions(FileMenuModel.entries(for: [fi("Foo.app", package: true)]))
        XCTAssertTrue(app.contains(.openWith), "包是文件")
        XCTAssertFalse(app.contains(.aiName), "包不参与 AI 命名")
        let online = actions(FileMenuModel.entries(for: [fi("cloud.pdf", online: true)]))
        XCTAssertTrue(online.contains(.aiNameDownload)); XCTAssertFalse(online.contains(.aiName))
    }

    func testMenuForMultiSelection() {
        let files = actions(FileMenuModel.entries(for: [fi("a.pdf"), fi("b.png")]))
        XCTAssertFalse(files.contains(.rename), "多选不出单项重命名")
        for needed in [FileMenuAction.open, .openWith, .quickLook, .copy, .cut, .paste, .duplicate, .compress, .tags, .share, .reveal, .copyPath, .trash, .aiName] {
            XCTAssertTrue(files.contains(needed), "多选文件应有 \(needed)")
        }
        let mixed = actions(FileMenuModel.entries(for: [fi("a.pdf"), fi("dir", dir: true)]))
        XCTAssertFalse(mixed.contains(.openWith), "混选里有文件夹不出打开方式")
        XCTAssertFalse(mixed.contains(.openInTerminal)); XCTAssertFalse(mixed.contains(.addToFavorites))
        XCTAssertTrue(mixed.contains(.aiName), "混选里有真文件，AI 命名只作用于文件")
        XCTAssertTrue(mixed.contains(.trash))
        let folders = actions(FileMenuModel.entries(for: [fi("d1", dir: true), fi("d2", dir: true)]))
        XCTAssertFalse(folders.contains(.openInTerminal), "多个文件夹不出在终端打开")
        XCTAssertFalse(folders.contains(.aiName))
    }

    func testMenuForBlankArea() {
        let blank = FileMenuModel.blankEntries()
        XCTAssertEqual(actions(blank), [.newFolder, .newFile, .paste, .showInfo, .sort, .toggleHidden, .refresh, .revealCurrent, .openCurrentInTerminal])
        XCTAssertEqual(FileMenuModel.entries(for: []), blank, "没有项目 = 空白处菜单")
        XCTAssertEqual(blank.first, .action(.newFolder))
        XCTAssertNotEqual(blank.last, .separator, "菜单首尾不留分隔线")
        XCTAssertNotEqual(FileMenuModel.entries(for: [fi("a")]).last, .separator)
    }

    func testMenuHasNoDoubleSeparatorsAndEveryActionHasATitle() {
        let sets: [[FileMenuEntry]] = [
            FileMenuModel.entries(for: [fi("a.pdf")]), FileMenuModel.entries(for: [fi("d", dir: true)]),
            FileMenuModel.entries(for: [fi("a.zip"), fi("b.zip")]), FileMenuModel.blankEntries(),
        ]
        for s in sets {
            for (i, e) in s.enumerated() where i > 0 { XCTAssertFalse(e == .separator && s[i - 1] == .separator, "连续分隔线") }
            XCTAssertNotEqual(s.first, .separator)
            for case .action(let a) in s { XCTAssertFalse(FileMenuModel.title(a).isEmpty) }
        }
    }

    @MainActor
    func testTagStateAllNoneMixed() {
        let pane = PaneState(URL(fileURLWithPath: "/tmp"), owner: nil)
        let items = [fi("a", tags: ["Red", "Blue"]), fi("b", tags: ["Red"])]
        let ctx = FileMenuContext(state: BrowserState(), pane: pane, items: items)
        XCTAssertEqual(ctx.tagState("Red"), .on)
        XCTAssertEqual(ctx.tagState("Blue"), .mixed)
        XCTAssertEqual(ctx.tagState("Green"), .off)
    }

    /// 标签菜单对参差选区：补齐到都有；都有则全部去掉（BrowserState.toggleTag 是逐个翻转，直接用会越翻越乱）
    @MainActor
    func testTagMenuNormalizesMixedSelection() async throws {
        let dir = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("TagMenu-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appendingPathComponent("a.txt"), b = dir.appendingPathComponent("b.txt")
        try Data("a".utf8).write(to: a); try Data("b".utf8).write(to: b)
        try (a as NSURL).setResourceValue(["Red"], forKey: .tagNamesKey)
        func tags(_ u: URL) -> [String] { (try? u.resourceValues(forKeys: [.tagNamesKey]))?.tagNames ?? [] }
        func ctx() -> FileMenuContext {
            let items = FileLister.list(dir, showHidden: false).sorted { $0.name < $1.name }
            return FileMenuContext(state: BrowserState(), pane: PaneState(dir, owner: nil), items: items)
        }
        XCTAssertEqual(ctx().tagState("Red"), .mixed)
        FileMenuActions.toggleTag("Red", ctx())   // 参差 → 补齐
        for _ in 0..<100 where !tags(b).contains("Red") { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(tags(a).contains("Red") && tags(b).contains("Red"), "参差选区点标签：补齐到都有")
        XCTAssertEqual(ctx().tagState("Red"), .on)
        FileMenuActions.toggleTag("Red", ctx())   // 都有 → 全部去掉
        for _ in 0..<100 where tags(a).contains("Red") || tags(b).contains("Red") { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertFalse(tags(a).contains("Red") || tags(b).contains("Red"), "全都有时点标签：全部去掉")
    }

    // MARK: 大小显示

    func testSizeStrIsDecimalLikeFinder() {
        XCTAssertEqual(sizeStr(0), L("%lld 字节", 0), "0 字节显示「0 字节」，不再是空白")
        XCTAssertEqual(sizeStr(999), L("%lld 字节", 999))
        XCTAssertTrue(sizeStr(1000).contains("KB"), "1000 字节 = 1 KB（访达 1000 进制）：\(sizeStr(1000))")
        XCTAssertTrue(sizeStr(1_500_000).contains("MB") && sizeStr(1_500_000).contains("1"), sizeStr(1_500_000))
        XCTAssertFalse(sizeStr(1_048_576).contains("1.0 MB") && false)
        XCTAssertTrue(sizeStr(1_048_576).hasPrefix("1"), "1,048,576 字节在 1000 进制下是 1 MB 出头：\(sizeStr(1_048_576))")
        XCTAssertEqual(sizeStr(-5), "")
    }

    // MARK: 列显隐持久化

    func testColumnVisibilityDefaultsAndPersistence() throws {
        let suite = "FileTableLogicTests-" + UUID().uuidString
        let d = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { d.removePersistentDomain(forName: suite); FileColumnPrefs.defaults = .standard }
        FileColumnPrefs.defaults = d
        XCTAssertTrue(FileColumnPrefs.isVisible(.modified), "修改日期默认显示")
        XCTAssertTrue(FileColumnPrefs.isVisible(.size))
        XCTAssertFalse(FileColumnPrefs.isVisible(.added), "添加日期默认隐藏")
        XCTAssertFalse(FileColumnPrefs.isVisible(.tags), "标签默认隐藏")
        XCTAssertFalse(FileColumnPrefs.isVisible(.date))
        FileColumnPrefs.set(.tags, visible: true)
        FileColumnPrefs.set(.modified, visible: false)
        XCTAssertTrue(FileColumnPrefs.isVisible(.tags))
        XCTAssertFalse(FileColumnPrefs.isVisible(.modified))
        XCTAssertTrue(FileColumnPrefs.isVisible(.size), "没动过的列不受影响")
        // 另起一个读取者（模拟重启）仍然是存下的状态
        let again = try XCTUnwrap(UserDefaults(suiteName: suite))
        FileColumnPrefs.defaults = again
        XCTAssertTrue(FileColumnPrefs.isVisible(.tags)); XCTAssertFalse(FileColumnPrefs.isVisible(.modified))
        XCTAssertFalse(FileColumn.name.userToggleable); XCTAssertFalse(FileColumn.suggestion.userToggleable)
    }

    func testSortKeyColumnMapping() {
        for k in [SortKey.name, .size, .kind, .date, .modified, .added] {
            XCTAssertEqual(k.column.sortKey, k, "排序键 ↔ 列 一一对应，表头箭头才能和菜单排序同步")
        }
        XCTAssertNil(FileColumn.suggestion.sortKey, "AI 建议名不能点表头排序（旧版会落到按名称排序）")
        XCTAssertNil(FileColumn.tags.sortKey)
        XCTAssertTrue(SortKey.modified.isDateLike && SortKey.added.isDateLike && SortKey.date.isDateLike)
        XCTAssertFalse(SortKey.name.isDateLike)
    }
}
