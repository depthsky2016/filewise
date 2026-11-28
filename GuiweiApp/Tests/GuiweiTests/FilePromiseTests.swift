import XCTest
import AppKit
@testable import Guiwei
import FilewiseCore

// 2026-10-06 从照片 / 邮件 / 浏览器拖入（文件承诺，G 线）。NSFilePromiseReceiver 没法在测试里凭空造，
// 所以用 PromisedFileSource 的替身：它在后台队列上「现写」文件再回调，和真实的承诺提供方同一个形状。
@MainActor
final class FilePromiseTests: XCTestCase {
    private var telemetryWasEnabled = true
    private var leftoverTrashWas: FileOps.TrashAction = FileOps.systemTrash
    var home: URL!
    var dir: URL!
    var trashDir: URL!

    override func setUpWithError() throws {
        telemetryWasEnabled = Telemetry.isEnabled
        Telemetry.isEnabled = false
        home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("FilePromiseTests-" + UUID().uuidString)
        dir = home.appendingPathComponent("work")
        trashDir = home.appendingPathComponent("FakeTrash")
        for d in [dir!, trashDir!] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        setenv("FILEWISE_HOME", home.appendingPathComponent("support").path, 1)
        // 没落地的暂存副本收尾时进废纸篓（复审 G-5）：换成替身，不碰真实废纸篓
        leftoverTrashWas = FilePromiseIntake.leftoverTrash
        let t = trashDir!
        FilePromiseIntake.leftoverTrash = { url in
            let out = t.appendingPathComponent("leftover-" + UUID().uuidString + "-" + url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: out)
            return out
        }
    }

    override func tearDownWithError() throws {
        FilePromiseIntake.leftoverTrash = leftoverTrashWas
        Telemetry.isEnabled = telemetryWasEnabled
        unsetenv("FILEWISE_HOME")
        try? FileManager.default.removeItem(at: home)
    }

    /// 承诺来源替身：files = (文件名, 内容)；每个文件在 queue 上延迟 delay 秒后写出并回调；fail = 回调失败
    final class FakeSource: PromisedFileSource {
        var files: [(String, String)]
        var delay: TimeInterval
        var fail: Bool
        var silent: Bool   // 永远不回调（对方卡死）
        init(_ files: [(String, String)], delay: TimeInterval = 0.05, fail: Bool = false, silent: Bool = false) {
            self.files = files; self.delay = delay; self.fail = fail; self.silent = silent
        }
        var promisedCount: Int { files.count }
        func receive(into destination: URL, on queue: OperationQueue, each: @escaping (URL?, Error?) -> Void) {
            guard !silent else { return }
            for (name, text) in files {
                queue.addOperation { [delay, fail] in
                    Thread.sleep(forTimeInterval: delay)
                    if fail { each(nil, NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "对方写不出文件"])); return }
                    let url = destination.appendingPathComponent(name)
                    try? Data(text.utf8).write(to: url)
                    each(url, nil)
                }
            }
        }
    }

    private func names(_ folder: URL) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }

    private func newBrowser() -> BrowserState {
        let browser = BrowserState()
        let pane = PaneState(dir, owner: browser)
        browser.panes = [pane]; pane.phase = .loaded
        return browser
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 8, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { XCTFail("等待超时：\(what)"); return }
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
    }

    // MARK: 接收、落地、撤销

    func testPromisedFilesLandInTheFolderRecordArrivalsAndLeaveNoStaging() async throws {
        let browser = newBrowser()
        browser.receivePromises([FakeSource([("照片1.jpg", "P1"), ("照片2.jpg", "P2")])], into: dir)
        await waitUntil("两个文件落地且暂存区清掉") { self.names(self.dir) == ["照片1.jpg", "照片2.jpg"] && browser.canUndo }
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("照片1.jpg"), encoding: .utf8), "P1")
        XCTAssertFalse(names(dir).contains { $0.hasPrefix(".fw-promise") }, "暂存目录用完即删")

        // 撤销记录是「新来了这些文件」（copy）：撤销 = 目标那份进废纸篓，不是搬回已经不存在的暂存目录
        let rec = try XCTUnwrap(UndoJournal.shared.latestUndoable())
        XCTAssertEqual(rec.kind, .copy)
        XCTAssertEqual(rec.pairs.map { $0.to.lastPathComponent }.sorted(), ["照片1.jpg", "照片2.jpg"])
        XCTAssertEqual(rec.identities.count, 2, "新来的文件落盘时补身份：撤销前核对，不动同路径上换成的别的东西")
        let t = trashDir!
        let r = UndoJournal.performReverse(rec, trashAction: { try FileManager.default.moveItem(at: $0, to: t.appendingPathComponent($0.lastPathComponent)) })
        XCTAssertEqual(r.done, 2); XCTAssertTrue(r.skippedPaths.isEmpty)
        XCTAssertEqual(names(dir), [])
        XCTAssertEqual(names(trashDir), ["照片1.jpg", "照片2.jpg"])
    }

    func testPromisedFileNeverOverwritesAnExistingOne() async throws {
        try Data("原来的".utf8).write(to: dir.appendingPathComponent("a.png"))
        let browser = newBrowser()
        // 没有 UI：冲突窗口会因「弹不出来」被安全地停止（M5 兜底），所以先把兜底时限调小
        let oldTimeout = ConflictRequest.presentTimeout
        ConflictRequest.presentTimeout = 0.3
        defer { ConflictRequest.presentTimeout = oldTimeout }
        browser.receivePromises([FakeSource([("a.png", "新来的")])], into: dir)
        await waitUntil("暂存区被清掉（冲突没人答 = 停止）") { !self.names(self.dir).contains { $0.hasPrefix(".fw-promise") } && self.names(self.dir) == ["a.png"] }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("a.png"), encoding: .utf8), "原来的", "原文件原样不动")
        XCTAssertEqual(names(dir), ["a.png"], "停止后新来的临时副本也清掉了（原件还在对方那里）")
        XCTAssertEqual(names(trashDir).filter { $0.hasPrefix("leftover-") }.count, 1, "清掉 = 移进废纸篓，不是直接删（复审 G-5）")
    }

    func testAProviderThatFailsIsReportedAndOthersStillLand() async throws {
        let browser = newBrowser()
        browser.receivePromises([FakeSource([("好的.txt", "ok")]), FakeSource([("坏的.txt", "x")], fail: true)], into: dir)
        await waitUntil("失败汇总出现且好的落地") { browser.taskReport != nil && self.names(self.dir) == ["好的.txt"] }
        XCTAssertEqual(browser.taskReport?.failures.count, 1)
        XCTAssertTrue(browser.taskReport?.failures.first?.reason.contains("对方写不出文件") ?? false, "原因原样给用户")
    }

    func testCancellingWhileWaitingCleansTheStagingFolder() async throws {
        let browser = newBrowser()
        browser.receivePromises([FakeSource([("永远不来.mov", "x")], silent: true)], into: dir)
        XCTAssertTrue(names(dir).contains { $0.hasPrefix(".fw-promise") }, "接收期间暂存目录在")
        await waitUntil("接收任务出现") { !FileTaskCenter.shared.tasks.isEmpty }
        FileTaskCenter.shared.tasks.forEach { $0.cancel() }
        await waitUntil("取消后暂存目录清掉") { self.names(self.dir).isEmpty }
        XCTAssertFalse(browser.canUndo && UndoJournal.shared.latestUndoable()?.name == L("拖入"), "取消 = 什么都没发生，不留撤销记录")
    }

    func testIntoAFolderRowTargetsThatFolder() async throws {
        let sub = dir.appendingPathComponent("子文件夹")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let browser = newBrowser()
        browser.receivePromises([FakeSource([("x.txt", "X")])], into: sub)
        await waitUntil("落进子文件夹") { self.names(sub) == ["x.txt"] }
        XCTAssertFalse(names(dir).contains { $0.hasPrefix(".fw-promise") }, "暂存目录建在目标文件夹里并用完即删")
    }

    // MARK: 等待、转换、收尾（纯逻辑）

    func testWaitReturnsCompleteCancelledAndTimedOut() {
        let c1 = PromiseCollector(expected: 2)
        c1.got(URL(fileURLWithPath: "/a"), nil); c1.got(nil, NSError(domain: "t", code: 1))
        XCTAssertEqual(FilePromiseIntake.wait(for: c1, control: FileTaskControl(), poll: 0.01), .complete, "成功和失败都算「回来了」")

        let c2 = PromiseCollector(expected: 1)
        let cancelled = FileTaskControl()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { cancelled.cancel() }
        XCTAssertEqual(FilePromiseIntake.wait(for: c2, control: cancelled, silenceTimeout: 5, poll: 0.01), .cancelled)

        let c3 = PromiseCollector(expected: 1)
        XCTAssertEqual(FilePromiseIntake.wait(for: c3, control: FileTaskControl(), silenceTimeout: 0.15, poll: 0.01), .timedOut,
                       "对方一直没有动静不能让任务永远挂着")
    }

    func testWaitReportsProgressAsFilesArrive() {
        let c = PromiseCollector(expected: 3)
        let control = FileTaskControl()
        c.got(URL(fileURLWithPath: "/a"), nil)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { c.got(URL(fileURLWithPath: "/b"), nil); c.got(URL(fileURLWithPath: "/c"), nil) }
        XCTAssertEqual(FilePromiseIntake.wait(for: c, control: control, poll: 0.01), .complete)
        XCTAssertEqual(control.snapshot.itemsTotal, 3)
        XCTAssertEqual(control.snapshot.itemsDone, 3)
    }

    func testArrivalsConvertsMovesToCopiesAndKeepsReplacementTrashSteps() {
        let a = URL(fileURLWithPath: "/stage/a"), b = URL(fileURLWithPath: "/dst/a"), t = URL(fileURLWithPath: "/trash/a")
        let converted = FilePromiseIntake.asArrivals([FileAction(kind: .trash, from: b, to: t), FileAction(kind: .move, from: a, to: b)])
        XCTAssertEqual(converted.map(\.kind), [.trash, .copy])
        XCTAssertEqual(converted[1].from, a); XCTAssertEqual(converted[1].to, b)
    }

    func testCleanUpRemovesUnplacedStagedItemsButKeepsFailedOnesAndOnlyEmptyFolders() throws {
        let staging = dir.appendingPathComponent(".fw-promise-x")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let skipped = staging.appendingPathComponent("skipped.txt"), failed = staging.appendingPathComponent("failed.txt")
        try Data("s".utf8).write(to: skipped); try Data("f".utf8).write(to: failed)
        FilePromiseIntake.cleanUp(staging: staging, staged: [skipped, failed], failed: [FileFailure(url: failed, reason: "无权限")])
        XCTAssertFalse(FileManager.default.fileExists(atPath: skipped.path), "跳过的是对方写出来的临时副本，清出暂存区")
        XCTAssertEqual(names(trashDir).filter { $0.hasSuffix("skipped.txt") }.count, 1, "进了废纸篓，不是直接删（复审 G-5）")
        XCTAssertTrue(FileManager.default.fileExists(atPath: failed.path), "落地失败的数据只在这里了，留着")
        XCTAssertTrue(FileManager.default.fileExists(atPath: staging.path), "暂存目录里还有东西就不删")
        // 都处理完：空了才删
        FilePromiseIntake.cleanUp(staging: staging, staged: [failed], failed: [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
    }
}
