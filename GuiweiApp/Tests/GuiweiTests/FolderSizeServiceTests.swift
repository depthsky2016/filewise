import XCTest
import AppKit
@testable import Guiwei
import FilewiseCore

// E 线：文件夹大小。测量与缓存、并发上限、取消、去重、网络卷策略、窗格写回与排序、驱动的端到端。
@MainActor
final class FolderSizeServiceTests: XCTestCase {
    private var telemetryWasEnabled = true
    private var home: URL!
    private var work: URL!
    private var prefsSuite = ""

    override func setUpWithError() throws {
        telemetryWasEnabled = Telemetry.isEnabled
        Telemetry.isEnabled = false
        prefsSuite = "FolderSizeServiceTests-" + UUID().uuidString
        ViewPrefs.defaults = UserDefaults(suiteName: prefsSuite)!
        home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("FolderSizeTests-" + UUID().uuidString)
        work = home.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        setenv("FILEWISE_HOME", home.appendingPathComponent("support").path, 1)
        FolderSizeCache.shared.removeAll()
    }
    override func tearDownWithError() throws {
        FolderSizeCache.shared.removeAll()
        ViewPrefs.defaults.removePersistentDomain(forName: prefsSuite)
        ViewPrefs.defaults = .standard
        Telemetry.isEnabled = telemetryWasEnabled
        try? FileManager.default.removeItem(at: home)
        unsetenv("FILEWISE_HOME")
    }

    /// 线程安全的计数器（给注入的枚举闭包用）
    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0, cur = 0, peakV = 0, cancelledV = 0
        func enter() { lock.lock(); n += 1; cur += 1; peakV = max(peakV, cur); lock.unlock() }
        func leave() { lock.lock(); cur -= 1; lock.unlock() }
        func sawCancel() { lock.lock(); cancelledV += 1; lock.unlock() }
        var calls: Int { lock.lock(); defer { lock.unlock() }; return n }
        var peak: Int { lock.lock(); defer { lock.unlock() }; return peakV }
        var cancels: Int { lock.lock(); defer { lock.unlock() }; return cancelledV }
    }

    private func mkdir(_ rel: String) throws -> URL {
        let u = work.appendingPathComponent(rel, isDirectory: true)
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
    private func write(_ dir: URL, _ name: String, bytes: Int) throws {
        try Data(repeating: 0x61, count: bytes).write(to: dir.appendingPathComponent(name))
    }
    private func wait(_ what: String, timeout: TimeInterval = 5, _ cond: () -> Bool) async throws {
        let t0 = Date()
        while !cond() {
            if Date().timeIntervalSince(t0) > timeout { XCTFail("等待超时：\(what)"); return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }
    private func modified(_ u: URL) -> Date {
        (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }
    private func fi(_ url: URL, dir: Bool = true, size: Int64 = 0, pkg: Bool = false, link: Bool = false, modified: Date = Date(timeIntervalSince1970: 1_000)) -> FileItem {
        var it = FileItem(url: url, name: url.lastPathComponent, isDir: dir, size: size, modified: modified, created: modified)
        it.isPackage = pkg; it.isSymlink = link
        return it
    }

    // MARK: 枚举

    func testEnumerateSumsFilesIncludingHiddenAndNested() throws {
        let a = try mkdir("tree/a"); let b = try mkdir("tree/a/b")
        try write(a, "x.bin", bytes: 1000)
        try write(a, ".hidden", bytes: 200)
        try write(b, "y.bin", bytes: 3000)
        let m = try XCTUnwrap(FolderSizeService.enumerateTree(work.appendingPathComponent("tree")) { false })
        XCTAssertEqual(m.logical, 4200, "含隐藏文件和子文件夹里的文件")
        XCTAssertEqual(m.fileCount, 3)
        XCTAssertGreaterThanOrEqual(m.allocated, m.logical, "磁盘占用不会小于逻辑大小（块对齐）")
    }

    func testEnumerateReturnsNilWhenCancelledOrUnreadable() throws {
        let a = try mkdir("big")
        for i in 0..<200 { try write(a, "f\(i)", bytes: 1) }
        XCTAssertNil(FolderSizeService.enumerateTree(a) { true }, "取消 → nil，不能返回量了一半的数")
        XCTAssertNil(FolderSizeService.enumerateTree(work.appendingPathComponent("nope")) { false }, "不存在 → nil")
        let locked = try mkdir("locked"); try write(locked, "z", bytes: 5)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        XCTAssertNil(FolderSizeService.enumerateTree(locked) { false }, "无权限读 → nil（不是 0 字节）")
    }

    // MARK: 缓存

    func testCacheKeyedByPathAndModifiedDate() {
        let c = FolderSizeCache(limit: 100)
        let u = URL(fileURLWithPath: "/tmp/fs-cache/a/")
        let d1 = Date(timeIntervalSince1970: 100), d2 = Date(timeIntervalSince1970: 200)
        c.put(u, modified: d1, FolderMeasure(logical: 5, allocated: 8, fileCount: 1))
        XCTAssertEqual(c.get(u, modified: d1)?.logical, 5)
        XCTAssertNil(c.get(u, modified: d2), "修改日期变了 = 里面增删过东西，旧值作废")
        XCTAssertEqual(c.get(URL(fileURLWithPath: "/tmp/fs-cache/a"), modified: d1)?.logical, 5, "结尾斜杠不影响命中（路径键）")
    }

    func testCacheEvictsLeastRecentlyUsedWhenOverLimit() {
        let c = FolderSizeCache(limit: 20)
        let d = Date(timeIntervalSince1970: 1)
        for i in 0..<20 { c.put(URL(fileURLWithPath: "/tmp/fs-lru/\(i)"), modified: d, FolderMeasure(logical: Int64(i), allocated: 0, fileCount: 0)) }
        _ = c.get(URL(fileURLWithPath: "/tmp/fs-lru/0"), modified: d)   // 0 号刚被用过
        c.put(URL(fileURLWithPath: "/tmp/fs-lru/new"), modified: d, FolderMeasure(logical: 99, allocated: 0, fileCount: 0))
        XCTAssertLessThanOrEqual(c.count, 20, "有上限")
        XCTAssertNotNil(c.get(URL(fileURLWithPath: "/tmp/fs-lru/0"), modified: d), "最近用过的不被淘汰")
        XCTAssertNotNil(c.get(URL(fileURLWithPath: "/tmp/fs-lru/new"), modified: d))
        XCTAssertNil(c.get(URL(fileURLWithPath: "/tmp/fs-lru/1"), modified: d), "最久没用的被淘汰")
    }

    // MARK: 服务

    func testMeasureCachesAndSecondCallDoesNotEnumerate() async throws {
        let counter = Counter()
        let svc = FolderSizeService(cache: FolderSizeCache(), limit: 2) { _, _ in counter.enter(); defer { counter.leave() }; return FolderMeasure(logical: 42, allocated: 64, fileCount: 2) }
        let u = URL(fileURLWithPath: "/tmp/fs-svc/a"), d = Date(timeIntervalSince1970: 5)
        let rev0 = svc.revision
        let a = await svc.measure(u, modified: d)
        let b = await svc.measure(u, modified: d)
        XCTAssertEqual(a?.logical, 42); XCTAssertEqual(b?.logical, 42)
        XCTAssertEqual(counter.calls, 1, "第二次命中缓存")
        XCTAssertGreaterThan(svc.revision, rev0, "新结果落地推进 revision（状态栏据此刷新）")
        let c = await svc.measure(u, modified: Date(timeIntervalSince1970: 6))
        XCTAssertEqual(c?.logical, 42); XCTAssertEqual(counter.calls, 2, "修改日期变了要重量")
    }

    func testConcurrentRequestsForSameFolderShareOneEnumeration() async throws {
        let counter = Counter()
        let svc = FolderSizeService(cache: FolderSizeCache(), limit: 2) { _, _ in
            counter.enter(); defer { counter.leave() }
            Thread.sleep(forTimeInterval: 0.15)
            return FolderMeasure(logical: 7, allocated: 7, fileCount: 1)
        }
        let u = URL(fileURLWithPath: "/tmp/fs-share/a"), d = Date(timeIntervalSince1970: 5)
        async let r1 = svc.measure(u, modified: d)
        async let r2 = svc.measure(u, modified: d)
        async let r3 = svc.measure(u, modified: d)
        let rs = await [r1, r2, r3]
        XCTAssertEqual(rs.compactMap { $0?.logical }, [7, 7, 7])
        XCTAssertEqual(counter.calls, 1, "同一个文件夹同时被要，只量一次")
    }

    func testConcurrencyIsLimited() async throws {
        let counter = Counter()
        let svc = FolderSizeService(cache: FolderSizeCache(), limit: 2) { _, _ in
            counter.enter(); defer { counter.leave() }
            Thread.sleep(forTimeInterval: 0.08)
            return FolderMeasure(logical: 1, allocated: 1, fileCount: 1)
        }
        let d = Date(timeIntervalSince1970: 5)
        await withTaskGroup(of: Void.self) { g in
            for i in 0..<8 { g.addTask { @MainActor in _ = await svc.measure(URL(fileURLWithPath: "/tmp/fs-lim/\(i)"), modified: d) } }
        }
        XCTAssertEqual(counter.calls, 8)
        XCTAssertLessThanOrEqual(counter.peak, 2, "同一时刻最多 2 个目录树在枚举：峰值 \(counter.peak)")
        let peak = await svc.gate.peak
        XCTAssertLessThanOrEqual(peak, 2)
    }

    func testCancellingTheOnlyWaiterCancelsTheEnumeration() async throws {
        let counter = Counter()
        let svc = FolderSizeService(cache: FolderSizeCache(), limit: 2) { _, isCancelled in
            counter.enter(); defer { counter.leave() }
            for _ in 0..<500 {
                if isCancelled() { counter.sawCancel(); return nil }
                Thread.sleep(forTimeInterval: 0.01)
            }
            return FolderMeasure(logical: 1, allocated: 1, fileCount: 1)
        }
        let u = URL(fileURLWithPath: "/tmp/fs-cancel/a"), d = Date(timeIntervalSince1970: 5)
        let t = Task { @MainActor in await svc.measure(u, modified: d) }
        try await wait("枚举开始") { counter.calls == 1 }
        t.cancel()
        let r = await t.value
        XCTAssertNil(r, "被取消的调用方拿到 nil")
        try await wait("枚举看到取消并退出", timeout: 3) { counter.cancels == 1 }
        try await wait("任务表清空") { svc.inFlightCount == 0 }
        XCTAssertNil(svc.cached(u, modified: d), "取消的结果不写缓存")
    }

    func testEnumerationSurvivesWhileAnotherWaiterRemains() async throws {
        let counter = Counter()
        let svc = FolderSizeService(cache: FolderSizeCache(), limit: 2) { _, isCancelled in
            counter.enter(); defer { counter.leave() }
            for _ in 0..<30 {
                if isCancelled() { counter.sawCancel(); return nil }
                Thread.sleep(forTimeInterval: 0.01)
            }
            return FolderMeasure(logical: 9, allocated: 9, fileCount: 1)
        }
        let u = URL(fileURLWithPath: "/tmp/fs-two/a"), d = Date(timeIntervalSince1970: 5)
        let t1 = Task { @MainActor in await svc.measure(u, modified: d) }
        let t2 = Task { @MainActor in await svc.measure(u, modified: d) }
        try await wait("枚举开始") { counter.calls == 1 }
        t1.cancel()
        let r1 = await t1.value, r2 = await t2.value
        XCTAssertNil(r1)
        XCTAssertEqual(r2?.logical, 9, "还有别人在等，枚举不能被一个调用方的取消带走")
        XCTAssertEqual(counter.cancels, 0)
    }

    // MARK: 策略

    func testPolicyMeasuresFoldersAndPackagesButNotLinks() {
        let u = URL(fileURLWithPath: "/tmp/p")
        XCTAssertTrue(FolderSizePolicy.isMeasurable(fi(u)))
        XCTAssertTrue(FolderSizePolicy.isMeasurable(fi(u, dir: false, pkg: true)), "包（.app）也量")
        XCTAssertFalse(FolderSizePolicy.isMeasurable(fi(u, dir: false)), "普通文件不量")
        XCTAssertFalse(FolderSizePolicy.isMeasurable(fi(u, link: true)), "指向文件夹的链接不量")
    }

    func testPolicyAllowsLocalVolumeAndGatesNetwork() {
        XCTAssertTrue(FolderSizePolicy.isAllowed(in: work, allowNetwork: false), "本地卷总是允许")
        XCTAssertTrue(FolderSizePolicy.isAllowed(in: URL(fileURLWithPath: "/Volumes/不存在的共享/x"), allowNetwork: true), "设置里开了就都允许")
    }

    // MARK: 合计

    func testSelectionSizeCountsKnownFoldersAndFlagsUnknown() {
        var known = fi(URL(fileURLWithPath: "/tmp/s/known"), size: 160); known.folderSize = 5_000
        let unknown = fi(URL(fileURLWithPath: "/tmp/s/unknown"), size: 160)
        let file = fi(URL(fileURLWithPath: "/tmp/s/f.txt"), dir: false, size: 1_000)
        var failed = fi(URL(fileURLWithPath: "/tmp/s/failed"), size: 160); failed.folderSize = -1
        let r = SelectionSize.of([known, unknown, file, failed])
        XCTAssertEqual(r.total, 6_000, "文件 + 已知的文件夹；文件夹自己的目录项大小（160）不计入")
        XCTAssertEqual(r.unknownFolders, 2, "没算出来的和读不出来的都算未知")
        let viaCache = SelectionSize.of([unknown]) { _ in FolderMeasure(logical: 777, allocated: 800, fileCount: 3) }
        XCTAssertEqual(viaCache.total, 777); XCTAssertEqual(viaCache.unknownFolders, 0, "缓存里有也算已知")
    }

    // MARK: 窗格写回与排序

    func testApplyFolderSizesWritesOnlyMatchingModifiedDateAndResorts() throws {
        let browser = BrowserState()
        let pane = PaneState(work, owner: browser)
        let d = Date(timeIntervalSince1970: 1_000)
        let a = fi(work.appendingPathComponent("a"), modified: d), b = fi(work.appendingPathComponent("b"), modified: d)
        let c = fi(work.appendingPathComponent("c"), modified: d)
        pane.items = [a, b, c]
        pane.sortKey = .size; pane.sortAsc = false
        pane.applyFolderSizes([
            a.url.selectionKey: (d, FolderMeasure(logical: 10, allocated: 10, fileCount: 1)),
            b.url.selectionKey: (d, FolderMeasure(logical: 900, allocated: 900, fileCount: 1)),
            c.url.selectionKey: (Date(timeIntervalSince1970: 5), FolderMeasure(logical: 5_000, allocated: 5_000, fileCount: 1)),   // 修改日期对不上：旧结果
        ])
        XCTAssertEqual(pane.items.first { $0.name == "c" }?.folderSize, nil, "旧结果不写到已经变过的文件夹上")
        XCTAssertEqual(pane.items.map(\.name), ["b", "a", "c"], "按大小降序：已算出的值参与排序，没算出的排最后")
        pane.applyFolderSizes([a.url.selectionKey: (d, nil)])
        XCTAssertEqual(pane.items.first { $0.name == "a" }?.folderSize, -1, "读不出来记 -1")
        pane.clearFolderSizes()
        XCTAssertTrue(pane.items.allSatisfy { $0.folderSize == nil }, "关掉开关把数字撤回去")
    }

    func testSortByFolderSizeWithinFoldersAscAndDesc() {
        let d = Date(timeIntervalSince1970: 1)
        var big = fi(URL(fileURLWithPath: "/tmp/ss/big"), modified: d); big.folderSize = 9_000
        var small = fi(URL(fileURLWithPath: "/tmp/ss/small"), modified: d); small.folderSize = 100
        let file = fi(URL(fileURLWithPath: "/tmp/ss/f"), dir: false, size: 5_000, modified: d)
        var list = [big, file, small]
        PaneState.sort(&list, key: .size, asc: true)
        XCTAssertEqual(list.map(\.name), ["small", "big", "f"], "文件夹仍排在文件前面，文件夹之间按算出的大小")
        PaneState.sort(&list, key: .size, asc: false)
        XCTAssertEqual(list.map(\.name), ["big", "small", "f"], "降序：文件夹整体仍在前（与访达一致），组内大的在前")
    }

    func testRebuildAttachesCachedSizesBeforeFirstPaint() async throws {
        let sub = try mkdir("attach/sub"); try write(sub, "x", bytes: 2_000)
        let root = work.appendingPathComponent("attach")
        FolderSizeCache.shared.put(sub, modified: modified(sub), FolderMeasure(logical: 2_000, allocated: 4_096, fileCount: 1))
        let browser = BrowserState()
        browser.showAllSizes = true
        let pane = PaneState(root, owner: browser)
        browser.panes = [pane]
        pane.go(root, record: false)
        try await wait("列完") { pane.phase == .loaded }
        XCTAssertEqual(pane.items.first?.folderSize, 2_000, "缓存里已有的大小在第一次列出来就套上，不闪「计算中」")
        browser.showAllSizes = false
        let rev = pane.itemsRevision
        pane.refresh()
        try await wait("刷新落地") { pane.itemsRevision != rev }
        XCTAssertNil(pane.items.first?.folderSize, "开关关着不套")
    }

    // MARK: 驱动端到端

    func testDriverMeasuresFoldersInPaneAndCancelsOnFolderChange() async throws {
        let a = try mkdir("drv/a"), b = try mkdir("drv/b"), c = try mkdir("drv/c")
        try write(a, "1", bytes: 1_000); try write(b, "1", bytes: 20_000); try write(c, "1", bytes: 300)
        let other = try mkdir("other")
        let root = work.appendingPathComponent("drv")
        let svc = FolderSizeService(cache: FolderSizeCache(), limit: 2)
        let driver = FolderSizeDriver(service: svc)
        driver.flushDelay = .milliseconds(20)
        let browser = BrowserState()
        let pane = PaneState(root, owner: browser)
        browser.panes = [pane]
        pane.go(root, record: false)
        try await wait("列完") { pane.phase == .loaded && pane.items.count == 3 }
        driver.sync(pane: pane, enabled: true, allowNetwork: false)
        try await wait("三个文件夹都量完") { pane.items.allSatisfy { $0.folderSize != nil } }
        XCTAssertEqual(pane.items.first { $0.name == "a" }?.folderSize, 1_000)
        XCTAssertEqual(pane.items.first { $0.name == "b" }?.folderSize, 20_000)
        XCTAssertEqual(pane.items.first { $0.name == "c" }?.folderSize, 300)
        // 重复 sync 不再排队
        driver.sync(pane: pane, enabled: true, allowNetwork: false)
        // 关掉：撤回
        driver.sync(pane: pane, enabled: false, allowNetwork: false)
        XCTAssertTrue(pane.items.allSatisfy { $0.folderSize == nil })
        XCTAssertTrue(driver.isIdle)
        // 换文件夹：旧文件夹里没量完的取消，不会写到新文件夹上
        pane.go(other, record: false)
        try await wait("换到 other") { pane.phase == .loaded && pane.current == other.standardizedFileURL }
        driver.sync(pane: pane, enabled: true, allowNetwork: false)
        XCTAssertTrue(pane.items.isEmpty)
    }

    func testUnreadableFolderStaysDashAfterListRefreshInsteadOfCalculatingForever() async throws {
        let a = try mkdir("fail/a"); try write(a, "1", bytes: 10)
        let root = work.appendingPathComponent("fail")
        let counter = Counter()
        let svc = FolderSizeService(cache: FolderSizeCache(), limit: 2) { _, _ in counter.enter(); counter.leave(); return nil }   // 一律读不出来
        let driver = FolderSizeDriver(service: svc)
        driver.flushDelay = .milliseconds(20)
        let browser = BrowserState()
        let pane = PaneState(root, owner: browser)
        browser.panes = [pane]
        pane.go(root, record: false)
        try await wait("列完") { pane.phase == .loaded && pane.items.count == 1 }
        driver.sync(pane: pane, enabled: true, allowNetwork: false)
        try await wait("记成读不出来") { pane.items.first?.folderSize == -1 }
        // 模拟列表刷新：换成不带大小的新条目
        pane.items = pane.items.map { var it = $0; it.folderSize = nil; return it }
        driver.sync(pane: pane, enabled: true, allowNetwork: false)
        XCTAssertEqual(pane.items.first?.folderSize, -1, "刷新后重新记上「--」，不是永远「计算中…」")
        XCTAssertEqual(counter.calls, 1, "不重量")
    }

    func testDriverSkipsNetworkVolumesUnlessAllowed() async throws {
        let a = try mkdir("net/a"); try write(a, "1", bytes: 100)
        let root = work.appendingPathComponent("net")
        let counter = Counter()
        let svc = FolderSizeService(cache: FolderSizeCache(), limit: 2) { _, _ in counter.enter(); counter.leave(); return FolderMeasure(logical: 1, allocated: 1, fileCount: 1) }
        let driver = FolderSizeDriver(service: svc)
        driver.flushDelay = .milliseconds(20)
        driver.isLocal = { _ in false }   // 假装这是个网络卷
        let browser = BrowserState()
        let pane = PaneState(root, owner: browser)
        browser.panes = [pane]
        pane.go(root, record: false)
        try await wait("列完") { pane.phase == .loaded }
        driver.sync(pane: pane, enabled: true, allowNetwork: false)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(counter.calls, 0, "网络卷默认不量")
        XCTAssertNil(pane.items.first?.folderSize)
        driver.sync(pane: pane, enabled: true, allowNetwork: true)
        try await wait("设置里开了之后量完") { pane.items.allSatisfy { $0.folderSize != nil } }
        XCTAssertEqual(counter.calls, 1)
    }
}
