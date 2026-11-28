import Foundation
import SwiftUI
import Observation
import FilewiseCore

// 文件夹大小：列表「大小」列（开「计算所有大小」后）、右栏简介、状态栏「选中 N 项，共 X」共用一套测量与缓存。
//
// 规矩：
//  · 后台量，限制并发（同一时刻最多 2 个目录树在枚举），绝不在主线程碰文件系统；
//  · 取消要真的停下来：枚举循环自己查 Task.isCancelled，等待它的人全走了就取消它（切目录、换选中都会触发）；
//  · 同一个文件夹同时被几处要，只量一次；
//  · 缓存键 = 路径键（URL.selectionKey）+ 文件夹自己的修改日期，有上限，超了按最久未用淘汰；
//  · 网络卷默认不量（一个共享盘上的递归枚举能拖死整个窗口），设置里可开。

/// 一个文件夹（或包）递归量出来的结果。
struct FolderMeasure: Equatable, Sendable {
    var logical: Int64      // 逻辑大小之和：与列表里文件的「大小」同一口径
    var allocated: Int64    // 磁盘上实际占用
    var fileCount: Int      // 里面的文件数（不含文件夹本身）
}

/// 线程安全的缓存：主线程的测量任务写，列表后台列举（PaneState.rebuild）读。
final class FolderSizeCache: @unchecked Sendable {
    static let shared = FolderSizeCache()

    private struct Entry { var modified: Date; var measure: FolderMeasure; var tick: Int }
    private let lock = NSLock()
    private var table: [String: Entry] = [:]
    private var tick = 0
    let limit: Int

    init(limit: Int = 5000) { self.limit = max(limit, 10) }

    var count: Int { lock.lock(); defer { lock.unlock() }; return table.count }

    /// 修改日期对不上 = 文件夹里直接增删过东西，旧值作废。
    func get(_ url: URL, modified: Date) -> FolderMeasure? {
        let key = url.selectionKey
        lock.lock(); defer { lock.unlock() }
        guard var e = table[key], e.modified == modified else { return nil }
        tick &+= 1; e.tick = tick; table[key] = e
        return e.measure
    }

    func put(_ url: URL, modified: Date, _ measure: FolderMeasure) {
        let key = url.selectionKey
        lock.lock(); defer { lock.unlock() }
        tick &+= 1
        table[key] = Entry(modified: modified, measure: measure, tick: tick)
        if table.count > limit {   // 超限：一次丢掉最久未用的 10%，不是每次只丢一条（省得每次写入都排序）
            let drop = table.sorted { $0.value.tick < $1.value.tick }.prefix(max(limit / 10, 1))
            for (k, _) in drop { table[k] = nil }
        }
    }

    func removeAll() { lock.lock(); table.removeAll(); lock.unlock() }
}

/// 谁该量、谁不该量（纯函数，可测）。
enum FolderSizePolicy {
    /// 文件夹和包（.app 等）要量；指向文件夹的链接 / 替身不量（它们的大小是链接本身）。
    static func isMeasurable(_ item: FileItem) -> Bool {
        (item.isDir || item.isPackage) && !item.isLink
    }

    /// 卷是不是本地卷。读不到信息返回 nil（按本地处理，不误伤）。
    static func volumeIsLocal(_ url: URL) -> Bool? { try? url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal }

    /// 窗格当前文件夹所在的卷能不能量：本地卷总是可以；网络卷默认不量，设置里开了才量。
    static func isAllowed(in folder: URL, allowNetwork: Bool, isLocal: (URL) -> Bool? = FolderSizePolicy.volumeIsLocal) -> Bool {
        if allowNetwork { return true }
        return isLocal(folder) ?? true
    }

    static let networkDefaultsKey = "folderSizeOnNetworkVolumes"
    static var allowNetworkFromDefaults: Bool { UserDefaults.standard.bool(forKey: networkDefaultsKey) }
    /// 右栏（简介、预览、多选合计）量单个文件夹前问这里：与列表同一个网络卷开关（复审 4 #10）。
    /// 选中 SMB 共享根目录下的一个文件夹，不能因为右栏开着就对整个共享递归枚举。
    static func allowsMeasuring(_ url: URL) -> Bool { isAllowed(in: url, allowNetwork: allowNetworkFromDefaults) }
}

/// 限制同时跑几个枚举。
actor FolderSizeGate {
    private let limit: Int
    private var running = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private(set) var peak = 0   // 测试用：历史上同时跑过的最大个数
    init(limit: Int) { self.limit = max(limit, 1) }

    func acquire() async {
        if running < limit { running += 1; peak = max(peak, running); return }
        await withCheckedContinuation { waiters.append($0) }   // 名额由 release 直接转交，running 不变
    }
    func release() {
        if waiters.isEmpty { running -= 1 } else { waiters.removeFirst().resume() }
    }
}

@MainActor
@Observable
final class FolderSizeService {
    static let shared = FolderSizeService()

    typealias Enumerate = @Sendable (URL, @Sendable () -> Bool) -> FolderMeasure?

    /// 每有一个新结果落地就 +1：状态栏 / 简介读它来订阅变化。
    private(set) var revision = 0

    @ObservationIgnored let cache: FolderSizeCache
    @ObservationIgnored let gate: FolderSizeGate
    @ObservationIgnored private let enumerate: Enumerate
    @ObservationIgnored private var jobs: [String: Job] = [:]

    private final class Job {
        let modified: Date
        var refs = 0
        var finished = false
        var task: Task<FolderMeasure?, Never>!
        init(modified: Date) { self.modified = modified }
    }
    /// 每个等待者一张：取消路径和正常路径都会释放，只算一次。
    private final class Ticket { var released = false }

    init(cache: FolderSizeCache = .shared, limit: Int = 2, enumerate: @escaping Enumerate = { FolderSizeService.enumerateTree($0, isCancelled: $1) }) {
        self.cache = cache
        self.gate = FolderSizeGate(limit: limit)
        self.enumerate = enumerate
    }

    /// 只看缓存，不量。
    func cached(_ url: URL, modified: Date) -> FolderMeasure? { cache.get(url, modified: modified) }

    var inFlightCount: Int { jobs.count }

    /// 量一个文件夹。命中缓存立刻返回；同一文件夹正在量就一起等；调用方被取消（切目录、换选中）返回 nil，
    /// 并且当最后一个等待者也走了，枚举本身随之取消。读不出来（无权限）也是 nil。
    func measure(_ url: URL, modified: Date) async -> FolderMeasure? {
        if let hit = cache.get(url, modified: modified) { return hit }
        let key = url.selectionKey
        let job: Job
        if let j = jobs[key], j.modified == modified { job = j } else { job = makeJob(url, key: key, modified: modified) }
        job.refs += 1
        let ticket = Ticket()
        let result = await withTaskCancellationHandler {
            await job.task.value
        } onCancel: {
            Task { @MainActor in self.release(job, key: key, ticket) }
        }
        release(job, key: key, ticket)
        return Task.isCancelled ? nil : result
    }

    private func release(_ job: Job, key: String, _ ticket: Ticket) {
        guard !ticket.released else { return }
        ticket.released = true
        job.refs -= 1
        if job.refs <= 0, !job.finished {
            job.task.cancel()
            if jobs[key] === job { jobs[key] = nil }
        }
    }

    private func makeJob(_ url: URL, key: String, modified: Date) -> Job {
        let job = Job(modified: modified)
        let gate = self.gate, enumerate = self.enumerate
        let inner = Task.detached(priority: .utility) { () -> FolderMeasure? in
            await gate.acquire()
            let r: FolderMeasure? = Task.isCancelled ? nil : enumerate(url) { Task.isCancelled }
            await gate.release()
            return r
        }
        job.task = Task { @MainActor [weak self] in
            let r = await withTaskCancellationHandler { await inner.value } onCancel: { inner.cancel() }
            job.finished = true
            if let self {
                if self.jobs[key] === job { self.jobs[key] = nil }
                if let r { self.cache.put(url, modified: modified, r); self.revision &+= 1 }
            }
            return r
        }
        jobs[key] = job
        return job
    }

    /// 真正的枚举：纯同步，调用方放在后台线程。取消返回 nil；根目录读不了（无权限 / 已消失）也返回 nil。
    nonisolated static func enumerateTree(_ root: URL, isCancelled: @Sendable () -> Bool) -> FolderMeasure? {
        guard FileManager.default.isReadableFile(atPath: root.path) else { return nil }
        let keys: [URLResourceKey] = [.fileSizeKey, .totalFileAllocatedSizeKey, .isDirectoryKey]
        let keySet = Set(keys)
        guard let en = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys, options: [],
                                                      errorHandler: { _, _ in true }) else { return nil }
        var logical: Int64 = 0, allocated: Int64 = 0, files = 0
        var n = 0
        while let u = en.nextObject() as? URL {
            n += 1
            if n & 0x3F == 0, isCancelled() { return nil }
            let v = try? u.resourceValues(forKeys: keySet)
            allocated += Int64(v?.totalFileAllocatedSize ?? 0)
            if v?.isDirectory == true { continue }   // 文件夹自己不算「大小」，只算占用
            logical += Int64(v?.fileSize ?? 0)
            files += 1
        }
        return isCancelled() ? nil : FolderMeasure(logical: logical, allocated: allocated, fileCount: files)
    }

    /// 列举出来的新列表套上缓存里已有的大小（后台线程调用，排序之前）：刷新一次不会让已经算出的数字闪回「计算中」，
    /// 按大小排序时行序也不会先错后对。
    nonisolated static func attachCached(_ items: inout [FileItem], cache: FolderSizeCache = .shared) {
        for i in items.indices where FolderSizePolicy.isMeasurable(items[i]) {
            if let m = cache.get(items[i].url, modified: items[i].modified) { items[i].folderSize = m.logical }
        }
    }
}

// MARK: - 选中项合计（状态栏「选中 N 项，共 X」）

/// 选中项的大小合计：文件按自己的大小，文件夹 / 包只计已经知道的（窗格里算出的，或缓存里有的），不知道的单独数出来。
struct SelectionSize: Equatable {
    var total: Int64 = 0
    var unknownFolders = 0
    var text: String { total > 0 ? sizeStr(total) : "" }

    static func of(_ items: [FileItem], cached: (FileItem) -> FolderMeasure? = { _ in nil }) -> SelectionSize {
        var r = SelectionSize()
        for it in items {
            if FolderSizePolicy.isMeasurable(it) {
                if let f = it.folderSize, f >= 0 { r.total += f }
                else if let m = cached(it) { r.total += m.logical }
                else { r.unknownFolders += 1 }
            } else {
                r.total += (it.isDir || it.isPackage) ? 0 : it.size   // 指向文件夹的链接：不计
            }
        }
        return r
    }
}

extension SelectionSize {
    /// 状态栏「选中 N 项，共 X」。文件夹大小没算出来的不计入，有合计时提一句，免得把「不含文件夹」的数当成总数。
    func statusText(count: Int) -> String {
        var t = total > 0
            ? (count == 1 ? L("选中 1 项，共 %@", text) : L("选中 %lld 项，共 %@", count, text))
            : (count == 1 ? L("选中 1 项") : L("选中 %lld 项", count))
        if total > 0, unknownFolders > 0 {
            t += unknownFolders == 1 ? L("（不含 1 个未计算的文件夹）") : L("（不含 %lld 个未计算的文件夹）", unknownFolders)
        }
        return t
    }
}

@MainActor
extension BrowserState {
    /// 读 FolderSizeService.revision 来订阅：简介 / 列表量出新结果后状态栏跟着变。
    var selectionSize: SelectionSize {
        _ = FolderSizeService.shared.revision
        let svc = FolderSizeService.shared
        return SelectionSize.of(selectedItems) { svc.cached($0.url, modified: $0.modified) }
    }
}

// MARK: - 窗格侧：把结果批量写回

extension FileItem {
    /// 排序和合计用的大小：算出来的文件夹大小优先；没算出来的文件夹 / 包按 0（它们自己的 st_size 是目录项大小，没有意义）；读不出来（< 0）也按 0。
    var sortSize: Int64 {
        if let f = folderSize { return max(f, 0) }
        return (isDir || isPackage) ? 0 : size
    }
}

@MainActor
extension PaneState {
    /// 一批结果写回列表（一次赋值，只触发一次刷新）。键 = 路径键，值 = (修改日期, 结果)：
    /// 只写「仍是同一个修改日期」的项，旧结果不会写到已经变过的文件夹上。nil 结果 = 读不出来，记 -1。
    func applyFolderSizes(_ batch: [String: (modified: Date, measure: FolderMeasure?)]) {
        guard !batch.isEmpty else { return }
        var list = items
        var changed = false
        for i in list.indices {
            guard FolderSizePolicy.isMeasurable(list[i]), let hit = batch[list[i].url.selectionKey], hit.modified == list[i].modified else { continue }
            let v = hit.measure?.logical ?? -1
            if list[i].folderSize != v { list[i].folderSize = v; changed = true }
        }
        guard changed else { return }
        items = list
        if sortKey == .size { sortItems() }   // 按大小排序：已算出的值立刻参与排序
    }

    /// 关掉「计算所有大小」：把写进列表的数字撤回去。
    func clearFolderSizes() {
        guard items.contains(where: { $0.folderSize != nil }) else { return }
        var list = items
        for i in list.indices { list[i].folderSize = nil }
        items = list
        if sortKey == .size { sortItems() }
    }
}

/// 一栏的测量调度：列表落地 / 开关变化后调用 sync，把还没有大小的文件夹排队去量（可见行优先），结果攒一小会儿再批量写回。
/// 换了文件夹、关了开关就整体取消。
@MainActor
final class FolderSizeDriver {
    private let service: FolderSizeService
    /// 任务的容器：驱动被释放（表格关了）时，没量完的任务跟着取消
    private final class TaskBag: @unchecked Sendable {
        var tasks: [Task<Void, Never>] = []
        var flush: Task<Void, Never>?
        deinit { tasks.forEach { $0.cancel() }; flush?.cancel() }
    }
    private let bag = TaskBag()
    private var tasks: [Task<Void, Never>] { get { bag.tasks } set { bag.tasks = newValue } }
    private var flushTask: Task<Void, Never>? { get { bag.flush } set { bag.flush = newValue } }
    private var folderKey: String?
    private var requested: Set<String> = []      // 「路径键|修改日期」：已经排过队的，重复 sync 不再排
    private var failed: Set<String> = []         // 其中量不出来的（无权限）：列表刷新后重新套上「--」，不重量也不永远挂着「计算中…」
    private var pending: [String: (modified: Date, measure: FolderMeasure?)] = [:]
    weak private var flushPane: PaneState?
    var flushDelay: Duration = .milliseconds(150)
    /// 同时向服务发起的请求数（服务自己还有并发闸，这里只是别一口气排几千个任务）
    var width = 3
    /// 卷是否本地：可注入，测试里用它模拟网络卷
    var isLocal: (URL) -> Bool? = FolderSizePolicy.volumeIsLocal

    init(service: FolderSizeService? = nil) { self.service = service ?? .shared }

    var isIdle: Bool { tasks.isEmpty && pending.isEmpty }

    func sync(pane: PaneState, enabled: Bool, allowNetwork: Bool, priority: [URL] = []) {
        let key = pane.current.selectionKey
        guard enabled, FolderSizePolicy.isAllowed(in: pane.current, allowNetwork: allowNetwork, isLocal: isLocal) else {
            stop()
            if !enabled { pane.clearFolderSizes() }
            return
        }
        if folderKey != key { stop(); folderKey = key }   // 换了文件夹：旧文件夹里没量完的统统取消
        // 列表刷新会换成不带大小的新条目：量不出来的那些要把「读不出来」重新记上
        if !failed.isEmpty {
            var again: [String: (modified: Date, measure: FolderMeasure?)] = [:]
            for it in pane.items where FolderSizePolicy.isMeasurable(it) && it.folderSize == nil && failed.contains(Self.token(it)) {
                again[it.url.selectionKey] = (it.modified, nil)
            }
            pane.applyFolderSizes(again)
        }
        let first = Set(priority.map(\.selectionKey))
        var targets = pane.items.filter { it in
            FolderSizePolicy.isMeasurable(it) && it.folderSize == nil && !requested.contains(Self.token(it))
        }
        guard !targets.isEmpty else { return }
        if !first.isEmpty { targets = targets.filter { first.contains($0.url.selectionKey) } + targets.filter { !first.contains($0.url.selectionKey) } }
        for t in targets { requested.insert(Self.token(t)) }
        flushPane = pane
        let service = self.service, width = self.width
        let weak = WeakDriver(self)
        let work = Task { @MainActor in
            await Self.pump(targets.map { ($0.url, $0.modified) }, service: service, width: width, driver: weak)
        }
        tasks.append(work)
    }

    func stop() {
        tasks.forEach { $0.cancel() }; tasks = []
        flushTask?.cancel(); flushTask = nil
        pending = [:]; requested = []; failed = []; folderKey = nil
    }

    private static func token(_ it: FileItem) -> String { it.url.selectionKey + "|" + String(it.modified.timeIntervalSince1970) }

    private final class WeakDriver { weak var value: FolderSizeDriver?; init(_ v: FolderSizeDriver) { value = v } }

    /// 静态函数 + 弱引用：量到一半表格关了、驱动释放，这里立刻停手，不会因为它被任务持有而一直活着。
    private static func pump(_ targets: [(URL, Date)], service: FolderSizeService, width: Int, driver: WeakDriver) async {
        await withTaskGroup(of: (URL, Date, FolderMeasure?).self) { group in
            var next = targets.makeIterator()
            func addNext() {
                guard let (url, modified) = next.next() else { return }
                group.addTask { @MainActor in (url, modified, await service.measure(url, modified: modified)) }
            }
            for _ in 0..<width { addNext() }
            while let (url, modified, m) = await group.next() {
                guard !Task.isCancelled, let d = driver.value else { group.cancelAll(); continue }
                d.collect(url, modified, m)
                addNext()
            }
        }
        if !Task.isCancelled { driver.value?.flushNow() }
    }

    private func collect(_ url: URL, _ modified: Date, _ m: FolderMeasure?) {
        pending[url.selectionKey] = (modified, m)
        if m == nil { failed.insert(url.selectionKey + "|" + String(modified.timeIntervalSince1970)) }
        guard flushTask == nil else { return }
        flushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: self?.flushDelay ?? .milliseconds(150))
            guard !Task.isCancelled else { return }
            self?.flushNow()
        }
    }

    private func flushNow() {
        flushTask?.cancel(); flushTask = nil
        guard !pending.isEmpty, let pane = flushPane else { pending = [:]; return }
        let batch = pending; pending = [:]
        pane.applyFolderSizes(batch)
    }
}

// MARK: - 状态栏可用空间

extension PaneState {
    /// 重读当前文件夹所在卷的可用空间。列举时顺带读过一次，但删 / 拷大文件后 APFS 的数字要过一会儿才落定，
    /// 所以状态栏在列表变化后再补读一次（见 FreeSpaceRefresh）。provider 可注入（测试）。
    @MainActor
    func refreshFreeSpace(provider: @escaping @Sendable (URL) -> String = { FileLister.freeSpace($0) }) async {
        let folder = current
        let text = await Task.detached(priority: .utility) { provider(folder) }.value
        guard !Task.isCancelled, current == folder, !text.isEmpty, text != freeSpace else { return }
        freeSpace = text
    }
}

/// 状态栏上的修饰：当前窗格的列表（或文件夹）变化后安静 1.5 秒，再读一次可用空间。连续变化只读最后一次。
struct FreeSpaceRefresh: ViewModifier {
    @Environment(BrowserState.self) private var s
    private struct Trigger: Equatable { var pane: UUID; var folder: URL; var revision: Int }
    func body(content: Content) -> some View {
        let pane = s.activePane
        let _ = pane.items   // 订阅列表变化
        content.task(id: Trigger(pane: pane.id, folder: pane.current, revision: pane.itemsRevision)) {
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled else { return }
            await pane.refreshFreeSpace()
        }
    }
}
