import XCTest
import UniformTypeIdentifiers
@testable import Guiwei
import FilewiseCore

// v0.7.4 F04：列目录改用预取键 + 扩展名描述缓存。新旧实现在同一棵临时目录树上必须逐项相同。
final class FileListerTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("FileListerTests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: 旧实现（v0.7.3 原样保留作对照）

    private static func legacyKindOf(_ url: URL, isDir: Bool) -> String {
        if isDir { return L("文件夹") }
        let ext = url.pathExtension
        if !ext.isEmpty, let ut = UTType(filenameExtension: ext), let d = ut.localizedDescription { return d }
        return ext.isEmpty ? L("文件") : ext.uppercased() + L(" 文件")
    }

    private static func legacyList(_ folder: URL, showHidden: Bool) -> [FileItem] {
        let fm = FileManager.default
        let basic: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .totalFileAllocatedSizeKey,
            .contentModificationDateKey, .creationDateKey, .isHiddenKey, .isAliasFileKey, .ubiquitousItemDownloadingStatusKey]
        let opts: FileManager.DirectoryEnumerationOptions = showHidden ? [] : [.skipsHiddenFiles]
        guard let urls = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: basic, options: opts) else { return [] }
        return urls.map { u in
            let v = try? u.resourceValues(forKeys: Set(basic))
            let isDir = v?.isDirectory ?? false
            let tags = (try? u.resourceValues(forKeys: [.tagNamesKey]))?.tagNames ?? []
            let logical = Int64(v?.fileSize ?? 0), alloc = Int64(v?.totalFileAllocatedSize ?? 0)
            let online = (v?.ubiquitousItemDownloadingStatus == .some(.notDownloaded)) || (!isDir && logical > 0 && alloc == 0)
            return FileItem(url: u, name: u.lastPathComponent, isDir: isDir,
                            size: logical > 0 ? logical : alloc,
                            modified: v?.contentModificationDate ?? Date.distantPast,
                            created: v?.creationDate ?? v?.contentModificationDate ?? Date.distantPast,
                            kind: legacyKindOf(u, isDir: isDir),
                            tags: tags,
                            isHidden: v?.isHidden ?? false,
                            isAlias: v?.isAliasFile ?? false,
                            isOnline: online)
        }
    }

    // MARK: 造数据

    /// 给文件写 Finder 标签（com.apple.metadata:_kMDItemUserTags，二进制 plist，元素形如「名字\n颜色号」）。
    private func setTags(_ tags: [String], on url: URL) throws {
        let data = try PropertyListSerialization.data(fromPropertyList: tags, format: .binary, options: 0)
        let rc = url.withUnsafeFileSystemRepresentation { p in
            data.withUnsafeBytes { setxattr(p, "com.apple.metadata:_kMDItemUserTags", $0.baseAddress, data.count, 0, 0) }
        }
        XCTAssertEqual(rc, 0, "写标签 xattr 失败 errno=\(errno)")
    }

    /// 造一棵覆盖各种形态的目录：普通文件（多扩展名、大小写扩展名、无扩展名、未知扩展名、空文件）、
    /// 子目录、隐藏文件、带标签文件、Finder 别名文件。
    @discardableResult
    private func buildTree(fileCount: Int) throws -> URL {
        let fm = FileManager.default
        let exts = ["pdf", "png", "jpg", "txt", "md", "docx", "xlsx", "zip", "dmg", "mp4", "json", "csv", "swift", "heic", "PDF", "JPG", "zzzxyz", ""]
        for i in 0..<fileCount {
            let ext = exts[i % exts.count]
            let name = "f\(i)" + (ext.isEmpty ? "" : "." + ext)
            let url = root.appendingPathComponent(name)
            try Data(repeating: 0x61, count: i % 17 == 0 ? 0 : (i % 5000) + 1).write(to: url)
            if i % 10 == 0 { try setTags(["Red\n6", "项目\n0"], on: url) }
            if i % 37 == 0 { try setTags(["Blue\n4"], on: url) }
        }
        for i in 0..<max(3, fileCount / 20) {
            let dir = root.appendingPathComponent("dir\(i)", isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("inner".utf8).write(to: dir.appendingPathComponent("inner.txt"))
        }
        for i in 0..<5 { try Data("h".utf8).write(to: root.appendingPathComponent(".hidden\(i)")) }
        // Finder 别名文件
        let target = root.appendingPathComponent("f1.png")
        let alias = root.appendingPathComponent("link-to-f1")
        let bookmark = try target.bookmarkData(options: .suitableForBookmarkFile)
        try URL.writeBookmarkData(bookmark, to: alias)
        return root
    }

    private func assertSame(_ lhs: [FileItem], _ rhs: [FileItem], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(lhs.count, rhs.count, "条目数不同", file: file, line: line)
        let byURL = Dictionary(uniqueKeysWithValues: rhs.map { ($0.url, $0) })
        XCTAssertEqual(byURL.count, rhs.count, "新实现里有重复 URL", file: file, line: line)
        for (index, a) in lhs.enumerated() {
            guard let b = byURL[a.url] else { XCTFail("新实现缺少 \(a.name)", file: file, line: line); continue }
            if rhs.indices.contains(index) { XCTAssertEqual(rhs[index].url, a.url, "第 \(index) 项顺序不同", file: file, line: line) }
            XCTAssertEqual(a.name, b.name, file: file, line: line)
            XCTAssertEqual(a.isDir, b.isDir, "\(a.name) isDir", file: file, line: line)
            XCTAssertEqual(a.size, b.size, "\(a.name) size", file: file, line: line)
            XCTAssertEqual(a.modified, b.modified, "\(a.name) modified", file: file, line: line)
            XCTAssertEqual(a.created, b.created, "\(a.name) created", file: file, line: line)
            XCTAssertEqual(a.kind, b.kind, "\(a.name) kind", file: file, line: line)
            XCTAssertEqual(a.tags, b.tags, "\(a.name) tags", file: file, line: line)
            XCTAssertEqual(a.isHidden, b.isHidden, "\(a.name) isHidden", file: file, line: line)
            XCTAssertEqual(a.isAlias, b.isAlias, "\(a.name) isAlias", file: file, line: line)
            XCTAssertEqual(a.isOnline, b.isOnline, "\(a.name) isOnline", file: file, line: line)
        }
    }

    // MARK: 逐项一致

    func testListMatchesLegacyWithoutHidden() throws {
        try buildTree(fileCount: 200)
        let old = Self.legacyList(root, showHidden: false)
        let new = FileLister.list(root, showHidden: false)
        XCTAssertFalse(new.contains { $0.isHidden }, "不显示隐藏文件时不该列出隐藏项")
        assertSame(old, new)
    }

    func testListMatchesLegacyWithHidden() throws {
        try buildTree(fileCount: 200)
        let old = Self.legacyList(root, showHidden: true)
        let new = FileLister.list(root, showHidden: true)
        XCTAssertTrue(new.contains { $0.isHidden }, "显示隐藏文件时应当列出 .hidden*")
        assertSame(old, new)
    }

    func testListCoversTagsDirsAliasAndKinds() throws {
        try buildTree(fileCount: 120)
        let items = FileLister.list(root, showHidden: false)
        XCTAssertTrue(items.contains { $0.tags == ["Red", "项目"] }, "带标签文件的标签名要原样读出（名字、不含颜色号）")
        XCTAssertTrue(items.contains { $0.isDir && $0.kind == L("文件夹") })
        XCTAssertTrue(items.contains { $0.isAlias }, "别名文件要标成 isAlias")
        XCTAssertTrue(items.contains { !$0.isDir && !$0.url.pathExtension.isEmpty && $0.kind == $0.url.pathExtension.uppercased() + L(" 文件") },
                      "未知扩展名要走「XXX 文件」兜底文案")
        XCTAssertTrue(items.contains { $0.url.lastPathComponent == "f17" && $0.kind == L("文件") }, "无扩展名走「文件」")
        XCTAssertTrue(items.allSatisfy { !$0.isOnline }, "本地临时文件不该被标成在线文件")
    }

    func testKindOfCacheMatchesFreshLookup() {
        for ext in ["pdf", "PDF", "Pdf", "png", "zzzxyz", "tar.gz", "docx"] {
            let url = URL(fileURLWithPath: "/tmp/a." + ext)
            // 连查两次：第一次填缓存、第二次走缓存，都要等于不带缓存的现查
            XCTAssertEqual(FileLister.kindOf(url, isDir: false), Self.legacyKindOf(url, isDir: false), ext)
            XCTAssertEqual(FileLister.kindOf(url, isDir: false), Self.legacyKindOf(url, isDir: false), ext)
        }
        XCTAssertEqual(FileLister.kindOf(URL(fileURLWithPath: "/tmp/x"), isDir: true), L("文件夹"))
        XCTAssertEqual(FileLister.kindOf(URL(fileURLWithPath: "/tmp/noext"), isDir: false), L("文件"))
    }

    func testListMissingFolderReturnsEmpty() {
        XCTAssertTrue(FileLister.list(root.appendingPathComponent("不存在的目录"), showHidden: false).isEmpty)
    }

    // MARK: 耗时对比（同批交替配对，只认相对差异；debug 构建，绝对值仅供参考）

    func testListTimingReport2000Files() throws {
        try buildTree(fileCount: 2000)
        func ms(_ body: () -> Void) -> Double {
            let t0 = DispatchTime.now().uptimeNanoseconds
            body()
            return Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
        }
        _ = FileLister.list(root, showHidden: false)   // 预热两边（页缓存 + UTType 系统缓存）
        _ = Self.legacyList(root, showHidden: false)
        var oldMs: [Double] = [], newMs: [Double] = []
        for round in 0..<7 {
            if round % 2 == 0 {
                oldMs.append(ms { _ = Self.legacyList(root, showHidden: false) })
                newMs.append(ms { _ = FileLister.list(root, showHidden: false) })
            } else {
                newMs.append(ms { _ = FileLister.list(root, showHidden: false) })
                oldMs.append(ms { _ = Self.legacyList(root, showHidden: false) })
            }
        }
        let om = oldMs.sorted()[oldMs.count / 2], nm = newMs.sorted()[newMs.count / 2]
        print(String(format: "[F04 perf] %d 项 · 旧 %.1f ms · 新 %.1f ms · 新/旧 = %.2f（7 轮交替配对中位数）",
                     FileLister.list(root, showHidden: false).count, om, nm, nm / om))
        XCTAssertLessThan(nm, om, "新实现不该比旧实现慢")
    }
}
