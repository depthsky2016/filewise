import Foundation
import FilewiseCore

// v0.7.4 F02：场景识别缓存。
//
// 原来的缓存是 `[URL: ScenarioMatch]`：键里没有文件内容的信息（文件被改了照样命中旧结果），
// 切目录就清空（回到刚才的文件夹要全部重算），而且只有右侧场景卡读写它——
// 「AI 起个好名字」按钮和「整理本夹」走 Core.propose，各自从头抽取 + 推理一遍；
// 采纳改名后文件的 URL 变了，旧结果整条作废，场景卡又要等一轮模型。
//
// 现在：
// - 键 = 路径 + 文件指纹（大小 + 修改时间纳秒）+ 界面语言 + 模型名。内容变了指纹就变，缓存自然失效，
//   所以不再需要切目录就清空；容量 400 条，超出按最久未用淘汰。
// - 缓存的是「抽取结果 + 场景识别结果」（ScenarioAnalysis），场景卡和 Core.propose 读写同一份。
// - 同一文件正在算，后来者加入等待而不是重复算；等待者全部取消时，把取消传给正在算的任务
//   （抽取 / OCR / 排队前的模型调用都有取消检查点），不再让被切走的文件占着本地模型。
// - 重命名 / 移动成功后，把旧 URL 的结果迁移到新 URL（指纹不变才迁），采纳改名后场景卡即时出现。
// - 键里还带「推理后端代号」（InferenceBackend.epoch）：3B 下载落地、本地模型重置、Ollama 可达性翻转时递增，
//   没有模型时算出的通用结果不会在模型可用之后继续被命中。显式入口（「AI 起个好名字」/ 整理本夹）另外认
//   `modelSlotMissing`：当时模型槽没拿到值的结果，在模型可用时绕过缓存重算。

/// 文件指纹：大小 + 修改时间（秒 + 纳秒）。重命名 / 移动不改变它，内容改动一定改变它。
struct FileStamp: Hashable, Sendable {
    let size: Int64
    let mtimeSec: Int
    let mtimeNsec: Int

    /// 取不到（文件不存在 / 无权限）返回 nil。stat 只读元数据，不会触发云盘文件下载。
    static func of(_ url: URL) -> FileStamp? {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return nil }
        return FileStamp(size: Int64(st.st_size), mtimeSec: Int(st.st_mtimespec.tv_sec), mtimeNsec: Int(st.st_mtimespec.tv_nsec))
    }
}

/// 推理后端代号。缓存键只认「文件 + 语言 + 模型名」，认不出后端换了代：新用户首启时 3B 还在下载，
/// 浏览文件夹得到的是没有模型槽的通用结果，下载完成后同一文件夹还会一直命中它。
/// 后端换代的地方（LocalLLM.reset / Ollama 可达性翻转）调用 bump()，旧代的缓存项自然失效。线程安全。
enum InferenceBackend {
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func read() -> Int { lock.lock(); defer { lock.unlock() }; return value }
        func increment() { lock.lock(); value += 1; lock.unlock() }
    }
    private static let counter = Counter()
    static var epoch: Int { counter.read() }
    static func bump() { counter.increment() }
}

/// 记录一次识别里「模型槽」有没有拿到值：describe 返回 nil / 空 = 当时没有可用模型，或模型没答出来。
/// 经 TaskLocal 传进 ScenarioDetector，不用改动检测函数的签名。
final class ModelSlotProbe: @unchecked Sendable {
    @TaskLocal static var current: ModelSlotProbe?
    private let lock = NSLock()
    private var _missed = false
    var missed: Bool { lock.lock(); defer { lock.unlock() }; return _missed }
    func recordMiss() { lock.lock(); _missed = true; lock.unlock() }
}

/// 一个文件的分析结果：抽取到的正文 / 来源，加上场景识别结果（Core.propose 的早退判断和通用模型兜底要用正文）。
struct ScenarioAnalysis: Sendable {
    let text: String
    let src: String
    let match: ScenarioMatch
    /// 识别过程中至少有一个模型槽没拿到值（见 ModelSlotProbe）。显式入口据此在模型可用时重算。
    var modelSlotMissing = false

    /// 同一文件、同一指纹、同一语言和模型下，Core.propose 与场景卡共用的计算体：抽取 → 识别。
    /// 返回 nil = 被取消（结果不完整，绝不能进缓存）。
    static func compute(url: URL, model: String, allowDownload: Bool) async -> ScenarioAnalysis? {
        if Task.isCancelled { return nil }
        let (text, src) = await Extractor.extract(url, allowDownload: allowDownload)
        if Task.isCancelled { return nil }
        let probe = ModelSlotProbe()
        let match = await ModelSlotProbe.$current.withValue(probe) {
            await ScenarioDetector.detect(url: url, text: text, src: src, model: model)
        }
        if Task.isCancelled { return nil }
        return ScenarioAnalysis(text: text, src: src, match: match, modelSlotMissing: probe.missed)
    }
}

@MainActor
final class ScenarioCache {
    /// 计算体可注入：测试用替身，不碰抽取 / 模型。
    typealias Compute = @Sendable (URL, String, Bool) async -> ScenarioAnalysis?

    /// 缓存键里「不随文件变、但随设置变」的部分：界面语言（识别结果里的文案、提示词语言都跟它走）和模型名。
    struct Context: Equatable {
        let language: String
        let model: String
        let backend: Int
        static func current(model: String) -> Context { Context(language: Loc.shared.language, model: model, backend: InferenceBackend.epoch) }
    }

    private struct Entry {
        var stamp: FileStamp
        var context: Context
        var analysis: ScenarioAnalysis
        var lastUse: Int
        var reported = false
    }

    /// 一次正在进行的计算，及还在等它的调用方个数。
    private final class Flight {
        let stamp: FileStamp
        let context: Context
        let allowDownload: Bool
        let task: Task<ScenarioAnalysis?, Never>
        var waiters = 0
        init(stamp: FileStamp, context: Context, allowDownload: Bool, task: Task<ScenarioAnalysis?, Never>) {
            self.stamp = stamp; self.context = context; self.allowDownload = allowDownload; self.task = task
        }
    }

    /// 一个等待者：保证「等到结果」和「被取消」两条路径只让 waiters 减一次（都在 MainActor 上改）。
    private final class Waiter { var released = false }

    let capacity: Int
    private let compute: Compute
    private var entries: [URL: Entry] = [:]
    private var flights: [URL: Flight] = [:]
    private var clock = 0

    init(capacity: Int = 400, compute: @escaping Compute = { url, model, allowDownload in
        await ScenarioAnalysis.compute(url: url, model: model, allowDownload: allowDownload)
    }) {
        self.capacity = capacity
        self.compute = compute
    }

    var count: Int { entries.count }
    var inFlightCount: Int { flights.count }

    // MARK: 读

    /// 只查缓存，不触发计算。指纹或语言 / 模型对不上都算未命中。
    /// 缓存的云盘「在线文件」结果（src == online）对「允许下载」的请求无效：用户要的是下载后再读。
    func peek(_ url: URL, model: String, allowDownload: Bool = false) -> ScenarioAnalysis? {
        guard let stamp = FileStamp.of(url) else { return nil }
        return lookup(url, stamp: stamp, context: .current(model: model), allowDownload: allowDownload, refreshIfModelSlotMissing: false)
    }

    private func lookup(_ url: URL, stamp: FileStamp, context: Context, allowDownload: Bool, refreshIfModelSlotMissing: Bool) -> ScenarioAnalysis? {
        guard var entry = entries[url], entry.stamp == stamp, entry.context == context else { return nil }
        if allowDownload && entry.analysis.src == "online" { return nil }
        if refreshIfModelSlotMissing && entry.analysis.modelSlotMissing { return nil }
        clock += 1; entry.lastUse = clock; entries[url] = entry
        return entry.analysis
    }

    /// 取一个文件的分析结果：命中缓存直接返回；同文件已在算就加入等待；否则开算。
    /// 返回 nil = 计算被取消（结果不完整，调用方不得使用）。调用方自己所在的 Task 被取消时，
    /// 不会中断等待本身，但会把「我不等了」告诉计算——最后一个等待者走掉，计算就被取消。
    /// `refreshIfModelSlotMissing`：显式入口传 true（且模型此刻可用）——缓存里的结果当时若没拿到模型槽就重算，
    /// 用户主动点「AI 起个好名字」不该拿到一份「没用上模型」的旧结果。
    func analysis(for url: URL, model: String, allowDownload: Bool = false, refreshIfModelSlotMissing: Bool = false) async -> ScenarioAnalysis? {
        guard let stamp = FileStamp.of(url) else {
            // 文件已不在：照常算一遍（会得到「读不到内容」的结果），但没有指纹可挂，不缓存
            return await compute(url, model, allowDownload)
        }
        let context = Context.current(model: model)
        if let hit = lookup(url, stamp: stamp, context: context, allowDownload: allowDownload,
                            refreshIfModelSlotMissing: refreshIfModelSlotMissing) { return hit }

        let flight: Flight
        if let running = flights[url], running.stamp == stamp, running.context == context,
           running.allowDownload || !allowDownload {
            flight = running
        } else {
            let compute = self.compute
            let task = Task<ScenarioAnalysis?, Never> { await compute(url, model, allowDownload) }
            flight = Flight(stamp: stamp, context: context, allowDownload: allowDownload, task: task)
            flights[url] = flight
        }
        flight.waiters += 1
        let waiter = Waiter()
        let result = await withTaskCancellationHandler {
            await flight.task.value
        } onCancel: {
            Task { @MainActor in self.release(waiter, from: flight, url: url, cancelTask: true) }
        }
        release(waiter, from: flight, url: url, cancelTask: false)
        if flights[url] === flight { flights[url] = nil }
        if let result { store(result, for: url, stamp: stamp, context: context) }
        return result
    }

    private func release(_ waiter: Waiter, from flight: Flight, url: URL, cancelTask: Bool) {
        guard !waiter.released else { return }
        waiter.released = true
        flight.waiters -= 1
        if cancelTask, flight.waiters == 0 {
            flight.task.cancel()
            if flights[url] === flight { flights[url] = nil }   // 新请求不要再加入一个已被取消的计算
        }
    }

    // MARK: 写

    private func store(_ analysis: ScenarioAnalysis, for url: URL, stamp: FileStamp, context: Context) {
        // 同指纹下已有「读到了内容」的结果，就不让一个「在线文件、没读正文」的结果把它顶掉
        if let old = entries[url], old.stamp == stamp, old.context == context,
           old.analysis.src != "online", analysis.src == "online" { return }
        clock += 1
        entries[url] = Entry(stamp: stamp, context: context, analysis: analysis, lastUse: clock,
                             reported: (entries[url].map { $0.stamp == stamp && $0.context == context && $0.reported }) ?? false)
        if entries.count > capacity { evict() }
    }

    /// 超出容量：按最久未用淘汰到容量的 3/4，一次腾出余量，免得每次写入都淘汰。
    private func evict() {
        let keep = max(1, capacity * 3 / 4)
        guard entries.count > keep else { return }
        let drop = entries.sorted { $0.value.lastUse < $1.value.lastUse }.prefix(entries.count - keep).map(\.key)
        for url in drop { entries[url] = nil }
    }

    /// 重命名 / 移动成功后迁移：旧 URL 的结果挂到新 URL 上，旧键删除。
    /// 只在新位置的指纹与缓存时一致时迁移（跨卷移动 / 改名后又被编辑过，则放弃，下次重算）。
    func migrate(from old: URL, to new: URL) {
        guard old != new, let entry = entries[old] else { return }
        entries[old] = nil
        guard let stamp = FileStamp.of(new), stamp == entry.stamp else { return }
        clock += 1
        var moved = entry; moved.lastUse = clock
        entries[new] = moved
    }

    /// 埋点用：这条缓存结果是不是第一次被场景卡消费。每条缓存项只上报一次，
    /// 保持「切目录清缓存、同一文件一次访问内只上报一次」的原有语义，同时不因缓存跨目录保留而重复上报。
    func claimReport(_ url: URL) -> Bool {
        guard var entry = entries[url], !entry.reported else { return false }
        entry.reported = true
        entries[url] = entry
        return true
    }

    func removeAll() { entries = [:] }
}
