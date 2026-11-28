import Foundation
import CryptoKit
import Observation
import FilewiseCore

// MARK: - 断点续传引擎
//
// 不依赖 UI 和单例：目标路径、下载源都由调用方传入，测试里指向本地 Range 服务器和临时目录。
//
// 半成品放在 <目标目录>/.partial/<文件名>，旁边一个 <文件名>.meta 记「来源 URL + ETag / Last-Modified + 总长」。
// 续传 = `Range: bytes=N-` + `If-Range`（强 ETag 优先，其次 Last-Modified）；服务器验证不过就整段重发 200，
// 引擎见 200 即清空半成品重写。每次请求都从原始 URL 重新走 302（CDN 签名会过期，绝不缓存最终 URL）。
// 同源先续传，换源才从头（不同服务器的 ETag 不可互认）；换源时半成品不是一开始就删，而是新源真的回了
// 200、要开始写的那一刻才被覆盖——断网时所有源都连不上，已下的字节不会白丢。
// 边写边算 SHA-256；续传时先把已有前缀重算一遍哈希（CryptoKit 的哈希状态不能序列化，2 GB 约 1～2 秒）。
struct ModelFetchRequest: Sendable, Equatable {
    let urls: [String]
    let sha256: String
    let targetURL: URL

    var partialDir: URL { targetURL.deletingLastPathComponent().appendingPathComponent(".partial", isDirectory: true) }
    var partialURL: URL { partialDir.appendingPathComponent(targetURL.lastPathComponent) }
    var metaURL: URL { partialDir.appendingPathComponent(targetURL.lastPathComponent + ".meta") }

    /// 半成品已有字节数（没有则 0）。
    var partialBytes: Int64 {
        Int64((try? partialURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
    }

    /// 有一份「能续传」的半成品：文件和 meta 都在。
    var hasResumablePartial: Bool { partialBytes > 0 && ModelFetcher.loadMeta(self) != nil }

    /// 丢弃半成品（用户取消、校验失败、源文件已不存在时调用）。
    func discardPartial() {
        try? FileManager.default.removeItem(at: partialURL)
        try? FileManager.default.removeItem(at: metaURL)
        // .partial 目录空了就一并收掉，不留空壳
        if let left = try? FileManager.default.contentsOfDirectory(atPath: partialDir.path), left.isEmpty {
            try? FileManager.default.removeItem(at: partialDir)
        }
    }
}

enum ModelFetcher {
    struct Config: Sendable {
        /// 同源重试的间隔；连续「没有任何进展」的失败次数达到 count 就放弃这个源。有进展的失败不计数。
        var retryDelays: [Double] = [1, 3, 8]
        /// 单次请求里两个数据包之间最长等多久（URLRequest.timeoutInterval）。断网时连接不会报错、只会静默，
        /// 超时就是发现断线的唯一手段；有续传兜底，重连的代价很小，所以不必等太久。
        var idleTimeout: TimeInterval = 30
    }

    struct Events: Sendable {
        /// 开始尝试第 index 个源；resumedFrom > 0 表示从半成品续传。
        var sourceStarted: @Sendable (_ index: Int, _ resumedFrom: Int64) -> Void = { _, _ in }
        /// 节流后的进度：每 0.5% 一次，慢速链路再加每秒最多一次保底。
        var progress: @Sendable (_ written: Int64, _ total: Int64) -> Void = { _, _ in }
        var verifying: @Sendable () -> Void = {}
        /// 某个源放弃了。reason：network / http / sha256 / mismatch。
        var sourceFailed: @Sendable (_ index: Int, _ reason: String) -> Void = { _, _ in }
    }

    enum Outcome: Equatable {
        case done(sourceIndex: Int, bytes: Int64)
        case failed(String)
        case cancelled
    }

    struct Meta: Codable, Equatable {
        var source: String
        var etag: String?
        var lastModified: String?
        var total: Int64?
    }

    // MARK: meta 读写

    static func loadMeta(_ req: ModelFetchRequest) -> Meta? {
        guard FileManager.default.fileExists(atPath: req.partialURL.path),
              let data = try? Data(contentsOf: req.metaURL),
              let meta = try? JSONDecoder().decode(Meta.self, from: data) else { return nil }
        return meta
    }

    static func saveMeta(_ meta: Meta, for req: ModelFetchRequest) throws {
        try FileManager.default.createDirectory(at: req.partialDir, withIntermediateDirectories: true)
        try JSONEncoder().encode(meta).write(to: req.metaURL, options: .atomic)
    }

    // MARK: 主流程

    static func run(_ req: ModelFetchRequest, config: Config = Config(), events: Events = Events()) async -> Outcome {
        let fm = FileManager.default
        do { try fm.createDirectory(at: req.partialDir, withIntermediateDirectories: true) }
        catch { return .failed(L("临时文件保存失败：%@", error.localizedDescription)) }

        // 半成品只有「文件 + 能解析的 meta + 来源仍在源列表里」三者齐全才算数，否则当垃圾清掉
        var owner: String?
        if let meta = loadMeta(req), req.urls.contains(meta.source), req.partialBytes > 0 {
            owner = meta.source
        } else {
            req.discardPartial()
            try? fm.createDirectory(at: req.partialDir, withIntermediateDirectories: true)
        }
        // 持有半成品的源排最前：同源先续传
        var order = Array(req.urls.indices)
        if let owner, let first = order.first(where: { req.urls[$0] == owner }) {
            order.removeAll { $0 == first }
            order.insert(first, at: 0)
        }

        var lastMessage = L("所有下载源都失败")
        for index in order {
            if Task.isCancelled { return .cancelled }
            guard let url = URL(string: req.urls[index]) else { continue }
            switch await fetch(from: url, sourceIndex: index, req: req, config: config, events: events) {
            case .done(let bytes): return .done(sourceIndex: index, bytes: bytes)
            case .cancelled: return .cancelled
            case .abort(let message): return .failed(message)
            case .nextSource(let message): lastMessage = message
            }
        }
        return .failed(lastMessage)
    }

    private enum SourceResult {
        case done(Int64)
        case nextSource(String)
        case abort(String)      // 本地写盘失败：换源也没用
        case cancelled
    }

    private static func fetch(from url: URL, sourceIndex: Int, req: ModelFetchRequest,
                              config: Config, events: Events) async -> SourceResult {
        let source = req.urls[sourceIndex]
        var failuresWithoutProgress = 0
        var freshRetryUsed = false
        var announced = false

        /// 半成品其实已经完整（上次在校验前被中断 / 416 说明起点就是文件末尾）：不再请求，直接校验落地。
        func completeFromExisting(_ resume: Resume) async -> SourceResult? {
            switch await finish(hasher: resume.hasher, bytes: resume.offset, req: req, events: events) {
            case .installed: return .done(resume.offset)
            case .ioError(let m): return .abort(m)
            case .badHash:
                events.sourceFailed(sourceIndex, "sha256")
                req.discardPartial()
                if freshRetryUsed { return .nextSource(L("校验失败（sha256 不匹配）")) }
                freshRetryUsed = true
                return nil
            }
        }

        while true {
            if Task.isCancelled { return .cancelled }
            let resume = await loadResume(req, source: source)
            if !announced { events.sourceStarted(sourceIndex, resume?.offset ?? 0); announced = true }

            if let resume, let total = loadMeta(req)?.total, resume.offset == total {
                if let result = await completeFromExisting(resume) { return result }
                continue
            }

            let attempt = FetchAttempt(url: url, source: source, req: req, resume: resume,
                                       idleTimeout: config.idleTimeout, onProgress: events.progress)
            let end = await attempt.run()
            let progressed = attempt.bytesThisAttempt > 0

            switch end {
            case .cancelled:
                return .cancelled

            case .io(let message):
                return .abort(L("临时文件保存失败：%@", message))

            case .finished:
                switch await finish(hasher: attempt.finalHasher, bytes: attempt.offset, req: req, events: events) {
                case .installed: return .done(attempt.offset)
                case .ioError(let m): return .abort(m)
                case .badHash:
                    events.sourceFailed(sourceIndex, "sha256")
                    req.discardPartial()
                    // 续传拼出来的文件校验不过：先从头再来一次同一个源（半成品可能是别的版本）
                    if attempt.resumedFrom > 0 && !freshRetryUsed { freshRetryUsed = true; continue }
                    return .nextSource(L("校验失败（sha256 不匹配）"))
                }

            case .mismatch:
                // 服务器的续传应答对不上（Content-Range 起点不对 / 内容版本变了）：清掉从头来一次
                req.discardPartial()
                if freshRetryUsed {
                    events.sourceFailed(sourceIndex, "mismatch")
                    return .nextSource(L("所有下载源都失败"))
                }
                freshRetryUsed = true
                continue

            case .unsatisfiable(let total):
                // 416：续传起点越界。半成品比服务器上的文件还长或文件换了 → 清掉从头来一次
                if let total, let resume, total == resume.offset {   // 起点正好是文件末尾 = 半成品其实完整
                    if let result = await completeFromExisting(resume) { return result }
                    continue
                }
                req.discardPartial()
                if freshRetryUsed {
                    events.sourceFailed(sourceIndex, "http")
                    return .nextSource(L("下载源返回错误（HTTP %lld）", 416))
                }
                freshRetryUsed = true
                continue

            case .http(let status):
                let transient = status == 408 || status == 429 || (500...599).contains(status)
                if !transient {
                    // 404 / 410：这个源上的文件已经没了，它名下的半成品没有再续的价值
                    if (status == 404 || status == 410), loadMeta(req)?.source == source { req.discardPartial() }
                    events.sourceFailed(sourceIndex, "http")
                    return .nextSource(L("下载源返回错误（HTTP %lld）", status))
                }
                failuresWithoutProgress = progressed ? 0 : failuresWithoutProgress + 1
                if failuresWithoutProgress >= max(config.retryDelays.count, 1) {
                    events.sourceFailed(sourceIndex, "http")
                    return .nextSource(L("下载源返回错误（HTTP %lld）", status))
                }

            case .network(let error):
                failuresWithoutProgress = progressed ? 0 : failuresWithoutProgress + 1
                if failuresWithoutProgress >= max(config.retryDelays.count, 1) {
                    events.sourceFailed(sourceIndex, "network")
                    return .nextSource(error.localizedDescription)
                }
            }

            // 走到这里 = 瞬时故障，同源续传重试（有进展则退避从头计）
            let delays = config.retryDelays
            let wait = delays.isEmpty ? 0 : delays[min(max(failuresWithoutProgress - 1, 0), delays.count - 1)]
            if wait > 0 {
                do { try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
                catch { return .cancelled }
            }
        }
    }

    private enum FinishResult { case installed, badHash, ioError(String) }

    private static func finish(hasher: SHA256, bytes: Int64, req: ModelFetchRequest, events: Events) async -> FinishResult {
        events.verifying()
        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard hex == req.sha256 else { return .badHash }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: req.targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.removeItem(at: req.targetURL)
            try fm.moveItem(at: req.partialURL, to: req.targetURL)   // 同卷 rename，原子落地
            try? fm.removeItem(at: req.metaURL)
            if let left = try? fm.contentsOfDirectory(atPath: req.partialDir.path), left.isEmpty {
                try? fm.removeItem(at: req.partialDir)
            }
            return .installed
        } catch {
            return .ioError(L("落地失败：%@", error.localizedDescription))
        }
    }

    // MARK: 续传现场

    struct Resume: @unchecked Sendable {
        let offset: Int64
        let hasher: SHA256
        let etag: String?
        let lastModified: String?
    }

    /// 读半成品并重算前缀哈希；半成品不属于 source、不完整可信（比总长还大）则返回 nil（不删文件，换源时由新源的 200 覆盖）。
    private static func loadResume(_ req: ModelFetchRequest, source: String) async -> Resume? {
        guard let meta = loadMeta(req), meta.source == source else { return nil }
        let size = req.partialBytes
        guard size > 0 else { return nil }
        if let total = meta.total, size > total { req.discardPartial(); return nil }
        let url = req.partialURL
        let hashed: (SHA256, Int64)? = await Task.detached(priority: .utility) { sha256Prefix(of: url, length: size) }.value
        guard let (hasher, n) = hashed, n > 0 else { return nil }
        return Resume(offset: n, hasher: hasher, etag: meta.etag, lastModified: meta.lastModified)
    }

    nonisolated static func sha256Prefix(of url: URL, length: Int64) -> (SHA256, Int64)? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        var remaining = length
        while remaining > 0 {
            guard let data = try? handle.read(upToCount: Int(min(remaining, 1 << 20))), !data.isEmpty else { break }
            hasher.update(data: data)
            remaining -= Int64(data.count)
        }
        return (hasher, length - remaining)
    }

    nonisolated static func verify(_ url: URL, sha: String) -> Bool {
        guard let (hasher, _) = sha256Prefix(of: url, length: Int64.max) else { return false }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined() == sha
    }
}

/// 进度节流：每 0.5% 一次（一次下载全程约 200 次）；慢速链路 0.5% 可能要等几十秒，再加每秒最多一次的保底。
struct ProgressThrottle {
    private var lastFraction = -1.0
    private var lastAt = Date.distantPast

    mutating func admit(offset: Int64, total: Int64, now: Date, force: Bool = false) -> Bool {
        guard total > 0 else { return false }
        let fraction = Double(offset) / Double(total)
        guard force || fraction - lastFraction >= 0.005 || now.timeIntervalSince(lastAt) >= 1 else { return false }
        lastFraction = fraction; lastAt = now
        return true
    }
}

// MARK: - 一次 HTTP 请求（一次尝试）
//
// 响应体流式追加到 .partial，同时更新 SHA-256。所有 delegate 回调都在同一条串行队列上，
// 可变状态只在那条队列里碰；run() 在最后一个回调（didCompleteWithError）之后才返回，
// 所以调用方读 offset / finalHasher 时不会再有写入在途。
private final class FetchAttempt: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    enum End {
        case finished
        case http(Int)
        case unsatisfiable(total: Int64?)
        case mismatch
        case network(Error)
        case io(String)
        case cancelled
    }

    private let url: URL
    private let source: String
    private let req: ModelFetchRequest
    private let resume: ModelFetcher.Resume?
    private let idleTimeout: TimeInterval
    private let onProgress: @Sendable (Int64, Int64) -> Void
    private let queue: OperationQueue = {
        let q = OperationQueue(); q.maxConcurrentOperationCount = 1; q.qualityOfService = .utility; return q
    }()

    // 跨线程（run 的调用方 / onCancel / delegate 队列）共享：锁保护
    private let lock = NSLock()
    private var continuation: CheckedContinuation<End, Never>?
    private var task: URLSessionDataTask?
    private var session: URLSession?
    private var wasCancelled = false
    private var finished = false

    // 只在 delegate 队列上读写
    private var handle: FileHandle?
    private var hasher = SHA256()
    private var total: Int64?
    private var pendingEnd: End?
    private var baseHeaders: [String: String] = [:]
    private var throttle = ProgressThrottle()
    private(set) var offset: Int64 = 0
    private(set) var bytesThisAttempt: Int64 = 0
    private(set) var resumedFrom: Int64 = 0

    var finalHasher: SHA256 { hasher }

    init(url: URL, source: String, req: ModelFetchRequest, resume: ModelFetcher.Resume?,
         idleTimeout: TimeInterval, onProgress: @escaping @Sendable (Int64, Int64) -> Void) {
        self.url = url; self.source = source; self.req = req; self.resume = resume
        self.idleTimeout = idleTimeout; self.onProgress = onProgress
        super.init()
    }

    func run() async -> End {
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = idleTimeout
        // 不要透明解压：续传偏移按字节算，必须和服务器发的字节一一对应
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let resume {
            request.setValue("bytes=\(resume.offset)-", forHTTPHeaderField: "Range")
            if let validator = resume.etag ?? resume.lastModified { request.setValue(validator, forHTTPHeaderField: "If-Range") }
        }
        baseHeaders = request.allHTTPHeaderFields ?? [:]

        let config = URLSessionConfiguration.ephemeral   // 2 GB 的响应不该进 URLCache
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config, delegate: self, delegateQueue: queue)
        let task = session.dataTask(with: request)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<End, Never>) in
                lock.lock()
                continuation = c; self.task = task; self.session = session
                let cancelledAlready = wasCancelled
                lock.unlock()
                task.resume()
                if cancelledAlready { task.cancel() }
            }
        } onCancel: {
            self.lock.lock()
            self.wasCancelled = true
            let t = self.task
            self.lock.unlock()
            t?.cancel()
        }
    }

    private var cancelRequested: Bool { lock.lock(); defer { lock.unlock() }; return wasCancelled }

    /// 只会真正结束一次。
    private func complete(_ end: End) {
        try? handle?.close(); handle = nil
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let c = continuation; continuation = nil
        let s = session; session = nil
        lock.unlock()
        s?.finishTasksAndInvalidate()
        c?.resume(returning: end)
    }

    // MARK: URLSessionDataDelegate

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        // 每次都重新走 302；Range / If-Range 必须带到最终地址（跨域重定向时 URLSession 不一定保留）
        var next = request
        for key in ["Range", "If-Range", "Accept-Encoding"] where next.value(forHTTPHeaderField: key) == nil {
            if let v = baseHeaders[key] { next.setValue(v, forHTTPHeaderField: key) }
        }
        completionHandler(next)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            pendingEnd = .http(0); completionHandler(.cancel); return
        }
        let status = http.statusCode
        let etag = Self.strongETag(http)
        let lastModified = http.value(forHTTPHeaderField: "Last-Modified")

        switch status {
        case 200:
            // 从头发：要么本来就是从头下，要么 If-Range 不匹配 / 服务器不认 Range。清空半成品重写。
            let length = http.expectedContentLength
            total = length > 0 ? length : nil
            if let failure = openFile(truncateTo: 0) { pendingEnd = .io(failure); completionHandler(.cancel); return }
            saveMeta(etag: etag, lastModified: lastModified)
            completionHandler(.allow)

        case 206:
            guard let resume, let range = Self.parseContentRange(http.value(forHTTPHeaderField: "Content-Range")),
                  range.start == resume.offset else {
                pendingEnd = .mismatch; completionHandler(.cancel); return
            }
            // 206 带回的 ETag 和存的不一致 = 文件已经换了版本：不能拼
            if let old = resume.etag, let new = etag, old != new { pendingEnd = .mismatch; completionHandler(.cancel); return }
            total = range.total
            hasher = resume.hasher
            if let failure = openFile(truncateTo: resume.offset) { pendingEnd = .io(failure); completionHandler(.cancel); return }
            resumedFrom = resume.offset
            offset = resume.offset
            // 保留原来存的校验符：服务器这次没回就不丢
            saveMeta(etag: resume.etag ?? etag, lastModified: resume.lastModified ?? lastModified)
            completionHandler(.allow)

        case 416:
            let totalHint = Self.parseContentRange(http.value(forHTTPHeaderField: "Content-Range"))?.total
            pendingEnd = .unsatisfiable(total: totalHint); completionHandler(.cancel)

        default:
            pendingEnd = .http(status); completionHandler(.cancel)
        }

        if pendingEnd == nil, let total { report(force: true, total: total) }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let handle, pendingEnd == nil else { return }
        do { try handle.write(contentsOf: data) }
        catch {
            pendingEnd = .io(error.localizedDescription)
            dataTask.cancel()
            return
        }
        hasher.update(data: data)
        offset += Int64(data.count)
        bytesThisAttempt += Int64(data.count)
        if let total { report(force: offset >= total, total: total) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let pendingEnd { complete(pendingEnd); return }
        if let error {
            if (error as NSError).code == NSURLErrorCancelled, cancelRequested { complete(.cancelled) }
            else { complete(.network(error)) }
            return
        }
        // 连接正常收尾但字节数对不上（被截断）：当成网络故障，由上层续传
        if let total, offset != total {
            complete(.network(NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost)))
            return
        }
        complete(.finished)
    }

    // MARK: 内部

    /// 打开半成品文件并截到 length（0 = 清空重写，同时重置哈希）。成功返回 nil，失败返回错误描述。
    private func openFile(truncateTo length: Int64) -> String? {
        do {
            try FileManager.default.createDirectory(at: req.partialDir, withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: req.partialURL.path) {
                guard FileManager.default.createFile(atPath: req.partialURL.path, contents: nil) else {
                    return req.partialURL.lastPathComponent
                }
            }
            let h = try FileHandle(forUpdating: req.partialURL)
            try h.truncate(atOffset: UInt64(length))
            try h.seekToEnd()
            handle = h
            if length == 0 { hasher = SHA256() }
            offset = length
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private func saveMeta(etag: String?, lastModified: String?) {
        try? ModelFetcher.saveMeta(ModelFetcher.Meta(source: source, etag: etag, lastModified: lastModified, total: total), for: req)
    }

    private func report(force: Bool, total: Int64) {
        if throttle.admit(offset: offset, total: total, now: Date(), force: force) { onProgress(offset, total) }
    }

    /// 强 ETag 才能给 If-Range 用（弱 ETag `W/"…"` 不行）。
    private static func strongETag(_ http: HTTPURLResponse) -> String? {
        guard let v = http.value(forHTTPHeaderField: "ETag"), !v.hasPrefix("W/") else { return nil }
        return v
    }

    /// `bytes 100-199/1000` 或 `bytes */1000`
    static func parseContentRange(_ value: String?) -> (start: Int64, total: Int64?)? {
        guard let value, value.hasPrefix("bytes ") else { return nil }
        let spec = value.dropFirst("bytes ".count)
        let parts = spec.split(separator: "/", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return nil }
        let total = Int64(parts[1])
        if parts[0] == "*" { return (start: -1, total: total) }
        guard let start = Int64(parts[0].split(separator: "-").first ?? "") else { return nil }
        return (start, total)
    }
}

// MARK: - 本地大脑下载（UI 状态 + 遥测 + 落地后动作）
// 按 Spec 下载：多源、sha256 校验、断点续传、原子落地、磁盘预检、落地后 reset+warmup+旧档清理。
@MainActor
@Observable
final class ModelDownload {
    static let shared = ModelDownload()

    enum State: Equatable { case idle, downloading(Double), verifying, done, failed(String) }
    var state: State = .idle
    // 首启引导第 2 步要显示「已下 MB + 来源名」，进度回调里顺手记下（@Observable → 视图自动刷新）
    var downloadedMB: Int = 0
    var sourceLabel: String = ""
    /// 文件总大小（MB）：拿到服务器的总长度之前是 0，界面写「约 2.1 GB」。
    var totalMB: Int = 0
    /// 预计剩余秒数：本轮至少下了 8 MB、过了 3 秒才给，免得头几秒乱跳；nil = 还不知道。
    var etaSeconds: Int?
    /// 失败属于哪一类（界面据此写人话和下一步）。state 是 .failed 时有效。
    var failureKind: BrainFailureKind = .network

    struct Spec: Equatable {
        let urls: [String]
        let sha256: String
        let targetPath: String
        let needBytes: Int64
        let label: String
    }

    /// 落地并校验通过后的动作。默认 = 丢弃旧 ctx + 后台预热；测试里替换成空操作，不加载任何真实模型。
    @ObservationIgnored var postInstall: @Sendable (_ targetURL: URL) async -> Void = { target in
        await LocalLLM.shared.reset()   // 丢弃可能的旧 ctx，下次 describe 加载新模型
        // 刚落盘立即后台预热，后续首次 describe 无需等待 Metal 现编 + 加载
        Task.detached(priority: .utility) { await LocalLLM.shared.warmup() }
    }
    /// 重试节奏（测试里缩短）。
    @ObservationIgnored var fetchConfig = ModelFetcher.Config()

    @ObservationIgnored private var spec: Spec = .defaultModel
    @ObservationIgnored private var runTask: Task<Void, Never>?
    @ObservationIgnored private var generation = 0                              // 每次 start / cancel 加一：过期一轮的回调一律忽略
    @ObservationIgnored private var currentURLs: [String] = []
    @ObservationIgnored private var flow: Telemetry.FlowTimer?                 // 一次下载尝试一个计时器，从 start 到终态
    @ObservationIgnored private var lastFailureReason: Telemetry.Reason = .network
    @ObservationIgnored private var lastSourceReason: String?                  // 本轮最后一个放弃的源是怎么挂的：sha256 / http / mismatch / network
    @ObservationIgnored private var runStartedAt = Date()
    @ObservationIgnored private var runStartBytes: Int64 = 0
    /// 磁盘可用字节数（测试里替换成固定值）。
    @ObservationIgnored var freeSpaceProvider: @Sendable () -> Int64? = {
        (try? URL(fileURLWithPath: NSHomeDirectory())
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage)
    }

    var present: Bool { FileManager.default.fileExists(atPath: spec.targetPath) }

    private func request(for spec: Spec) -> ModelFetchRequest {
        ModelFetchRequest(urls: spec.urls, sha256: spec.sha256, targetURL: URL(fileURLWithPath: spec.targetPath))
    }

    /// 上次下载被中断（断网 / 退出 / 崩溃）留下了能续传的半成品，且目标文件还没落地。
    static func hasUnfinishedPartial(_ spec: Spec) -> Bool {
        guard !FileManager.default.fileExists(atPath: spec.targetPath) else { return false }
        return ModelFetchRequest(urls: spec.urls, sha256: spec.sha256, targetURL: URL(fileURLWithPath: spec.targetPath)).hasResumablePartial
    }

    /// 启动时调用：有未完成的半成品就自动续传（用户主动取消的下载会丢半成品，所以不会被偷偷续上）。
    func resumeInterruptedIfAny(_ spec: Spec = .defaultModel) {
        if Self.hasUnfinishedPartial(spec) { start(spec) }
    }

    func start(_ spec: Spec) {
        self.spec = spec
        if FileManager.default.fileExists(atPath: spec.targetPath) { state = .done; return }
        if case .downloading = state { return }
        if case .verifying = state { return }
        let req = request(for: spec)
        // 磁盘预检：已有半成品的部分不再占新空间
        let need = max(0, spec.needBytes - req.partialBytes)
        if let free = freeSpaceProvider(), free < need {
            failureKind = .disk(needBytes: spec.needBytes, freeBytes: free)
            state = .failed(BrainFailureKind.disk(needBytes: spec.needBytes, freeBytes: free).title)
            Telemetry.track(.modelDownload(phase: "fail", source: Self.sourceName(spec.urls.first ?? ""), reason: "disk", mb: 0))
            Telemetry.flow(.modelDownload).finish(ok: false, reason: .quota)
            return
        }
        flow = Telemetry.flow(.modelDownload)
        lastFailureReason = .network
        lastSourceReason = nil
        state = .downloading(spec.needBytes > 0 ? Double(req.partialBytes) / Double(spec.needBytes) : 0)
        downloadedMB = Int(req.partialBytes / 1_000_000)
        totalMB = 0; etaSeconds = nil
        runStartedAt = Date(); runStartBytes = req.partialBytes
        currentURLs = spec.urls
        generation += 1
        let gen = generation
        let previous = runTask
        let postInstall = self.postInstall
        let config = fetchConfig
        runTask = Task { @MainActor in
            await previous?.value    // 上一轮（被取消的）彻底收尾后再开始，两轮不会同时写一个半成品
            await self.run(spec, req: req, config: config, postInstall: postInstall, gen: gen)
        }
    }

    private func run(_ spec: Spec, req: ModelFetchRequest, config: ModelFetcher.Config,
                     postInstall: @Sendable (URL) async -> Void, gen: Int) async {
        // 事件从下载线程经主队列（严格 FIFO）送回；过期一轮（已取消 / 已重开）的事件直接丢
        let events = ModelFetcher.Events(
            sourceStarted: { [weak self] index, resumed in
                DispatchQueue.main.async { MainActor.assumeIsolated { if self?.generation == gen { self?.sourceBegan(index, resumedFrom: resumed) } } }
            },
            progress: { [weak self] written, total in
                DispatchQueue.main.async { MainActor.assumeIsolated { if self?.generation == gen { self?.progressed(written, total) } } }
            },
            verifying: { [weak self] in
                DispatchQueue.main.async { MainActor.assumeIsolated {
                    if self?.generation == gen, case .downloading = self?.state { self?.state = .verifying }
                } }
            },
            sourceFailed: { [weak self] index, reason in
                DispatchQueue.main.async { MainActor.assumeIsolated { if self?.generation == gen { self?.sourceFailed(index, reason: reason) } } }
            })
        let outcome = await ModelFetcher.run(req, config: config, events: events)
        switch outcome {
        case .done(let index, let bytes):
            await postInstall(req.targetURL)
            LegacyModelCleanup.removeAfterInstall(of: req.targetURL)   // 新模型刚校验落地：旧 1.7B / 0.5B 档成了孤儿（旧 3B 等跑通再删）
            Telemetry.track(.modelDownload(phase: "done", source: Self.sourceName(spec.urls[index]), reason: nil, mb: Int(bytes / 1_000_000)))
            flow?.finish(ok: true)
            state = .done
        case .failed(let message):
            guard gen == generation else { return }
            flow?.finish(ok: false, reason: lastFailureReason)
            let kind = BrainFailureKind.classify(sourceReason: lastSourceReason, message: message)
            failureKind = kind
            etaSeconds = nil
            state = .failed(kind.title)
        case .cancelled:
            req.discardPartial()   // 用户主动取消 = 放弃这次下载，不留隐藏的大文件
            Telemetry.track(.modelDownload(phase: "fail", source: Self.sourceName(spec.urls.first ?? ""), reason: "cancel", mb: 0))
        }
        if gen == generation { flow = nil; runTask = nil }
    }

    private func sourceBegan(_ index: Int, resumedFrom: Int64) {
        guard index >= 0, index < currentURLs.count else { return }
        let name = Self.sourceName(currentURLs[index])
        sourceLabel = Self.displayName(name)
        if resumedFrom == 0 { downloadedMB = 0 }
        if case .downloading = state, resumedFrom == 0 { state = .downloading(0) }
        // 续传在 start 事件里体现为 mb > 0（不新增 reason 取值，服务端 allowlist 不变）
        Telemetry.track(.modelDownload(phase: "start", source: name, reason: nil, mb: Int(resumedFrom / 1_000_000)))
    }

    private func progressed(_ written: Int64, _ total: Int64) {
        guard total > 0, case .downloading = state else { return }
        state = .downloading(min(1, Double(written) / Double(total)))
        downloadedMB = Int(written / 1_000_000)
        totalMB = Int(total / 1_000_000)
        etaSeconds = Self.eta(written: written, total: total, startBytes: runStartBytes, elapsed: Date().timeIntervalSince(runStartedAt))
    }

    /// 剩余秒数估计：用本轮的平均速度；样本太少（不足 8 MB 或 3 秒）不给。
    nonisolated static func eta(written: Int64, total: Int64, startBytes: Int64, elapsed: TimeInterval) -> Int? {
        let got = written - startBytes
        guard got >= 8_000_000, elapsed >= 3, total > written else { return nil }
        let rate = Double(got) / elapsed
        guard rate > 0 else { return nil }
        return Int((Double(total - written) / rate).rounded(.up))
    }

    /// reason 沿用契约里已有的取值：sha256 保持原样，http / mismatch 这类服务端侧的问题归入 network。
    private func sourceFailed(_ index: Int, reason: String) {
        let name = index >= 0 && index < currentURLs.count ? Self.sourceName(currentURLs[index]) : "unknown"
        lastSourceReason = reason
        let token = reason == "sha256" ? "sha256" : "network"
        lastFailureReason = token == "sha256" ? .internal : .network
        Telemetry.track(.modelDownload(phase: "fail", source: name, reason: token, mb: 0))
    }

    // 从下载 URL 的 host 推出遥测 source 枚举（三源固定，不做通用域名解析）。
    nonisolated static func sourceName(_ urlString: String) -> String {
        guard let host = URL(string: urlString)?.host else { return "unknown" }
        if host.contains("modelscope") { return "modelscope" }
        if host.contains("huggingface") { return "huggingface" }
        if host.contains("github") { return "github" }
        return "unknown"
    }

    // 给用户看的下载源名字（遥测 token → 人话）。
    nonisolated static func displayName(_ source: String) -> String {
        switch source {
        case "modelscope":  return "ModelScope"
        case "huggingface": return "Hugging Face"
        case "github":      return "GitHub"
        default:            return L("下载源")
        }
    }

    /// 用户主动取消：停下并丢弃半成品（app 退出 / 断网不走这里，半成品会留着下次续传）。
    func cancel() {
        switch state { case .downloading, .verifying: break; default: return }
        generation += 1
        runTask?.cancel()
        flow?.finish(ok: false, reason: .cancelled); flow = nil
        state = .idle
    }

    nonisolated static func verify(_ url: URL, sha: String) -> Bool { ModelFetcher.verify(url, sha: sha) }
}

// MARK: - 孤儿旧模型清理（SZ-06；0.9.0 加「新默认模型跑通后删旧 3B」）
//
// 两类旧档，两道不同的闸：
// ① 1.7B / 0.5B：任一「3B 级」模型（新默认 Qwen3.5-4B 或存量 Qwen2.5-3B）就绪后，它们永远不会再被
//    LocalLLM.activeModelPath 选中，白占 1.2 GB + 0.47 GB → 就绪即删（原 SZ-06 逻辑）。
// ② 存量 Qwen2.5-3B（2.1 GB）：必须「新模型就绪 + 新模型在本机跑通过一次」两个条件都满足才删。
//    就绪 = 下载校验后原子落地、长度完全对；跑通 = LocalLLM 用它装载并真的出过字（markDefaultProven）。
//    顺序上永远是先有新再删旧：下载失败 / 中断 / 新模型装不上，旧 3B 一直留着、一直是可用的回退。
// 只删下面这几个精确文件名（App 自管缓存，不是用户文件）；同目录里任何别的文件一概不碰。
enum LegacyModelCleanup {
    static let orphanNames = ["Qwen3-1.7B-Q4_K_M.gguf", "qwen2.5-0.5b-instruct-q4_k_m.gguf"]
    /// 新默认模型的文件名与字节数（与 Spec.defaultModel 的 sha256 同一份文件；ModelScope / HF 两源 2026-11-28 回读一致）。
    static let defaultName = "Qwen3.5-4B-Q4_K_M.gguf"
    static let defaultBytes: Int64 = 2_740_937_888
    /// 存量 Qwen2.5-3B 官方文件。
    static let legacy3BName = "qwen2.5-3b-instruct-q4_k_m.gguf"
    static let legacy3BBytes: Int64 = 2_104_932_768

    private static func hasExact(_ name: String, bytes: Int64, in dir: URL) -> Bool {
        let values = try? dir.appendingPathComponent(name).resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        return values?.isRegularFile == true && Int64(values?.fileSize ?? -1) == bytes
    }

    /// 新默认模型就绪 = 完整版打包的在，或下载落点里的文件长度完全正确（下载是先校验再原子落地，长度不对说明不是我们落的）。
    static func isDefaultReady(modelDir: URL, bundledDefault: URL?) -> Bool {
        if let bundledDefault, FileManager.default.fileExists(atPath: bundledDefault.path) { return true }
        return hasExact(defaultName, bytes: defaultBytes, in: modelDir)
    }

    /// 「3B 级」模型就绪（决定 1.7B / 0.5B 是否成了孤儿）：新默认模型或存量 3B 任一在。
    static func isReady(modelDir: URL, bundledDefault: URL?) -> Bool {
        isDefaultReady(modelDir: modelDir, bundledDefault: bundledDefault) || hasExact(legacy3BName, bytes: legacy3BBytes, in: modelDir)
    }

    /// 开发副本 / 冒烟测试的安全开关：开发副本和正式版共用 ~/Library/Application Support/Filewise/models，
    /// 设了 FILEWISE_SKIP_MODEL_CLEANUP=1 的进程一个文件都不删。
    static var disabledByEnvironment: Bool { ProcessInfo.processInfo.environment["FILEWISE_SKIP_MODEL_CLEANUP"] == "1" }

    // ── 「新默认模型已在本机跑通」标记：记的是文件名，以后再换模型自动作废。
    static let provenKey = "llmDefaultModelProven"
    static var defaultProven: Bool { UserDefaults.standard.string(forKey: provenKey) == defaultName }
    static func markDefaultProven() { UserDefaults.standard.set(defaultName, forKey: provenKey) }

    /// 只处理普通文件：同名的目录 / 符号链接不是我们落的，绝不动。返回实际删掉的文件名。
    private static func removeFiles(_ names: [String], in modelDir: URL) -> [String] {
        var removed: [String] = []
        for name in names {
            let url = modelDir.appendingPathComponent(name)
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true else { continue }
            if (try? FileManager.default.removeItem(at: url)) != nil { removed.append(name) }
        }
        return removed
    }

    /// ① 1.7B / 0.5B 孤儿。ready 为 false 时什么都不删。
    @discardableResult
    static func remove(in modelDir: URL, ready: Bool) -> [String] {
        guard ready, !disabledByEnvironment else { return [] }
        return removeFiles(orphanNames, in: modelDir)
    }

    /// ② 存量 Qwen2.5-3B：新模型就绪且跑通过才删；任一条件不满足什么都不删。
    @discardableResult
    static func removeSuperseded3B(in modelDir: URL, defaultReady: Bool, defaultProven: Bool) -> [String] {
        guard defaultReady, defaultProven, !disabledByEnvironment else { return [] }
        return removeFiles([legacy3BName], in: modelDir)
    }

    /// 下载刚校验落地：落的是新默认模型 / 3B 就清 1.7B / 0.5B 孤儿（sha256 已验过，不必再比长度）。
    /// 旧 3B 这里不删：新模型还没跑过，要等 LocalLLM 第一次用它出字（预热就会触发）。
    @discardableResult
    static func removeAfterInstall(of target: URL) -> [String] {
        remove(in: target.deletingLastPathComponent(), ready: [defaultName, legacy3BName].contains(target.lastPathComponent))
    }

    /// 启动时 / 新模型首次跑通时调用：真实目录 + 真实打包状态 + 真实跑通标记。
    @discardableResult
    static func removeIfReady() -> [String] {
        let dir = LocalLLM.modelDir
        let defaultReady = isDefaultReady(modelDir: dir, bundledDefault: LocalLLM.bundledDefaultURL)
        return remove(in: dir, ready: isReady(modelDir: dir, bundledDefault: LocalLLM.bundledDefaultURL))
            + removeSuperseded3B(in: dir, defaultReady: defaultReady, defaultProven: defaultProven)
    }
}

// MARK: - 预定义 Spec（nonisolated，可作默认参数/静态引用）
extension ModelDownload.Spec {
    // 默认「本地大脑」= Qwen3.5-4B Q4_K_M（0.9.0 起；Apache-2.0。精简版首启下载、存量 3B 用户启动时后台下载；完整版已打包无需下）。
    // 源：unsloth/Qwen3.5-4B-GGUF。ModelScope（国内直连最快）优先，HuggingFace 兜底。
    // 两源同一文件：2026-11-28 回读 ModelScope X-Linked-Etag、HF LFS oid 都是 00fe7986…ef11a4，长度都是 2,740,937,888。
    static let defaultModel = ModelDownload.Spec(
        urls: ["https://modelscope.cn/models/unsloth/Qwen3.5-4B-GGUF/resolve/master/Qwen3.5-4B-Q4_K_M.gguf",
               "https://huggingface.co/unsloth/Qwen3.5-4B-GGUF/resolve/main/Qwen3.5-4B-Q4_K_M.gguf"],
        sha256: "00fe7986ff5f6b463e62455821146049db6f9313603938a70800d1fb69ef11a4",
        targetPath: LocalLLM.downloadedDefault.path, needBytes: 3_300_000_000, label: L("约 2.7GB"))   // 留 ~550MB 余量（下载临时区 + 落地峰值）

    // 旧：精简版基础 0.5B（存量兼容，新装不再用）
    static let base05B = ModelDownload.Spec(
        urls: ["https://github.com/depthsky2016/filewise-dist/releases/download/models/qwen2.5-0.5b-instruct-q4_k_m.gguf"],
        sha256: "74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db",
        targetPath: LocalLLM.downloaded05B.path, needBytes: 700_000_000, label: L("约 470MB"))

    // 可选升级：更强的 1.7B
    static let upgrade17B = ModelDownload.Spec(
        urls: ["https://modelscope.cn/models/ggml-org/Qwen3-1.7B-GGUF/resolve/master/Qwen3-1.7B-Q4_K_M.gguf",
               "https://huggingface.co/ggml-org/Qwen3-1.7B-GGUF/resolve/main/Qwen3-1.7B-Q4_K_M.gguf"],
        sha256: "d2387ca2dbfee2ffabce7120d3770dadca0b293052bc2f0e138fdc940d9bc7b5",
        targetPath: LocalLLM.modelPath.path, needBytes: 1_600_000_000, label: "1.3GB")
}
