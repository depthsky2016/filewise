import XCTest
@testable import Guiwei
import FilewiseCore

/// 断点续传测试：全部对着本地 Python Range 服务器 + 临时目录跑，绝不访问真实模型源，
/// 也不碰真实的 ~/Library/Application Support/Filewise。
final class ModelDownloaderTests: XCTestCase {
    private var server: RangeTestServer!
    private var dir: URL!
    private var telemetryWasEnabled = true

    private final class EventLog: @unchecked Sendable {
        private let lock = NSLock()
        private var _started: [(Int, Int64)] = []
        private var _progress: [(Int64, Int64)] = []
        private var _failed: [(Int, String)] = []
        private var _verifying = 0
        var started: [(Int, Int64)] { lock.lock(); defer { lock.unlock() }; return _started }
        var progress: [(Int64, Int64)] { lock.lock(); defer { lock.unlock() }; return _progress }
        var failed: [(Int, String)] { lock.lock(); defer { lock.unlock() }; return _failed }
        var verifying: Int { lock.lock(); defer { lock.unlock() }; return _verifying }
        lazy var events = ModelFetcher.Events(
            sourceStarted: { [self] i, r in lock.lock(); _started.append((i, r)); lock.unlock() },
            progress: { [self] w, t in lock.lock(); _progress.append((w, t)); lock.unlock() },
            verifying: { [self] in lock.lock(); _verifying += 1; lock.unlock() },
            sourceFailed: { [self] i, r in lock.lock(); _failed.append((i, r)); lock.unlock() })
    }

    private let fast = ModelFetcher.Config(retryDelays: [0.05, 0.05, 0.05], idleTimeout: 15)

    override func setUpWithError() throws {
        telemetryWasEnabled = Telemetry.isEnabled
        Telemetry.isEnabled = false
        do { server = try RangeTestServer() } catch { throw XCTSkip("没有可用的 python3，跳过续传测试：\(error)") }
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("FilewiseDownloaderTests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        Telemetry.isEnabled = telemetryWasEnabled
        server?.stop()
        if let dir { try? FileManager.default.removeItem(at: dir) }
    }

    private func request(_ paths: [String], sha: String, name: String = "model.gguf") -> ModelFetchRequest {
        ModelFetchRequest(urls: paths.map { server.url($0) }, sha256: sha,
                          targetURL: dir.appendingPathComponent("models", isDirectory: true).appendingPathComponent(name))
    }

    /// 跑一次 ModelFetcher.run。调用方事先在服务器上开了 hold 模式：每条被掐断的连接先挂起，
    /// 等引擎确认收下这条连接的字节（磁盘半成品变长）再放行，见 RangeTestServer.driveHeldConnections。
    /// 凡是「先掐断、再看续传」的测试都走这里，不赌 CFNetwork 在 FIN 前交付了多少字节。
    private func runWithHeldConnections(_ req: ModelFetchRequest, config: ModelFetcher.Config? = nil) async throws -> ModelFetcher.Outcome {
        let done = RangeTestServer.Flag()
        let cfg = config ?? fast
        let run = Task { () -> ModelFetcher.Outcome in
            let outcome = await ModelFetcher.run(req, config: cfg)
            done.set()
            return outcome
        }
        let confirmed = try await server.driveHeldConnections(partialBytes: { req.partialBytes }, finished: { done.isSet })
        let outcome = await run.value
        XCTAssertTrue(confirmed, "引擎没有在限时内确认收下被掐断连接的字节")
        return outcome
    }

    /// 造一份「下到一半被掐断、重试也都失败」的现场：半成品 + meta 留在磁盘上，run 返回 failed。
    /// 半成品至少有 1 字节由 runWithHeldConnections 的确认保证。放行后在途未交付的数据仍会被 URLSession 丢弃，
    /// 因此磁盘上的字节数 ≤ 服务器发出的字节数，续传偏移以磁盘上实际写下的为准。
    @discardableResult
    private func leavePartial(_ req: ModelFetchRequest, dropAfter: Int = 1_000_000) async throws -> Int {
        try await server.control(["drop_after": String(dropAfter), "drop_times": "1", "fail503_resume": "50",
                                  "hold": "1", "reset_log": "1"])
        let outcome = try await runWithHeldConnections(req)
        try await server.control(["fail503": "0", "fail503_resume": "0", "drop_after": "none", "drop_times": "0", "hold": "0"])
        guard case .failed = outcome else { XCTFail("期望失败，实际 \(outcome)"); return 0 }
        XCTAssertTrue(FileManager.default.fileExists(atPath: req.partialURL.path), "失败后半成品必须留着")
        XCTAssertTrue(FileManager.default.fileExists(atPath: req.metaURL.path))
        XCTAssertGreaterThan(req.partialBytes, 0)
        XCTAssertLessThanOrEqual(req.partialBytes, Int64(dropAfter))
        return Int(req.partialBytes)
    }

    /// 取请求日志的第 i 条：条数不够时报断言失败（写明实际条数）并结束这条测试，而不是下标越界把整个测试进程崩掉。
    private func hit(_ hits: [RangeTestServer.Hit], _ i: Int, file: StaticString = #filePath, line: UInt = #line) throws -> RangeTestServer.Hit {
        try XCTUnwrap(hits.indices.contains(i) ? hits[i] : nil, "请求日志只有 \(hits.count) 条，取不到第 \(i) 条（0 起）", file: file, line: line)
    }

    // MARK: 基本路径

    func testFreshDownloadVerifiesAndInstallsAtomically() async throws {
        let info = try await server.info()
        let req = request(["/file/a"], sha: info.sha256)
        let log = EventLog()
        let outcome = await ModelFetcher.run(req, config: fast, events: log.events)
        XCTAssertEqual(outcome, .done(sourceIndex: 0, bytes: Int64(info.size)))
        XCTAssertEqual(try RangeTestServer.sha256(of: req.targetURL), info.sha256)
        XCTAssertFalse(FileManager.default.fileExists(atPath: req.partialDir.path), "落地后 .partial 目录应被收掉")
        XCTAssertEqual(log.verifying, 1)
        XCTAssertEqual(log.started.map { $0.0 }, [0])
        let hits = try await server.fileHits()
        XCTAssertEqual(hits.count, 1)
        let only = try hit(hits, 0)
        XCTAssertNil(only.range, "全新下载不该带 Range")
        XCTAssertEqual(only.acceptEncoding, "identity", "续传按字节偏移，必须禁止透明解压")
    }

    // MARK: 中断后续传

    func testInterruptedConnectionResumesWithRangeAndIfRange() async throws {
        let info = try await server.info()
        try await server.control(["drop_after": "1200000", "drop_times": "1", "hold": "1", "reset_log": "1"])
        let req = request(["/file/a"], sha: info.sha256)
        let outcome = try await runWithHeldConnections(req)
        XCTAssertEqual(outcome, .done(sourceIndex: 0, bytes: Int64(info.size)))
        XCTAssertEqual(try RangeTestServer.sha256(of: req.targetURL), info.sha256)

        let hits = try await server.fileHits()
        XCTAssertEqual(hits.count, 2, "掐断一次 → 恰好一次续传请求")
        let first = try hit(hits, 0), second = try hit(hits, 1)
        XCTAssertEqual(first.status, 200)
        XCTAssertEqual(second.status, 206)
        let resumeAt = try XCTUnwrap(second.rangeStart)
        XCTAssertGreaterThan(resumeAt, 0)
        XCTAssertLessThanOrEqual(resumeAt, 1_200_000)
        XCTAssertEqual(second.ifRange, "\"v1\"", "续传必须带 If-Range（强 ETag）")
        XCTAssertEqual(second.sent, info.size - resumeAt, "第二次只发剩下的字节，没有从头重发")
    }

    func testResumeAcrossLaunchesAfterAllRetriesFail() async throws {
        let info = try await server.info()
        let req = request(["/file/a"], sha: info.sha256)
        let left = try await leavePartial(req)
        XCTAssertTrue(req.hasResumablePartial)
        XCTAssertEqual(ModelFetcher.loadMeta(req)?.etag, "\"v1\"")

        // 「下次启动」：全新一次 run，从半成品续
        try await server.control(["reset_log": "1"])
        let log = EventLog()
        let outcome = await ModelFetcher.run(req, config: fast, events: log.events)
        XCTAssertEqual(outcome, .done(sourceIndex: 0, bytes: Int64(info.size)))
        XCTAssertEqual(try RangeTestServer.sha256(of: req.targetURL), info.sha256)
        XCTAssertEqual(log.started.first?.1, Int64(left), "事件要如实告诉 UI 是从半成品字节数续的")
        let hits = try await server.fileHits()
        XCTAssertEqual(hits.first?.rangeStart, left)
        XCTAssertEqual(hits.first?.status, 206)
        XCTAssertEqual(log.progress.first?.0, Int64(left), "进度从续传位置起，不是从 0")
        XCTAssertEqual(hits.first?.sent, info.size - left, "只发剩下的字节")
    }

    func testRepeatedFailuresWithoutProgressGiveUpAfterThreeTries() async throws {
        let info = try await server.info()
        try await server.control(["fail503": "50", "reset_log": "1"])
        let req = request(["/file/a"], sha: info.sha256)
        let log = EventLog()
        let outcome = await ModelFetcher.run(req, config: fast, events: log.events)
        guard case .failed(let message) = outcome else { return XCTFail("期望失败，实际 \(outcome)") }
        XCTAssertTrue(message.contains("503"), message)
        let hits = try await server.fileHits()
        XCTAssertEqual(hits.count, 3, "无进展的瞬时失败最多尝试 3 次")
        XCTAssertEqual(log.failed.map { $0.1 }, ["http"])
    }

    func testFailuresWithProgressKeepRetryingUntilComplete() async throws {
        // 每次连接只发 600 KB 就被掐断：每次都有进展，不该被「3 次放弃」误伤，最终下完
        let info = try await server.info()
        try await server.control(["drop_after": "600000", "drop_times": "20", "hold": "1", "reset_log": "1"])
        let req = request(["/file/a"], sha: info.sha256)
        let outcome = try await runWithHeldConnections(req)
        XCTAssertEqual(outcome, .done(sourceIndex: 0, bytes: Int64(info.size)))
        XCTAssertEqual(try RangeTestServer.sha256(of: req.targetURL), info.sha256)
        let hits = try await server.fileHits()
        XCTAssertGreaterThanOrEqual(hits.count, 5, "3 MB / 每次最多 600 KB，至少 5 次连接")
        let offsets = hits.dropFirst().compactMap { $0.rangeStart }
        XCTAssertEqual(offsets.count, hits.count - 1, "第一次之后的每次请求都是续传")
        XCTAssertEqual(offsets, offsets.sorted())
        XCTAssertEqual(Set(offsets).count, offsets.count, "每次续传都比上一次走得更远，没有原地打转")
    }

    // MARK: ETag 变化 → 从头

    func testChangedETagRestartsFromZeroAndDropsOldPrefix() async throws {
        let oldInfo = try await server.info()
        let req = request(["/file/a"], sha: oldInfo.sha256)
        try await leavePartial(req)

        // 服务器上的文件换了版本（内容与 ETag 都变）
        try await server.control(["seed": "2", "etag": "\"v2\"", "reset_log": "1"])
        let newInfo = try await server.info()
        XCTAssertNotEqual(newInfo.sha256, oldInfo.sha256)
        let newReq = request(["/file/a"], sha: newInfo.sha256)

        let outcome = await ModelFetcher.run(newReq, config: fast)
        XCTAssertEqual(outcome, .done(sourceIndex: 0, bytes: Int64(newInfo.size)))
        XCTAssertEqual(try RangeTestServer.sha256(of: newReq.targetURL), newInfo.sha256, "旧前缀不能混进新文件")
        let hits = try await server.fileHits()
        XCTAssertEqual(hits.count, 1)
        let only = try hit(hits, 0)
        XCTAssertEqual(only.ifRange, "\"v1\"", "续传请求带的是旧 ETag")
        XCTAssertEqual(only.status, 200, "If-Range 不匹配 → 服务器整段重发")
        XCTAssertEqual(only.sent, newInfo.size)
    }

    func testResumeWithoutValidatorStillWorksAndShaCatchesStaleMix() async throws {
        // 服务器没有任何校验符（既无 ETag 也不认 If-Range）：续传靠 Range 本身，换了版本由 SHA 兜底并自动从头重来
        let oldInfo = try await server.info()
        try await server.control(["noetag": "1"])
        let req = request(["/file/a"], sha: oldInfo.sha256)
        try await leavePartial(req)
        XCTAssertNil(ModelFetcher.loadMeta(req)?.etag)
        XCTAssertNotNil(ModelFetcher.loadMeta(req)?.lastModified, "没有 ETag 时退到 Last-Modified")

        try await server.control(["seed": "2", "ignore_if_range": "1", "reset_log": "1"])
        let newInfo = try await server.info()
        let newReq = request(["/file/a"], sha: newInfo.sha256)
        let log = EventLog()
        let outcome = await ModelFetcher.run(newReq, config: fast, events: log.events)
        XCTAssertEqual(outcome, .done(sourceIndex: 0, bytes: Int64(newInfo.size)))
        XCTAssertEqual(try RangeTestServer.sha256(of: newReq.targetURL), newInfo.sha256)
        let hits = try await server.fileHits()
        XCTAssertEqual(hits.count, 2, "拼出来的文件 SHA 不对 → 丢弃 → 同源从头再来一次")
        let resumed = try hit(hits, 0), restarted = try hit(hits, 1)
        XCTAssertEqual(resumed.status, 206)
        XCTAssertEqual(restarted.status, 200)
        XCTAssertNil(restarted.range)
        XCTAssertEqual(log.failed.map { $0.1 }, ["sha256"])
    }

    // MARK: 换源 → 从头

    func testDifferentSourceStartsFromScratch() async throws {
        let info = try await server.info()
        let first = request(["/file/a"], sha: info.sha256)
        try await leavePartial(first)

        try await server.control(["reset_log": "1"])
        let second = request(["/file/b"], sha: info.sha256)    // 另一个源（URL 不同）
        let outcome = await ModelFetcher.run(second, config: fast)
        XCTAssertEqual(outcome, .done(sourceIndex: 0, bytes: Int64(info.size)))
        XCTAssertEqual(try RangeTestServer.sha256(of: second.targetURL), info.sha256)
        let hits = try await server.fileHits()
        XCTAssertEqual(hits.count, 1)
        let only = try hit(hits, 0)
        XCTAssertNil(only.range, "换源不续传：不同服务器的 ETag 不可互认")
        XCTAssertNil(only.ifRange)
        XCTAssertEqual(only.path, "/file/b")
    }

    func testSourceOwningThePartialIsTriedFirstAndResumed() async throws {
        let info = try await server.info()
        let first = request(["/file/a"], sha: info.sha256)
        let left = try await leavePartial(first)

        try await server.control(["reset_log": "1"])
        let both = request(["/file/b", "/file/a"], sha: info.sha256)    // 列表里 b 在前，但半成品属于 a
        let log = EventLog()
        let outcome = await ModelFetcher.run(both, config: fast, events: log.events)
        XCTAssertEqual(outcome, .done(sourceIndex: 1, bytes: Int64(info.size)))
        let hits = try await server.fileHits()
        XCTAssertEqual(hits.map { $0.path }, ["/file/a"], "只请求了持有半成品的 a，没有碰 b")
        XCTAssertEqual(hits.first?.rangeStart, left)
        XCTAssertEqual(log.started.first?.0, 1)
    }

    func testFallingOverToSecondSourceDoesNotResumeFromFirstSourcesPartial() async throws {
        // 半成品属于 a；a 挂了（503）后换到 b：b 必须从头发（不同服务器的 ETag 不可互认），而不是拿 a 的前缀拼
        let info = try await server.info()
        let first = request(["/file/a"], sha: info.sha256)
        let left = try await leavePartial(first)
        XCTAssertGreaterThan(left, 0)

        try await server.control(["fail503": "50", "fail503_path": "/file/a", "reset_log": "1"])
        let both = request(["/file/a", "/file/b"], sha: info.sha256)
        let log = EventLog()
        let outcome = await ModelFetcher.run(both, config: fast, events: log.events)
        XCTAssertEqual(outcome, .done(sourceIndex: 1, bytes: Int64(info.size)))
        XCTAssertEqual(try RangeTestServer.sha256(of: both.targetURL), info.sha256)
        let hits = try await server.fileHits()
        let bHits = hits.filter { $0.path == "/file/b" }
        XCTAssertEqual(bHits.count, 1)
        let bHit = try hit(bHits, 0)
        XCTAssertNil(bHit.range, "换源从头：b 不能收到 a 的续传偏移")
        XCTAssertEqual(bHit.sent, info.size)
        XCTAssertEqual(log.started.map { $0.0 }, [0, 1])
        XCTAssertEqual(log.started.map { $0.1 }, [Int64(left), 0], "a 是续传起步，b 从 0 起步")
    }

    func testPartialSurvivesUntilNewSourceActuallyRespondsWith200() async throws {
        // 所有源都连不上（断网）时，已下的字节不能因为「换源」白丢
        let info = try await server.info()
        let first = request(["/file/a"], sha: info.sha256)
        try await leavePartial(first)
        let before = first.partialBytes

        try await server.control(["fail503": "50"])
        let both = request(["/file/a", "/file/b"], sha: info.sha256)
        let outcome = await ModelFetcher.run(both, config: fast)
        guard case .failed = outcome else { return XCTFail("期望失败，实际 \(outcome)") }
        XCTAssertEqual(first.partialBytes, before, "两个源都拒绝服务，半成品原样保留")
        XCTAssertEqual(ModelFetcher.loadMeta(first)?.source, server.url("/file/a"))
    }

    func testMissingSourceFallsBackToNextSource() async throws {
        let info = try await server.info()
        let req = request(["/missing", "/file/ok"], sha: info.sha256)
        let log = EventLog()
        let outcome = await ModelFetcher.run(req, config: fast, events: log.events)
        XCTAssertEqual(outcome, .done(sourceIndex: 1, bytes: Int64(info.size)))
        XCTAssertEqual(log.failed.map { $0.1 }, ["http"])
        XCTAssertEqual(log.started.map { $0.0 }, [0, 1])
    }

    // MARK: SHA 不符

    func testShaMismatchFailsAndLeavesNothingBehind() async throws {
        let req = request(["/file/a", "/file/b"], sha: String(repeating: "0", count: 64))
        let log = EventLog()
        let outcome = await ModelFetcher.run(req, config: fast, events: log.events)
        XCTAssertEqual(outcome, .failed(L("校验失败（sha256 不匹配）")))
        XCTAssertFalse(FileManager.default.fileExists(atPath: req.targetURL.path), "校验不过绝不落地")
        XCTAssertEqual(req.partialBytes, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: req.metaURL.path))
        XCTAssertEqual(log.failed.map { $0.1 }, ["sha256", "sha256"], "两个源各校验一次，都不符")
    }

    func testExistingTargetIsReplacedOnlyAfterVerification() async throws {
        let info = try await server.info()
        let req = request(["/file/a"], sha: String(repeating: "0", count: 64))
        try FileManager.default.createDirectory(at: req.targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("old model".utf8).write(to: req.targetURL)
        _ = await ModelFetcher.run(req, config: fast)
        XCTAssertEqual(try String(contentsOf: req.targetURL, encoding: .utf8), "old model", "校验失败不能动已有的文件")
        _ = info
    }

    // MARK: 302 每次重新解析

    func testRedirectIsResolvedAgainOnEveryRequestAndRangeSurvivesIt() async throws {
        let info = try await server.info()
        try await server.control(["drop_after": "900000", "drop_times": "1", "hold": "1", "reset_log": "1"])
        let req = request(["/redir/a"], sha: info.sha256)
        let outcome = try await runWithHeldConnections(req)
        XCTAssertEqual(outcome, .done(sourceIndex: 0, bytes: Int64(info.size)))
        let all = try await server.hits()
        XCTAssertEqual(all.filter { $0.path.hasPrefix("/redir/") }.count, 2, "两次请求各自重新走一遍 302，不缓存最终地址")
        let files = try await server.fileHits()
        XCTAssertEqual(files.count, 2)
        let second = try hit(files, 1)
        let resumeAt = try XCTUnwrap(second.rangeStart, "Range 必须跟着重定向带到最终地址")
        XCTAssertGreaterThan(resumeAt, 0)
        XCTAssertLessThanOrEqual(resumeAt, 900_000)
        XCTAssertEqual(second.ifRange, "\"v1\"")
    }

    // MARK: 已完整的半成品 / 416

    func testCompletePartialWithKnownTotalIsVerifiedWithoutAnyRequest() async throws {
        let info = try await server.info()
        let req = request(["/file/a"], sha: info.sha256)
        try await writePartial(req, from: "/file/seed", total: info.size)
        try await server.control(["reset_log": "1"])
        let outcome = await ModelFetcher.run(req, config: fast)
        XCTAssertEqual(outcome, .done(sourceIndex: 0, bytes: Int64(info.size)))
        let hits = try await server.hits()
        XCTAssertTrue(hits.isEmpty, "半成品已经完整：直接校验落地，不再请求")
    }

    func testRangeNotSatisfiableOnCompletePartialIsTreatedAsFinished() async throws {
        let info = try await server.info()
        let req = request(["/file/a"], sha: info.sha256)
        try await writePartial(req, from: "/file/seed", total: nil)   // 不知道总长 → 必须问服务器
        try await server.control(["reset_log": "1"])
        let outcome = await ModelFetcher.run(req, config: fast)
        XCTAssertEqual(outcome, .done(sourceIndex: 0, bytes: Int64(info.size)))
        let hits = try await server.fileHits()
        XCTAssertEqual(hits.count, 1)
        let only = try hit(hits, 0)
        XCTAssertEqual(only.status, 416)
        XCTAssertEqual(only.rangeStart, info.size)
    }

    func testPartialLongerThanServerFileIsDiscardedAndRestarted() async throws {
        let info = try await server.info()
        let req = request(["/file/a"], sha: info.sha256)
        try await writePartial(req, from: "/file/seed", total: nil, extraGarbage: 4096)   // 比服务器上的文件还长
        try await server.control(["reset_log": "1"])
        let outcome = await ModelFetcher.run(req, config: fast)
        XCTAssertEqual(outcome, .done(sourceIndex: 0, bytes: Int64(info.size)))
        XCTAssertEqual(try RangeTestServer.sha256(of: req.targetURL), info.sha256)
        let hits = try await server.fileHits()
        XCTAssertEqual(hits.map { $0.status }, [416, 200])
    }

    func testPartialWithoutMetaIsTreatedAsGarbage() async throws {
        let info = try await server.info()
        let req = request(["/file/a"], sha: info.sha256)
        try FileManager.default.createDirectory(at: req.partialDir, withIntermediateDirectories: true)
        try Data(repeating: 7, count: 12345).write(to: req.partialURL)    // 有文件没 meta：来历不明
        XCTAssertFalse(req.hasResumablePartial)
        let outcome = await ModelFetcher.run(req, config: fast)
        XCTAssertEqual(outcome, .done(sourceIndex: 0, bytes: Int64(info.size)))
        XCTAssertEqual(try RangeTestServer.sha256(of: req.targetURL), info.sha256)
        let hits = try await server.fileHits()
        XCTAssertNil(try hit(hits, 0).range)
    }

    // MARK: 零字节边界（确定性版本）
    //
    // 「URLSession 在干净 FIN 后一个字节都没交付就报错」是 CFNetwork 的偶发行为，下面两条把它造成确定性的输入：
    // 一条直接摆出磁盘现场，一条让服务器只发响应头就断开。

    func testZeroBytePartialWithMetaIsDiscardedAndDownloadedFresh() async throws {
        // 0 字节半成品 + 看上去完好的 meta：不算能续传，不发 Range，整段重下
        let info = try await server.info()
        let req = request(["/file/a"], sha: info.sha256)
        try FileManager.default.createDirectory(at: req.partialDir, withIntermediateDirectories: true)
        XCTAssertTrue(FileManager.default.createFile(atPath: req.partialURL.path, contents: nil))
        try ModelFetcher.saveMeta(.init(source: req.urls[0], etag: "\"v1\"", lastModified: nil, total: Int64(info.size)), for: req)
        XCTAssertEqual(req.partialBytes, 0)
        XCTAssertFalse(req.hasResumablePartial, "0 字节不算能续传的半成品")
        try await server.control(["reset_log": "1"])
        let log = EventLog()
        let outcome = await ModelFetcher.run(req, config: fast, events: log.events)
        XCTAssertEqual(outcome, .done(sourceIndex: 0, bytes: Int64(info.size)))
        XCTAssertEqual(try RangeTestServer.sha256(of: req.targetURL), info.sha256)
        XCTAssertEqual(log.started.map { $0.1 }, [0], "界面看到的是从 0 起步，不是续传")
        let hits = try await server.fileHits()
        XCTAssertEqual(hits.count, 1)
        let only = try hit(hits, 0)
        XCTAssertNil(only.range, "0 字节没有前缀可续，不能发 Range")
        XCTAssertNil(only.ifRange)
        XCTAssertEqual(only.status, 200)
        XCTAssertFalse(FileManager.default.fileExists(atPath: req.partialDir.path), "落地后 .partial 目录应被收掉")
    }

    func testConnectionCutBeforeAnyBodyByteRetriesFromScratchWithoutRange() async throws {
        // 服务器只发响应头、一个正文字节都没发就干净 FIN（drop_after=0）：引擎最多留下 0 字节半成品，
        // 同源重试必须不带 Range 整段重下，最终文件正确，且一次无进展的瞬时失败不会让这个源被放弃
        let info = try await server.info()
        try await server.control(["drop_after": "0", "drop_times": "1", "reset_log": "1"])
        let req = request(["/file/a"], sha: info.sha256)
        let log = EventLog()
        let outcome = await ModelFetcher.run(req, config: fast, events: log.events)
        XCTAssertEqual(outcome, .done(sourceIndex: 0, bytes: Int64(info.size)))
        XCTAssertEqual(try RangeTestServer.sha256(of: req.targetURL), info.sha256)
        XCTAssertEqual(log.started.map { $0.1 }, [0])
        XCTAssertTrue(log.failed.isEmpty, "只失败一次、没放弃这个源：\(log.failed)")
        let hits = try await server.fileHits()
        XCTAssertEqual(hits.count, 2, "掐断一次 → 恰好一次重试")
        let first = try hit(hits, 0), retry = try hit(hits, 1)
        XCTAssertNil(first.range)
        XCTAssertNil(retry.range, "0 字节没有进展可续，重试不带 Range")
        XCTAssertEqual(retry.status, 200)
        XCTAssertEqual(retry.sent, info.size)
    }

    // MARK: 进度节流 / 取消

    func testProgressCallbacksAreThrottledAndMonotonic() async throws {
        try await server.control(["size": "8000000", "chunk": "4096"])
        let info = try await server.info()
        let req = request(["/file/a"], sha: info.sha256)
        let log = EventLog()
        let outcome = await ModelFetcher.run(req, config: fast, events: log.events)
        XCTAssertEqual(outcome, .done(sourceIndex: 0, bytes: Int64(info.size)))
        let progress = log.progress
        XCTAssertLessThanOrEqual(progress.count, 205, "每 0.5% 一次 → 全程约 200 次，实际 \(progress.count)")
        // 下限只防「整个下载只回调一次」：回调次数取决于 CFNetwork 一次交付多大的块，机器忙时块更大、次数更少
        // （10-06 全量并行时实测只有 5 次），不能拿具体次数当断言——与 030ec98b 修续传测试同一个道理。
        XCTAssertGreaterThan(progress.count, 1)
        XCTAssertEqual(progress.map { $0.0 }, progress.map { $0.0 }.sorted(), "进度只增不减")
        XCTAssertEqual(progress.last?.0, Int64(info.size))
        XCTAssertEqual(progress.last?.1, Int64(info.size))
    }

    func testProgressThrottleLogicCapsCallbacksAtRoughlyTwoHundred() {
        // 2 GB、每个数据块 16 KB、一瞬间收完（时间不前进）：12 万次回调只放行约 200 次
        var throttle = ProgressThrottle()
        let total: Int64 = 2_104_932_768
        var admitted = 0
        var offset: Int64 = 0
        let now = Date()
        while offset < total {
            offset = min(total, offset + 16_384)
            if throttle.admit(offset: offset, total: total, now: now, force: offset >= total) { admitted += 1 }
        }
        XCTAssertLessThanOrEqual(admitted, 202)
        XCTAssertGreaterThanOrEqual(admitted, 199)

        // 慢速链路：0.1% 都没走完，但已经过了 1 秒 → 保底放行一次
        var slow = ProgressThrottle()
        XCTAssertTrue(slow.admit(offset: 1_000, total: total, now: now))
        XCTAssertFalse(slow.admit(offset: 2_000, total: total, now: now.addingTimeInterval(0.4)))
        XCTAssertTrue(slow.admit(offset: 3_000, total: total, now: now.addingTimeInterval(1.1)))
        XCTAssertFalse(slow.admit(offset: 3_000, total: 0, now: now.addingTimeInterval(9)), "总长未知不报")
    }

    func testAbruptConnectionResetStillEndsWithCorrectFile() async throws {
        // 真实断网会丢在途数据（RST）：续传偏移 = 磁盘上实际写下的字节，最终 SHA 必须正确
        let info = try await server.info()
        try await server.control(["abrupt": "1", "drop_after": "900000", "drop_times": "3", "reset_log": "1"])
        let req = request(["/file/a"], sha: info.sha256)
        // CFNetwork 收到 RST 后偶尔不上报错误、一直挂到请求超时（用裸 URLSession 也能复现，约 3%～30%）：
        // 这条路径正好验证「超时 → 同源续传」也是通的，所以把空闲超时压到 2 秒，别让测试等 15 秒
        let outcome = await ModelFetcher.run(req, config: .init(retryDelays: [0.05, 0.05, 0.05], idleTimeout: 2))
        XCTAssertEqual(outcome, .done(sourceIndex: 0, bytes: Int64(info.size)))
        XCTAssertEqual(try RangeTestServer.sha256(of: req.targetURL), info.sha256)
        let hits = try await server.fileHits()
        XCTAssertGreaterThanOrEqual(hits.count, 2)
        let offsets = hits.compactMap { $0.rangeStart }
        XCTAssertEqual(offsets, offsets.sorted())
        XCTAssertTrue(offsets.allSatisfy { $0 > 0 })
    }

    func testCancellationStopsPromptlyAndLeavesPartialForCaller() async throws {
        try await server.control(["size": "6000000", "slow": "0.03", "chunk": "65536"])
        let info = try await server.info()
        let req = request(["/file/a"], sha: info.sha256)
        let log = EventLog()
        let task = Task { await ModelFetcher.run(req, config: fast, events: log.events) }
        let deadline = Date().addingTimeInterval(10)
        while log.progress.isEmpty && Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertFalse(log.progress.isEmpty, "应该已经开始收数据")
        let cancelledAt = Date()
        task.cancel()
        let outcome = await task.value
        XCTAssertEqual(outcome, .cancelled)
        XCTAssertLessThan(Date().timeIntervalSince(cancelledAt), 3, "取消要立刻生效")
        XCTAssertFalse(FileManager.default.fileExists(atPath: req.targetURL.path))
        XCTAssertTrue(req.hasResumablePartial, "引擎本身不丢半成品；是否丢弃由调用方（用户取消 / 退出）决定")
        req.discardPartial()
        XCTAssertFalse(FileManager.default.fileExists(atPath: req.partialDir.path))
    }

    // MARK: helpers

    /// 用服务器上的完整内容造一份半成品（可选：meta 里记总长、尾部多塞垃圾字节）。
    private func writePartial(_ req: ModelFetchRequest, from path: String, total: Int?, extraGarbage: Int = 0) async throws {
        let (data, response) = try await URLSession.shared.data(from: URL(string: server.url(path))!)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        try FileManager.default.createDirectory(at: req.partialDir, withIntermediateDirectories: true)
        var bytes = data
        if extraGarbage > 0 { bytes.append(Data(repeating: 0xEE, count: extraGarbage)) }
        try bytes.write(to: req.partialURL)
        try ModelFetcher.saveMeta(.init(source: req.urls[0], etag: "\"v1\"", lastModified: nil, total: total.map(Int64.init)), for: req)
    }
}
