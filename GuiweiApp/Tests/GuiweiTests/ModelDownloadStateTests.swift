import XCTest
@testable import Guiwei

/// ModelDownload（界面状态 + 取消 / 续传语义）的测试：同样只对着本地 Range 服务器和临时目录，
/// postInstall 换成记录器，绝不触发真实模型的 reset / warmup。
@MainActor
final class ModelDownloadStateTests: XCTestCase {
    private var server: RangeTestServer!
    private var dir: URL!
    private var telemetryWasEnabled = true

    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _urls: [URL] = []
        func add(_ u: URL) { lock.lock(); _urls.append(u); lock.unlock() }
        var urls: [URL] { lock.lock(); defer { lock.unlock() }; return _urls }
    }

    override func setUpWithError() throws {
        telemetryWasEnabled = Telemetry.isEnabled
        Telemetry.isEnabled = false
        do { server = try RangeTestServer() } catch { throw XCTSkip("没有可用的 python3，跳过：\(error)") }
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("FilewiseDownloadStateTests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        Telemetry.isEnabled = telemetryWasEnabled
        server?.stop()
        if let dir { try? FileManager.default.removeItem(at: dir) }
    }

    private func make(paths: [String] = ["/file/a"], sha: String, needBytes: Int64 = 1_000, recorder: Recorder = Recorder())
        -> (ModelDownload, ModelDownload.Spec, Recorder) {
        let dl = ModelDownload()
        dl.fetchConfig = ModelFetcher.Config(retryDelays: [0.05, 0.05, 0.05], idleTimeout: 15)
        dl.postInstall = { url in recorder.add(url) }
        let spec = ModelDownload.Spec(urls: paths.map { server.url($0) }, sha256: sha,
                                      targetPath: dir.appendingPathComponent("models/model.gguf").path,
                                      needBytes: needBytes, label: "test")
        return (dl, spec, recorder)
    }

    private func waitUntil(_ dl: ModelDownload, timeout: TimeInterval = 20, _ done: (ModelDownload.State) -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !done(dl.state) && Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(done(dl.state), "等待状态超时，当前 \(dl.state)")
    }

    private func isTerminal(_ s: ModelDownload.State) -> Bool {
        switch s { case .done, .failed: return true; default: return false }
    }

    func testStartDownloadsInstallsAndRunsPostInstall() async throws {
        let info = try await server.info()
        let (dl, spec, recorder) = make(sha: info.sha256)
        dl.start(spec)
        if case .downloading = dl.state {} else { XCTFail("start 之后应立即进入 downloading，实际 \(dl.state)") }
        try await waitUntil(dl, isTerminal)
        XCTAssertEqual(dl.state, .done)
        XCTAssertTrue(dl.present)
        XCTAssertEqual(try RangeTestServer.sha256(of: URL(fileURLWithPath: spec.targetPath)), info.sha256)
        XCTAssertEqual(recorder.urls.map(\.path), [spec.targetPath])
        XCTAssertEqual(dl.downloadedMB, info.size / 1_000_000)
    }

    func testCancelAfterCompletionDoesNotResetDoneState() async throws {
        let info = try await server.info()
        let (dl, spec, _) = make(sha: info.sha256)
        dl.start(spec)
        try await waitUntil(dl, isTerminal)
        dl.cancel()
        XCTAssertEqual(dl.state, .done, "已经下完再点取消（竞态）不能把状态抹成 idle")
    }

    func testCancelDiscardsPartialAndImmediateRestartIsClean() async throws {
        try await server.control(["size": "6000000", "slow": "0.03"])
        let info = try await server.info()
        let (dl, spec, _) = make(sha: info.sha256)
        dl.start(spec)
        try await waitUntil(dl) { if case .downloading(let f) = $0 { return f > 0 }; return false }
        dl.cancel()
        XCTAssertEqual(dl.state, .idle, "取消立刻回到 idle")

        // 取消后马上重新开始：新一轮要等上一轮彻底收尾（丢半成品）后再起，且最终文件完好
        try await server.control(["slow": "0", "reset_log": "1"])
        dl.start(spec)
        try await waitUntil(dl, isTerminal)
        XCTAssertEqual(dl.state, .done)
        XCTAssertEqual(try RangeTestServer.sha256(of: URL(fileURLWithPath: spec.targetPath)), info.sha256)
        let hits = try await server.fileHits()
        XCTAssertNil(hits.first?.range, "用户取消会丢半成品，重新开始是全新下载")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("models/.partial").path))
    }

    func testFailureKeepsPartialAndResumeInterruptedFinishesIt() async throws {
        let info = try await server.info()
        let (dl, spec, recorder) = make(sha: info.sha256)
        XCTAssertFalse(ModelDownload.hasUnfinishedPartial(spec))
        // 服务器发完 1 MB 先挂起连接，等引擎确认收下再放行掐断：半成品至少有 1 字节，不赌 CFNetwork 在 FIN 前交付了多少
        try await server.control(["drop_after": "1000000", "drop_times": "1", "fail503_resume": "50", "hold": "1"])
        let partialReq = ModelFetchRequest(urls: spec.urls, sha256: spec.sha256, targetURL: URL(fileURLWithPath: spec.targetPath))
        dl.start(spec)
        let confirmed = try await server.driveHeldConnections(partialBytes: { partialReq.partialBytes }, finished: { isTerminal(dl.state) })
        XCTAssertTrue(confirmed, "引擎没有在限时内确认收下被掐断连接的字节，造不出半成品")
        try await waitUntil(dl, isTerminal)
        guard case .failed = dl.state else { return XCTFail("期望 failed，实际 \(dl.state)") }
        XCTAssertTrue(ModelDownload.hasUnfinishedPartial(spec), "失败（断网）后半成品留着")
        let left = Int(partialReq.partialBytes)
        XCTAssertGreaterThan(left, 0)
        XCTAssertTrue(recorder.urls.isEmpty)

        // 「下次启动」：自动续传
        try await server.control(["fail503": "0", "fail503_resume": "0", "drop_after": "none", "drop_times": "0", "hold": "0", "reset_log": "1"])
        let (dl2, _, _) = make(sha: info.sha256, recorder: recorder)
        dl2.resumeInterruptedIfAny(spec)
        try await waitUntil(dl2, isTerminal)
        XCTAssertEqual(dl2.state, .done)
        XCTAssertEqual(try RangeTestServer.sha256(of: URL(fileURLWithPath: spec.targetPath)), info.sha256)
        let hits = try await server.fileHits()
        XCTAssertEqual(hits.first?.rangeStart, left)
        XCTAssertEqual(recorder.urls.count, 1)
        XCTAssertFalse(ModelDownload.hasUnfinishedPartial(spec))
    }

    func testVerifiedInstallOfThe3BCleansOrphansButNotBystanders() async throws {
        let info = try await server.info()
        let models = dir.appendingPathComponent("models", isDirectory: true)
        try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
        for name in LegacyModelCleanup.orphanNames + ["bystander.gguf"] { try Data("old".utf8).write(to: models.appendingPathComponent(name)) }
        let dl = ModelDownload()
        dl.fetchConfig = ModelFetcher.Config(retryDelays: [0.05], idleTimeout: 15)
        dl.postInstall = { _ in }
        let spec = ModelDownload.Spec(urls: [server.url("/file/a")], sha256: info.sha256,
                                      targetPath: models.appendingPathComponent(LegacyModelCleanup.defaultName).path,
                                      needBytes: 1_000, label: "test")
        dl.start(spec)
        try await waitUntil(dl, isTerminal)
        XCTAssertEqual(dl.state, .done)
        let left = Set(try FileManager.default.contentsOfDirectory(atPath: models.path))
        XCTAssertEqual(left, [LegacyModelCleanup.defaultName, "bystander.gguf"], "校验落地后孤儿被清，别的文件原样")
    }

    func testFailedOrCancelledDownloadNeverTouchesOrphans() async throws {
        let models = dir.appendingPathComponent("models", isDirectory: true)
        try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
        for name in LegacyModelCleanup.orphanNames { try Data("old".utf8).write(to: models.appendingPathComponent(name)) }
        let dl = ModelDownload()
        dl.fetchConfig = ModelFetcher.Config(retryDelays: [0.05], idleTimeout: 15)
        dl.postInstall = { _ in }
        let spec = ModelDownload.Spec(urls: [server.url("/file/a")], sha256: String(repeating: "0", count: 64),   // 校验必不过
                                      targetPath: models.appendingPathComponent(LegacyModelCleanup.defaultName).path,
                                      needBytes: 1_000, label: "test")
        dl.start(spec)
        try await waitUntil(dl, isTerminal)
        guard case .failed = dl.state else { return XCTFail("期望 failed，实际 \(dl.state)") }
        XCTAssertTrue(FileManager.default.fileExists(atPath: models.appendingPathComponent("Qwen3-1.7B-Q4_K_M.gguf").path), "新模型没装成，旧档是唯一能用的，不能删")
        XCTAssertTrue(FileManager.default.fileExists(atPath: models.appendingPathComponent("qwen2.5-0.5b-instruct-q4_k_m.gguf").path))
    }

    func testResumeInterruptedDoesNothingWithoutPartial() async throws {
        let info = try await server.info()
        let (dl, spec, _) = make(sha: info.sha256)
        dl.resumeInterruptedIfAny(spec)
        XCTAssertEqual(dl.state, .idle)
        let hits = try await server.hits()
        XCTAssertTrue(hits.isEmpty)
    }

    func testDiskPrecheckCountsExistingPartialAndFailsBeforeAnyRequest() async throws {
        let info = try await server.info()
        let (dl, spec, _) = make(sha: info.sha256, needBytes: Int64.max / 2)
        dl.start(spec)
        guard case .failed = dl.state else { return XCTFail("磁盘不足应同步失败，实际 \(dl.state)") }
        let hits = try await server.hits()
        XCTAssertTrue(hits.isEmpty, "预检失败不发任何请求")
    }

    func testAlreadyPresentTargetShortCircuits() async throws {
        let info = try await server.info()
        let (dl, spec, _) = make(sha: info.sha256)
        try FileManager.default.createDirectory(atPath: dir.appendingPathComponent("models").path, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: URL(fileURLWithPath: spec.targetPath))
        dl.start(spec)
        XCTAssertEqual(dl.state, .done)
        let hits = try await server.hits()
        XCTAssertTrue(hits.isEmpty)
    }
}
