import XCTest
import CoreServices
@testable import Guiwei

/// F07 索引监视：事件过滤 / 增量处理 / 整树扫描移出主线程。
/// 全部在临时目录里跑；真实的 FSEvents 集成测试用独立的临时库和独立的 defaults 域，不碰 ~/Library/Application Support/Filewise。
final class ContentIndexWatcherTests: XCTestCase {
    private var dir: URL!
    private var telemetryWasEnabled = true

    private let created = UInt32(kFSEventStreamEventFlagItemCreated)
    private let modified = UInt32(kFSEventStreamEventFlagItemModified)
    private let removed = UInt32(kFSEventStreamEventFlagItemRemoved)
    private let renamed = UInt32(kFSEventStreamEventFlagItemRenamed)
    private let isDir = UInt32(kFSEventStreamEventFlagItemIsDir)
    private let xattrOnly = UInt32(kFSEventStreamEventFlagItemXattrMod)

    override func setUpWithError() throws {
        telemetryWasEnabled = Telemetry.isEnabled
        Telemetry.isEnabled = false
        // 取规范路径（/private/var/…）：FSEvents 和扫描器用的都是这一种写法
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("FilewiseWatcherTests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        dir = URL(fileURLWithPath: try XCTUnwrap(WatchRoot.realpath(base.path)))
        XCTAssertTrue(dir.path.hasPrefix("/private/"), "测试前提：临时目录的规范路径带 /private 前缀")
    }

    override func tearDownWithError() throws {
        Telemetry.isEnabled = telemetryWasEnabled
        if let dir { try? FileManager.default.removeItem(at: dir) }
    }

    private func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    private func ev(_ path: String, _ flags: UInt32) -> ContentIndexEventPlanner.Event { .init(path: path, flags: flags) }

    // MARK: 事件规划（纯函数）

    func testEventsInDirectoriesTheScannerNeverEntersAreDropped() {
        let root = dir.appendingPathComponent("root")
        let r = root.path
        let noise: [String] = [
            "\(r)/proj/node_modules/pkg/index.js", "\(r)/proj/.git/objects/ab/cdef", "\(r)/proj/build/out.o", "\(r)/proj/DerivedData/x/y.txt",
            "\(r)/proj/target/debug/app", "\(r)/proj/dist/bundle.js", "\(r)/proj/Pods/Alamofire/a.swift", "\(r)/proj/.venv/lib/site.py",
            "\(r)/proj/__pycache__/m.pyc", "\(r)/App.app/Contents/Info.plist", "\(r)/Kit.framework/Versions/A/Kit", "\(r)/P.xcodeproj/project.pbxproj",
            "\(r)/.hidden/secret.txt", "\(r)/notes/.DS_Store", "\(r)/.cache/deep/er/file.txt",
            "\(r)/proj/_worktrees/feature-a/README.md",
        ]
        let plan = ContentIndexEventPlanner.plan(events: noise.map { ev($0, created | modified) }, roots: [root])
        XCTAssertEqual(plan, .none, "这些路径扫描器本来就不会索引，事件必须直接丢弃")

        // 同一批里混着一个正常文件：只留正常的
        let mixed = noise.map { ev($0, modified) } + [ev("\(r)/docs/contract.txt", created)]
        XCTAssertEqual(ContentIndexEventPlanner.plan(events: mixed, roots: [root]), .incremental(["\(r)/docs/contract.txt": created]))
    }

    func testPlannerAgreesWithTheScannerAboutWhatIsIndexable() throws {
        // 决定性对照：建一棵真实目录树，扫描器认得的文件 = 规划器放行的路径，两边必须一致
        let root = dir.appendingPathComponent("tree")
        let all = ["docs/a.txt", "docs/sub/b.md", "src/main.swift", "node_modules/x/y.txt", ".git/config", ".hidden/h.txt", "build/o.txt",
                   "App.app/Contents/i.txt", "target/t.txt", "DerivedData/d.txt", "ok/c.txt", "ok/.dot.txt", "Pods/p/q.txt", "venv/v.txt",
                   "proj/_worktrees/a/readme.md", "proj/worktrees/readme.md"]
        for rel in all { try write(rel, to: root.appendingPathComponent(rel)) }
        let scanned = Set(ContentIndexScanner.files(in: [root]).map { $0.url.path })
        let planned = Set(all.compactMap { rel -> String? in
            let p = root.appendingPathComponent(rel).path
            if case .incremental(let m) = ContentIndexEventPlanner.plan(events: [ev(p, modified)], roots: [root]) { return m.keys.first }
            return nil
        })
        XCTAssertEqual(planned, scanned)
        XCTAssertFalse(scanned.isEmpty)
    }

    func testCheckoutBurstInsideWorktreesDoesNotTriggerARescan() {
        // 0.9.7：开发副本成批增删（一次 checkout 几千个文件）以前必然超过突发上限，每次都整树重扫
        let root = dir.appendingPathComponent("root"); let r = root.path
        let burst = (0..<3_000).map { ev("\(r)/proj/_worktrees/v1/src/file\($0).swift", created | modified) }
        XCTAssertEqual(ContentIndexEventPlanner.plan(events: burst, roots: [root]), .none)
    }

    func testUpgradeRemovesWorktreeRowsAndKeepsTheOriginals() async throws {
        // 老版本已经把副本索引进库：升级后第一轮整树扫描要把它们清掉，原件留着，磁盘上的文件一个不动
        let root = dir.appendingPathComponent("root")
        let original = root.appendingPathComponent("proj/readme.md"), copy = root.appendingPathComponent("proj/_worktrees/a/readme.md")
        try write("originaltoken", to: original)
        try write("copytoken", to: copy)
        let db = try makeDB("upgrade.sqlite")
        for url in [original, copy] {
            try await db.upsert(ContentIndexDocument(path: url.path, name: url.lastPathComponent, directory: url.deletingLastPathComponent().path,
                                                     extensionName: "md", modified: .distantPast, size: 1, source: "text", text: url == copy ? "copytoken" : "originaltoken"))
        }
        let outcome = await ContentIndexPipeline.fullScan(db: db, roots: [root], isCancelled: { false }, progress: { _, _ in })
        XCTAssertNil(outcome.error)
        let kept = try await db.search("originaltoken", limit: 5), dropped = try await db.search("copytoken", limit: 5)
        XCTAssertEqual(kept.map(\.path), [original.path])
        XCTAssertTrue(dropped.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: copy.path))
        XCTAssertFalse(FileFilter.shouldSkipForNaming(root.appendingPathComponent("proj/_worktrees/a/合同.pdf")), "只影响索引，AI 改名照旧")
    }

    func testSearchIsAnsweredWhileALargePruneIsRunning() async throws {
        let db = try makeDB("busy.sqlite")
        let rows = 5_000
        for i in 0..<rows {
            try await db.upsert(ContentIndexDocument(path: String(format: "/r/%05d.txt", i), name: "\(i).txt", directory: "/r", extensionName: "txt",
                                                     modified: .distantPast, size: 1, source: "text", text: i == rows - 1 ? "needletoken" : "filler \(i)"))
        }
        final class Seen: @unchecked Sendable { let lock = NSLock(); private var v = 0
            func bump() { lock.withLock { v += 1 } }
            var n: Int { lock.withLock { v } } }
        let seen = Seen(), last = String(format: "/r/%05d.txt", rows - 1)
        let prune = Task.detached(priority: .utility) { try await db.prune(roots: ["/r"], isStale: { seen.bump(); return $0 != last }) }
        while seen.n == 0 { try await Task.sleep(for: .milliseconds(1)) }
        let hits = try await db.search("needletoken", limit: 5)
        XCTAssertEqual(hits.map(\.path), [last])
        XCTAssertLessThan(seen.n, rows, "搜索要插在清理中间得到答复，不能等整轮清完")
        try await prune.value
        let left = try await db.count(), consistent = try await db.integrityCheck()
        XCTAssertEqual(left, 1)
        XCTAssertTrue(consistent)
    }

    func testPlannerMergesFlagsPerPathAndKeepsDirectoryEvents() {
        let root = dir.appendingPathComponent("root"); let r = root.path
        let plan = ContentIndexEventPlanner.plan(events: [
            ev("\(r)/a.txt", created), ev("\(r)/a.txt", modified), ev("\(r)/b.txt", removed),
            ev("\(r)/newdir", created | isDir), ev("\(r)/c.txt", xattrOnly), ev("\(r)/d.txt", 0),
        ], roots: [root])
        XCTAssertEqual(plan, .incremental(["\(r)/a.txt": created | modified, "\(r)/b.txt": removed, "\(r)/newdir": created | isDir]),
                       "只改了 xattr / 无关标志的事件不算（和旧版 relevant 掩码一致）")
    }

    func testPlannerEscalatesToFullRescanOnlyWhenNecessary() {
        let root = dir.appendingPathComponent("root"); let r = root.path
        for flag in [kFSEventStreamEventFlagMustScanSubDirs, kFSEventStreamEventFlagUserDropped, kFSEventStreamEventFlagKernelDropped,
                     kFSEventStreamEventFlagEventIdsWrapped, kFSEventStreamEventFlagRootChanged] {
            XCTAssertEqual(ContentIndexEventPlanner.plan(events: [ev("\(r)/a.txt", modified), ev(r, UInt32(flag))], roots: [root]), .fullRescan)
        }
        let burst = (0..<(ContentIndexEventPlanner.burstLimit + 1)).map { ev("\(r)/f\($0).txt", created) }
        XCTAssertEqual(ContentIndexEventPlanner.plan(events: burst, roots: [root]), .fullRescan, "一批里不同路径超过上限：突发，退回整树")
        let atLimit = (0..<ContentIndexEventPlanner.burstLimit).map { ev("\(r)/f\($0).txt", created) }
        if case .incremental(let m) = ContentIndexEventPlanner.plan(events: atLimit, roots: [root]) { XCTAssertEqual(m.count, 500) } else { XCTFail() }
        // 同一路径重复 10 万次不算突发
        let same = (0..<5_000).map { _ in ev("\(r)/log.txt", modified) }
        XCTAssertEqual(ContentIndexEventPlanner.plan(events: same, roots: [root]), .incremental(["\(r)/log.txt": modified]))
    }

    func testPlannerDropsEventsOutsideRootsAndMapsEventPathsToTheScannersSpelling() throws {
        let canonicalRoot = dir.appendingPathComponent("real")
        try FileManager.default.createDirectory(at: canonicalRoot, withIntermediateDirectories: true)
        // 根按「/var/…」写法保存（FileManager.temporaryDirectory 就是这种），FSEvents 报「/private/var/…」，
        // 扫描器产出的键也是「/private/var/…」：规划器必须落到这一种写法上，库里才不会出现两种拼写
        let nonCanonicalRoot = URL(fileURLWithPath: String(canonicalRoot.path.dropFirst("/private".count)))
        XCTAssertTrue(nonCanonicalRoot.path.hasPrefix("/var/"))
        XCTAssertEqual(WatchRoot(url: nonCanonicalRoot).resolved, canonicalRoot.path)

        let eventInCanonicalSpelling = canonicalRoot.appendingPathComponent("a.txt").path
        let eventInRootSpelling = nonCanonicalRoot.appendingPathComponent("b.txt").path
        let plan = ContentIndexEventPlanner.plan(events: [ev(eventInCanonicalSpelling, created), ev(eventInRootSpelling, created),
                                                          ev(dir.appendingPathComponent("elsewhere/c.txt").path, created),
                                                          ev(canonicalRoot.path, modified)], roots: [nonCanonicalRoot])
        XCTAssertEqual(plan, .incremental([canonicalRoot.appendingPathComponent("a.txt").path: created,
                                           canonicalRoot.appendingPathComponent("b.txt").path: created]))
        XCTAssertEqual(ContentIndexEventPlanner.plan(events: [ev(dir.appendingPathComponent("other/c.txt").path, created)], roots: [canonicalRoot]), .none)

        // 扫描器的实际产出：与规划器的规范写法一致
        try write("x", to: canonicalRoot.appendingPathComponent("a.txt"))
        XCTAssertEqual(ContentIndexScanner.files(in: [nonCanonicalRoot]).map(\.url.path), [canonicalRoot.appendingPathComponent("a.txt").path])
    }

    func testThreeThousandDevDirectoryEventsAreFilteredInMilliseconds() {
        let root = dir.appendingPathComponent("root"); let r = root.path
        let storm = (0..<3_000).map { ev("\(r)/proj/node_modules/pkg\($0 % 50)/file\($0).js", created | modified) }
        let t0 = Date()
        let plan = ContentIndexEventPlanner.plan(events: storm, roots: [root])
        let ms = Date().timeIntervalSince(t0) * 1000
        print("WATCH-FILTER 3000 node_modules events → \(plan) in \(String(format: "%.1f", ms)) ms")
        XCTAssertEqual(plan, .none)
        XCTAssertLessThan(ms, 500)
    }

    // MARK: 增量处理

    private func makeDB(_ name: String = "inc.sqlite") throws -> ContentIndexDatabase {
        try ContentIndexDatabase(url: dir.appendingPathComponent(name))
    }

    func testIncrementalApplyHandlesCreateModifyDeleteAndDirectories() async throws {
        let root = dir.appendingPathComponent("root")
        let db = try makeDB()
        let file = root.appendingPathComponent("a.txt")
        try write("firstversion keyword", to: file)

        var result = await ContentIndexPipeline.applyIncremental([file.path: created], db: db)
        XCTAssertEqual(result.indexed, 1)
        var rows = try await db.search("firstversion", limit: 5); XCTAssertEqual(rows.map(\.path), [file.path])

        // 内容与大小都变了
        try write("secondversion keyword with more text", to: file)
        result = await ContentIndexPipeline.applyIncremental([file.path: modified], db: db)
        XCTAssertEqual(result.indexed, 1)
        rows = try await db.search("firstversion", limit: 5); XCTAssertTrue(rows.isEmpty)
        rows = try await db.search("secondversion", limit: 5); XCTAssertEqual(rows.map(\.path), [file.path])

        // 没变：不重新抽取、不写库（indexed_at 不动）
        result = await ContentIndexPipeline.applyIncremental([file.path: modified], db: db)
        XCTAssertEqual(result.indexed, 0)

        // 删除
        try FileManager.default.removeItem(at: file)
        result = await ContentIndexPipeline.applyIncremental([file.path: removed], db: db)
        XCTAssertEqual(result.removed, 1)
        rows = try await db.search("secondversion", limit: 5); XCTAssertTrue(rows.isEmpty)

        // 新建 / 搬进来的目录：只扫这个子树，且遵守扫描器的跳过规则
        let moved = root.appendingPathComponent("incoming")
        try write("dirword one", to: moved.appendingPathComponent("1.txt"))
        try write("dirword two", to: moved.appendingPathComponent("deep/2.txt"))
        try write("dirword hidden", to: moved.appendingPathComponent(".secret/3.txt"))
        try write("dirword dep", to: moved.appendingPathComponent("node_modules/p/4.txt"))
        result = await ContentIndexPipeline.applyIncremental([moved.path: created | isDir], db: db)
        XCTAssertEqual(result.indexed, 2)
        rows = try await db.search("dirword", limit: 10)
        XCTAssertEqual(Set(rows.map(\.path)), [moved.appendingPathComponent("1.txt").path, moved.appendingPathComponent("deep/2.txt").path])

        // 目录自身的 modified 事件什么都不做
        try write("dirword late", to: moved.appendingPathComponent("late.txt"))
        result = await ContentIndexPipeline.applyIncremental([moved.path: modified | isDir], db: db)
        XCTAssertEqual(result.indexed, 0)

        // 改名：旧路径事件（已不存在）删子树，新路径事件（目录）重新收进来；同前缀兄弟目录不受牵连
        let sibling = root.appendingPathComponent("incoming-keep")
        try write("dirword sibling", to: sibling.appendingPathComponent("s.txt"))
        _ = await ContentIndexPipeline.applyIncremental([sibling.path: created | isDir], db: db)
        let renamedDir = root.appendingPathComponent("renamed")
        try FileManager.default.moveItem(at: moved, to: renamedDir)
        result = await ContentIndexPipeline.applyIncremental([moved.path: renamed | isDir, renamedDir.path: renamed | isDir], db: db)
        rows = try await db.search("dirword", limit: 10)
        XCTAssertEqual(Set(rows.map(\.path)),
                       [renamedDir.appendingPathComponent("1.txt").path, renamedDir.appendingPathComponent("deep/2.txt").path,
                        renamedDir.appendingPathComponent("late.txt").path, sibling.appendingPathComponent("s.txt").path])
        let ok = try await db.integrityCheck(); XCTAssertTrue(ok)

        // 整个目录被删
        try FileManager.default.removeItem(at: renamedDir)
        result = await ContentIndexPipeline.applyIncremental([renamedDir.path: removed | isDir], db: db)
        rows = try await db.search("dirword", limit: 10)
        XCTAssertEqual(rows.map(\.path), [sibling.appendingPathComponent("s.txt").path])
    }

    func testIncrementalIsOrdersOfMagnitudeCheaperThanAFullRescanOnABigTree() async throws {
        let root = dir.appendingPathComponent("big")
        for i in 0..<4_000 { try write("file number \(i) bigtreeword", to: root.appendingPathComponent("d\(i % 40)/f\(i).txt")) }
        let db = try makeDB("big.sqlite")
        let build = await ContentIndexPipeline.fullScan(db: db, roots: [root], isCancelled: { false }, progress: { _, _ in })
        XCTAssertEqual(build.indexedCount, 4_000)

        // 没有任何变化时的整树重扫 = 旧版每次事件之后都要付的代价
        let t0 = Date()
        let again = await ContentIndexPipeline.fullScan(db: db, roots: [root], isCancelled: { false }, progress: { _, _ in })
        let full = Date().timeIntervalSince(t0)
        XCTAssertEqual(again.indexedCount, 4_000)

        let fresh = root.appendingPathComponent("d1/new-file.txt")
        try write("freshly created needle", to: fresh)
        let t1 = Date()
        let inc = await ContentIndexPipeline.applyIncremental([fresh.path: created], db: db)
        let incremental = Date().timeIntervalSince(t1)
        XCTAssertEqual(inc.indexed, 1)
        let rows = try await db.search("needle", limit: 5)
        XCTAssertEqual(rows.map(\.path), [fresh.path])
        print("WATCH-COST 4000 files, 1 changed: full rescan=\(String(format: "%.0f", full * 1000)) ms, incremental=\(String(format: "%.1f", incremental * 1000)) ms, ratio=\(String(format: "%.0f", full / incremental))x")
        XCTAssertLessThan(incremental * 10, full, "增量处理一个文件必须比整树重扫便宜一个数量级以上")
    }

    /// 手动测量：FW_SCAN_MEM_DB 指向真实索引库的副本（cp -c 克隆），对下载和桌面跑一轮整树扫描，打印峰值内存。
    /// 2026-12-23 基线（一次性枚举 + 现存路径集合）：33.8 万个文件 770 MB。
    func testFullScanPeakMemoryOnRealLibrary() async throws {
        guard let path = ProcessInfo.processInfo.environment["FW_SCAN_MEM_DB"] else { throw XCTSkip("手动测量用") }
        func footprint() -> Int {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
            _ = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) } }
            return Int(info.phys_footprint) / 1_000_000
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let db = try ContentIndexDatabase(url: URL(fileURLWithPath: path))
        let before = footprint()
        actor Peak {
            var value = 0; var lastLogged = -1.0
            func see(_ v: Int, _ f: Double = 1, _ n: Int = 0) {
                value = max(value, v)
                if f - lastLogged >= 0.05 { lastLogged = f; print("SCAN-MEM-STEP \(Int(f * 100))% footprint=\(v) MB docs=\(n)") }
            }
        }
        let peak = Peak()
        let start = Date()
        let outcome = await ContentIndexPipeline.fullScan(
            db: db, roots: [home.appendingPathComponent("Downloads"), home.appendingPathComponent("Desktop")],
            isCancelled: { false }, progress: { f, n in await peak.see(footprint(), f, n) })
        await peak.see(footprint())
        let top = await peak.value
        print("SCAN-MEM before=\(before) MB peak=\(top) MB docs=\(outcome.indexedCount) error=\(outcome.error ?? "-") seconds=\(Int(Date().timeIntervalSince(start)))")
        XCTAssertLessThan(top - before, 250)
    }

    func testFullScanReportsThrottledProgressAndHonoursCancellation() async throws {
        let root = dir.appendingPathComponent("prog")
        for i in 0..<1_500 { try write("p\(i)", to: root.appendingPathComponent("f\(i).txt")) }
        let db = try makeDB("prog.sqlite")
        actor Collector { var values: [Double] = []; func add(_ v: Double) { values.append(v) } }
        let collector = Collector()
        let outcome = await ContentIndexPipeline.fullScan(db: db, roots: [root], isCancelled: { false }, progress: { f, _ in await collector.add(f) })
        XCTAssertFalse(outcome.cancelled)
        let values = await collector.values
        print("SCAN-PROGRESS 1500 files → \(values.count) main-thread progress updates (old loop: one per file = 1500, plus a COUNT(*) every 20 files)")
        XCTAssertLessThanOrEqual(values.count, 205, "进度回调节流：1,500 个文件最多约 200 次回主线程，实际 \(values.count)")
        XCTAssertEqual(values, values.sorted())
        XCTAssertEqual(values.last, 1)

        let cancelDB = try makeDB("cancel.sqlite")
        let counter = Collector()
        let cancelled = await ContentIndexPipeline.fullScan(db: cancelDB, roots: [root], isCancelled: { true }, progress: { f, _ in await counter.add(f) })
        XCTAssertTrue(cancelled.cancelled)
        let n = try await cancelDB.count(); XCTAssertEqual(n, 0)
    }

    // MARK: 真实 FSEvents → ContentIndex（临时库、独立 defaults 域）

    @MainActor
    private func waitUntil(_ timeout: TimeInterval = 20, _ condition: () async -> Bool) async throws -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        return await condition()
    }

    @MainActor
    func testRealFSEventsDriveIncrementalUpdatesAndNeverRescanForDevDirectoryNoise() async throws {
        let canonicalRoot = dir.appendingPathComponent("watched")
        try FileManager.default.createDirectory(at: canonicalRoot, withIntermediateDirectories: true)
        // 根用「/var/…」写法（用户给的写法 / FileManager.temporaryDirectory 的写法），FSEvents 报「/private/var/…」：最难的那种情形
        let root = URL(fileURLWithPath: String(canonicalRoot.path.dropFirst("/private".count)))
        try write("preexisting baseline", to: root.appendingPathComponent("base.txt"))
        let defaults = InMemoryDefaults()
        let index = ContentIndex(databaseURL: dir.appendingPathComponent("watch.sqlite"), defaults: defaults, roots: [root])
        defer { index.stop() }

        index.setEnabled(true)
        let firstScan = try await waitUntil { index.fullScanCount == 1 && !index.isIndexing && index.indexedCount == 1 }
        XCTAssertTrue(firstScan, "首轮整树扫描应索引到 base.txt（scan=\(index.fullScanCount) indexing=\(index.isIndexing) count=\(index.indexedCount)）")
        XCTAssertNotNil(index.lastIndexedAt)

        // 1) 新增一个文件 → 增量索引，且没有整树重扫
        try write("zebraunique appears", to: root.appendingPathComponent("docs/alpha.txt"))
        let sawAlpha = try await waitUntil { await !index.search("zebraunique").isEmpty }
        XCTAssertTrue(sawAlpha, "FSEvents 新增事件应让新文件进入索引")
        XCTAssertEqual(index.fullScanCount, 1, "单个文件新增走增量，不整树重扫")
        XCTAssertGreaterThanOrEqual(index.incrementalPassCount, 1)

        // 2) 开发 / 隐藏 / 应用包目录里的事件：被过滤掉，不索引、不重扫、连增量批次都不产生
        let passesBefore = index.incrementalPassCount
        for rel in ["node_modules/pkg/x.txt", ".git/y.txt", "build/z.txt", ".hidden/h.txt", "Demo.app/Contents/i.txt", "DerivedData/d.txt", "_worktrees/a/w.txt"] {
            try write("noisetoken inside \(rel)", to: root.appendingPathComponent(rel))
        }
        try await Task.sleep(nanoseconds: 5_000_000_000)    // FSEvents 延迟 1 s + 去抖 2 s + 余量
        let noise = await index.search("noisetoken")
        XCTAssertTrue(noise.isEmpty, "被过滤目录里的文件不该进索引")
        XCTAssertEqual(index.fullScanCount, 1, "过滤目录里的事件不该触发整树重扫")
        XCTAssertEqual(index.incrementalPassCount, passesBefore, "被过滤的事件连增量批次都不该产生")

        // 3) 修改
        try write("zebraunique replaced by quokkaunique", to: root.appendingPathComponent("docs/alpha.txt"))
        let sawQuokka = try await waitUntil { await !index.search("quokkaunique").isEmpty }
        XCTAssertTrue(sawQuokka)
        XCTAssertEqual(index.fullScanCount, 1)

        // 4) 删除
        try FileManager.default.removeItem(at: root.appendingPathComponent("docs/alpha.txt"))
        let gone = try await waitUntil { await index.search("quokkaunique").isEmpty }
        XCTAssertTrue(gone, "删除事件应把条目摘掉")
        XCTAssertEqual(index.fullScanCount, 1)

        // 5) 从外面搬进来一整个目录
        let staging = dir.appendingPathComponent("staging")
        try write("wombatunique one", to: staging.appendingPathComponent("1.txt"))
        try write("wombatunique two", to: staging.appendingPathComponent("sub/2.txt"))
        try FileManager.default.moveItem(at: staging, to: root.appendingPathComponent("arrived"))
        let arrived = try await waitUntil { await index.search("wombatunique").count == 2 }
        XCTAssertTrue(arrived, "整个目录搬进来，里面的文件都应被收进索引")
        XCTAssertEqual(index.fullScanCount, 1, "全程只有启动时那一次整树扫描")
        print("WATCH-INTEGRATION fullScans=\(index.fullScanCount) incrementalPasses=\(index.incrementalPassCount)")
    }

    // MARK: 审查 F7：事件规划与扫描器对「隐藏」的判定一致，并丢弃 Filewise 自己的库文件

    func testPlannerSkipsDirectoriesCarryingTheHiddenFlagLikeTheScanner() throws {
        // ~/Library 不以「.」开头，但带 UF_HIDDEN：扫描器（.skipsHiddenFiles）整棵不进，事件规划器此前却放行
        let root = dir.appendingPathComponent("home")
        let all = ["Library/Preferences/app.plist", "Library/Application Support/x/notes.txt", "Documents/a.txt", "Documents/sub/b.txt"]
        for rel in all { try write("content \(rel)", to: root.appendingPathComponent(rel)) }
        var hidden = URLResourceValues(); hidden.isHidden = true
        var libraryURL = root.appendingPathComponent("Library")
        try libraryURL.setResourceValues(hidden)

        let scanned = Set(ContentIndexScanner.files(in: [root]).map { $0.url.path })
        XCTAssertEqual(scanned, [root.appendingPathComponent("Documents/a.txt").path, root.appendingPathComponent("Documents/sub/b.txt").path],
                       "前提：扫描器跳过带 hidden 标志的 Library")
        let planned = Set(all.compactMap { rel -> String? in
            if case .incremental(let m) = ContentIndexEventPlanner.plan(events: [ev(root.appendingPathComponent(rel).path, modified)], roots: [root]) { return m.keys.first }
            return nil
        })
        XCTAssertEqual(planned, scanned, "规划器放行的路径必须等于扫描器会索引的路径")
        // 已删除的路径（删除事件）查不到标志，照常放行：没入过库的删除是空操作，入过库的要能摘掉
        let gone = root.appendingPathComponent("Documents/deleted.txt").path
        XCTAssertEqual(ContentIndexEventPlanner.plan(events: [ev(gone, removed)], roots: [root]), .incremental([gone: removed]))
    }

    func testPlannerDropsTheIndexDatabaseFilesAndPreferencesToBreakTheSelfFeedingLoop() {
        let root = dir.appendingPathComponent("home"); let r = root.path
        let db = "\(r)/Library/Application Support/Filewise/content-index.sqlite"
        let excluded = [db, "\(r)/Library/Preferences/"]
        let noise = [db, db + "-wal", db + "-shm", db + ".migrating", "\(r)/Library/Preferences/dev.local.filewise.plist"]
        let docs = "\(r)/Documents/contract.txt"
        let plan = ContentIndexEventPlanner.plan(events: (noise + [docs]).map { ev($0, modified) }, roots: [root], excluding: excluded)
        XCTAssertEqual(plan, .incremental([docs: modified]), "库文件（含 -wal / -shm）和偏好设置的事件必须丢弃，别的不动")
        XCTAssertEqual(ContentIndexEventPlanner.plan(events: noise.map { ev($0, modified) }, roots: [root], excluding: excluded), .none)
        // 不传排除项：行为与此前一致
        if case .incremental(let m) = ContentIndexEventPlanner.plan(events: [ev(db, modified)], roots: [root]) { XCTAssertEqual(m.count, 1) } else { XCTFail() }
    }

    // MARK: 审查 F14：整树 / 增量 / prune 对路径写法保持一致

    func testSymlinkedRootIsScannedPrunedAndRemovedUnderItsRealPath() async throws {
        let real = dir.appendingPathComponent("real")
        try write("alpha one", to: real.appendingPathComponent("a.txt"))
        try write("beta two", to: real.appendingPathComponent("sub/b.txt"))
        let link = dir.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)

        // 此前：FileManager.enumerator 对符号链接的根什么也枚举不出
        let files = ContentIndexScanner.files(in: [link])
        XCTAssertEqual(Set(files.map { $0.url.path }), [real.appendingPathComponent("a.txt").path, real.appendingPathComponent("sub/b.txt").path])
        XCTAssertEqual(Set(ContentIndexPipeline.ownershipRoots([link])), [link.path, real.path], "归属判断两种写法都要认")

        let db = try makeDB("symlink.sqlite")
        var outcome = await ContentIndexPipeline.fullScan(db: db, roots: [link], isCancelled: { false }, progress: { _, _ in })
        XCTAssertEqual(outcome.indexedCount, 2)
        // 增量路径按真实路径入库的条目，prune 必须认得它属于这个根（此前用未解析的路径判断归属，永远清不掉）
        try FileManager.default.removeItem(at: real.appendingPathComponent("a.txt"))
        outcome = await ContentIndexPipeline.fullScan(db: db, roots: [link], isCancelled: { false }, progress: { _, _ in })
        XCTAssertEqual(outcome.indexedCount, 1, "文件删了，下一轮整树扫描要把它从库里清掉")
        let rows = try await db.search("alpha", limit: 5); XCTAssertTrue(rows.isEmpty)

        // 移除根：两种写法下的条目都删
        for path in ContentIndexPipeline.ownershipRoots([link]) { try await db.removeUnder(root: path) }
        let left = try await db.count(); XCTAssertEqual(left, 0)
    }

    func testCaseOnlyRenameReplacesTheStaleRowInsteadOfLeavingTwoResults() async throws {
        let root = dir.appendingPathComponent("case")
        let upper = root.appendingPathComponent("Report.txt"), lower = root.appendingPathComponent("report.txt")
        try write("quarterly figures", to: upper)
        // 前提：这块卷对大小写不敏感（默认 APFS）；大小写敏感的卷上不存在这个问题
        guard FileManager.default.fileExists(atPath: lower.path) else { throw XCTSkip("卷是大小写敏感的") }
        let db = try makeDB("case.sqlite")
        _ = await ContentIndexPipeline.applyIncremental([upper.path: created], db: db)
        var rows = try await db.search("quarterly", limit: 5); XCTAssertEqual(rows.map(\.path), [upper.path])

        try FileManager.default.moveItem(at: upper, to: root.appendingPathComponent("tmp-rename.txt"))
        try FileManager.default.moveItem(at: root.appendingPathComponent("tmp-rename.txt"), to: lower)
        // FSEvents 对只改大小写的重命名：旧写法和新写法各一个事件；旧写法的路径在这种卷上照样「存在」
        let result = await ContentIndexPipeline.applyIncremental([upper.path: renamed, lower.path: renamed], db: db)
        XCTAssertNil(result.error)
        rows = try await db.search("quarterly", limit: 5)
        XCTAssertEqual(rows.map(\.path), [lower.path], "只剩磁盘上的真实写法，不能出现旧写法的陈旧条目")
        let ok = try await db.integrityCheck(); XCTAssertTrue(ok)

        // 只来了旧写法的事件（新写法的事件被合并掉）：同样按真实写法收进来
        try FileManager.default.moveItem(at: lower, to: root.appendingPathComponent("tmp2.txt"))
        try FileManager.default.moveItem(at: root.appendingPathComponent("tmp2.txt"), to: upper)
        _ = await ContentIndexPipeline.applyIncremental([lower.path: renamed], db: db)
        rows = try await db.search("quarterly", limit: 5)
        XCTAssertEqual(rows.map(\.path), [upper.path])
    }

    func testSymlinkedFileIsIndexedUnderTheLinkPathLikeTheScannerDoes() async throws {
        // canonicalPathKey 不跟随文件符号链接：增量路径对链接文件的处理必须与扫描器一致（按链接自己的路径入库）
        let root = dir.appendingPathComponent("links")
        let target = dir.appendingPathComponent("outside/target.txt")
        try write("pelican content", to: target)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let link = root.appendingPathComponent("shortcut.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let scanDB = try makeDB("link-scan.sqlite")
        _ = await ContentIndexPipeline.fullScan(db: scanDB, roots: [root], isCancelled: { false }, progress: { _, _ in })
        let incDB = try makeDB("link-inc.sqlite")
        _ = await ContentIndexPipeline.applyIncremental([link.path: created], db: incDB)
        // 按文件名搜（符号链接文件的正文抽取不跟随链接，整树和增量一样，都只靠文件名命中）
        let scanned = try await scanDB.search("shortcut", limit: 5).map(\.path)
        let incremental = try await incDB.search("shortcut", limit: 5).map(\.path)
        XCTAssertEqual(scanned, [link.path], "整树扫描：符号链接文件按链接自己的路径入库")
        XCTAssertEqual(incremental, scanned, "增量与整树对符号链接文件落在同一个键上")
    }

    // MARK: 取消传播（审查 F1 / F2）：关索引 / 清除数据之后，在飞的增量批次不能再往库里写

    /// 在被监视的根之外造一个「大目录」：一个目录到达事件就能让增量批次逐个抽取、入库几千个文件，批次足够长。
    private func makeDropDirectory(files: Int) throws -> URL {
        let drop = dir.appendingPathComponent("drop")
        let body = (0..<400).map { "w\($0)" }.joined(separator: " ")
        for i in 0..<files { try write("doc\(i) \(body) tail\(i)", to: drop.appendingPathComponent("d\(i % 20)/f\(i).txt")) }
        return drop
    }

    @MainActor
    private func startIndexWithRunningBatch(files: Int, dbName: String) async throws -> (ContentIndex, ContentIndexDatabase, Int) {
        let watched = dir.appendingPathComponent("watched")
        try FileManager.default.createDirectory(at: watched, withIntermediateDirectories: true)
        let drop = try makeDropDirectory(files: files)
        let index = ContentIndex(databaseURL: dir.appendingPathComponent(dbName), defaults: InMemoryDefaults(), roots: [watched])
        index.setEnabled(true)
        let scanned = try await waitUntil { index.fullScanCount == 1 && !index.isIndexing }
        XCTAssertTrue(scanned)
        let maybeDB = await index.ensureDatabase()
        let db = try XCTUnwrap(maybeDB)
        index.receive(.incremental([drop.path: created | isDir]))          // 2 秒去抖之后批次开跑
        let running = try await waitUntil(30) {
            guard index.incrementalPassCount == 1 else { return false }
            let n = (try? await db.count()) ?? 0
            return n > 20
        }
        XCTAssertTrue(running, "批次应已开跑并写入了第一批文件")
        let partial = try await db.count()
        XCTAssertLessThan(partial, files, "测试前提：这时批次还没做完（\(partial)/\(files)），否则测不到取消")
        return (index, db, partial)
    }

    @MainActor
    func testStopCancelsARunningIncrementalBatchAndNothingIsWrittenAfterwards() async throws {
        let files = 3_000
        let (index, db, _) = try await startIndexWithRunningBatch(files: files, dbName: "stop.sqlite")
        defer { index.stop() }
        index.stop()
        try await Task.sleep(nanoseconds: 300_000_000)      // 让正在处理的那一个文件收尾
        let atStop = try await db.count()
        try await Task.sleep(nanoseconds: 2_000_000_000)
        let later = try await db.count()
        print("CANCEL-STOP files=\(files) atStop=\(atStop) 2s-later=\(later)")
        XCTAssertEqual(later, atStop, "stop() 之后批次必须停：库行数不再增加")
        XCTAssertLessThan(later, files)
    }

    @MainActor
    func testClearStoredDataDuringARunningBatchLeavesAnEmptyIndex() async throws {
        let files = 3_000
        let (index, db, _) = try await startIndexWithRunningBatch(files: files, dbName: "clear.sqlite")
        defer { index.stop() }
        index.clearStoredData()
        let cleared = try await waitUntil(30) { ((try? await db.count()) ?? -1) == 0 }
        XCTAssertTrue(cleared, "清除之后库应为空")
        // 此前：外层任务被取消、里面的 detached 批次不受影响，clearAll 之后它又把抽取出的正文写了回去
        for _ in 0..<20 {
            try await Task.sleep(nanoseconds: 100_000_000)
            let n = try await db.count()
            XCTAssertEqual(n, 0, "clearStoredData() 之后库里不能再出现抽取出的正文")
            if n != 0 { break }
        }
        let hits = await index.search("tail7")
        XCTAssertTrue(hits.isEmpty)
    }

    func testCancelledExtractionIsNotIndexedSoTheFileIsRetriedOnTheNextPass() async throws {
        let db = try makeDB("cancelled-extract.sqlite")
        let url = dir.appendingPathComponent("root/shot.txt")
        try write("some real extracted body", to: url)
        let values = try url.resourceValues(forKeys: ContentIndexScanner.resourceKeys)
        let file = IndexedFile(url: url, size: ContentIndexScanner.size(of: values), modified: values.contentModificationDate ?? .distantPast)

        // 抽取阶段被取消：不得入库（OCR 取消后返回的是空文本 / 部分页，入库就再也不会重读）
        let task = Task.detached(priority: .utility) { () -> Bool in
            while !Task.isCancelled { try? await Task.sleep(nanoseconds: 1_000_000) }
            var budget = 0
            return (try? await ContentIndexPipeline.indexIfNeeded(file, db: db, extractBudget: &budget)) ?? true
        }
        task.cancel()
        let wrote = await task.value
        XCTAssertFalse(wrote)
        var needs = try await db.needsIndex(path: url.path, modified: file.modified, size: file.size)
        XCTAssertTrue(needs, "被取消的抽取不能让文件看起来「已经索引过」")
        let before = try await db.count(); XCTAssertEqual(before, 0)

        // 下一轮（未被取消）正常入库
        var budget = 0
        let wroteLater = try await ContentIndexPipeline.indexIfNeeded(file, db: db, extractBudget: &budget)
        XCTAssertTrue(wroteLater)
        needs = try await db.needsIndex(path: url.path, modified: file.modified, size: file.size)
        XCTAssertFalse(needs)
    }

    @MainActor
    func testIndexDatabaseInsideAWatchedRootDoesNotFeedItself() async throws {
        // 根选在家目录时，索引库在 ~/Library/Application Support/Filewise 里，库每写一次都是一个事件。
        // 这里把库直接放进被监视的根：没有排除的话「写库 → 事件 → 增量 → 写库」会每 2 秒转一圈
        let root = dir.appendingPathComponent("selfroot")
        try write("seed document", to: root.appendingPathComponent("docs/seed.txt"))
        let index = ContentIndex(databaseURL: root.appendingPathComponent("idx/content-index.sqlite"), defaults: InMemoryDefaults(), roots: [root])
        defer { index.stop() }
        index.setEnabled(true)
        let first = try await waitUntil { index.fullScanCount == 1 && !index.isIndexing && index.indexedCount == 1 }
        XCTAssertTrue(first, "整树扫描也不能把库自己的文件（.sqlite / -wal / -shm）当文档索引：只应有 seed.txt（count=\(index.indexedCount)）")

        try write("pangolinunique appears", to: root.appendingPathComponent("docs/new.txt"))
        let sawNew = try await waitUntil { await !index.search("pangolinunique").isEmpty }
        XCTAssertTrue(sawNew)
        let passes = index.incrementalPassCount
        XCTAssertGreaterThanOrEqual(passes, 1)
        try await Task.sleep(nanoseconds: 7_000_000_000)    // 足够转两三圈（FSEvents 1 s + 去抖 2 s）
        XCTAssertEqual(index.incrementalPassCount, passes, "库文件自己的写入事件必须被丢弃，不能再触发增量批次")
        XCTAssertEqual(index.fullScanCount, 1)
    }

    @MainActor
    func testEnablingTheIndexOnALegacyDatabaseMigratesItAndKeepsItsDocuments() async throws {
        let root = dir.appendingPathComponent("root")
        try write("freshfile content", to: root.appendingPathComponent("fresh.txt"))
        let dbURL = dir.appendingPathComponent("legacy-app.sqlite")
        let legacy = try LegacyContentIndexDB(url: dbURL)
        var corpus = SyntheticCorpus()
        for i in 0..<30 { try legacy.upsert(corpus.document(index: i, words: 50)) }   // 路径在 /corpus 下，不属于任何根
        legacy.checkpointAndClose()

        let defaults = InMemoryDefaults()
        let index = ContentIndex(databaseURL: dbURL, defaults: defaults, roots: [root])
        defer { index.stop() }
        index.setEnabled(true)
        let done = try await waitUntil { index.fullScanCount == 1 && !index.isIndexing && index.indexedCount == 31 }
        XCTAssertTrue(done, "迁移 + 首轮扫描后应有 30 篇旧文档 + 1 个新文件（count=\(index.indexedCount)）")
        let old = await index.search("token7")
        XCTAssertEqual(old.map(\.url.path), ["/corpus/folder-7/doc-7.txt"], "旧库里的文档迁移后照常可搜")
        let fresh = await index.search("freshfile")
        XCTAssertEqual(fresh.count, 1)
    }
}

/// 纯内存的 defaults：ContentIndex 只用 object / stringArray / set / removeObject 四个入口，全部覆盖掉，
/// 既碰不到 Filewise 自己的偏好域，也不会在 ~/Library/Preferences 里留下 plist（UserDefaults(suiteName:) 会）。
final class InMemoryDefaults: UserDefaults {
    private let lock = NSLock()
    private var storage: [String: Any] = [:]

    convenience init() { self.init(suiteName: "FilewiseInMemoryDefaults-unused")! }

    override func object(forKey defaultName: String) -> Any? { lock.lock(); defer { lock.unlock() }; return storage[defaultName] }
    override func stringArray(forKey defaultName: String) -> [String]? { object(forKey: defaultName) as? [String] }
    override func set(_ value: Any?, forKey defaultName: String) { lock.lock(); storage[defaultName] = value; lock.unlock() }
    override func set(_ value: Bool, forKey defaultName: String) { set(value as Any?, forKey: defaultName) }
    override func removeObject(forKey defaultName: String) { lock.lock(); storage[defaultName] = nil; lock.unlock() }
}
