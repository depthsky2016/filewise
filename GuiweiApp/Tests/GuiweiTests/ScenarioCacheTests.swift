import XCTest
@testable import Guiwei
import FilewiseCore

// v0.7.4 F02：场景识别缓存。键含文件指纹（大小 + 修改时间）+ 语言 + 模型；
// 场景卡 / 「AI 起个好名字」/ 整理本夹共用；采纳改名后用旧结果迁移到新 URL；容量有界。
// 计算体全程注入替身，不碰抽取 / 模型；FILEWISE_HOME 指向临时目录，不碰真实数据。
final class ScenarioCacheTests: XCTestCase {
    private var telemetryWasEnabled = true
    var home: URL!
    var workDir: URL!

    override func setUpWithError() throws {
        // 遥测关掉：scenarioDetected / flow_result(model_load) 都会真发到生产遥测（TelemetryFrictionEventsTests 同款约定），测试绝不外发
        telemetryWasEnabled = Telemetry.isEnabled
        Telemetry.isEnabled = false
        home = FileManager.default.temporaryDirectory.appendingPathComponent("ScenarioCacheTests-" + UUID().uuidString)
        workDir = home.appendingPathComponent("files")
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        setenv("FILEWISE_HOME", home.path, 1)
    }

    override func tearDownWithError() throws {
        Telemetry.isEnabled = telemetryWasEnabled
        unsetenv("FILEWISE_HOME")
        try? FileManager.default.removeItem(at: home)
    }

    /// 线程安全的调用记录
    final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var urls: [URL] = []
        private var downloads: [Bool] = []
        func record(_ url: URL, allowDownload: Bool) { lock.lock(); urls.append(url); downloads.append(allowDownload); lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return urls.count }
        func count(for url: URL) -> Int { lock.lock(); defer { lock.unlock() }; return urls.filter { $0 == url }.count }
        var lastAllowedDownload: Bool? { lock.lock(); defer { lock.unlock() }; return downloads.last }
    }

    static func analysis(_ tag: String, src: String = "text") -> ScenarioAnalysis {
        var m = ScenarioMatch(kind: .document, conf: .high)
        m.recognized = "识别：" + tag; m.base = "主体-" + tag; m.renameReady = true
        return ScenarioAnalysis(text: "正文-" + tag + " 足够长的正文内容", src: src, match: m)
    }

    @MainActor
    private func makeCache(capacity: Int = 400, calls: Calls, delayNs: UInt64 = 0, src: String = "text") -> ScenarioCache {
        ScenarioCache(capacity: capacity, compute: { url, _, allowDownload in
            calls.record(url, allowDownload: allowDownload)
            if delayNs > 0 { try? await Task.sleep(nanoseconds: delayNs) }
            return Self.analysis(url.lastPathComponent + "#\(calls.count(for: url))", src: src)
        })
    }

    private func makeFile(_ name: String, bytes: Int = 100) throws -> URL {
        let url = workDir.appendingPathComponent(name)
        try Data(repeating: 0x61, count: bytes).write(to: url)
        return url
    }

    private func setMtime(_ url: URL, _ date: Date) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    // MARK: 命中 / 失效

    @MainActor
    func testSecondLookupHitsCacheWithoutComputing() async throws {
        let calls = Calls()
        let cache = makeCache(calls: calls)
        let url = try makeFile("a.txt")
        let first = await cache.analysis(for: url, model: "m")
        let second = await cache.analysis(for: url, model: "m")
        XCTAssertNotNil(first)
        XCTAssertEqual(first?.text, second?.text)
        XCTAssertEqual(calls.count, 1, "第二次必须命中缓存")
        XCTAssertNotNil(cache.peek(url, model: "m"))
        XCTAssertEqual(calls.count, 1, "peek 绝不触发计算")
    }

    @MainActor
    func testPeekOfUnknownFileIsNilAndNeverComputes() throws {
        let calls = Calls()
        let cache = makeCache(calls: calls)
        XCTAssertNil(cache.peek(try makeFile("never.txt"), model: "m"))
        XCTAssertNil(cache.peek(workDir.appendingPathComponent("不存在.txt"), model: "m"))
        XCTAssertEqual(calls.count, 0)
    }

    @MainActor
    func testModificationTimeChangeInvalidates() async throws {
        let calls = Calls()
        let cache = makeCache(calls: calls)
        let url = try makeFile("b.txt")
        _ = await cache.analysis(for: url, model: "m")
        try setMtime(url, Date().addingTimeInterval(3600))   // 内容长度不变、只改修改时间
        XCTAssertNil(cache.peek(url, model: "m"), "修改时间变了，旧结果不能再命中")
        _ = await cache.analysis(for: url, model: "m")
        XCTAssertEqual(calls.count, 2, "mtime 变化后必须重算")
        _ = await cache.analysis(for: url, model: "m")
        XCTAssertEqual(calls.count, 2, "重算之后又命中")
    }

    @MainActor
    func testSizeChangeInvalidates() async throws {
        let calls = Calls()
        let cache = makeCache(calls: calls)
        let url = try makeFile("c.txt", bytes: 100)
        _ = await cache.analysis(for: url, model: "m")
        let mtime = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)
        try Data(repeating: 0x62, count: 250).write(to: url)
        try setMtime(url, mtime)   // 把 mtime 还原：只剩大小不同
        XCTAssertNil(cache.peek(url, model: "m"), "大小变了，旧结果不能再命中")
        _ = await cache.analysis(for: url, model: "m")
        XCTAssertEqual(calls.count, 2)
    }

    @MainActor
    func testModelChangeInvalidates() async throws {
        let calls = Calls()
        let cache = makeCache(calls: calls)
        let url = try makeFile("d.txt")
        _ = await cache.analysis(for: url, model: "model-A")
        _ = await cache.analysis(for: url, model: "model-B")
        XCTAssertEqual(calls.count, 2, "模型名不同不能共用结果")
        XCTAssertNotNil(cache.peek(url, model: "model-B"))
    }

    func testContextDistinguishesLanguageAndModel() {
        XCTAssertNotEqual(ScenarioCache.Context(language: "zh-Hans", model: "m", backend: 0), ScenarioCache.Context(language: "en", model: "m", backend: 0),
                          "界面语言不同，识别结果里的文案不同，不能共用")
        XCTAssertEqual(ScenarioCache.Context(language: "en", model: "m", backend: 0), ScenarioCache.Context(language: "en", model: "m", backend: 0))
        XCTAssertNotEqual(ScenarioCache.Context(language: "en", model: "m", backend: 0), ScenarioCache.Context(language: "en", model: "m", backend: 1),
                          "推理后端换代，旧结果不能共用")
        XCTAssertEqual(ScenarioCache.Context.current(model: "x").language, Loc.shared.language)
        XCTAssertEqual(ScenarioCache.Context.current(model: "x").backend, InferenceBackend.epoch)
    }

    func testFileStampIsStableAcrossRenameAndChangesOnEdit() throws {
        let url = try makeFile("stamp.txt")
        let before = try XCTUnwrap(FileStamp.of(url))
        let renamed = workDir.appendingPathComponent("stamp-renamed.txt")
        try FileManager.default.moveItem(at: url, to: renamed)
        XCTAssertEqual(FileStamp.of(renamed), before, "重命名不改变指纹")
        try Data("changed".utf8).write(to: renamed)
        XCTAssertNotEqual(FileStamp.of(renamed), before, "内容改动必须改变指纹")
        XCTAssertNil(FileStamp.of(workDir.appendingPathComponent("不存在")))
    }

    @MainActor
    func testMissingFileIsNotCached() async throws {
        let calls = Calls()
        let cache = makeCache(calls: calls)
        let ghost = workDir.appendingPathComponent("ghost.txt")
        _ = await cache.analysis(for: ghost, model: "m")
        _ = await cache.analysis(for: ghost, model: "m")
        XCTAssertEqual(calls.count, 2, "文件已不在、没有指纹可挂，不缓存")
        XCTAssertEqual(cache.count, 0)
    }

    // MARK: 推理后端换代（审查 F3）

    @MainActor
    func testBackendChangeInvalidatesCachedResults() async throws {
        let calls = Calls()
        let cache = makeCache(calls: calls)
        let url = try makeFile("backend.txt")
        _ = await cache.analysis(for: url, model: "m")
        XCTAssertNotNil(cache.peek(url, model: "m"))
        // 3B 下载落地（postInstall → LocalLLM.reset）、Ollama 起来了……：后端换代，没模型时算出的结果不能继续命中
        await LocalLLM.shared.reset()
        XCTAssertNil(cache.peek(url, model: "m"), "后端换代之后旧结果必须失效")
        _ = await cache.analysis(for: url, model: "m")
        XCTAssertEqual(calls.count, 2, "换代后重算一次")
        _ = await cache.analysis(for: url, model: "m")
        XCTAssertEqual(calls.count, 2, "重算之后又命中")
    }

    @MainActor
    func testOllamaReachabilityFlipBumpsTheBackendEpochButSteadyStateDoesNot() {
        let wasUp = Namer.cachedOllamaUp, wasProbe = Namer.lastProbe
        defer { Namer.cachedOllamaUp = wasUp; Namer.lastProbe = wasProbe }
        Namer.recordProbe(false)
        let base = InferenceBackend.epoch
        Namer.recordProbe(false)
        XCTAssertEqual(InferenceBackend.epoch, base, "可达性没变不换代")
        Namer.recordProbe(true)
        XCTAssertEqual(InferenceBackend.epoch, base + 1, "不可达 → 可达 = 后端换代")
        Namer.recordProbe(true)
        XCTAssertEqual(InferenceBackend.epoch, base + 1)
        Namer.recordProbe(false)
        XCTAssertEqual(InferenceBackend.epoch, base + 2, "可达 → 不可达也是")
    }

    @MainActor
    func testExplicitRefreshRecomputesOnlyResultsThatLackedTheModelSlot() async throws {
        let calls = Calls()
        // 第一次算出来「模型槽没拿到值」（比如首启 3B 还在下载），之后的计算拿到了
        let cache = ScenarioCache(compute: { url, _, allowDownload in
            calls.record(url, allowDownload: allowDownload)
            var a = Self.analysis("v\(calls.count(for: url))")
            a.modelSlotMissing = calls.count(for: url) == 1
            return a
        })
        let url = try makeFile("slot.txt")
        let first = await cache.analysis(for: url, model: "m")
        XCTAssertEqual(first?.modelSlotMissing, true)
        _ = await cache.analysis(for: url, model: "m")
        XCTAssertEqual(calls.count, 1, "普通读取（场景卡 / 预读）照常命中缓存")
        let refreshed = await cache.analysis(for: url, model: "m", refreshIfModelSlotMissing: true)
        XCTAssertEqual(calls.count, 2, "显式入口：缓存里的结果当时没用上模型，重算")
        XCTAssertEqual(refreshed?.modelSlotMissing, false)
        _ = await cache.analysis(for: url, model: "m", refreshIfModelSlotMissing: true)
        XCTAssertEqual(calls.count, 2, "拿到模型槽的结果不再重算")
        XCTAssertNil(cache.peek(workDir.appendingPathComponent("never.txt"), model: "m"))
    }

    func testModelSlotProbeIsSeenThroughTheTaskLocalOnlyInsideItsScope() async {
        XCTAssertNil(ModelSlotProbe.current)
        let probe = ModelSlotProbe()
        await ModelSlotProbe.$current.withValue(probe) {
            await Task.yield()
            ModelSlotProbe.current?.recordMiss()
        }
        XCTAssertTrue(probe.missed)
        XCTAssertNil(ModelSlotProbe.current)
        XCTAssertFalse(ModelSlotProbe().missed)
    }

    // MARK: 迁移

    @MainActor
    func testMigrateMovesResultToNewURLAfterRename() async throws {
        let calls = Calls()
        let cache = makeCache(calls: calls)
        let old = try makeFile("old-name.txt")
        let first = await cache.analysis(for: old, model: "m")
        let new = workDir.appendingPathComponent("新名字.txt")
        try FileManager.default.moveItem(at: old, to: new)
        cache.migrate(from: old, to: new)
        XCTAssertNil(cache.peek(old, model: "m"))
        let migrated = await cache.analysis(for: new, model: "m")
        XCTAssertEqual(calls.count, 1, "迁移后新 URL 直接命中，不再整条重算")
        XCTAssertEqual(migrated?.text, first?.text)
        XCTAssertEqual(cache.count, 1, "旧键必须删掉，不留残影")
    }

    @MainActor
    func testMigrateRefusesWhenFileChangedAfterRename() async throws {
        let calls = Calls()
        let cache = makeCache(calls: calls)
        let old = try makeFile("e-old.txt")
        _ = await cache.analysis(for: old, model: "m")
        let new = workDir.appendingPathComponent("e-new.txt")
        try FileManager.default.moveItem(at: old, to: new)
        try Data("edited after rename, different size".utf8).write(to: new)
        cache.migrate(from: old, to: new)
        XCTAssertNil(cache.peek(new, model: "m"), "指纹对不上不迁，免得给被改过的文件挂上旧结果")
        XCTAssertEqual(cache.count, 0)
    }

    @MainActor
    func testMigrateIgnoresUnknownSourceAndSelfMove() async throws {
        let calls = Calls()
        let cache = makeCache(calls: calls)
        let a = try makeFile("f-a.txt")
        _ = await cache.analysis(for: a, model: "m")
        cache.migrate(from: workDir.appendingPathComponent("没缓存过.txt"), to: a)
        cache.migrate(from: a, to: a)
        XCTAssertNotNil(cache.peek(a, model: "m"), "自己迁自己、迁入未知来源都不能伤到已有结果")
        XCTAssertEqual(cache.count, 1)
    }

    // MARK: 同文件并发合并

    @MainActor
    func testConcurrentRequestsForSameFileShareOneComputation() async throws {
        let calls = Calls()
        let cache = makeCache(calls: calls, delayNs: 120_000_000)
        let url = try makeFile("g.txt")
        let texts = await withTaskGroup(of: String?.self, returning: [String?].self) { group in
            for _ in 0..<6 { group.addTask { await cache.analysis(for: url, model: "m")?.text } }
            var out: [String?] = []
            for await t in group { out.append(t) }
            return out
        }
        XCTAssertEqual(calls.count, 1, "6 个并发请求同一个文件，只该算 1 次")
        XCTAssertEqual(Set(texts.compactMap { $0 }).count, 1, "所有等待者拿到同一份结果")
        XCTAssertEqual(texts.compactMap { $0 }.count, 6)
        XCTAssertEqual(cache.inFlightCount, 0, "算完要清掉在途记录")
    }

    @MainActor
    func testDifferentFilesComputeIndependently() async throws {
        let calls = Calls()
        let cache = makeCache(calls: calls, delayNs: 30_000_000)
        let urls = try (0..<4).map { try makeFile("h\($0).txt") }
        await withTaskGroup(of: Void.self) { group in
            for u in urls { group.addTask { _ = await cache.analysis(for: u, model: "m") } }
        }
        XCTAssertEqual(calls.count, 4)
        XCTAssertEqual(cache.count, 4)
    }

    // MARK: 容量与淘汰

    @MainActor
    func testEvictionKeepsRecentlyUsedAndStaysWithinCapacity() async throws {
        let calls = Calls()
        let cache = makeCache(capacity: 4, calls: calls)
        let urls = try (0..<5).map { try makeFile("i\($0).txt") }
        for u in urls.prefix(4) { _ = await cache.analysis(for: u, model: "m") }
        _ = cache.peek(urls[0], model: "m")                     // 刚用过 i0：最近使用，不该先被淘汰
        _ = await cache.analysis(for: urls[4], model: "m")      // 第 5 条：超容量，淘汰到 3/4
        XCTAssertLessThanOrEqual(cache.count, 4)
        XCTAssertEqual(cache.count, 3)
        XCTAssertNotNil(cache.peek(urls[0], model: "m"), "最近用过的留下")
        XCTAssertNotNil(cache.peek(urls[4], model: "m"), "刚写入的留下")
        XCTAssertNil(cache.peek(urls[1], model: "m"), "最久没用的先走")
    }

    @MainActor
    func testCapacityHoldsUnderManyInsertions() async throws {
        let calls = Calls()
        let cache = makeCache(capacity: 20, calls: calls)
        for n in 0..<200 { _ = await cache.analysis(for: try makeFile("many\(n).txt"), model: "m") }
        XCTAssertLessThanOrEqual(cache.count, 20)
        XCTAssertGreaterThan(cache.count, 10)
    }

    // MARK: 云盘在线文件

    @MainActor
    func testCachedOnlineResultIsBypassedWhenUserAsksToDownload() async throws {
        let calls = Calls()
        let cache = makeCache(calls: calls, src: "online")
        let url = try makeFile("cloud.txt")
        _ = await cache.analysis(for: url, model: "m")
        XCTAssertNotNil(cache.peek(url, model: "m"), "普通请求照常命中「在线文件」结果")
        XCTAssertNil(cache.peek(url, model: "m", allowDownload: true), "用户要下载后读时，不能拿未下载的旧结果凑合")
        _ = await cache.analysis(for: url, model: "m", allowDownload: true)
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(calls.lastAllowedDownload, true)
    }

    @MainActor
    func testLateOnlineResultNeverOverwritesReadResultForSameFingerprint() async throws {
        // 普通请求（不下载）先发、算得慢，结果是「在线文件」；随后用户要求下载后读，算得快、读到了正文。
        // 慢的那个后到达，不能把读到正文的结果顶掉。
        let url = try makeFile("mixed.txt")
        let cache = ScenarioCache(compute: { _, _, allowDownload in
            if allowDownload { return Self.analysis("downloaded", src: "text") }
            try? await Task.sleep(nanoseconds: 200_000_000)
            return Self.analysis("placeholder", src: "online")
        })
        async let slow = cache.analysis(for: url, model: "m")
        try await Task.sleep(nanoseconds: 30_000_000)   // 让不下载的那次先进入「在算」
        let fast = await cache.analysis(for: url, model: "m", allowDownload: true)
        XCTAssertEqual(fast?.src, "text")
        let late = await slow
        XCTAssertEqual(late?.src, "online", "慢的调用方自己仍拿到自己的结果")
        XCTAssertEqual(cache.peek(url, model: "m")?.src, "text", "缓存里留下读到正文的那份")
    }

    // MARK: 埋点只报一次

    @MainActor
    func testClaimReportIsOncePerEntryAndSurvivesMigration() async throws {
        let calls = Calls()
        let cache = makeCache(calls: calls)
        let old = try makeFile("r-old.txt")
        XCTAssertFalse(cache.claimReport(old), "没有缓存项就没有可上报的")
        _ = await cache.analysis(for: old, model: "m")
        XCTAssertTrue(cache.claimReport(old), "第一次被消费：上报")
        XCTAssertFalse(cache.claimReport(old), "同一条缓存项不再重复上报")
        _ = cache.peek(old, model: "m")
        XCTAssertFalse(cache.claimReport(old))
        let new = workDir.appendingPathComponent("r-new.txt")
        try FileManager.default.moveItem(at: old, to: new)
        cache.migrate(from: old, to: new)
        XCTAssertFalse(cache.claimReport(new), "改名后迁移过去的结果不当成新识别，不重复上报")
    }

    // MARK: Core.propose 复用缓存的分析结果

    func testProposeUsesProvidedAnalysisWithoutReextracting() async throws {
        // 文件根本不存在：若 propose 自己重抽取，会得到「内容为空」；用传入的分析结果则直接出建议名
        let ghost = workDir.appendingPathComponent("IMG_0001.txt")
        var m = ScenarioMatch(kind: .invoice, conf: .high)
        m.recognized = "报销发票"; m.base = "测试公司_发票"; m.datePrefix = "2026-09-18"; m.renameReady = true; m.signalStrength = 2
        let analysis = ScenarioAnalysis(text: "发票内容 足够长的正文 12345678", src: "pdf-text", match: m)
        let p = await Core.propose(ghost, model: "m", analysis: analysis)
        XCTAssertTrue(p.changed, "应直接用传入的识别结果出建议名：\(p.reason)")
        XCTAssertTrue(p.newName.contains("测试公司_发票"))
        XCTAssertTrue(p.newName.hasSuffix(".txt"))
        XCTAssertEqual(p.reason, "报销发票")
    }

    func testProposeKeepsEarlyExitsForAnalysisOnlineEmptyAndGarbled() async throws {
        let ghost = workDir.appendingPathComponent("x.pdf")
        var m = ScenarioMatch(kind: .invoice, conf: .high)
        m.base = "不该被采用"; m.renameReady = true; m.signalStrength = 2
        for (text, src, label) in [("", "online", "在线文件"), ("ab", "text", "内容为空"), (String(repeating: "\u{FFFD}", count: 30) + "正文正文正文", "text", "乱码")] {
            let p = await Core.propose(ghost, model: "m", analysis: ScenarioAnalysis(text: text, src: src, match: m))
            XCTAssertFalse(p.changed, "\(label)：早退判断必须与不走缓存时一致")
            XCTAssertEqual(p.newName, "x.pdf")
        }
    }

    // MARK: 改名 / 移动成功后迁移缓存（BrowserState.pushUndo）

    @MainActor
    func testPushUndoMigratesCacheForRenameAndMoveButNotCopyOrTrash() async throws {
        let calls = Calls()
        let s = BrowserState()
        s.scenarioStore = makeCache(calls: calls)
        func prime(_ name: String) async throws -> URL {
            let u = try makeFile(name)
            _ = await s.scenarioStore.analysis(for: u, model: s.model)
            return u
        }
        func rename(_ u: URL, to name: String) throws -> URL {
            let dst = workDir.appendingPathComponent(name)
            try FileManager.default.moveItem(at: u, to: dst)
            return dst
        }
        let a = try await prime("k-a.txt"), b = try await prime("k-b.txt")
        let a2 = try rename(a, to: "k-a-renamed.txt"), b2 = try rename(b, to: "k-b-moved.txt")
        XCTAssertTrue(s.pushUndo("重命名", kind: .rename, pairs: [(from: a, to: a2)]))
        XCTAssertTrue(s.pushUndo("移动", kind: .move, pairs: [(from: b, to: b2)]))
        XCTAssertNotNil(s.scenarioStore.peek(a2, model: s.model), "改名成功后结果迁到新 URL")
        XCTAssertNotNil(s.scenarioStore.peek(b2, model: s.model), "移动成功后结果迁到新 URL")
        XCTAssertEqual(calls.count, 2, "迁移不触发任何重算")

        // 复制：新文件，旧文件还在原位 → 不迁，旧结果不动
        let c = try await prime("k-c.txt")
        let c2 = workDir.appendingPathComponent("k-c-copy.txt")
        try FileManager.default.copyItem(at: c, to: c2)
        XCTAssertTrue(s.pushUndo("拷贝", kind: .copy, pairs: [(from: c, to: c2)]))
        XCTAssertNotNil(s.scenarioStore.peek(c, model: s.model), "复制不动原文件的缓存")
        XCTAssertNil(s.scenarioStore.peek(c2, model: s.model), "复制出来的是新文件，不继承结果")

        // 废纸篓：离开视野 → 不迁
        let d = try await prime("k-d.txt")
        let d2 = workDir.appendingPathComponent("trashed-k-d.txt")
        try FileManager.default.moveItem(at: d, to: d2)
        XCTAssertTrue(s.pushUndo("移到废纸篓", kind: .trash, pairs: [(from: d, to: d2)]))
        XCTAssertNil(s.scenarioStore.peek(d2, model: s.model))
    }
}
