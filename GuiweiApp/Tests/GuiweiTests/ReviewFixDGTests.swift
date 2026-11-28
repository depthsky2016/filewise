import XCTest
import AppKit
@testable import Guiwei
import FilewiseCore

// 2026-10-06 第二批复审 3（D 标签页 / G 操作补全）的修复回归。前五条由复审探针（Review3ProbeTests）改写而来：
// 探针断言的是「问题还在」，这里断言的是正确行为——修复前红、修复后绿。
// 全部在临时目录里做真实文件操作；废纸篓一律用替身（临时目录里的 FakeTrash / 登记过的 .Trash），
// FILEWISE_HOME 指向临时目录，遥测关掉，「使用习惯」放在临时 UserDefaults suite 里。
@MainActor
final class ReviewFixDGTests: XCTestCase {
    private var telemetryWasEnabled = true
    private var leftoverTrashWas: FileOps.TrashAction = FileOps.systemTrash
    private var habitsWas: UserDefaults = .standard
    private var suite = ""
    private var home: URL!
    private var work: URL!
    private var trashDir: URL!
    private var browsers: [BrowserState] = []

    override func setUp() async throws {
        telemetryWasEnabled = Telemetry.isEnabled
        Telemetry.isEnabled = false
        home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("ReviewFixDG-" + UUID().uuidString)
        work = home.appendingPathComponent("work")
        trashDir = home.appendingPathComponent("FakeTrash")
        for d in ["a", "b", "c"] { try FileManager.default.createDirectory(at: work.appendingPathComponent(d), withIntermediateDirectories: true) }
        try FileManager.default.createDirectory(at: trashDir, withIntermediateDirectories: true)
        setenv("FILEWISE_HOME", home.appendingPathComponent("support").path, 1)
        leftoverTrashWas = FilePromiseIntake.leftoverTrash
        FilePromiseIntake.leftoverTrash = fakeTrash()
        habitsWas = Habits.defaults
        suite = "ReviewFixDG-" + UUID().uuidString
        Habits.defaults = UserDefaults(suiteName: suite)!
    }

    override func tearDown() async throws {
        for b in browsers { for t in b.allTabs { t.shutDown() } }
        browsers = []
        FilePromiseIntake.leftoverTrash = leftoverTrashWas
        FileOps.extraTrashRoots = []
        Habits.defaults.removePersistentDomain(forName: suite)
        Habits.defaults = habitsWas
        Telemetry.isEnabled = telemetryWasEnabled
        unsetenv("FILEWISE_HOME")
        try? FileManager.default.removeItem(at: home)
    }

    // MARK: 小工具

    private func waitUntil(_ what: String, timeout: TimeInterval = 8, _ cond: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !cond() {
            if Date() > deadline { XCTFail("等待超时：\(what)"); return }
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
    }

    /// 废纸篓替身：移进 FakeTrash，返回新位置
    private func fakeTrash() -> FileOps.TrashAction {
        let t = trashDir!
        return { url in
            let out = t.appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: out)
            return out
        }
    }
    private func fakeTrashVoid() -> (URL) throws -> Void { let f = fakeTrash(); return { _ = try f($0) } }

    private func names(_ folder: URL) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }
    private func read(_ url: URL) -> String? { (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) } }

    @discardableResult
    private func write(_ name: String, _ text: String = "x", in folder: URL? = nil) throws -> URL {
        let url = (folder ?? work).appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return url
    }

    private func newBrowser(_ folder: URL? = nil) -> (BrowserState, PaneState) {
        let browser = BrowserState()
        let pane = PaneState(folder ?? work, owner: browser)
        browser.panes = [pane]
        pane.phase = .loaded
        browsers.append(browser)
        return (browser, pane)
    }

    /// 承诺来源替身：在后台队列上「现写」文件再回调（与 FilePromiseTests.FakeSource 同形）
    final class FakeSource: PromisedFileSource {
        let files: [(String, String)]
        init(_ files: [(String, String)]) { self.files = files }
        var promisedCount: Int { files.count }
        func receive(into destination: URL, on queue: OperationQueue, each: @escaping (URL?, Error?) -> Void) {
            for (name, text) in files {
                queue.addOperation {
                    let url = destination.appendingPathComponent(name)
                    try? Data(text.utf8).write(to: url)
                    each(url, nil)
                }
            }
        }
    }

    private static var packageRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    // MARK: D-1 ⌘W 只收起当前窗格；换布局收掉的标签 ⇧⌘T 找得回来

    /// 探针 P1 改写：双栏，右栏 3 个标签，焦点在只有 1 个标签的左栏按 ⌘W
    func testCmdWInSingleTabPaneClosesOnlyThatPaneAndKeepsTheOtherPanesTabs() throws {
        let (browser, left) = newBrowser()
        left.go(work, record: false)
        browser.setLayout(.dual)
        browser.setActivePane(1)
        let r1 = browser.slots[1].tab
        let r2 = browser.newTab(work.appendingPathComponent("a"), in: 1)
        let r3 = browser.newTab(work.appendingPathComponent("b"), in: 1)
        XCTAssertEqual(browser.slots[1].tabs.count, 3)
        browser.setActivePane(0)

        XCTAssertTrue(browser.closeActiveTabOrPane(), "⌘W")
        XCTAssertEqual(browser.slots.count, 1)
        XCTAssertEqual(browser.layout, .single)
        XCTAssertEqual(browser.slots[0].tabs.map(\.id), [r1.id, r2.id, r3.id], "右栏的 3 个标签原样留着")
        XCTAssertFalse(r1.isShutDown || r2.isShutDown || r3.isShutDown, "留下的标签照常工作")
        XCTAssertTrue(left.isShutDown, "收起的是按 ⌘W 的那一栏")
        XCTAssertEqual(browser.closedTabs.count, 1, "收起的那一栏的标签进了「最近关闭」")
        XCTAssertTrue(browser.canReopenTab)
        browser.reopenClosedTab()
        XCTAssertEqual(browser.slots[0].tabs.count, 4, "⇧⌘T 找回来了")
        XCTAssertTrue(browser.slots[0].tabs.contains { $0.current.selectionKey == self.work.selectionKey && $0 !== r1 })
    }

    func testCmdWInQuadLayoutClosesOneCellAndKeepsTheOtherThree() throws {
        let (browser, _) = newBrowser()
        browser.setLayout(.quad)
        let others = [0, 1, 3].map { browser.slots[$0].tab }
        browser.setActivePane(2)
        XCTAssertTrue(browser.closeActiveTabOrPane())
        XCTAssertEqual(browser.layout, .triPin, "四宫格收起一格 = 品字")
        XCTAssertEqual(browser.slots.map(\.tab.id), others.map(\.id), "其余三格原样、顺序不变")
        XCTAssertEqual(browser.activeIndex, 2, "激活的换成右边的邻居")
        XCTAssertEqual(browser.closedTabs.count, 1)
    }

    /// ⌃⌘1 / 顶栏布局选择器：收掉的窗格里每个标签都进「最近关闭」，一次收掉的超过 10 个也不裁
    func testShrinkingTheLayoutSendsEveryDroppedTabToRecentlyClosed() throws {
        let (browser, left) = newBrowser()
        browser.setLayout(.dual)
        for _ in 0..<11 { _ = browser.newTab(work.appendingPathComponent("c"), in: 1, activate: false) }
        let right = browser.slots[1].tabs
        XCTAssertEqual(right.count, 12)
        browser.setActivePane(0)
        browser.setLayout(.single)
        XCTAssertEqual(browser.slots.map(\.tab.id), [left.id])
        XCTAssertTrue(right.allSatisfy(\.isShutDown))
        XCTAssertEqual(browser.closedTabs.count, 12, "一次收掉的 12 个全都找得回来")
        for _ in 0..<12 { browser.reopenClosedTab() }
        XCTAssertEqual(browser.slots[0].tabs.count, 13)
        XCTAssertFalse(browser.canReopenTab)
    }

    // MARK: D-2 换激活窗格不翻整个窗口的视图

    /// 探针 P4 改写：左栏 a 记「图标」、右栏 b 记「列表」，用 Tab / 侧键 / 轻扫（setActivePane）换到右栏
    func testSwitchingTheActivePaneDoesNotFlipTheWindowViewMode() throws {
        let browser = BrowserState(); browsers.append(browser)
        let p0 = PaneState(work.appendingPathComponent("a"), owner: browser)
        let p1 = PaneState(work.appendingPathComponent("b"), owner: browser)
        browser.panes = [p0, p1]; browser.layout = .dual
        Store.shared.setViewMode(p0.current, ViewMode.icon.rawValue)
        Store.shared.setViewMode(p1.current, ViewMode.list.rawValue)
        browser.viewMode = .icon
        browser.setActivePane(1)
        XCTAssertEqual(browser.viewMode, .icon, "换激活窗格不翻视图（与点表格激活一致），左栏不会跟着变")
        browser.setActivePane(0)
        XCTAssertEqual(browser.viewMode, .icon)
        // 在激活窗格里换文件夹照常套用记忆
        p0.navigate(to: work.appendingPathComponent("b"))
        XCTAssertEqual(browser.viewMode, .list, "进 b：列表视图")
    }

    // MARK: D-3 关掉后台标签，⇧⌘T 恢复滚动位置

    func testClosingABackgroundTabKeepsItsScrollPositionForReopen() throws {
        let (browser, _) = newBrowser()
        let bg = browser.newTab(work.appendingPathComponent("a"), activate: false)
        let anchor = ScrollAnchor(url: work.appendingPathComponent("a/x.txt"), delta: 7)
        bg.scrollRestore = PendingScrollRestore(folderKey: bg.current.selectionKey, anchor: anchor)   // 切走时挂好的恢复请求
        XCTAssertNil(bg.captureScrollAnchor(), "后台标签没有表格")
        browser.closeTab(at: 1, in: 0)
        XCTAssertEqual(browser.closedTabs.last?.scroll, anchor)
        browser.reopenClosedTab()
        XCTAssertEqual(browser.activePane.scrollRestore?.anchor, anchor, "重开后由新表格兑现")
    }

    // MARK: D-5 / D-6

    func testAutomaticWindowTabbingIsTurnedOffBeforeWindowsExist() {
        let was = NSWindow.allowsAutomaticWindowTabbing
        defer { NSWindow.allowsAutomaticWindowTabbing = was }
        NSWindow.allowsAutomaticWindowTabbing = true
        AppDelegate().applicationWillFinishLaunching(Notification(name: NSApplication.willFinishLaunchingNotification))
        XCTAssertFalse(NSWindow.allowsAutomaticWindowTabbing)
    }

    /// 代码里每个 UTType(exportedAs:) 都要在 build.sh 写出的 Info.plist 里声明（否则系统不认这个私有拖拽类型）
    func testEveryExportedDragTypeIsDeclaredInInfoPlist() throws {
        let root = Self.packageRoot
        let script = try String(contentsOf: root.deletingLastPathComponent().appendingPathComponent("build.sh"), encoding: .utf8)
        let sources = root.appendingPathComponent("Sources/Guiwei")
        let re = try NSRegularExpression(pattern: #"UTType\(exportedAs:\s*"([^"]+)""#)
        var found: [String] = []
        for name in try FileManager.default.contentsOfDirectory(atPath: sources.path) where name.hasSuffix(".swift") {
            let text = try String(contentsOf: sources.appendingPathComponent(name), encoding: .utf8)
            for m in re.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                found.append(String(text[Range(m.range(at: 1), in: text)!]))
            }
        }
        XCTAssertTrue(found.contains("fyi.filewise.pane-tab"))
        for id in found { XCTAssertTrue(script.contains("<string>\(id)</string>"), "build.sh 的 UTExportedTypeDeclarations 缺 \(id)") }
    }

    // MARK: G-1 / G-5 承诺收尾只碰暂存目录里的项，没落地的进废纸篓

    /// 探针 P2 改写：对方报回 <暂存>/../用户的文件.txt
    func testPromiseIntakeNeverTouchesAReportedURLOutsideStaging() async throws {
        let user = try write("用户的文件.txt", "重要内容")
        let (browser, _) = newBrowser()
        let staging = FileOps.tempURL(in: work, "promise")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        let reported = staging.appendingPathComponent("../用户的文件.txt")
        browser.placeReceived(.complete, urls: [reported], errors: [], staging: staging, into: work)
        await waitUntil("收尾结束（暂存目录被 rmdir）") { !FileManager.default.fileExists(atPath: staging.path) }
        await waitUntil("失败汇总") { browser.taskReport != nil }
        XCTAssertEqual(read(user), "重要内容", "用户文件原样还在")
        XCTAssertEqual(names(trashDir), [], "也没有被送进废纸篓")
        XCTAssertEqual(browser.taskReport?.failures.count, 1, "越界的地址如实报成失败")
    }

    /// 探针 P2b 改写 + G-5
    func testCleanUpOnlyTrashesItemsInsideStagingAndNeverDeletes() throws {
        let staging = work.appendingPathComponent(".fw-promise-x")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let outside = try write("不在暂存区.txt")
        let skipped = try write("截图.png", "唯一的一份", in: staging)
        let left = FilePromiseIntake.cleanUp(staging: staging, staged: [outside, skipped], failed: [], trash: fakeTrash())
        XCTAssertEqual(left.map(\.selectionKey), [outside.selectionKey], "越界的报回来，不碰")
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: skipped.path))
        XCTAssertEqual(names(trashDir).count, 1, "没落地的暂存副本进了废纸篓，不是直接删掉")
        XCTAssertEqual(read(trashDir.appendingPathComponent(names(trashDir)[0])), "唯一的一份")
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path), "空了的暂存目录删掉")
    }

    func testIsInsideStagingRejectsDotDotAndSymlinkEscapes() throws {
        let staging = work.appendingPathComponent(".fw-promise-y")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let elsewhere = work.appendingPathComponent("a")
        try FileManager.default.createSymbolicLink(at: staging.appendingPathComponent("link"), withDestinationURL: elsewhere)
        XCTAssertTrue(FilePromiseIntake.isInsideStaging(staging.appendingPathComponent("照片.jpg"), staging))
        XCTAssertFalse(FilePromiseIntake.isInsideStaging(staging.appendingPathComponent("../x.txt"), staging))
        XCTAssertFalse(FilePromiseIntake.isInsideStaging(staging.appendingPathComponent("link/x.txt"), staging), "经由链接指到别处")
        XCTAssertFalse(FilePromiseIntake.isInsideStaging(staging.appendingPathComponent("sub/x.txt"), staging), "只认直接一项")
        XCTAssertFalse(FilePromiseIntake.isInsideStaging(staging, staging))
        XCTAssertFalse(FilePromiseIntake.isInsideStaging(work.appendingPathComponent("x.txt"), staging))
        // /private/var 与 /var 是同一个位置
        let alt = URL(fileURLWithPath: staging.path.hasPrefix("/private/") ? String(staging.path.dropFirst("/private".count)) : "/private" + staging.path)
        XCTAssertTrue(FilePromiseIntake.isInsideStaging(alt.appendingPathComponent("照片.jpg"), staging))
    }

    func testCollectorRecordsAURLOutsideStagingAsAFailure() {
        let staging = work.appendingPathComponent(".fw-promise-z")
        let c = PromiseCollector(expected: 2, staging: staging)
        c.got(staging.appendingPathComponent("好的.jpg"), nil)
        c.got(staging.appendingPathComponent("../坏的.jpg"), nil)
        let snap = c.snapshot()
        XCTAssertEqual(snap.urls.map(\.lastPathComponent), ["好的.jpg"])
        XCTAssertEqual(snap.errors.count, 1)
        XCTAssertEqual(c.finishedCount, 2, "越界的也算对方回过话了，不会一直等")
    }

    // MARK: G-2 承诺优先、绝不移动来源——所有落点共用一个入口

    /// 照片 / 邮件同时放了承诺和指向自己库里原件的文件地址：走承诺（拷贝语义），⌘ 也一样，原件原地不动
    func testDropWithPromisesAndFileURLsTakesThePromiseAndNeverMovesTheSource() async throws {
        let original = try write("IMG_0001.jpg", "原件", in: work.appendingPathComponent("库"))
        let dest = work.appendingPathComponent("b")
        let (browser, _) = newBrowser()
        for (i, op) in [TransferOp.auto, .move].enumerated() {
            let name = "导出-\(i).jpg"
            browser.acceptDrop(into: dest, urls: [original], promises: [FakeSource([(name, "对方现写的")])], operation: op)
            await waitUntil("承诺落地（\(op)）") { FileManager.default.fileExists(atPath: dest.appendingPathComponent(name).path) }
            XCTAssertEqual(read(dest.appendingPathComponent(name)), "对方现写的", "落地的是对方现写的新文件")
            XCTAssertEqual(read(original), "原件", "来源原地不动（\(op)）")
        }
        await waitUntil("暂存目录收尾") { !self.names(dest).contains { $0.hasPrefix(".fw-") } }
        XCTAssertEqual(names(dest), ["导出-0.jpg", "导出-1.jpg"], "没有按文件地址把原件拿过来")
    }

    /// 真实的拖拽剪贴板形状：同时带承诺与文件地址时，承诺读得出来（入口据此走承诺），文件地址也读得出来（SwiftUI 落点拿到的就是它）
    func testPasteboardCarryingBothAPromiseAndAFileURLIsSeenAsAPromise() throws {
        final class Delegate: NSObject, NSFilePromiseProviderDelegate {
            func filePromiseProvider(_ p: NSFilePromiseProvider, fileNameForType fileType: String) -> String { "IMG_0001.jpg" }
            func filePromiseProvider(_ p: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void) { completionHandler(nil) }
        }
        let original = try write("IMG_0001.jpg", "原件")
        let delegate = Delegate()
        let provider = NSFilePromiseProvider(fileType: "public.jpeg", delegate: delegate)
        let pb = NSPasteboard(name: NSPasteboard.Name("fyi.filewise.test." + UUID().uuidString))
        defer { pb.releaseGlobally() }
        pb.clearContents()
        XCTAssertTrue(pb.writeObjects([provider, original as NSURL]))
        XCTAssertTrue(FilePromiseIntake.hasPromises(pb))
        XCTAssertFalse(FilePromiseIntake.receivers(from: pb).isEmpty, "入口读得到承诺 → 走承诺")
        let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        XCTAssertEqual(urls?.map(\.selectionKey), [original.selectionKey], "同一份剪贴板上文件地址也在")
        // 只有文件地址的普通拖拽：没有承诺
        let plain = NSPasteboard(name: NSPasteboard.Name("fyi.filewise.test." + UUID().uuidString))
        defer { plain.releaseGlobally() }
        plain.clearContents(); plain.writeObjects([original as NSURL])
        XCTAssertFalse(FilePromiseIntake.hasPromises(plain))
    }

    /// 列表、图标视图、标签栏、侧栏、面包屑、空文件夹……任何落点都不许绕过 acceptDrop 直接调 dropInto / receivePromises
    func testEveryDropSiteGoesThroughTheCommonEntry() throws {
        let sources = Self.packageRoot.appendingPathComponent("Sources/Guiwei")
        for name in try FileManager.default.contentsOfDirectory(atPath: sources.path) where name.hasSuffix(".swift") {
            let code = try String(contentsOf: sources.appendingPathComponent(name), encoding: .utf8)
                .components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
            let drops = code.components(separatedBy: "dropInto(").count - 1
            let promises = code.components(separatedBy: "receivePromises(").count - 1
            switch name {
            case "FileViews.swift":
                XCTAssertEqual(drops, 2, "定义 + acceptDrop 里的一处")
                XCTAssertEqual(promises, 1, "只有 acceptDrop 调")
            case "FileCommands.swift":
                XCTAssertEqual(drops, 0); XCTAssertEqual(promises, 1, "定义")
            default:
                XCTAssertEqual(drops, 0, "\(name) 直接调了 dropInto，应改走 acceptDrop")
                XCTAssertEqual(promises, 0, "\(name) 直接调了 receivePromises，应改走 acceptDrop")
            }
        }
    }

    /// 只带文件地址、来源在另一个 App 的库（包）里：不按修饰键一律拷贝，「总是移动」也不例外；⌘ 照旧移动
    func testSourceInsideAnotherAppsLibraryIsCopiedNotMoved() async throws {
        let lib = work.appendingPathComponent("测试图库.photoslibrary")
        let original = try write("IMG_0002.jpg", "原件", in: lib.appendingPathComponent("originals/0"))
        try XCTSkipUnless(FileOps.isPackage(lib), "本机没有登记 .photoslibrary 包类型")
        let dest = work.appendingPathComponent("b")
        XCTAssertEqual(TransferOp.auto.resolved(source: original, destination: dest), .copy)
        XCTAssertEqual(DropRules.dragOperation(modifiers: [], sources: [original], destination: dest), .copy, "光标同样显示拷贝")
        Habits.defaults.set(Habits.DropDefault.move.rawValue, forKey: Habits.Key.dropDefault)
        XCTAssertEqual(TransferOp.auto.resolved(source: original, destination: dest), .copy, "「总是移动」也不移动库里的原件")
        XCTAssertEqual(TransferOp.move.resolved(source: original, destination: dest), .move, "⌘ 是用户明说要移动")
        XCTAssertEqual(TransferOp.auto.resolved(source: original, destination: lib.appendingPathComponent("originals")), .move,
                       "在同一个包里面整理照常移动")
        let (browser, _) = newBrowser()
        browser.acceptDrop(into: dest, urls: [original], promises: [], operation: .auto)
        await waitUntil("拷贝落地") { FileManager.default.fileExists(atPath: dest.appendingPathComponent("IMG_0002.jpg").path) }
        XCTAssertEqual(read(original), "原件", "库里的原件还在")
    }

    func testLibraryRuleCoversHomeLibraryButNotCloudDrives() {
        let h = home.appendingPathComponent("fakehome").path
        func p(_ s: String) -> URL { URL(fileURLWithPath: h + "/" + s) }
        XCTAssertTrue(TransferOp.isInAnotherAppsLibrary(p("Library/Mail/V10/x.emlx"), destination: p("Desktop"), home: h))
        XCTAssertTrue(TransferOp.isInAnotherAppsLibrary(p("Library/Containers/com.x/Data/a.txt"), destination: p("Desktop"), home: h))
        XCTAssertFalse(TransferOp.isInAnotherAppsLibrary(p("Library/Mobile Documents/com~apple~CloudDocs/a.txt"), destination: p("Desktop"), home: h), "iCloud 云盘照常")
        XCTAssertFalse(TransferOp.isInAnotherAppsLibrary(p("Library/CloudStorage/Dropbox/a.txt"), destination: p("Desktop"), home: h))
        XCTAssertFalse(TransferOp.isInAnotherAppsLibrary(p("Library/Mail/x"), destination: p("Library/Other"), home: h), "在 Library 里面整理照常")
        XCTAssertFalse(TransferOp.isInAnotherAppsLibrary(p("Desktop/a.txt"), destination: p("Documents"), home: h))
    }

    // MARK: G-3 新建 / 粘贴为文件的撤销核对修改时间

    /// 探针 P3 改写：原地改写同长度内容（同 inode、同字节数），撤销不能把改过的文件送进废纸篓
    func testCreateUndoSkipsASameSizeInPlaceEdit() throws {
        let url = try FileOps.createFile(in: work, name: "粘贴的文本.txt", data: Data("hello".utf8))
        let id = try XCTUnwrap(FileIdentity(of: url))
        let mtime = try XCTUnwrap(FileOps.modificationNanos(url))
        Thread.sleep(forTimeInterval: 0.02)
        let h = try FileHandle(forWritingTo: url)
        try h.write(contentsOf: Data("HELLO".utf8)); try h.close()
        XCTAssertEqual(FileIdentity(of: url), id, "原地改写：同 inode")
        XCTAssertEqual(FileOps.fileSize(url), 5, "同字节数")
        var r = UndoableRecord(id: "p3", name: "粘贴", kind: .create, pairs: [(from: url, to: url)], collabTxID: nil)
        r.identities = [url.path: id]; r.sizes = [url.path: 5]; r.mtimes = [url.path: mtime]
        let res = UndoJournal.reverse(r, trashAction: fakeTrashVoid())
        XCTAssertEqual(res.done, 0)
        XCTAssertTrue(res.skipReasons.first?.contains("粘贴的文本.txt") ?? false)
        XCTAssertEqual(read(url), "HELLO", "改过的文件原地不动")
        // 没改过：照常进废纸篓
        var fresh = r; fresh.mtimes = [url.path: try XCTUnwrap(FileOps.modificationNanos(url))]
        XCTAssertEqual(UndoJournal.reverse(fresh, trashAction: fakeTrashVoid()).done, 1)
    }

    func testPasteAsFileRecordsTheModificationTimeInTheJournal() async throws {
        let realTrash = UndoJournal.shared.trashAction
        UndoJournal.shared.trashAction = fakeTrashVoid()
        defer { UndoJournal.shared.trashAction = realTrash }
        let (browser, _) = newBrowser()
        let pb = NSPasteboard(name: NSPasteboard.Name("fyi.filewise.test." + UUID().uuidString))
        defer { pb.releaseGlobally() }
        pb.clearContents(); pb.setString("一段文字", forType: .string)
        XCTAssertTrue(browser.pasteClipboardAsFile(pasteboard: pb))
        await waitUntil("粘贴完成并记录撤销") { browser.canUndo && UndoJournal.shared.latestUndoable()?.kind == .create }
        let rec = try XCTUnwrap(UndoJournal().latestUndoable(), "另一个实例（相当于重启后）从磁盘读")
        let path = try XCTUnwrap(rec.pairs.first?.to.path)
        XCTAssertEqual(rec.mtimes[path], FileOps.modificationNanos(URL(fileURLWithPath: path)))
        browser.performUndo()
        await waitUntil("撤销：没改过的文件进废纸篓") { !FileManager.default.fileExists(atPath: path) }
        XCTAssertEqual(names(trashDir).count, 1)
    }

    // MARK: G-6 旧日志行（无身份）的放回原处要核对放进废纸篓的时间

    func testLegacyTrashRecordWithoutIdentityChecksWhenTheItemEnteredTheTrash() throws {
        let t = home.appendingPathComponent(".Trash/a.txt")
        let ts = Date(timeIntervalSince1970: 1_800_000_000)
        let entry = UndoJournalEntry(v: 2, id: "old", event: "applied", name: "移到废纸篓", kind: .trash,
                                     pairs: [UndoPair(from: "/work/a.txt", to: t.path)], ts: ts, collabTxID: nil, skipped: nil)
        func origin(added: Date?) -> URL? { UndoJournal.trashOrigins(in: [entry], for: [t], identity: { _ in nil }, addedDate: { _ in added })[t] }
        XCTAssertEqual(origin(added: ts.addingTimeInterval(-3))?.path, "/work/a.txt", "记录之前就在废纸篓里：是我们放进去的那个")
        XCTAssertNil(origin(added: ts.addingTimeInterval(3600)), "记录之后才放进来的同名项：不是我们的")
        XCTAssertNil(origin(added: nil), "读不到添加日期：不猜，交给访达")
        // 真实文件系统上「添加日期」读得到，且是放进来的那一刻
        let trash = home.appendingPathComponent(".Trash")
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        let f = try write("b.txt")
        let before = Date()
        try FileManager.default.moveItem(at: f, to: trash.appendingPathComponent("b.txt"))
        let added = try XCTUnwrap(UndoJournal.addedToDirectoryDate(trash.appendingPathComponent("b.txt")))
        XCTAssertLessThanOrEqual(abs(added.timeIntervalSince(before)), 5)
    }

    // MARK: G-7 / G-8 替身与链接

    func testLinkCommandsAreUnavailableInTheTrash() async throws {
        let trash = home.appendingPathComponent(".Trash")
        FileOps.extraTrashRoots = [trash]
        let inTrash = try write("a.txt", in: trash)
        let (browser, pane) = newBrowser(trash)
        pane.selection = [inTrash]
        XCTAssertFalse(browser.linkActionAllowed, "菜单栏「制作替身 / 创建符号链接」在废纸篓里禁用")
        browser.makeAliases([inTrash])
        browser.makeSymlinks([inTrash])
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(names(trash), ["a.txt"], "废纸篓里什么都没建")
        let (normal, p2) = newBrowser()
        p2.selection = [try write("b.txt")]
        _ = normal
        XCTAssertTrue(normal.linkActionAllowed)
    }

    func testUndoOfALinkWhoseOriginalIsGoneStillTrashesTheLink() throws {
        let original = try write("原件.txt")
        let link = try FileOps.makeSymlink(to: original)
        var rec = UndoableRecord(id: "l", name: "创建符号链接", kind: .create, pairs: [(from: original, to: link)], collabTxID: nil)
        rec.identities = FileIdentity(of: link).map { [link.path: $0] } ?? [:]
        try FileManager.default.removeItem(at: original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: link.path), "fileExists 跟随链接：原件没了就报不在")
        let r = UndoJournal.reverse(rec, trashAction: fakeTrashVoid())
        XCTAssertEqual(r.done, 1, "链接本身还在，照常撤")
        XCTAssertFalse(FileOps.exists(link))
        XCTAssertEqual(names(trashDir).count, 1)
    }

    // MARK: G-9 暂存台账：「以后再说」不销账，占位的改成可见名字

    func testLeftoverOriginalsAreNeverLeftHiddenAndForgotten() throws {
        func stage(_ name: String, occupied: Bool) throws -> TempLedgerEntry {
            let original = try write(name, "原件 " + name)
            let tmp = work.appendingPathComponent(".fw-replace-" + UUID().uuidString)
            TempLedger.begin(temp: tmp, original: original)
            try FileOps.moveNoClobber(original, tmp)
            if occupied { try write(name, "后来的") }
            return try XCTUnwrap(TempLedger.pending().first { $0.temp == tmp.path })
        }
        let free = try stage("a.txt", occupied: false), taken = try stage("b.txt", occupied: true)
        XCTAssertEqual(TempLedger.state(of: free), .restorable)
        XCTAssertEqual(TempLedger.state(of: taken), .blocked)

        // 以后再说：什么都不动，台账留着
        XCTAssertEqual(TempLedger.settle(restorable: [free], blocked: [taken], choice: .later), [])
        XCTAssertEqual(TempLedger.pending().count, 2, "下次启动还会问")

        // 恢复：能放回的放回；原位置被占的改成可见名字，并显示出来
        let shown = TempLedger.settle(restorable: [free], blocked: [taken], choice: .restore)
        XCTAssertEqual(read(work.appendingPathComponent("a.txt")), "原件 a.txt")
        XCTAssertEqual(read(work.appendingPathComponent("b.txt")), "后来的", "占位的不覆盖")
        XCTAssertEqual(shown.map(\.lastPathComponent), ["b（找回的原件）.txt"])
        XCTAssertEqual(read(shown[0]), "原件 b.txt")
        XCTAssertTrue(TempLedger.pending().isEmpty, "都有了着落才销账")
        XCTAssertFalse(names(work).contains { $0.hasPrefix(".fw-replace-") }, "没有留在隐藏名下的原件")
    }

    func testRevealMakesHiddenOriginalsVisibleBeforeShowingThem() throws {
        let original = try write("c.txt", "原件")
        let tmp = work.appendingPathComponent(".fw-rename-" + UUID().uuidString)
        TempLedger.begin(temp: tmp, original: original)
        try FileOps.moveNoClobber(original, tmp)
        let entry = try XCTUnwrap(TempLedger.pending().first)
        let shown = TempLedger.settle(restorable: [entry], blocked: [], choice: .reveal)
        XCTAssertEqual(shown.map(\.lastPathComponent), ["c（找回的原件）.txt"])
        XCTAssertEqual(read(shown[0]), "原件")
        XCTAssertTrue(TempLedger.pending().isEmpty)
    }

    // MARK: G-10 只认真正的废纸篓

    func testOnlyRealTrashFoldersCountAsTheTrash() {
        let homeTrash = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".Trash")
        XCTAssertTrue(FileOps.isInTrash(homeTrash.appendingPathComponent("x.txt")))
        XCTAssertTrue(FileOps.isTrashLocation(homeTrash))
        XCTAssertTrue(FileOps.isInTrash(URL(fileURLWithPath: "/.Trashes/501/x.txt")), "启动盘卷根")
        XCTAssertTrue(FileOps.isInTrash(URL(fileURLWithPath: "/Volumes/U/.Trashes/501/x.txt")))
        XCTAssertFalse(FileOps.isInTrash(URL(fileURLWithPath: "/Users/a/项目/.Trash/x.txt")), "用户自建的 .Trash 文件夹不算")
        XCTAssertFalse(FileOps.isTrashLocation(URL(fileURLWithPath: "/Users/a/项目/.Trash")))
        XCTAssertFalse(FileOps.isInTrash(work.appendingPathComponent(".Trash/x.txt")))
        XCTAssertFalse(FileOps.isInTrash(URL(fileURLWithPath: "/Volumes/U/资料/.Trashes/501/x.txt")), ".Trashes 只认卷根上的")
        XCTAssertFalse(FileOps.isInTrash(URL(fileURLWithPath: "/Volumes/U/.Trashes/abc/x.txt")), ".Trashes 下一层是 uid")
        // 测试替身：登记进来才算
        let fake = home.appendingPathComponent(".Trash")
        FileOps.extraTrashRoots = [fake]
        XCTAssertTrue(FileOps.isInTrash(fake.appendingPathComponent("x.txt")))
        XCTAssertFalse(FileOps.isInTrash(fake))
        XCTAssertTrue(FileOps.isTrashLocation(fake))
    }
}
