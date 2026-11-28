import Foundation
import AppKit
import UniformTypeIdentifiers
import FilewiseCore

// F 线：统一搜索的模型。
//
// 一个搜索框、四个范围：
//   当前文件夹（即时筛选，窗格里的列表就是文件夹本身，行为沿用旧的「筛选当前栏」）
//   → 含子文件夹（递归文件名搜索，后台枚举、分批流式出结果）
//   → 这台 Mac（Spotlight，NSMetadataQuery，名称 + 内容）
//   → 文件内容（本地内容索引 ContentIndex）。
// 后三个范围的结果以平铺列表显示在当前窗格里（加「位置」列），所有常规操作照常可用。
//
// 状态归属：搜索状态属于「一个窗格 / 标签」（PaneState.search），查询词沿用 PaneState.filterText（D 线按标签保存的那个）。
// 不变式：
//  · 非「当前文件夹」范围 = 结果模式：PaneState.displayed 返回搜索结果，窗格自己的 items（文件夹列表）照常刷新、原样保留，
//    退出搜索（Esc）后原封不动地回来；
//  · 结果模式里 pane.selection 装的是「结果」。进入时记下原选中，退出时对齐回文件夹的列表（见 enterResults / leaveResults）；
//  · 窗格导航到别的文件夹（含「显示所在位置」「双击结果里的文件夹」）= 结束搜索；
//  · 每次新搜索 / 退出都会换代号（generation），旧搜索的结果一律不写回，后台枚举随任务取消尽早收工。

// MARK: - 范围

enum SearchScope: String, CaseIterable, Sendable {
    case folder, subfolders, thisMac, content

    var title: String {
        switch self {
        case .folder: return L("当前文件夹")
        case .subfolders: return L("含子文件夹")
        case .thisMac: return L("这台 Mac")
        case .content: return L("文件内容")
        }
    }
    var placeholder: String {
        switch self {
        case .folder: return L("搜索当前文件夹")
        case .subfolders: return L("搜索文件夹里的所有文件名")
        case .thisMac: return L("在这台 Mac 上搜索")
        case .content: return L("搜索文件里的文字")
        }
    }
}

// MARK: - 筛选条件

enum SearchKind: String, CaseIterable, Sendable {
    case image, document, pdf, archive, folder
    var title: String {
        switch self {
        case .image: return L("图片")
        case .document: return L("文档")
        case .pdf: return "PDF"
        case .archive: return L("压缩包")
        case .folder: return L("文件夹")
        }
    }
}

enum SearchAge: String, CaseIterable, Sendable {
    case today, week, month
    var title: String {
        switch self {
        case .today: return L("今天")
        case .week: return L("7 天内")
        case .month: return L("30 天内")
        }
    }
    /// 「今天」= 从今天零点起；「7 天内」= 含今天在内的 7 个自然日（和 Spotlight 的 $time.today(-6) 一致）
    var days: Int { switch self { case .today: return 1; case .week: return 7; case .month: return 30 } }
    func cutoff(now: Date, calendar: Calendar = .current) -> Date {
        let start = calendar.startOfDay(for: now)
        return calendar.date(byAdding: .day, value: -(days - 1), to: start) ?? start
    }
}

/// 扩展名 → 属于哪几种「种类」。UTType 查询每次几微秒，递归几十万项时不能每项都查：按扩展名缓存（线程安全，后台搜索线程也用）。
private final class ExtensionKindCache: @unchecked Sendable {
    static let shared = ExtensionKindCache()
    private let lock = NSLock()
    private var table: [String: Set<SearchKind>] = [:]
    // UTType 认不全的老格式 / 常见压缩包
    private static let legacyDocuments: Set<String> = ["doc", "dot", "ppt", "pps", "xls", "xlt", "wps", "odt", "ods", "odp"]
    private static let archives: Set<String> = ["zip", "rar", "7z", "tar", "gz", "tgz", "bz2", "xz", "zst", "dmg", "iso"]

    func kinds(forExtension ext: String) -> Set<SearchKind> {
        let e = ext.lowercased()
        lock.lock(); defer { lock.unlock() }
        if let hit = table[e] { return hit }
        var out: Set<SearchKind> = []
        if e == "pdf" { out.formUnion([.pdf, .document]) }
        if let t = UTType(filenameExtension: e) {
            if t.conforms(to: .image) { out.insert(.image) }
            if t.conforms(to: .archive) || t.conforms(to: .diskImage) { out.insert(.archive) }
            if t.conforms(to: .text) || t.conforms(to: .compositeContent) || t.conforms(to: .presentation) || t.conforms(to: .spreadsheet) { out.insert(.document) }
        }
        if Self.legacyDocuments.contains(e) { out.insert(.document) }
        if Self.archives.contains(e) { out.insert(.archive) }
        table[e] = out
        return out
    }
}

struct SearchFilters: Equatable, Sendable {
    var kind: SearchKind?
    var age: SearchAge?
    /// 大于 N MB。1 MB 跟随「使用习惯」里的大小单位：1000 进制 = 1,000,000 字节，1024 进制 = 1,048,576 字节，
    /// 与列表「大小」列的显示一致（复审 4 #12：1024 进制下显示「977 KB」的文件不能命中「大于 1 MB」）
    var minSizeMB: Int?
    var minSizeBytes: Int64? { minSizeMB.map { Int64($0) * (Habits.sizeUnit == .binary ? 1_048_576 : 1_000_000) } }

    var isActive: Bool { kind != nil || age != nil || minSizeMB != nil }

    func matches(_ item: FileItem, now: Date = Date()) -> Bool {
        if let kind {
            switch kind {
            case .folder: if !item.isDir { return false }
            default:
                if item.isDir || item.isPackage { return false }
                if !ExtensionKindCache.shared.kinds(forExtension: item.url.pathExtension).contains(kind) { return false }
            }
        }
        if let age, item.modified < age.cutoff(now: now) { return false }
        if let bytes = minSizeBytes {
            // 文件夹 / 包没有可比的「大小」（列表里显示 --），带大小条件时不算命中
            if item.isDir || item.isPackage || item.size <= bytes { return false }
        }
        return true
    }
}

// MARK: - 名称匹配（不区分大小写与变音、多词取交集、含汉字名支持全拼与首字母）

struct NameSearchMatcher: Sendable {
    private struct Term: Sendable {
        let folded: String
        let pinyinEligible: Bool
    }
    private let terms: [Term]

    var isEmpty: Bool { terms.isEmpty }

    init(query: String) {
        terms = query.split(whereSeparator: { $0.isWhitespace }).map { raw in
            let folded = Self.fold(String(raw))
            // 拼音只给至少两个字母的纯 ASCII 词：单个字母会命中几乎所有汉字名，纯噪声
            let eligible = folded.count >= 2 && folded.utf8.allSatisfy { ($0 >= 97 && $0 <= 122) || ($0 >= 48 && $0 <= 57) }
            return Term(folded: folded, pinyinEligible: eligible)
        }
    }

    static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    func matches(_ name: String) -> Bool {
        guard !terms.isEmpty else { return true }
        let folded = Self.fold(name)
        let ascii = name.utf8.allSatisfy { $0 < 0x80 }
        var keys: NameKeys?
        for t in terms {
            if folded.range(of: t.folded) != nil { continue }
            if t.pinyinEligible, !ascii {
                // 复用第一批的拼音工具（整串转换，多音字按上下文取读音）；每个名字最多转一次
                if keys == nil { keys = PinyinMatcher.keys(for: name) }
                if let k = keys, k.pinyin.contains(t.folded) || k.initials.contains(t.folded) { continue }
            }
            return false
        }
        return true
    }
}

// MARK: - 递归文件名搜索（纯函数：在调用线程上同步跑，后台调用；可取消、可流式）

enum RecursiveSearch {
    struct Config: Sendable {
        var root: URL
        var query: String
        var filters = SearchFilters()
        var includeHidden = false
        var limit = 5000
        /// 跳过前 N 个命中（「显示更多」续搜：枚举顺序在文件系统不变时是确定的，已显示的不再重发）
        var skip = 0
        var batchSize = 200
        var flushInterval: TimeInterval = 0.12
        var now = Date()
    }
    struct Outcome: Sendable {
        var emitted = 0
        var scanned = 0
        var truncated = false     // 命中数超过上限，还有更多
        var cancelled = false
    }

    /// 枚举 root 之下的所有文件和文件夹（不含 root 自己），名称命中 query（空 = 不限名称）且满足筛选条件的分批 emit。
    /// 默认跳过隐藏文件 / 文件夹和包内部（.app、.pages 包等当一个文件，不展开）；符号链接不跟随（避免环）。
    static func run(_ cfg: Config, isCancelled: () -> Bool, emit: ([FileItem]) -> Void) -> Outcome {
        var out = Outcome()
        let matcher = NameSearchMatcher(query: cfg.query)
        var opts: FileManager.DirectoryEnumerationOptions = [.skipsPackageDescendants]
        if !cfg.includeHidden { opts.insert(.skipsHiddenFiles) }
        guard let en = FileManager.default.enumerator(at: cfg.root, includingPropertiesForKeys: [.isDirectoryKey],
                                                      options: opts, errorHandler: { _, _ in true }) else { return out }
        // 枚举器给的路径以根的 realpath 为前缀（/tmp → /private/tmp）。结果的 URL 要和窗格自己的 URL 同一种写法，
        // 否则「显示所在位置」「位置」列和文件夹列表里同一个文件会有两种拼写。
        let real = WatchRoot.realpath(cfg.root.path)
        let rootPath = cfg.root.path
        func spelled(_ u: URL) -> URL {
            guard let real, real != rootPath, u.path.hasPrefix(real + "/") else { return u }
            return URL(fileURLWithPath: rootPath + u.path.dropFirst(real.count), isDirectory: (try? u.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false)
        }
        var batch: [FileItem] = []
        var lastFlush = CFAbsoluteTimeGetCurrent()
        var skipped = 0
        func flush() {
            if !batch.isEmpty { emit(batch); out.emitted += batch.count; batch.removeAll(keepingCapacity: true) }
            lastFlush = CFAbsoluteTimeGetCurrent()
        }
        while let obj = en.nextObject() {
            if isCancelled() { out.cancelled = true; return out }
            guard let enumerated = obj as? URL else { continue }
            out.scanned += 1
            let url = enumerated
            if !matcher.isEmpty, !matcher.matches(url.lastPathComponent) { continue }
            // 没有筛选条件时，跳过的命中不必建 FileItem（建一个要读一遍文件属性）
            if !cfg.filters.isActive, skipped < cfg.skip { skipped += 1; continue }
            let item = FileLister.makeItem(spelled(enumerated))
            if cfg.filters.isActive {
                guard cfg.filters.matches(item, now: cfg.now) else { continue }
                if skipped < cfg.skip { skipped += 1; continue }
            }
            if out.emitted + batch.count >= cfg.limit { out.truncated = true; break }
            batch.append(item)
            if batch.count >= cfg.batchSize || CFAbsoluteTimeGetCurrent() - lastFlush >= cfg.flushInterval { flush() }
        }
        flush()
        return out
    }
}

// MARK: - Spotlight 查询（纯函数部分）

enum SpotlightQuery {
    /// 转成 mdfind 语法的查询串（NSPredicate(fromMetadataQueryString:) 认它）。
    /// 每个词：文件名包含它，或正文里有以它开头的词；多个词取交集。没有词也没有条件 → nil（不发空查询，免得返回全盘）。
    static func queryString(query: String, filters: SearchFilters, now: Date = Date()) -> String? {
        var clauses: [String] = []
        for raw in query.split(whereSeparator: { $0.isWhitespace }) {
            let term = escape(String(raw))
            if term.isEmpty { continue }
            clauses.append("(kMDItemFSName == \"*\(term)*\"cd || kMDItemTextContent == \"\(term)*\"cd)")
        }
        if let kind = filters.kind {
            switch kind {
            case .image: clauses.append("kMDItemContentTypeTree == \"public.image\"")
            case .pdf: clauses.append("kMDItemContentType == \"com.adobe.pdf\"")
            case .archive: clauses.append("kMDItemContentTypeTree == \"public.archive\"")
            case .folder: clauses.append("kMDItemContentType == \"public.folder\"")
            case .document:
                clauses.append("(kMDItemContentTypeTree == \"public.text\" || kMDItemContentTypeTree == \"public.composite-content\""
                               + " || kMDItemContentTypeTree == \"public.presentation\" || kMDItemContentTypeTree == \"public.spreadsheet\")")
            }
        }
        if let age = filters.age {
            clauses.append(age == .today ? "kMDItemFSContentChangeDate >= $time.today" : "kMDItemFSContentChangeDate >= $time.today(-\(age.days - 1))")
        }
        if let bytes = filters.minSizeBytes { clauses.append("kMDItemFSSize > \(bytes)") }
        return clauses.isEmpty ? nil : clauses.joined(separator: " && ")
    }

    /// 词里的 * 当普通字符不行（会变成通配），去掉；引号和反斜杠转义
    static func escape(_ term: String) -> String {
        term.replacingOccurrences(of: "*", with: "")
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
}

/// 一次 Spotlight 查询。结果按「新增的」分批回调（url 列表，是否收尾）；到上限或收尾后自己停掉，不常驻、不监听后续更新。
/// 查询跑在自己的串行队列上（NSMetadataQuery.operationQueue）：逐个 NSMetadataItem 读路径（常见词第一批就有几千个）
/// 在那个队列上做，主线程只收现成的 URL 数组（复审 4 #7：旧版在主线程上读，一批 5000 个会顿几十到上百毫秒）。
/// 对外的接口与状态（start / stop / stopped / totalAvailable）仍只在主线程上用。
@MainActor
final class SpotlightSession {
    private let core = SpotlightQueryCore()
    private var onResults: (([URL], Bool) -> Void)?
    private(set) var stopped = false
    private(set) var totalAvailable = 0

    func start(queryString: String, limit: Int, onResults: @escaping ([URL], Bool) -> Void) {
        guard let predicate = NSPredicate(fromMetadataQueryString: queryString) else { onResults([], true); stopped = true; return }
        self.onResults = onResults
        core.start(predicate: predicate, limit: limit) { [weak self] urls, total, done in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.deliver(urls, total: total, done: done) } }
        }
    }

    private func deliver(_ urls: [URL], total: Int, done: Bool) {
        guard !stopped else { return }
        totalAvailable = total
        onResults?(urls, done)
        if done { stop() }
    }

    func stop() {
        stopped = true
        onResults = nil
        core.stop()
    }

    deinit { core.stop() }
}

/// SpotlightSession 的查询侧：下面的可变状态只在 queue 上读写（start / 通知 / stop 都排进这个串行队列）。
/// NSMetadataQuery 设了 operationQueue 之后，start、stop、读结果都要在那个队列上做。
private final class SpotlightQueryCore: @unchecked Sendable {
    private let queue: OperationQueue = {
        let q = OperationQueue()
        q.name = "fyi.filewise.spotlight"
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .userInitiated
        return q
    }()
    private let query = NSMetadataQuery()
    private var observers: [NSObjectProtocol] = []
    private var emit: (@Sendable ([URL], Int, Bool) -> Void)?
    private var limit = 0
    private var readCount = 0
    private var finished = false

    func start(predicate: NSPredicate, limit: Int, emit: @escaping @Sendable ([URL], Int, Bool) -> Void) {
        queue.addOperation { [self] in
            guard !finished else { return }
            self.limit = limit
            self.emit = emit
            query.operationQueue = queue
            query.predicate = predicate
            query.searchScopes = [NSMetadataQueryLocalComputerScope]
            query.notificationBatchingInterval = 0.25
            let center = NotificationCenter.default
            for name in [Notification.Name.NSMetadataQueryGatheringProgress, .NSMetadataQueryDidFinishGathering] {
                observers.append(center.addObserver(forName: name, object: query, queue: queue) { [weak self] note in
                    self?.drain(finished: note.name == .NSMetadataQueryDidFinishGathering)
                })
            }
            if !query.start() { emit([], 0, true); finish() }
        }
    }

    /// 在 queue 上
    private func drain(finished gathered: Bool) {
        guard !finished else { return }
        query.disableUpdates()
        let total = query.resultCount
        let upper = min(total, limit)
        var urls: [URL] = []
        urls.reserveCapacity(max(0, upper - readCount))
        while readCount < upper {
            if let item = query.result(at: readCount) as? NSMetadataItem,
               let path = item.value(forAttribute: NSMetadataItemPathKey) as? String {
                urls.append(URL(fileURLWithPath: path))
            }
            readCount += 1
        }
        query.enableUpdates()
        let done = gathered || readCount >= limit
        emit?(urls, total, done)
        if done { finish() }
    }

    func stop() { queue.addOperation { [self] in finish() } }

    /// 在 queue 上
    private func finish() {
        guard !finished else { return }
        finished = true
        query.stop()
        for o in observers { NotificationCenter.default.removeObserver(o) }
        observers = []
        emit = nil
    }
}

// MARK: - 结果排序（总序：同名文件在不同目录也有确定顺序）

enum SearchOrder {
    static func parentPath(_ item: FileItem) -> String { item.url.deletingLastPathComponent().path }

    static func ordered(_ a: FileItem, _ b: FileItem, key: SortKey, asc: Bool) -> Bool {
        // 与文件夹列表一致：名称 / 大小 / 类型 / 位置排序时文件夹归到一起；日期类混排
        if !key.isDateLike, a.isDir != b.isDir { return a.isDir }
        func cmp<T: Comparable>(_ x: T, _ y: T) -> ComparisonResult { x == y ? .orderedSame : (x < y ? .orderedAscending : .orderedDescending) }
        var c: ComparisonResult
        switch key {
        case .name: c = a.name.localizedStandardCompare(b.name)
        case .size: c = cmp(a.sortSize, b.sortSize)   // 与文件夹列表同一口径：文件夹自己的 st_size 是目录项大小，没有意义（复审 4 #3）
        case .kind: c = a.kind.localizedStandardCompare(b.kind)
        case .date: c = cmp(a.created, b.created)
        case .modified: c = cmp(a.modified, b.modified)
        case .added: c = cmp(a.added, b.added)
        case .location: c = parentPath(a).localizedStandardCompare(parentPath(b))
        }
        if c == .orderedSame, key != .name { c = a.name.localizedStandardCompare(b.name) }
        if c == .orderedSame { c = a.url.path.compare(b.url.path) }
        return asc ? c == .orderedAscending : c == .orderedDescending
    }

    /// 两个各自已排好序的数组归并（O(n + m)，流式追加结果时不必每批对全表重排）
    static func merge(_ a: [FileItem], _ b: [FileItem], key: SortKey, asc: Bool) -> [FileItem] {
        if a.isEmpty { return b }
        if b.isEmpty { return a }
        var out: [FileItem] = []
        out.reserveCapacity(a.count + b.count)
        var i = 0, j = 0
        while i < a.count, j < b.count {
            if ordered(b[j], a[i], key: key, asc: asc) { out.append(b[j]); j += 1 } else { out.append(a[i]); i += 1 }
        }
        if i < a.count { out.append(contentsOf: a[i...]) }
        if j < b.count { out.append(contentsOf: b[j...]) }
        return out
    }
}

enum SearchRules {
    /// 表格上落下拖放时收不收。搜索结果是一张平铺列表，不是某个文件夹：只有落在某个文件夹行上才收（目标明确），落在空白处不收。
    static func dropAllowed(inResults: Bool, onFolderRow: Bool) -> Bool { !inResults || onFolderRow }
}

enum SearchPaths {
    /// 「位置」列的文字：所在文件夹，家目录缩写成 ~
    static func display(_ folder: URL) -> String { (folder.selectionKey as NSString).abbreviatingWithTildeInPath }   // selectionKey：/private/var → /var，与别处同一种写法
}

// MARK: - 窗格的搜索状态

enum SearchPhase: Equatable { case idle, searching, done, failed(String) }

/// 后台线程里读的取消标志（Task.isCancelled 只对协作线程池里的任务有效）
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return flag }
    func cancel() { lock.lock(); flag = true; lock.unlock() }
}

/// 句柄壳：PaneSearch 释放（窗格 / 标签被关）时让后台搜索和 Spotlight 查询一起收工。
final class SearchHandles: @unchecked Sendable {
    var task: Task<Void, Never>?
    var refresh: Task<Void, Never>?
    var spotlight: SpotlightSession?
    deinit {
        task?.cancel(); refresh?.cancel()
        if let s = spotlight { DispatchQueue.main.async { MainActor.assumeIsolated { s.stop() } } }
    }
}

@MainActor
@Observable
final class PaneSearch {
    static let pageSize = 5000          // 递归 / Spotlight 一页的结果上限
    static let contentPageSize = 500    // 内容索引一页（每条带摘要，比文件名重）

    // 用户可见状态
    private(set) var scope: SearchScope = .folder
    private(set) var filters = SearchFilters()
    var barVisible = false               // 搜索栏（范围 + 条件）是否展开
    private(set) var results: [FileItem] = []
    private(set) var resultsRevision = 0
    private(set) var phase: SearchPhase = .idle
    private(set) var truncated = false
    /// 结果的排序；nil = 按引擎给的顺序（文件内容范围 = 相关度）。独立于文件夹自己的「每文件夹排序记忆」。
    private(set) var sortKey: SortKey? = .name
    private(set) var sortAsc = true

    @ObservationIgnored private(set) var snippets: [String: String] = [:]
    @ObservationIgnored weak var pane: PaneState?
    /// 内容索引的来源；测试里换成临时库的实例
    @ObservationIgnored var contentIndexProvider: () -> ContentIndex = { ContentIndex.shared }
    @ObservationIgnored private let handles = SearchHandles()
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var savedSelection: Set<URL>?
    /// 递归 / Spotlight 一页的上限（测试里调小，验「显示更多」）
    @ObservationIgnored var recursivePageSize = PaneSearch.pageSize
    @ObservationIgnored private var limit = PaneSearch.pageSize
    @ObservationIgnored private var emittedCount = 0
    @ObservationIgnored private var pendingSelectionKeys: Set<String> = []
    @ObservationIgnored private var lastQuery = ""

    // MARK: 派生

    var query: String { (pane?.filterText ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
    /// 结果模式：非「当前文件夹」范围。窗格里显示的是搜索结果，不是文件夹列表。
    var showsResults: Bool { scope != .folder }
    /// 引擎该不该跑：有词；或（递归 / Spotlight 范围）只有筛选条件
    var canRun: Bool { showsResults && (!query.isEmpty || (scope != .content && filters.isActive)) }
    /// Esc 该不该动手
    var isEngaged: Bool { barVisible || showsResults || filters.isActive || !(pane?.filterText.isEmpty ?? true) }
    var contentIndexOff: Bool { scope == .content && !contentIndexProvider().enabled }
    func snippet(for url: URL) -> String? { snippets[url.selectionKey] }

    private func pageSize(for scope: SearchScope) -> Int { scope == .content ? Self.contentPageSize : recursivePageSize }

    // MARK: 用户动作

    func setScope(_ new: SearchScope) {
        guard new != scope else { return }
        let wasResults = showsResults
        scope = new
        barVisible = true
        limit = pageSize(for: new)
        sortKey = new == .content ? nil : .name
        sortAsc = true
        if new == .folder {
            leaveResults(restoreSelection: true)
        } else {
            if !wasResults { enterResults() }
            restart(debounce: .zero)
        }
    }

    func setFilters(_ f: SearchFilters) {
        guard f != filters else { return }
        filters = f
        barVisible = true
        if showsResults { limit = pageSize(for: scope); restart(debounce: .zero) }
    }

    /// PaneState.filterText 的 setter 调这里（每次赋值）。「当前文件夹」范围是表格里的即时筛选，不需要引擎。
    func queryChanged() {
        let q = pane?.filterText ?? ""
        guard q != lastQuery else { return }
        lastQuery = q
        if !q.isEmpty { barVisible = true }
        guard showsResults else { return }
        limit = pageSize(for: scope)
        restart(debounce: scope == .thisMac ? .milliseconds(300) : .milliseconds(200))
    }

    /// 退出搜索（Esc）：清词、清条件、回到「当前文件夹」，文件夹列表和原选中原样回来。
    func exit() {
        let was = showsResults
        scope = .folder
        filters = SearchFilters()
        barVisible = false
        sortKey = .name; sortAsc = true
        limit = recursivePageSize
        if let p = pane, !p.filterText.isEmpty { p.filterText = "" }
        lastQuery = ""
        if was { leaveResults(restoreSelection: true) } else { stopEngine() }
    }

    /// 窗格导航到别的文件夹（PaneState.go 调用）。「当前文件夹」范围不动：筛选词跟着窗格走，和以前一样。
    func endForNavigation() {
        guard showsResults else { return }
        scope = .folder
        filters = SearchFilters()
        barVisible = false
        sortKey = .name; sortAsc = true
        limit = recursivePageSize
        if let p = pane, !p.filterText.isEmpty { p.filterText = "" }
        lastQuery = ""
        leaveResults(restoreSelection: false)
    }

    func setSort(_ key: SortKey) {
        if sortKey == key { sortAsc.toggle() } else { sortKey = key; sortAsc = !key.isDateLike }
        resort()
    }
    func applySort(_ key: SortKey, asc: Bool) {
        guard sortKey != key || sortAsc != asc else { return }
        sortKey = key; sortAsc = asc
        resort()
    }

    /// 「显示更多」：上限加一页。递归范围接着上次的位置续搜；其余范围带新上限重查，结果就绪后整体替换。
    func showMore() {
        guard showsResults, truncated, phase != .searching else { return }
        limit += pageSize(for: scope)
        restart(debounce: .zero, silent: scope != .subfolders, append: scope == .subfolders)
    }

    // MARK: 选中（结果模式下 pane.selection 装的是结果）

    /// PaneState.assignSelection 在结果模式下转到这里：只收结果里有的。
    /// 重命名这类操作写进来的新 URL 要等重搜完才在结果里，先记下，结果就绪后补选。
    func assignSelection(_ urls: Set<URL>) {
        let mine = PaneState.align(urls, to: results)
        if mine.isEmpty { pendingSelectionKeys = Set(urls.map(\.selectionKey)); return }
        pane?.selection = mine
    }

    private func applyPendingSelection(final: Bool) {
        guard !pendingSelectionKeys.isEmpty else { return }
        let hit = results.filter { pendingSelectionKeys.contains($0.url.selectionKey) }.map(\.url)
        if !hit.isEmpty { pane?.selection = Set(hit) }
        if final || !hit.isEmpty { pendingSelectionKeys = [] }
    }

    // MARK: 进出结果模式

    private func enterResults() {
        savedSelection = pane?.selection ?? []
        pane?.selection = []
        clearResults()
    }

    private func leaveResults(restoreSelection: Bool) {
        stopEngine()
        clearResults()
        phase = .idle
        pendingSelectionKeys = []
        if let p = pane {
            if restoreSelection, let saved = savedSelection { p.selection = PaneState.align(saved, to: p.items) }
            else if !restoreSelection { p.selection = [] }
        }
        savedSelection = nil
    }

    private func clearResults() {
        results = []
        snippets = [:]
        truncated = false
        emittedCount = 0
        resultsRevision &+= 1
    }

    // MARK: 引擎

    private struct Job: Sendable {
        var scope: SearchScope
        var query: String
        var filters: SearchFilters
        var root: URL
        var includeHidden: Bool
        var limit: Int
        var skip: Int
    }

    /// 标签关闭（PaneState.shutDown）：停掉进行中的搜索。递归枚举只在流里来新结果时才检查窗格还在不在，
    /// 很少命中的词在大目录树里可能一直走到底（复审 4 #4）。
    func cancelAll() {
        stopEngine()
        if phase == .searching { phase = .idle }
    }

    private func stopEngine() {
        generation += 1
        handles.task?.cancel(); handles.task = nil
        handles.refresh?.cancel(); handles.refresh = nil
        handles.spotlight?.stop(); handles.spotlight = nil
    }

    /// silent：保留旧结果，新结果攒齐后一次性替换（文件操作后的刷新、「显示更多」）；append：在已有结果后面续搜。
    private func restart(debounce: Duration, silent: Bool = false, append: Bool = false) {
        stopEngine()
        guard showsResults else { return }
        guard canRun else {
            if !silent { clearResults() }
            phase = .idle
            truncated = false
            return
        }
        if !silent && !append { clearResults() }
        phase = .searching
        let gen = generation
        let job = Job(scope: scope, query: query, filters: filters, root: pane?.current ?? FileManager.default.homeDirectoryForCurrentUser,
                      includeHidden: pane?.owner?.showHidden ?? false, limit: append ? pageSize(for: scope) : limit, skip: append ? emittedCount : 0)
        handles.task = Task { [weak self] in
            if debounce > .zero { try? await Task.sleep(for: debounce) }
            guard !Task.isCancelled, let self, self.generation == gen else { return }
            switch job.scope {
            case .folder: break
            case .subfolders: await self.runRecursive(job, gen: gen, silent: silent)
            case .content: await self.runContent(job, gen: gen)
            case .thisMac: await self.runSpotlight(job, gen: gen, silent: silent)
            }
        }
    }

    /// 窗格的文件夹列表重新落地（文件操作后的 softRefresh、目录监听、手动刷新）：结果可能已经过期（删了 / 改名了 / 新增了），静默重搜。
    func folderReloaded() {
        guard showsResults, canRun else { return }
        handles.refresh?.cancel()
        handles.refresh = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self else { return }
            self.handles.refresh = nil
            self.restart(debounce: .zero, silent: true)
        }
    }

    /// 测试用：等当前搜索（含它的防抖、静默重搜）跑完
    func waitUntilIdle() async {
        while true {
            if let r = handles.refresh { await r.value; continue }
            guard let t = handles.task else { return }
            await t.value
            if handles.task == t, handles.refresh == nil { return }
        }
    }

    private enum RecursiveEvent { case batch([FileItem]), done(RecursiveSearch.Outcome) }

    private func runRecursive(_ job: Job, gen: Int, silent: Bool) async {
        let cfg = RecursiveSearch.Config(root: job.root, query: job.query, filters: job.filters, includeHidden: job.includeHidden,
                                         limit: job.limit, skip: job.skip)
        // 枚举是长时间的同步阻塞活（文件系统调用）：不放进 Swift 并发的协作线程池（线程数只有核数，占着一个几秒会拖慢
        // 池里别的任务：Task.sleep 的定时、别处的后台排序……），放在自己的 GCD 队列线程上，取消靠一个原子标志。
        let stream = AsyncStream<RecursiveEvent> { cont in
            let flag = CancelFlag()
            DispatchQueue.global(qos: .userInitiated).async {
                let outcome = RecursiveSearch.run(cfg, isCancelled: { flag.isCancelled }, emit: { cont.yield(.batch($0)) })
                cont.yield(.done(outcome))
                cont.finish()
            }
            cont.onTermination = { _ in flag.cancel() }
        }
        var collected: [FileItem] = []
        for await event in stream {
            guard gen == generation, pane != nil else { return }   // 被新搜索 / 退出顶掉，或窗格 / 标签已关：离开循环，流终止，后台枚举收到取消
            switch event {
            case .batch(let b):
                if silent { collected += b } else { await receive(b, gen: gen) }
                // 后台出结果比主线程归并得快时，流里会积压：next() 有现成元素就不挂起，不让出线程会把主线程一口气占到积压清空。
                // 每批之后让一下，界面事件（点击、滚动、下一次键入）在批与批之间照常处理。
                await Task.yield()
            case .done(let o):
                if o.cancelled { return }
                if silent { await replaceResults(collected, gen: gen) }
                guard gen == generation else { return }
                truncated = o.truncated
                finish()
            }
        }
    }

    private func runContent(_ job: Job, gen: Int) async {
        let index = contentIndexProvider()
        guard index.enabled else { phase = .done; return }   // 说明页由视图负责
        let rows = await index.search(job.query, limit: job.limit)
        guard gen == generation else { return }
        let built: [(item: FileItem, snippet: String)] = await Task.detached(priority: .userInitiated) {
            rows.compactMap { r in
                guard FileManager.default.fileExists(atPath: r.url.path) else { return nil }   // 索引可能滞后：文件已经没了
                return (FileLister.makeItem(r.url), r.snippet)
            }
        }.value
        guard gen == generation else { return }
        let kept = built.filter { job.filters.matches($0.item) }
        var snips: [String: String] = [:]
        for k in kept where !k.snippet.isEmpty { snips[k.item.url.selectionKey] = k.snippet }
        await replaceResults(kept.map(\.item), snippets: snips, gen: gen)
        guard gen == generation else { return }
        truncated = rows.count >= job.limit
        finish()
    }

    private func runSpotlight(_ job: Job, gen: Int, silent: Bool) async {
        guard let qs = SpotlightQuery.queryString(query: job.query, filters: job.filters) else { phase = .idle; return }
        let session = SpotlightSession()
        handles.spotlight = session
        let stream = AsyncStream<(urls: [URL], done: Bool)> { cont in
            session.start(queryString: qs, limit: job.limit) { urls, done in
                cont.yield((urls, done))
                if done { cont.finish() }
            }
            if session.stopped { cont.finish() }
            cont.onTermination = { _ in DispatchQueue.main.async { MainActor.assumeIsolated { session.stop() } } }
        }
        let includeHidden = job.includeHidden
        var collected: [FileItem] = []
        for await (urls, done) in stream {
            guard gen == generation, pane != nil else { return }
            let wanted = includeHidden ? urls : urls.filter { u in !u.pathComponents.contains { $0.hasPrefix(".") } }
            let items = await Task.detached(priority: .userInitiated) { wanted.map { FileLister.makeItem($0) } }.value
            guard gen == generation else { return }
            if silent { collected += items } else { await receive(items, gen: gen) }
            if done {
                if silent { await replaceResults(collected, gen: gen) }
                guard gen == generation else { return }
                truncated = session.totalAvailable > job.limit
                finish()
            }
        }
        if gen == generation, phase == .searching { finish() }   // 流意外结束（Spotlight 没启动）也要收尾，不能一直转圈
    }

    // MARK: 结果写入

    private func finish() {
        phase = .done
        applyPendingSelection(final: true)
        resultsRevision &+= 1
        handles.spotlight = nil
    }

    /// 排序 / 归并：结果多了在主线程上做要几十到几百毫秒（逐个 localizedStandardCompare），放后台做，主线程只换数组。
    private static let offMainThreshold = 500

    private static func sorted(_ items: [FileItem], key: SortKey?, asc: Bool) async -> [FileItem] {
        guard let key, items.count > 1 else { return items }
        if items.count < offMainThreshold {
            var l = items; l.sort { SearchOrder.ordered($0, $1, key: key, asc: asc) }; return l
        }
        return await Task.detached(priority: .userInitiated) {
            var l = items; l.sort { SearchOrder.ordered($0, $1, key: key, asc: asc) }; return l
        }.value
    }

    private static func merged(_ base: [FileItem], with batch: [FileItem], key: SortKey?, asc: Bool) async -> [FileItem] {
        guard let key else { return base + batch }
        if base.count + batch.count < offMainThreshold {
            var b = batch; b.sort { SearchOrder.ordered($0, $1, key: key, asc: asc) }
            return SearchOrder.merge(base, b, key: key, asc: asc)
        }
        return await Task.detached(priority: .userInitiated) {
            var b = batch; b.sort { SearchOrder.ordered($0, $1, key: key, asc: asc) }
            return SearchOrder.merge(base, b, key: key, asc: asc)
        }.value
    }

    /// 流式追加一批：批内排序后与已有结果归并
    private func receive(_ batch: [FileItem], gen: Int) async {
        guard !batch.isEmpty else { return }
        emittedCount += batch.count
        while true {
            let key = sortKey, asc = sortAsc, rev = resultsRevision
            let merged = await Self.merged(results, with: batch, key: key, asc: asc)
            guard gen == generation else { return }
            if rev == resultsRevision, key == sortKey, asc == sortAsc {
                results = merged
                resultsRevision &+= 1
                break
            }
            // 归并期间结果被别处改写（用户换了排序……）：按最新状态重来
        }
        applyPendingSelection(final: false)
    }

    /// 整体替换（静默刷新、内容 / 「显示更多」重查）。选中里已经不在新结果中的丢掉。
    private func replaceResults(_ items: [FileItem], snippets snips: [String: String] = [:], gen: Int) async {
        var list = items
        while true {
            let key = sortKey, asc = sortAsc
            list = await Self.sorted(items, key: key, asc: asc)
            guard gen == generation else { return }
            if key == sortKey, asc == sortAsc { break }
        }
        results = list
        snippets = snips
        emittedCount = list.count
        resultsRevision &+= 1
        if let p = pane, !p.selection.isEmpty { p.selection = PaneState.align(p.selection, to: list) }
    }

    /// 换了排序：小结果集当场排（同步），大的放后台排，排的是旧快照就对最新的再来
    @ObservationIgnored private var resortGen = 0
    private func resort() {
        guard let key = sortKey else { return }
        resortGen += 1
        if results.count < Self.offMainThreshold {
            var list = results
            list.sort { SearchOrder.ordered($0, $1, key: key, asc: sortAsc) }
            results = list
            resultsRevision &+= 1
            return
        }
        let gen = resortGen, asc = sortAsc, snapshot = results, rev = resultsRevision
        Task { [weak self] in
            let list = await Self.sorted(snapshot, key: key, asc: asc)
            guard let self, gen == self.resortGen else { return }
            if rev != self.resultsRevision { self.resort(); return }
            self.results = list
            self.resultsRevision &+= 1
        }
    }
}

// MARK: - 窗口级命令（菜单、快捷键、右键菜单共用）

@MainActor
extension BrowserState {
    /// ⌘F：展开搜索栏并把焦点给搜索框（范围保持窗格当前的）
    func focusSearch() {
        activePane.search.barVisible = true
        filterFocusTick += 1
    }
    /// ⇧⌘F：直接切到「文件内容」范围
    func searchContents() {
        activePane.search.setScope(.content)
        filterFocusTick += 1
    }
    func setSearchScope(_ scope: SearchScope) {
        activePane.search.setScope(scope)
        filterFocusTick += 1
    }
    func exitSearch() { activePane.search.exit() }

    /// 当前窗格正显示搜索结果：粘贴、新建文件夹、拖入这类「只对某个文件夹成立」的动作此时没有明确的目标，一律不做
    var inSearchResults: Bool { activePane.search.showsResults }
    /// 菜单 / 快捷键入口用：结果模式下返回 false 并在状态栏说明原因
    func folderActionAllowed() -> Bool {
        guard inSearchResults else { return true }
        status = L("搜索结果里没有「当前文件夹」，请先退出搜索或进入一个文件夹")
        return false
    }

    /// 「显示所在位置」：进入文件所在的文件夹并选中它（同时结束搜索）
    func revealInFolder(_ url: URL) {
        activePane.navigate(to: url.deletingLastPathComponent(), selecting: [url])
    }
}
