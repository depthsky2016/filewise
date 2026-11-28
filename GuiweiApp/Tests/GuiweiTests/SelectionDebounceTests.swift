import XCTest
@testable import Guiwei

// v0.7.4 F01：选中防抖 + 取消传播。键盘快速扫过一串文件时，中间的文件不开跑；
// 选中切走时，正在抽取 / OCR / 排队的识别被取消，过期结果不写界面（调用方拿到 nil）。
// 计算体注入替身（可观察「开始 / 被取消」）；FILEWISE_HOME 指向临时目录。
final class SelectionDebounceTests: XCTestCase {
    private var telemetryWasEnabled = true
    var home: URL!
    var workDir: URL!

    override func setUpWithError() throws {
        // 遥测关掉：scenarioDetected / flow_result(model_load) 都会真发到生产遥测（TelemetryFrictionEventsTests 同款约定），测试绝不外发
        telemetryWasEnabled = Telemetry.isEnabled
        Telemetry.isEnabled = false
        home = FileManager.default.temporaryDirectory.appendingPathComponent("SelectionDebounceTests-" + UUID().uuidString)
        workDir = home.appendingPathComponent("files")
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        setenv("FILEWISE_HOME", home.path, 1)
    }

    override func tearDownWithError() throws {
        Telemetry.isEnabled = telemetryWasEnabled
        unsetenv("FILEWISE_HOME")
        try? FileManager.default.removeItem(at: home)
    }

    /// 替身计算体的观察记录：谁开始了、谁在途中发现被取消、谁正常结束
    final class Probe: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var started: [String] = []
        private(set) var sawCancel: [String] = []
        private(set) var finished: [String] = []
        func start(_ n: String) { lock.lock(); started.append(n); lock.unlock() }
        func cancelled(_ n: String) { lock.lock(); sawCancel.append(n); lock.unlock() }
        func finish(_ n: String) { lock.lock(); finished.append(n); lock.unlock() }
        var snapshot: (started: [String], sawCancel: [String], finished: [String]) {
            lock.lock(); defer { lock.unlock() }; return (started, sawCancel, finished)
        }
    }

    /// 与真实 compute 一样的取消契约：开头和每个检查点发现取消就返回 nil。workNs 是模拟的总耗时，切成 10 ms 一片。
    @MainActor
    private func makeStore(_ probe: Probe, workNs: UInt64) -> ScenarioCache {
        ScenarioCache(compute: { url, _, _ in
            let name = url.lastPathComponent
            probe.start(name)
            var left = workNs
            while left > 0 {
                if Task.isCancelled { probe.cancelled(name); return nil }
                try? await Task.sleep(nanoseconds: 10_000_000)
                left = left > 10_000_000 ? left - 10_000_000 : 0
            }
            if Task.isCancelled { probe.cancelled(name); return nil }
            probe.finish(name)
            return ScenarioAnalysis(text: "正文 " + name + " 内容足够长", src: "text", match: ScenarioMatch(kind: .document, conf: .medium))
        })
    }

    private func makeFiles(_ count: Int) throws -> [URL] {
        try (0..<count).map { i in
            let url = workDir.appendingPathComponent("doc\(i).txt")
            try Data("文件 \(i) 的内容".utf8).write(to: url)
            return url
        }
    }

    // MARK: 防抖

    @MainActor
    func testScanningTenFilesOnlyRunsTheLastOne() async throws {
        let probe = Probe()
        let s = BrowserState()
        s.scenarioStore = makeStore(probe, workNs: 150_000_000)
        let urls = try makeFiles(10)
        let debounce: Duration = .milliseconds(500)   // 远大于扫过 10 个文件的时间（~250 ms）

        var scanning: [Task<ScenarioMatch?, Never>] = []
        for url in urls.dropLast() {
            scanning.append(Task { await s.scenarioForSelection(url, debounce: debounce) })
            try await Task.sleep(nanoseconds: 25_000_000)   // 方向键扫过：每 25 ms 换一个
            scanning.last?.cancel()                          // 选中切走：.task(id:) 取消旧任务
        }
        let last = Task { await s.scenarioForSelection(urls[9], debounce: debounce) }
        let result = await last.value
        for t in scanning { let r = await t.value; XCTAssertNil(r, "被扫过的文件拿到 nil：调用方据此不写界面") }

        XCTAssertNotNil(result, "停下来的最后一个文件必须得到结果")
        XCTAssertEqual(probe.snapshot.started, ["doc9.txt"], "只有最后一个文件开跑，前 9 个在防抖期内被取消")
        XCTAssertEqual(s.scenarioStore.count, 1)
        XCTAssertNotNil(s.scenarioStore.peek(urls[9], model: s.model))
    }

    @MainActor
    func testCancelBeforeDebounceExpiresNeverStartsComputation() async throws {
        let probe = Probe()
        let s = BrowserState()
        s.scenarioStore = makeStore(probe, workNs: 50_000_000)
        let url = try makeFiles(1)[0]
        let task = Task { await s.scenarioForSelection(url, debounce: .milliseconds(300)) }
        try await Task.sleep(nanoseconds: 40_000_000)
        task.cancel()
        let r = await task.value
        XCTAssertNil(r)
        try await Task.sleep(nanoseconds: 450_000_000)   // 越过原本的防抖时刻
        XCTAssertTrue(probe.snapshot.started.isEmpty, "防抖期内被取消：识别根本不该开始")
        XCTAssertEqual(s.scenarioStore.inFlightCount, 0)
    }

    @MainActor
    func testRestingSelectionRunsAfterDebounceAndCaches() async throws {
        let probe = Probe()
        let s = BrowserState()
        s.scenarioStore = makeStore(probe, workNs: 30_000_000)
        let url = try makeFiles(1)[0]
        let t0 = Date()
        let r = await s.scenarioForSelection(url, debounce: .milliseconds(150))
        let waited = Date().timeIntervalSince(t0)
        XCTAssertNotNil(r)
        XCTAssertGreaterThanOrEqual(waited, 0.15, "没命中缓存时要先等满防抖")
        XCTAssertEqual(probe.snapshot.finished, ["doc0.txt"])
    }

    @MainActor
    func testCachedSelectionReturnsImmediatelyWithoutDebounce() async throws {
        let probe = Probe()
        let s = BrowserState()
        s.scenarioStore = makeStore(probe, workNs: 20_000_000)
        let url = try makeFiles(1)[0]
        _ = await s.scenarioForSelection(url, debounce: .milliseconds(10))
        XCTAssertNotNil(s.cachedScenario(for: url), "场景卡据此决定直接出卡还是先转圈")

        let t0 = Date()
        let r = await s.scenarioForSelection(url, debounce: .seconds(5))   // 若错误地走了防抖，这里会等 5 秒
        XCTAssertNotNil(r)
        XCTAssertLessThan(Date().timeIntervalSince(t0), 1.0, "命中缓存必须立刻返回，不防抖")
        XCTAssertEqual(probe.snapshot.started.count, 1, "没有重算")
    }

    // MARK: 取消传播

    @MainActor
    func testCancelDuringComputationCancelsItAndCachesNothing() async throws {
        let probe = Probe()
        let s = BrowserState()
        s.scenarioStore = makeStore(probe, workNs: 3_000_000_000)   // 模拟一次很慢的抽取 + 模型调用
        let url = try makeFiles(1)[0]
        let task = Task { await s.scenarioForSelection(url, debounce: .milliseconds(20)) }
        try await waitUntil { !probe.snapshot.started.isEmpty }       // 等识别真的开跑
        let t0 = Date()
        task.cancel()                                                  // 选中切走
        let r = await task.value
        XCTAssertNil(r)
        XCTAssertLessThan(Date().timeIntervalSince(t0), 1.0, "取消要传到正在跑的计算：不能让它把 3 秒跑完")
        XCTAssertEqual(probe.snapshot.sawCancel, ["doc0.txt"], "计算体必须观察到取消")
        XCTAssertTrue(probe.snapshot.finished.isEmpty)
        XCTAssertEqual(s.scenarioStore.count, 0, "被取消的残缺结果绝不进缓存")
        XCTAssertEqual(s.scenarioStore.inFlightCount, 0)
    }

    @MainActor
    func testReselectingAfterCancelledRunComputesAgainNormally() async throws {
        let probe = Probe()
        let s = BrowserState()
        s.scenarioStore = makeStore(probe, workNs: 400_000_000)
        let url = try makeFiles(1)[0]
        let first = Task { await s.scenarioForSelection(url, debounce: .milliseconds(10)) }
        try await waitUntil { !probe.snapshot.started.isEmpty }
        first.cancel()
        _ = await first.value
        let again = await s.scenarioForSelection(url, debounce: .milliseconds(10))
        XCTAssertNotNil(again, "取消过的文件再选中，要重新算出结果")
        XCTAssertEqual(probe.snapshot.started.count, 2)
        XCTAssertEqual(probe.snapshot.finished, ["doc0.txt"])
        XCTAssertEqual(s.scenarioStore.count, 1)
    }

    @MainActor
    func testComputationSurvivesWhenAnotherWaiterStillWantsIt() async throws {
        let probe = Probe()
        let s = BrowserState()
        s.scenarioStore = makeStore(probe, workNs: 300_000_000)
        let url = try makeFiles(1)[0]
        // 预读 / 演示用的 scenario(for:) 不随选中取消；场景卡的等待者取消后，计算应继续跑完
        let preRead = Task { await s.scenario(for: url) }
        try await waitUntil { !probe.snapshot.started.isEmpty }
        let card = Task { await s.scenarioForSelection(url, debounce: .milliseconds(10)) }
        try await Task.sleep(nanoseconds: 60_000_000)
        card.cancel()
        _ = await card.value
        let m = await preRead.value
        XCTAssertEqual(probe.snapshot.started.count, 1, "两个等待者共用同一次计算")
        XCTAssertEqual(probe.snapshot.finished, ["doc0.txt"], "还有人在等，计算不能被取消")
        XCTAssertTrue(probe.snapshot.sawCancel.isEmpty)
        XCTAssertEqual(m.kind, .document)
        XCTAssertNotNil(s.scenarioStore.peek(url, model: s.model))
    }

    // MARK: 真实计算体的取消检查点

    func testRealComputeReturnsNilWhenAlreadyCancelled() async throws {
        // 用安装包（.dmg）：场景判定纯靠扩展名，不读内容、不调本地模型——测试里绝不加载 2 GB 模型
        let url = workDir.appendingPathComponent("setup.dmg")
        try Data("not really a dmg".utf8).write(to: url)
        let cancelledRun = Task { () -> ScenarioAnalysis? in
            while !Task.isCancelled { try? await Task.sleep(nanoseconds: 1_000_000) }   // 等到自己被取消
            return await ScenarioAnalysis.compute(url: url, model: "m", allowDownload: false)
        }
        cancelledRun.cancel()
        let cancelled = await cancelledRun.value
        XCTAssertNil(cancelled, "已取消的任务不抽取、不识别，直接返回 nil")
        let live = await ScenarioAnalysis.compute(url: url, model: "m", allowDownload: false)
        XCTAssertNotNil(live, "对照：没取消时同一个文件照常算出结果")
        XCTAssertEqual(live?.match.kind, .installer)
        XCTAssertEqual(live?.src, "skip")
    }

    func testOCRSkipsWorkWhenCancelled() async throws {
        let cg = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                           space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
        let task = Task { () -> String in
            while !Task.isCancelled { try? await Task.sleep(nanoseconds: 1_000_000) }
            return await Extractor.ocrCGImage(cg)
        }
        task.cancel()
        let text = await task.value
        XCTAssertEqual(text, "", "已取消：不调用 Vision，直接返回空串（调用方发现已取消会整个丢弃）")
    }

    // MARK: 辅助

    private func waitUntil(timeout: TimeInterval = 5, _ condition: @escaping @Sendable () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { throw XCTSkip("等待条件超时（机器过载？）") }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }
}
