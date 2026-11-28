import XCTest
import AppKit
@testable import Guiwei
import FilewiseCore

// 2026-10-06 文件操作补全（G 线）：新建文件、制作替身 / 符号链接 / 显示原身、剪贴板内容变文件、
// 拷贝路径写法、标签变更可撤销、右键菜单里的新条目。全部在临时目录里做真实文件操作；
// 废纸篓全程用替身（移进临时目录里的 FakeTrash），FILEWISE_HOME 指向临时目录，遥测关掉。
@MainActor
final class FileCreationTests: XCTestCase {
    private var telemetryWasEnabled = true
    var home: URL!
    var dir: URL!
    var trashDir: URL!

    override func setUpWithError() throws {
        telemetryWasEnabled = Telemetry.isEnabled
        Telemetry.isEnabled = false
        home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("FileCreationTests-" + UUID().uuidString)
        dir = home.appendingPathComponent("work")
        trashDir = home.appendingPathComponent("FakeTrash")
        for d in [dir!, trashDir!] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        setenv("FILEWISE_HOME", home.appendingPathComponent("support").path, 1)
    }

    override func tearDownWithError() throws {
        // 可能有测试把目录改成了只读
        chmod(dir.path, 0o755)
        Telemetry.isEnabled = telemetryWasEnabled
        unsetenv("FILEWISE_HOME")
        try? FileManager.default.removeItem(at: home)
    }

    // MARK: 小工具

    @discardableResult
    private func write(_ name: String, _ text: String = "x", in folder: URL? = nil) throws -> URL {
        let url = (folder ?? dir).appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }

    private func names(_ folder: URL? = nil) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: (folder ?? dir).path)) ?? []).sorted()
    }

    private func fakeTrash() -> (URL) throws -> Void {
        let t = trashDir!
        return { url in
            try FileManager.default.moveItem(at: url, to: t.appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent))
        }
    }

    private func newBrowser() -> (BrowserState, PaneState) {
        let browser = BrowserState()
        let pane = PaneState(dir, owner: browser)
        browser.panes = [pane]
        pane.phase = .loaded
        return (browser, pane)
    }

    /// 等条件成立（任务在后台跑、完成回调回主线程）
    private func waitUntil(_ what: String, timeout: TimeInterval = 5, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { XCTFail("等待超时：\(what)"); return }
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
    }

    // MARK: 新建文件

    func testEveryNewFileKindWritesAValidFileWithItsExtension() throws {
        for kind in NewFileKind.allCases {
            let data = try kind.makeData()
            let url = try FileOps.createFile(in: dir, name: kind.defaultName, data: data)
            XCTAssertEqual(FileOps.fileSize(url), Int64(data.count), "\(kind) 写出的字节数 = 内容长度")
            switch kind {
            case .text: XCTAssertEqual(url.pathExtension, "txt"); XCTAssertEqual(data.count, 0)
            case .markdown: XCTAssertEqual(url.pathExtension, "md"); XCTAssertEqual(data.count, 0)
            case .blank: XCTAssertEqual(url.pathExtension, ""); XCTAssertEqual(data.count, 0)
            case .rtf:
                XCTAssertEqual(url.pathExtension, "rtf")
                XCTAssertTrue(String(decoding: data.prefix(5), as: UTF8.self).hasPrefix("{\\rtf"), "RTF 文件头")
                XCTAssertNotNil(try? NSAttributedString(data: data, options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil))
            case .word:
                XCTAssertEqual(url.pathExtension, "docx")
                XCTAssertEqual(Array(data.prefix(2)), [0x50, 0x4B], "docx 是 zip 包（PK 开头）")
                XCTAssertNotNil(try? NSAttributedString(data: data, options: [.documentType: NSAttributedString.DocumentType.officeOpenXML], documentAttributes: nil),
                                "写出来的 docx 能被文字处理框架读回")
            }
        }
        XCTAssertEqual(names().count, NewFileKind.allCases.count)
    }

    func testCreateFileNeverOverwritesAndNumbersCollisions() throws {
        let first = try write("未命名.txt", "别人先放在这里的内容")
        let a = try FileOps.createFile(in: dir, name: "未命名.txt", data: Data())
        let b = try FileOps.createFile(in: dir, name: "未命名.txt", data: Data())
        XCTAssertEqual([a, b].map(\.lastPathComponent), ["未命名 2.txt", "未命名 3.txt"])
        XCTAssertEqual(try String(contentsOf: first, encoding: .utf8), "别人先放在这里的内容", "已有的文件原样不动")
        // 有内容的路径（先写临时名再 RENAME_EXCL）同样不覆盖
        let docx = try NewFileKind.word.makeData()
        let c = try FileOps.createFile(in: dir, name: "未命名.txt", data: docx)
        XCTAssertEqual(c.lastPathComponent, "未命名 4.txt")
        XCTAssertFalse(names().contains { $0.hasPrefix(".fw-") }, "不留临时文件")
    }

    func testCreateFileFailureLeavesNoPartialFile() throws {
        chmod(dir.path, 0o555)   // 文件夹只读：建不了
        XCTAssertThrowsError(try FileOps.createFile(in: dir, name: "a.txt", data: Data()))
        XCTAssertThrowsError(try FileOps.createFile(in: dir, name: "a.docx", data: Data("x".utf8)))
        chmod(dir.path, 0o755)
        XCTAssertEqual(names(), [], "失败后什么都没留下，包括隐藏临时名")
    }

    func testUndoTrashesAFreshlyCreatedFileButNeverOneTheUserHasWrittenTo() throws {
        let url = try FileOps.createFile(in: dir, name: "新.txt", data: Data())
        func record(size: Int64?) -> UndoableRecord {
            var r = UndoableRecord(id: UUID().uuidString, name: "新建文件", kind: .create, pairs: [(from: url, to: url)], collabTxID: nil)
            r.identities = FileIdentity(of: url).map { [url.path: $0] } ?? [:]
            if let size { r.sizes = [url.path: size] }
            return r
        }
        // 没动过：撤销 = 进废纸篓
        var r = UndoJournal.performReverse(record(size: 0), trashAction: fakeTrash())
        XCTAssertEqual(r.done, 1); XCTAssertTrue(r.skippedPaths.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(names(trashDir).count, 1, "进了废纸篓，没有被删除")

        // 用户往里写了内容：不是这次操作的东西，不碰
        let url2 = try FileOps.createFile(in: dir, name: "新.txt", data: Data())
        try FileHandle(forWritingTo: url2).seekToEndAndWrite(Data("写了一篇长文".utf8))
        var rec2 = UndoableRecord(id: "2", name: "新建文件", kind: .create, pairs: [(from: url2, to: url2)], collabTxID: nil)
        rec2.sizes = [url2.path: 0]
        let full = UndoJournal.reverse(rec2, trashAction: fakeTrash())
        XCTAssertEqual(full.done, 0); XCTAssertEqual(full.skippedPaths, [url2.path])
        XCTAssertTrue(full.skipReasons.first?.contains(url2.lastPathComponent) ?? false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url2.path), "写过内容的文件原地不动")

        // 旧式记录（from = to、没有记大小）里的文件：保守起见不碰（旧版 from = to 只有新建文件夹）
        let url3 = try write("旧.txt")
        let rec3 = UndoableRecord(id: "3", name: "新建", kind: .create, pairs: [(from: url3, to: url3)], collabTxID: nil)
        r = UndoJournal.performReverse(rec3, trashAction: fakeTrash())
        XCTAssertEqual(r.done, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url3.path))
    }

    func testCreatedFileRecordSizeSurvivesTheJournal() async throws {
        let url = try FileOps.createFile(in: dir, name: "x.rtf", data: try NewFileKind.rtf.makeData())
        let size = FileOps.fileSize(url)!
        let journal = UndoJournal()
        let step = UndoStep(kind: .create, pairs: [UndoPair(from: url.path, to: url.path, size: size)])
        XCTAssertNotNil(journal.recordApplied(name: "新建文件", kind: .create, pairs: [(from: url, to: url)], steps: [step], collabTxID: nil))
        // 另一个实例（相当于重启后）从磁盘读
        let reread = try XCTUnwrap(UndoJournal().latestUndoable())
        XCTAssertEqual(reread.sizes[url.path], size)
        XCTAssertNotNil(reread.identities[url.path], "create 记录落盘时自动补身份")
        XCTAssertEqual(UndoJournal.performReverse(reread, trashAction: fakeTrash()).done, 1)
    }

    func testNewFileCommandCreatesSelectsEntersRenameAndIsUndoable() async throws {
        let realTrash = UndoJournal.shared.trashAction
        let fake = fakeTrash()
        UndoJournal.shared.trashAction = { try fake($0) }   // 撤销走替身，不碰真实废纸篓
        defer { UndoJournal.shared.trashAction = realTrash }
        let (browser, pane) = newBrowser()
        browser.newFile(.markdown)
        let expected = dir.appendingPathComponent(NewFileKind.markdown.defaultName)
        await waitUntil("新建文件完成") { FileManager.default.fileExists(atPath: expected.path) && browser.editingRename != nil }
        XCTAssertEqual(browser.editingRename?.selectionKey, expected.selectionKey, "建好即进入改名")
        XCTAssertTrue(pane.selection.map(\.selectionKey).contains(expected.selectionKey))
        XCTAssertTrue(browser.canUndo)
        XCTAssertEqual(UndoJournal.shared.latestUndoable()?.kind, .create)
        browser.performUndo()
        await waitUntil("撤销完成") { !FileManager.default.fileExists(atPath: expected.path) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: expected.path), "撤销后文件离开原位（进废纸篓）")
    }

    func testNewFileIsRefusedInsideTheTrash() async throws {
        let trash = home.appendingPathComponent(".Trash")
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        FileOps.extraTrashRoots = [trash]   // 替身废纸篓要登记才算（复审 G-10）
        defer { FileOps.extraTrashRoots = [] }
        let browser = BrowserState()
        let pane = PaneState(trash, owner: browser)
        browser.panes = [pane]; pane.phase = .loaded
        browser.newFile(.text)
        XCTAssertEqual(names(trash), [], "废纸篓里不新建文件")
        XCTAssertFalse(browser.status.isEmpty)
    }

    // MARK: 替身与符号链接

    func testAliasIsARealFinderAliasNextToTheOriginalAndNumbersCollisions() throws {
        let original = try write("报告.pdf", "pdf")
        let a1 = try FileOps.makeAlias(of: original)
        let a2 = try FileOps.makeAlias(of: original)
        XCTAssertEqual([a1, a2].map(\.lastPathComponent), ["报告.pdf 替身", "报告.pdf 替身 2"], "与访达一样把后缀接在完整文件名后面")
        XCTAssertEqual(a1.deletingLastPathComponent().selectionKey, dir.selectionKey, "放在原件旁边")
        XCTAssertEqual(try a1.resourceValues(forKeys: [.isAliasFileKey]).isAliasFile, true)
        let resolved = try URL(resolvingAliasFileAt: a1, options: [.withoutUI, .withoutMounting])
        XCTAssertEqual(resolved.resolvingSymlinksInPath().path, original.resolvingSymlinksInPath().path)
        XCTAssertEqual(FileOps.resolveOriginal(of: a2)?.resolvingSymlinksInPath().path, original.resolvingSymlinksInPath().path)
        XCTAssertFalse(names().contains { $0.hasPrefix(".fw-") })
        XCTAssertEqual(try String(contentsOf: original, encoding: .utf8), "pdf", "原件不动")
    }

    func testSymlinkPointsAtTheOriginalAndShowOriginalResolvesIt() throws {
        let original = try write("a.txt")
        let link = try FileOps.makeSymlink(to: original)
        XCTAssertEqual(link.lastPathComponent, "a.txt 符号链接")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), original.path)
        XCTAssertEqual(FileOps.resolveOriginal(of: link)?.path, original.path)
        let again = try FileOps.makeSymlink(to: original)
        XCTAssertEqual(again.lastPathComponent, "a.txt 符号链接 2")
        // 原身没了：显示原身给 nil（界面提示找不到），不是崩溃或指向别处
        try FileManager.default.removeItem(at: original)
        XCTAssertNil(FileOps.resolveOriginal(of: link))
        XCTAssertNil(FileOps.resolveOriginal(of: dir), "不是替身也不是链接")
    }

    func testRelativeSymlinkResolvesAgainstItsOwnFolder() throws {
        let sub = dir.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let target = try write("t.txt")
        let link = sub.appendingPathComponent("rel")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "../t.txt")
        XCTAssertEqual(FileOps.resolveOriginal(of: link)?.path, target.path)
    }

    func testMakeLinkFailsHonestlyWhenTheOriginalIsGone() throws {
        let gone = dir.appendingPathComponent("不存在.txt")
        XCTAssertThrowsError(try FileOps.makeAlias(of: gone))
        XCTAssertThrowsError(try FileOps.makeSymlink(to: gone))
        XCTAssertEqual(names(), [])
    }

    func testMakeLinksCommandIsOneUndoableStepAndUndoOnlyTouchesTheLinks() async throws {
        let (browser, pane) = newBrowser()
        let a = try write("a.txt"), b = try write("b.txt")
        browser.makeAliases([a, b])
        await waitUntil("两个替身都建好") { self.names().filter { $0.hasSuffix("替身") }.count == 2 }
        await waitUntil("撤销记录落盘") { browser.canUndo }
        _ = pane
        let rec = try XCTUnwrap(UndoJournal.shared.latestUndoable())
        XCTAssertEqual(rec.kind, .create)
        XCTAssertEqual(rec.pairs.count, 2)
        let r = UndoJournal.performReverse(rec, trashAction: fakeTrash())
        XCTAssertEqual(r.done, 2)
        XCTAssertEqual(names(), ["a.txt", "b.txt"], "撤销只把替身送进废纸篓，原件不动")
    }

    func testUndoSkipsALinkThatWasReplacedBySomethingElse() throws {
        let original = try write("a.txt")
        let link = try FileOps.makeSymlink(to: original)
        var rec = UndoableRecord(id: "l", name: "创建符号链接", kind: .create, pairs: [(from: original, to: link)], collabTxID: nil)
        rec.identities = FileIdentity(of: link).map { [link.path: $0] } ?? [:]
        try FileManager.default.removeItem(at: link)
        try Data("别的东西".utf8).write(to: link)   // 同一路径换成了别的文件
        let r = UndoJournal.performReverse(rec, trashAction: fakeTrash())
        XCTAssertEqual(r.done, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: link.path), "不是我们建的那个，不碰")
    }

    // MARK: 粘贴剪贴板内容为文件

    private func privatePasteboard() -> NSPasteboard {
        let pb = NSPasteboard(name: NSPasteboard.Name("fyi.filewise.test." + UUID().uuidString))
        pb.clearContents()
        return pb
    }

    private func pngData(width: Int = 4, height: Int = 4) -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        return rep.representation(using: .png, properties: [:])!
    }

    private func fixedDate() -> Date {
        Calendar.current.date(from: DateComponents(year: 2026, month: 10, day: 6, hour: 23, minute: 50, second: 12))!
    }

    func testClipboardImageBecomesPngAndTextBecomesTxtWithDatedNames() {
        let pbImage = privatePasteboard()
        pbImage.setData(pngData(), forType: .png)
        guard case .image(let png)? = ClipboardFile.read(from: pbImage) else { return XCTFail("应识别为图片") }
        XCTAssertEqual(Array(png.prefix(4)), [0x89, 0x50, 0x4E, 0x47], "PNG 文件头")
        XCTAssertEqual(ClipboardFile.read(from: pbImage)?.fileName(at: fixedDate()), L("粘贴的图片 %@", "2026-10-06 23.50.12") + ".png")

        let pbText = privatePasteboard()
        pbText.setString("一段文字", forType: .string)
        let text = ClipboardFile.read(from: pbText)
        XCTAssertEqual(text?.data, Data("一段文字".utf8))
        XCTAssertEqual(text?.fileName(at: fixedDate()), L("粘贴的文本 %@", "2026-10-06 23.50.12") + ".txt")
    }

    func testClipboardTiffIsConvertedToPngAndImageWinsOverText() {
        let tiff = NSBitmapImageRep(data: pngData())!.tiffRepresentation!
        let pb = privatePasteboard()
        pb.setData(tiff, forType: .tiff)
        pb.setString("表格里的文字", forType: .string)
        guard case .image(let png)? = ClipboardFile.read(from: pb) else { return XCTFail("图片和文本都有时按图片处理") }
        XCTAssertEqual(Array(png.prefix(4)), [0x89, 0x50, 0x4E, 0x47], "TIFF 转成 PNG 再存")
    }

    func testClipboardWithNothingUsableIsRecognizedAsSuch() {
        let empty = privatePasteboard()
        XCTAssertNil(ClipboardFile.read(from: empty))
        XCTAssertFalse(ClipboardFile.canRead(from: empty))
        let blankText = privatePasteboard()
        blankText.setString("", forType: .string)
        XCTAssertNil(ClipboardFile.read(from: blankText), "空字符串不生成文件")
        let img = privatePasteboard(); img.setData(pngData(), forType: .png)
        XCTAssertTrue(ClipboardFile.canRead(from: img))
        let txt = privatePasteboard(); txt.setString("a", forType: .string)
        XCTAssertTrue(ClipboardFile.canRead(from: txt))
    }

    func testPasteClipboardCommandWritesFileSelectsItAndIsUndoable() async throws {
        let (browser, pane) = newBrowser()
        let pb = privatePasteboard()
        pb.setString("你好，剪贴板", forType: .string)
        XCTAssertTrue(browser.pasteClipboardAsFile(pasteboard: pb, now: fixedDate()))
        let name = ClipboardFile.text("").fileName(at: fixedDate())
        let url = dir.appendingPathComponent(name)
        await waitUntil("文件写出") { FileManager.default.fileExists(atPath: url.path) && browser.canUndo }
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "你好，剪贴板")
        XCTAssertTrue(pane.selection.map(\.selectionKey).contains(url.selectionKey))
        // 同一秒再粘一次：不覆盖，顺延编号
        XCTAssertTrue(browser.pasteClipboardAsFile(pasteboard: pb, now: fixedDate()))
        await waitUntil("第二个文件") { self.names().count == 2 }
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "你好，剪贴板")
        // 撤销：最近一次粘贴的文件进废纸篓（没改过）
        let rec = try XCTUnwrap(UndoJournal.shared.latestUndoable())
        XCTAssertEqual(UndoJournal.performReverse(rec, trashAction: fakeTrash()).done, 1)
        XCTAssertEqual(names().count, 1)
    }

    func testPasteClipboardCommandDoesNothingWhenThereIsNothingToPaste() {
        let (browser, _) = newBrowser()
        XCTAssertFalse(browser.pasteClipboardAsFile(pasteboard: privatePasteboard()))
        XCTAssertEqual(names(), [])
    }

    // MARK: 拷贝路径

    func testCopyPathStylesRenderOnePerLine() {
        let home = "/Users/alice"
        let urls = [URL(fileURLWithPath: "/Users/alice/Documents/a b.txt"), URL(fileURLWithPath: "/Volumes/U/x.txt"), URL(fileURLWithPath: "/Users/alice")]
        XCTAssertEqual(PathCopyStyle.full.render(urls, home: home), "/Users/alice/Documents/a b.txt\n/Volumes/U/x.txt\n/Users/alice")
        XCTAssertEqual(PathCopyStyle.tilde.render(urls, home: home), "~/Documents/a b.txt\n/Volumes/U/x.txt\n~")
        XCTAssertEqual(PathCopyStyle.name.render(urls, home: home), "a b.txt\nx.txt\nalice")
        XCTAssertEqual(PathCopyStyle.quoted.render([urls[0]], home: home), "\"/Users/alice/Documents/a b.txt\"")
        XCTAssertEqual(PathCopyStyle.tilde.render([URL(fileURLWithPath: "/Users/alicex/a")], home: home), "/Users/alicex/a", "前缀相同但不是主目录")
    }

    func testQuotedPathEscapesWhatTheShellStillInterpretsInsideDoubleQuotes() {
        let u = URL(fileURLWithPath: "/tmp/he said \"hi\" $HOME `x` back\\slash")
        XCTAssertEqual(PathCopyStyle.quoted.render([u]), "\"/tmp/he said \\\"hi\\\" \\$HOME \\`x\\` back\\\\slash\"")
    }

    func testCopyPathCommandPutsTheChosenStyleOnThePasteboardInListOrder() async throws {
        let (browser, pane) = newBrowser()
        let a = try write("a.txt"), b = try write("b.txt")
        pane.items = [a, b].map { FileItem(url: $0, name: $0.lastPathComponent, isDir: false, size: 1, modified: Date(), created: Date()) }
        pane.selection = [b, a]
        let pb = privatePasteboard()   // 不碰真实剪贴板
        browser.copyPath(style: .name, pasteboard: pb)
        XCTAssertEqual(pb.string(forType: .string), "a.txt\nb.txt", "按列表顺序，不是 Set 的随机顺序")
        browser.copyPath(pasteboard: pb)
        XCTAssertEqual(pb.string(forType: .string), "\(a.path)\n\(b.path)")
    }

    // MARK: 标签变更可撤销

    private func setTags(_ url: URL, _ tags: [String]) throws { try FileOps.setTagNames(url, tags) }

    func testToggleTagIsUndoableAndUndoOnlyReversesThisChange() async throws {
        let (browser, pane) = newBrowser()
        let f = try write("a.txt")
        pane.items = [FileItem(url: f, name: "a.txt", isDir: false, size: 1, modified: Date(), created: Date())]
        browser.toggleTag("Red", on: [f])
        await waitUntil("标签写上") { FileOps.tagNames(of: f) == ["Red"] && browser.canUndo }
        let rec = try XCTUnwrap(UndoJournal.shared.latestUndoable())
        XCTAssertEqual(rec.kind, .tags)
        XCTAssertEqual(rec.tagChanges[f.path], TagChange(before: [], after: ["Red"]))

        // 期间别处又给它加了蓝标签：撤销只去掉这次加的红，蓝保留（不是整组覆盖回空）
        try setTags(f, ["Red", "Blue"])
        let r = UndoJournal.performReverse(rec, trashAction: fakeTrash())
        XCTAssertEqual(r.done, 1)
        XCTAssertEqual(FileOps.tagNames(of: f), ["Blue"])
    }

    func testUndoRestoresATagTheToggleRemoved() async throws {
        let (browser, pane) = newBrowser()
        let f = try write("a.txt")
        try setTags(f, ["Red", "Green"])
        pane.items = [FileItem(url: f, name: "a.txt", isDir: false, size: 1, modified: Date(), created: Date(), tags: ["Red", "Green"])]
        browser.toggleTag("Red", on: [f])   // 有 → 去掉
        await waitUntil("标签去掉") { FileOps.tagNames(of: f) == ["Green"] && browser.canUndo }
        let rec = try XCTUnwrap(UndoJournal.shared.latestUndoable())
        XCTAssertEqual(UndoJournal.performReverse(rec, trashAction: fakeTrash()).done, 1)
        XCTAssertEqual(Set(FileOps.tagNames(of: f)), ["Red", "Green"])
    }

    func testToggleTagOnSeveralFilesIsOneRecordAndSurvivesTheJournal() async throws {
        let (browser, pane) = newBrowser()
        let a = try write("a.txt"), b = try write("b.txt")
        try setTags(b, ["Red"])
        pane.items = [a, b].map { FileItem(url: $0, name: $0.lastPathComponent, isDir: false, size: 1, modified: Date(), created: Date()) }
        browser.toggleTag("Red", on: [a, b])   // a 加上、b 去掉
        await waitUntil("两项都改完") { FileOps.tagNames(of: a) == ["Red"] && FileOps.tagNames(of: b).isEmpty && browser.canUndo }
        let rec = try XCTUnwrap(UndoJournal().latestUndoable(), "另一个实例从磁盘读")
        XCTAssertEqual(rec.pairs.count, 2)
        XCTAssertEqual(rec.tagChanges.count, 2)
        XCTAssertEqual(UndoJournal.performReverse(rec, trashAction: fakeTrash()).done, 2)
        XCTAssertTrue(FileOps.tagNames(of: a).isEmpty)
        XCTAssertEqual(FileOps.tagNames(of: b), ["Red"])
    }

    func testTagUndoSkipsAFileThatIsGone() throws {
        let f = dir.appendingPathComponent("没了.txt")
        var rec = UndoableRecord(id: "t", name: "设置标签", kind: .tags, pairs: [(from: f, to: f)], collabTxID: nil)
        rec.tagChanges = [f.path: TagChange(before: [], after: ["Red"])]
        let r = UndoJournal.performReverse(rec, trashAction: fakeTrash())
        XCTAssertEqual(r.done, 0); XCTAssertEqual(r.skippedPaths, [f.path])
    }

    func testCancelledTagUndoKeepsTheRemainingStepsUndoable() throws {
        let a = try write("a.txt"), b = try write("b.txt")
        try setTags(a, ["Red"]); try setTags(b, ["Red"])
        var rec = UndoableRecord(id: "t", name: "设置标签", kind: .tags, pairs: [(from: a, to: a), (from: b, to: b)], collabTxID: nil,
                                 steps: [(kind: .tags, pairs: [(from: a, to: a), (from: b, to: b)])])
        rec.tagChanges = [a.path: TagChange(before: [], after: ["Red"]), b.path: TagChange(before: [], after: ["Red"])]
        let control = FileTaskControl()
        control.onItemFinished = { n in if n == 1 { control.cancel() } }
        let r = UndoJournal.reverse(rec, trashAction: fakeTrash(), control: control)
        XCTAssertTrue(r.cancelled)
        XCTAssertEqual(r.done, 1)
        // 没来得及撤的步骤带着标签信息续成新记录，下次还能撤
        let rest = try XCTUnwrap(FileOps.undoPayload(r.notAttempted, preferred: .tags))
        XCTAssertEqual(rest.kind, .tags)
        let pair = try XCTUnwrap(rest.steps?.first?.pairs.first)
        XCTAssertEqual(pair.tagsBefore, [])
        XCTAssertEqual(pair.tagsAfter, ["Red"])
    }

    func testLegacyJournalLinesWithoutTheNewFieldsStillDecode() throws {
        let line = #"{"v":3,"id":"x","event":"applied","name":"拷贝","kind":"copy","pairs":[{"from":"/a","to":"/b"}],"ts":"2026-10-05T10:00:00Z","steps":[{"kind":"copy","pairs":[{"from":"/a","to":"/b","identity":{"dev":1,"ino":2}}]}]}"#
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        let e = try dec.decode(UndoJournalEntry.self, from: Data(line.utf8))
        XCTAssertNil(e.steps?.first?.pairs.first?.size)
        XCTAssertNil(e.steps?.first?.pairs.first?.tagsBefore)
        XCTAssertEqual(e.steps?.first?.pairs.first?.identity, FileIdentity.testValue(dev: 1, ino: 2))
    }

    // MARK: 右键菜单里的新条目

    private func item(_ name: String, link: Bool = false, in folder: URL? = nil) -> FileItem {
        FileItem(url: (folder ?? dir).appendingPathComponent(name), name: name, isDir: false, size: 1,
                 modified: Date(), created: Date(), isAlias: link)
    }

    func testMenuHasLinkEntriesAndNewFileSubmenuInTheRightPlaces() {
        let normal = FileMenuModel.entries(for: [item("a.txt")])
        XCTAssertTrue(normal.contains(.action(.makeAlias)))
        XCTAssertTrue(normal.contains(.action(.makeSymlink)))
        XCTAssertFalse(normal.contains(.action(.revealOriginal)), "普通文件没有「显示原身」")
        XCTAssertFalse(normal.contains(.action(.putBack)), "不在废纸篓里没有「放回原处」")
        XCTAssertTrue(FileMenuModel.entries(for: [item("a 替身", link: true)]).contains(.action(.revealOriginal)))
        XCTAssertFalse(FileMenuModel.entries(for: [item("a", link: true), item("b", link: true)]).contains(.action(.revealOriginal)), "多选不显示")
        XCTAssertTrue(FileMenuModel.blankEntries().contains(.action(.newFile)))
        XCTAssertTrue(FileMenuModel.entries(for: [item("a.txt")]).contains(.action(.copyPath)), "拷贝路径仍在菜单里（渲染成子菜单）")
    }

    func testMenuInTheTrashOffersPutBackFirstAndNoLinkEntries() {
        let trash = home.appendingPathComponent(".Trash")
        FileOps.extraTrashRoots = [trash]   // 替身废纸篓要登记才算（复审 G-10）
        defer { FileOps.extraTrashRoots = [] }
        let inTrash = FileMenuModel.entries(for: [item("a.txt", in: trash)])
        XCTAssertEqual(inTrash.first, .action(.putBack))
        XCTAssertFalse(inTrash.contains(.action(.makeAlias)), "在废纸篓里建替身没有意义")
        // 一半在废纸篓一半不在（搜索结果之类）：不当作废纸篓
        XCTAssertFalse(FileMenuModel.entries(for: [item("a.txt", in: trash), item("b.txt")]).contains(.action(.putBack)))
    }

    func testEveryNewMenuActionHasATitle() {
        for a in [FileMenuAction.newFile, .makeAlias, .makeSymlink, .revealOriginal, .putBack] {
            XCTAssertFalse(FileMenuModel.title(a).isEmpty)
        }
    }
}

private extension FileHandle {
    func seekToEndAndWrite(_ data: Data) throws {
        defer { try? close() }
        try seekToEnd()
        try write(contentsOf: data)
    }
}

extension FileIdentity {
    /// 测试用：直接构造一个身份（真实代码只从 lstat 取）
    static func testValue(dev: Int32, ino: UInt64) -> FileIdentity {
        let json = #"{"dev":\#(dev),"ino":\#(ino)}"#
        return try! JSONDecoder().decode(FileIdentity.self, from: Data(json.utf8))
    }
}
