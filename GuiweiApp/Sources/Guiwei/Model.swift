import SwiftUI
import Foundation
import Observation
import AppKit
import FilewiseCore

struct Proposal: Sendable {
    let url: URL
    let oldName: String
    var newName: String
    var confidence: String
    var reason: String
    var changed: Bool

    /// 对照表里默认勾不勾：有改动且把握不是「低」才默认勾（低把握的建议由用户自己决定要不要）。
    var defaultAccept: Bool { changed && confidence != "low" }
}

/// 改名之后「顺手归位」的一条候选（2026-12-09 首日路径）：场景识别高把握给出了归宿的文件。
/// url 是改名后的当前位置；folder 是相对文件所在目录的归宿（可嵌套，如「财务/2026-06」）。
struct FilingCandidate: Identifiable, Sendable {
    let id = UUID()
    let url: URL
    let folder: String
    let kind: String   // ScenarioKind.rawValue，遥测用
}

/// 归位完成后的结果条：让用户亲眼看到文件去了哪，一键去看 / 撤销。
struct FilingResult: Equatable {
    let count: Int
    let folderLabel: String   // 第一个归宿的相对路径，界面展示用
    let folderURL: URL        // 第一个归宿的绝对路径，「去看看」导航用
    let fileURL: URL          // 第一个被归位文件的新位置，「去看看」后选中它
}

/// 整理结果的四个数（状态栏、工具条「应用 · n」都取这一份，保证文案与勾选一致）。
struct OrganizeCounts: Equatable {
    var suggested = 0   // 有建议名的
    var checked = 0     // 有建议且已勾选的
    var low = 0         // 有建议但把握低的
    var kept = 0        // 读过、但保持原样的

    init(_ items: [FileItem]) {
        for it in items {
            if it.suggestion != nil {
                suggested += 1
                if it.accept { checked += 1 }
                if it.conf == "low" { low += 1 }
            } else if !it.reason.isEmpty && !it.organizing {
                kept += 1
            }
        }
    }

    /// 「7 个有建议，已勾选 5 个 · 2 个把握低，默认没勾 · 2 个保持原样」
    var summary: String {
        var parts = [L("%lld 个有建议，已勾选 %lld 个", suggested, checked)]
        if low > 0 { parts.append(L("%lld 个把握低，默认没勾", low)) }
        if kept > 0 { parts.append(L("%lld 个保持原样", kept)) }
        return parts.joined(separator: " · ")
    }
}

// date = 创建日期（沿用旧的存档值 "date"，每文件夹排序记忆里已有这个值）；modified / added 是后加的
enum SortKey: String {
    case name, size, kind, date, modified, added
    case location   // 仅搜索结果的「位置」列用（见 PaneSearch）；文件夹列表没有这一列，也不会写进每文件夹排序记忆
    /// 日期类排序：首选降序（最新在最前），文件与文件夹混排
    var isDateLike: Bool { self == .date || self == .modified || self == .added }
}
enum ViewMode: String { case list, icon }

// 窗格布局：单栏 / 双栏 / 品字（上一下二）/ 田字（2×2）
enum PaneLayout: String, CaseIterable {
    case single, dual, triPin, quad
    var count: Int { switch self { case .single: 1; case .dual: 2; case .triPin: 3; case .quad: 4 } }
    var label: String { switch self { case .single: L("单栏"); case .dual: L("双栏"); case .triPin: L("品字（三）"); case .quad: L("田字（四）") } }
    var icon: String { switch self { case .single: "square"; case .dual: "rectangle.split.2x1"; case .triPin: "rectangle.split.3x1"; case .quad: "square.grid.2x2" } }
}

struct FileItem: Identifiable, Equatable {
    var id: URL { url }
    let url: URL
    var name: String
    /// 当文件夹用：真文件夹，或指向文件夹的符号链接 / 替身。包（.app、.pages…）不算，它们是文件。
    let isDir: Bool
    let size: Int64
    let modified: Date
    let created: Date
    var added: Date = .distantPast   // 添加到当前文件夹的日期
    var kind: String = ""
    var tags: [String] = []
    var isHidden: Bool = false
    var isAlias: Bool = false
    var isOnline: Bool = false      // 云盘在线文件（dataless，仅云端未下载）
    var isPackage: Bool = false     // 包：访达里是一个文件，双击启动 / 打开而不是进入
    var isSymlink: Bool = false
    var linkTarget: URL? = nil      // 符号链接 / 替身指向的文件夹（isDir 为真时双击进入它）
    var suggestion: String? = nil
    var conf: String = "—"
    var reason: String = ""
    var accept: Bool = false
    var organizing: Bool = false    // 整理进行中、还没轮到读这个文件（对照表的「读到」格显示「正在读取…」）
    /// 文件夹 / 包递归算出的大小（「计算所有大小」开启时由 FolderSizeService 填，见 FolderSizeService.swift）。
    /// nil = 没算（或功能关着）；< 0 = 读不出来（无权限）。
    var folderSize: Int64? = nil

    /// 双击 / 进入时真正导航到的位置
    var navigationURL: URL { linkTarget ?? url }
    var isLink: Bool { isSymlink || isAlias }
}

enum LoadPhase: Equatable {
    case loading                         // 刚切目录、列表还没落地
    case loaded
    case failed(DirectoryListError)      // 列不出来（无权限等），和「真的空」区分开
}

// 一栏：一个独立的文件夹浏览状态（双栏时每栏一份）
@Observable
@MainActor
final class PaneState: Identifiable {
    let id = UUID()
    var current: URL
    // items 手写观察：每次赋值（含 items[i].x = … 的原地改动）都推进 itemsRevision，
    // 表格据此判断「列表有没有变」，不必每次选中变化都对全表重算签名（5 万项时一次 87 ms）。
    @ObservationIgnored private var _items: [FileItem] = []
    @ObservationIgnored private(set) var itemsRevision = 0
    var items: [FileItem] {
        get { access(keyPath: \.items); return _items }
        set { withMutation(keyPath: \.items) { _items = newValue; itemsRevision &+= 1 } }
    }
    var selection: Set<URL> = []
    var back: [URL] = []
    var forward: [URL] = []
    var sortKey: SortKey = .name
    var sortAsc = true
    // 筛选词 = 搜索框里的词（四个范围共用）。赋值要通知 PaneSearch：非「当前文件夹」范围时它据此重搜。
    @ObservationIgnored private var _filterText = ""
    var filterText: String {
        get { access(keyPath: \.filterText); return _filterText }
        set { withMutation(keyPath: \.filterText) { _filterText = newValue }; search.queryChanged() }
    }
    var freeSpace = ""
    /// 统一搜索的状态（范围 / 条件 / 结果）。窗格 = 一个标签，搜索状态跟着它走。
    let search = PaneSearch()
    // 加载状态：切目录后旧内容立即清空，phase 区分「还在列」「列完了」「列不出来」。
    var phase: LoadPhase = .loading
    var showLoadingIndicator = false   // 列了超过 200 ms 才亮，快目录不闪
    @ObservationIgnored var watcher: FSWatcher?
    @ObservationIgnored weak var owner: BrowserState?
    // 导航后待选中的项（「定位」、地址栏输入文件路径、别的 App 的「在访达中显示」）。
    // 导航会异步重新列目录，列完会按 preserveSelection=false 清空选中——所以不能在 navigate
    // 之后立刻给 selection 赋值，要等列表落地后再应用。
    @ObservationIgnored var pendingSelection: Set<URL> = []
    // 列表落地后执行一次的动作（「进入并 AI 整理」要等新文件夹的列表到手才能整理）。每次 go() 都会重置：
    // 导航被别的导航顶掉、目录列不出来、回退到别处时，这个动作随之作废，不会在错误的文件夹上执行。
    @ObservationIgnored private var afterNextLoad: (() -> Void)?
    // 列目录的实现。测试里换成会报错 / 延迟的替身，复现网络卷的各种错误；生产恒为 FileLister.listing。
    @ObservationIgnored var lister: @Sendable (URL, Bool, () -> Bool) -> DirectoryListing = { folder, showHidden, isCancelled in
        FileLister.listing(folder, showHidden: showHidden, isCancelled: isCancelled)
    }
    // 列举（复审 4 #1）：running = 正在跑的那次（文件夹、取消标志、要不要保留选中）。同一文件夹同时只跑一次，
    // 期间来的刷新只记进 relistAfter（值 = 补列时要不要保留选中，几次合并时有一次不保留就不保留），跑完按最新状态补列一次；
    // 只有最新一次列举的结果写回。
    @ObservationIgnored private var running: (folder: URL, flag: CancelFlag, preserveSelection: Bool)?
    @ObservationIgnored private var relistAfter: Bool?
    @ObservationIgnored private var loadingTimer: Task<Void, Never>?
    @ObservationIgnored private var resortGen = 0
    @ObservationIgnored private var unmountToken: NotificationToken?
    // displayed 缓存：键 = 列表版本 + 筛选词 + 标签过滤
    @ObservationIgnored private var displayedCache: [FileItem] = []
    @ObservationIgnored private var displayedCacheRev = -1
    @ObservationIgnored private var displayedCacheFilter = ""
    @ObservationIgnored private var displayedCacheTag: String?
    @ObservationIgnored private var displayedCacheFilters = SearchFilters()
    @ObservationIgnored private var displayedInSearch = false
    @ObservationIgnored private var displayedSearchRev = -1
    @ObservationIgnored private var displayedSearchTag: String?
    @ObservationIgnored private(set) var displayedStamp = 0
    // 导航记忆（D 线，见 NavMemory.swift）：离开某文件夹时的选中与滚动位置，后退 / 前进回来时恢复；
    // scrollRestore 是交给表格的一次性滚动恢复请求（列表落地、目标行出现时兑现）。
    @ObservationIgnored var folderMemory: [String: FolderViewMemory] = [:]
    @ObservationIgnored var folderMemoryOrder: [String] = []
    @ObservationIgnored var scrollRestore: PendingScrollRestore?
    // 会话恢复出来的后台标签：先不列目录、不挂监听，第一次切到它时再列（见 TabBar.swift）。
    // 列过的标签退到后台后收到刷新也走这条路：rebuild 只记一笔（staleWhileHidden），切回来时 go() 补列一次。
    @ObservationIgnored var deferredLoad = false
    @ObservationIgnored private(set) var staleWhileHidden = false
    @ObservationIgnored private(set) var isShutDown = false

    init(_ folder: URL, owner: BrowserState?) {
        self.current = folder.standardizedFileURL; self.owner = owner
        // 外部推出所在的卷（NSWorkspace 的通知走自己的中心，不是 default）：窗格要立刻回退到最近存在的上层
        unmountToken = NotificationToken(center: NSWorkspace.shared.notificationCenter,
                                         name: NSWorkspace.didUnmountNotification) { [weak self] note in
            let vol = (note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL)?.path
            Task { @MainActor in
                guard let self else { return }
                if let vol, !(self.current.path == vol || self.current.path.hasPrefix(vol + "/")) { return }
                self.rebuild(preserveSelection: true)
            }
        }
        search.pane = self
    }

    var canUp: Bool { current.standardizedFileURL.path != "/" }   // 根目录不能再上（避免 / → /.. 无限 ..）
    var canBack: Bool { !back.isEmpty }
    var canForward: Bool { !forward.isEmpty }
    /// 选中项所在的列表：结果模式 = 搜索结果，否则 = 文件夹列表
    private var selectionSource: [FileItem] { search.showsResults ? search.results : items }
    var selectedItems: [FileItem] { selectionSource.filter { selection.contains($0.url) } }
    // 包（.app 等）是文件，但不是 AI 命名的对象
    var selectedFileURLs: [URL] { selectionSource.filter { selection.contains($0.url) && !$0.isDir && !$0.isPackage }.map { $0.url } }
    var displayed: [FileItem] {
        let tag = owner?.tagFilter
        if search.showsResults {           // 结果模式：窗格里显示搜索结果（读取即订阅结果与版本）
            let rev = search.resultsRevision
            let results = search.results
            if !displayedInSearch || displayedSearchRev != rev || displayedSearchTag != tag {
                displayedInSearch = true; displayedSearchRev = rev; displayedSearchTag = tag
                displayedStamp &+= 1
            }
            guard let t = tag else { return results }
            return results.filter { $0.tags.contains(t) }
        }
        if displayedInSearch { displayedInSearch = false; displayedCacheRev = -1; displayedStamp &+= 1 }   // 退出搜索：文件夹列表重新当家
        let all = items                    // 读取即订阅
        let filter = filterText
        let filters = search.filters
        if displayedCacheRev == itemsRevision, displayedCacheFilter == filter, displayedCacheTag == tag, displayedCacheFilters == filters { return displayedCache }
        let now = Date()
        let matcher = NameSearchMatcher(query: filter)   // 与递归搜索同一套：多词取交集、汉字名可用全拼和首字母
        let list = (filter.isEmpty && tag == nil && !filters.isActive) ? all : all.filter { it in
            if !filter.isEmpty, !matcher.matches(it.name) { return false }
            if let t = tag, !it.tags.contains(t) { return false }
            if filters.isActive, !filters.matches(it, now: now) { return false }
            return true
        }
        displayedCache = list
        displayedCacheRev = itemsRevision; displayedCacheFilter = filter; displayedCacheTag = tag; displayedCacheFilters = filters
        displayedStamp &+= 1
        return list
    }
    /// 窗格底部「共 N 项」。数据由这里给，StatusBar 想用也可以直接读 activePane.countText。
    var countText: String {
        let shown = displayed.count, total = items.count
        // 英文单复数：1 项写 “1 item”，不是 “1 items”（中文两条同文）
        if shown == total { return total == 1 ? L("共 1 项") : L("共 %lld 项", total) }
        return total == 1 ? L("显示 %lld 项，共 1 项", shown) : L("显示 %lld 项，共 %lld 项", shown, total)
    }

    /// restoreView：后退 / 前进（含历史菜单跳转）时为真——回到的文件夹恢复离开时的选中与滚动位置。
    func go(_ folder: URL, record: Bool, restoreView: Bool = false, then: (() -> Void)? = nil) {
        // 列过的后台标签在后台期间过期了（见 rebuild）：切回来时 TabBar 照「第一次切过去」的路子调 go(current)，
        // 这里只补列一次，选中、滚动位置原样保留，不当成一次新导航
        if staleWhileHidden, !record, then == nil, folder.standardizedFileURL == current {
            staleWhileHidden = false; deferredLoad = false
            rebuild(preserveSelection: true)
            return
        }
        staleWhileHidden = false
        afterNextLoad = then
        deferredLoad = false
        let target = folder.standardizedFileURL   // 解析掉 .. / .，根目录不再渗入 ..
        let changing = target != current
        rememberView()                             // 离开前记下这个文件夹的选中与滚动（NavMemory.swift）
        if changing { search.endForNavigation() }   // 进了别的文件夹 = 结束搜索（含「显示所在位置」、双击结果里的文件夹）
        if record && target != current { back.append(current); forward = [] }
        current = target
        prepareViewRestore(for: target, restoring: restoreView)
        if let fv = Store.shared.sortFor(target), let k = SortKey(rawValue: fv.sortKey) {   // 每文件夹排序记忆
            sortKey = k; sortAsc = fv.asc
        }
        Store.shared.recordVisit(target)          // frecency 打点
        owner?.saveSession()                       // 记住窗格布局/路径，下次启动回到这里
        owner?.applyFolderViewMode(for: self)      // 每文件夹记住列表 / 图标视图
        armWatcher()
        // 面包屑已是新路径时，列表不能还是旧内容（双击会按旧项导航、粘贴会进新目录）：旧内容立即清空
        if changing || phase != .loaded {
            items = []; selection = []
            phase = .loading
            startLoadingTimer()
        }
        rebuild(preserveSelection: false)
    }
    func navigate(to folder: URL) { go(folder, record: true) }
    /// 进入 folder，列表落地后执行 then（只执行一次；中途被别的导航顶掉或目录读不出来则不执行）。
    func navigate(to folder: URL, then: @escaping () -> Void) { go(folder, record: true, then: then) }
    /// 进入 folder，并在列表落地后选中 items（按标准化路径匹配）。
    func navigate(to folder: URL, selecting items: [URL]) {
        pendingSelection = Set(items.map { $0.standardizedFileURL })
        go(folder, record: true)
    }
    /// 程序写入选中（BrowserState.selection 的写入口，任务收尾、新建 / 改名 / 解压后选中结果都走这里）：只收本窗格当前文件夹里的项。
    /// 后台任务结束时写的是「当前激活窗格」，而用户可能早已切到另一个窗格（当前文件夹不同）——那些 URL 在这个窗格里找不到，
    /// 写进去只会把用户在这个窗格里的选中冲掉（下一次刷新还会把它清空）。一个都不属于这里就整个忽略，保持用户现有的选中。
    func assignSelection(_ urls: Set<URL>) {
        if urls.isEmpty { selection = []; return }
        if search.showsResults { search.assignSelection(urls); return }   // 结果模式：选的是结果（可能散在各个文件夹里）
        let here = current.selectionKey
        let mine = urls.filter { $0.deletingLastPathComponent().selectionKey == here }
        if mine.isEmpty { return }
        selection = mine
    }
    /// 回上层后选中刚离开的那个文件夹（和访达一致）：连按 ⌘↑ 一路往上时知道自己从哪来，方向键也接着这一行走。
    func goUp() { if canUp { navigate(to: current.deletingLastPathComponent(), selecting: [current]) } }
    func goBack() { guard let d = back.popLast() else { return }; forward.append(current); go(d, record: false, restoreView: true) }
    func goForward() { guard let d = forward.popLast() else { return }; back.append(current); go(d, record: false, restoreView: true) }
    func refresh() { rebuild(preserveSelection: true) }
    /// 标签关闭 / 窗格收起：停监听、作废进行中的列举、停掉进行中的搜索，之后这个对象不再写回任何状态
    func shutDown() {
        isShutDown = true
        watcher?.stop(); watcher = nil
        running?.flag.cancel(); running = nil; relistAfter = nil
        loadingTimer?.cancel(); loadingTimer = nil
        afterNextLoad = nil
        search.cancelAll()   // 递归枚举 / Spotlight / 内容查询不等下一批结果才发现标签没了（复审 4 #4）
    }

    func armWatcher() {
        watcher?.stop(); watcher = nil
        let folder = current
        Task.detached {
            let w = FSWatcher(folder) { [weak self] in Task { @MainActor in if self?.current == folder { self?.rebuild(preserveSelection: true) } } }
            await MainActor.run { if self.current == folder && !self.isShutDown { self.watcher = w } else { w?.stop() } }
        }
    }

    private func startLoadingTimer() {
        loadingTimer?.cancel()
        showLoadingIndicator = false
        loadingTimer = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled, let self, self.phase == .loading else { return }
            self.showLoadingIndicator = true
        }
    }

    /// 列目录专用队列（复审 4 #1）。contentsOfDirectory 是不可取消的阻塞调用（每项还要读 xattr 标签，网络卷上可能卡几十秒），
    /// 放进 Swift 并发的协作线程池（线程数 = 核数）会把池子占满，期间所有 Task.sleep 去抖、后台排序、搜索归并、文件夹大小都跟着停。
    /// GCD 线程不受这个上限。同时在跑的列举数由「每个标签同一文件夹只跑一次 + 后台标签不列」限住（≈ 可见窗格数）；
    /// 不再加全局闸——一个卡住的网络卷不该挡住别的窗格列本地文件夹。
    nonisolated static let listingQueue = DispatchQueue(label: "fyi.filewise.listing", qos: .userInitiated, attributes: .concurrent)

    /// 在某个窗格里、但不是那个窗格当前显示的标签
    private var isBackgroundTab: Bool {
        guard let o = owner else { return false }
        var inSlots = false
        for slot in o.slots {
            if slot.tab === self { return false }
            if slot.index(of: self) != nil { inSlots = true }
        }
        return inSlots
    }

    func rebuild(preserveSelection: Bool) {
        guard !isShutDown else { return }   // 已关闭的标签：监听 / 卸载通知迟到的刷新不再列目录
        if isBackgroundTab {
            // 后台标签（文件操作后的 softRefresh、目录监听、卷卸载）：只记「过期」，切回来时再列。没列过的本来就要等切过去
            if !deferredLoad { deferredLoad = true; staleWhileHidden = true }
            return
        }
        if let r = running, r.folder == current {
            relistAfter = (relistAfter ?? r.preserveSelection) && preserveSelection   // 正在列这个文件夹：跑完再按最新状态补列一次
            return
        }
        running?.flag.cancel()   // 上一个文件夹的列举已经过期：让它尽快收手（contentsOfDirectory 本身停不下来，跑完结果丢弃）
        relistAfter = nil
        let folder = current
        let showHidden = owner?.showHidden ?? false
        let key = sortKey, asc = sortAsc
        let lister = self.lister
        let attachSizes = owner?.showAllSizes ?? false
        let flag = CancelFlag()
        running = (folder, flag, preserveSelection)
        Self.listingQueue.async { [weak self] in
            let listing = lister(folder, showHidden, { flag.isCancelled })
            if flag.isCancelled { return }
            var work = listing.items
            if attachSizes { FolderSizeService.attachCached(&work) }   // 缓存里已有的文件夹大小先套上，再排序（按大小排序行序不闪）
            PaneState.sort(&work, key: key, asc: asc)   // 大目录排序在后台做，主线程只赋值
            let sorted = work
            let free = FileLister.freeSpace(folder)
            let fallback = (listing.error?.shouldFallBack ?? false) ? FileLister.nearestExistingAncestor(of: folder) : nil
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.listingFinished(flag, folder: folder, listing: listing, sorted: sorted, free: free, fallback: fallback,
                                          key: key, asc: asc, preserveSelection: preserveSelection)
                }
            }
        }
    }

    private func listingFinished(_ flag: CancelFlag, folder: URL, listing: DirectoryListing, sorted: [FileItem], free: String,
                                 fallback: URL?, key: SortKey, asc: Bool, preserveSelection: Bool) {
        guard let r = running, r.flag === flag else { return }   // 已被别的文件夹的列举顶掉 / 标签已关
        running = nil
        if let again = relistAfter {
            // 跑的期间又来了刷新：这次的结果已经过时，按最新状态补列一次（只有最新一次的结果写回）
            relistAfter = nil
            rebuild(preserveSelection: again)
            return
        }
        finishRebuild(folder: folder, listing: listing, sorted: sorted, free: free, fallback: fallback,
                      key: key, asc: asc, preserveSelection: preserveSelection)
    }

    private func finishRebuild(folder: URL, listing: DirectoryListing, sorted: [FileItem], free: String,
                               fallback: URL?, key: SortKey, asc: Bool, preserveSelection: Bool) {
        guard current == folder else { return }   // 过期结果不写回
        if let err = listing.error {
            // 目录确定没了 / 所在卷已卸载：回退到最近存在的上层，并在状态栏说明。
            // 网络卷抖一下、磁盘偶发 EIO 这类暂时性错误不在此列（shouldFallBack 为假）：留在原地，等用户重试。
            if err.shouldFallBack, let up = fallback, up != folder {
                owner?.status = err == .volumeUnavailable
                    ? L("「%@」所在的磁盘已不可用，已回到「%@」", displayName(folder), displayName(up))
                    : L("「%@」已不存在，已回到「%@」", displayName(folder), displayName(up))
                forward.append(folder)   // 原来的位置进前进栈：卷重新挂上后 ⌘] 能回去（后退栈里不留死目录，否则 ⌘[ 会回到它再被弹走）
                go(up, record: false)
                return
            }
            loadingTimer?.cancel(); showLoadingIndicator = false
            afterNextLoad = nil
            if err == .temporarilyUnavailable, phase == .loaded, !items.isEmpty {
                // 已经列出来的文件夹刷新时撞上暂时性错误：保留上次的内容，只在状态栏提示，别把用户眼前的列表清空
                owner?.status = L("暂时无法读取「%@」，先显示上次的内容", displayName(folder))
                return
            }
            items = []; selection = []; freeSpace = free
            phase = .failed(err)
            return
        }
        items = sorted
        if sortKey != key || sortAsc != asc { sortItems() }   // 列举期间用户改了排序：补排一次
        let list = items
        if search.showsResults {
            // 结果模式：选中归搜索管（选的是结果，不是本文件夹的项）；本文件夹的列表照常落地，退出搜索后原样回来。
            // 文件操作后的刷新走到这里：结果可能已过期（删了 / 改名了），让搜索静默重搜一次。
            search.folderReloaded()
        } else if !pendingSelection.isEmpty {
            // 按路径键比（URL.selectionKey）：外部交来的 URL 可能是 /private/var/… 的写法、列表里是 /var/…（或反过来），standardizedFileURL 抹不平
            let want = Set(pendingSelection.map(\.selectionKey))
            selection = Set(list.filter { want.contains($0.url.selectionKey) }.map { $0.url })
            pendingSelection = []
        } else {
            selection = preserveSelection ? Self.align(selection, to: list) : []
        }
        freeSpace = free
        phase = .loaded
        loadingTimer?.cancel(); showLoadingIndicator = false
        // items 真正落地后再预读（仅活动栏）——避免在 navigate 同步阶段拿到上一个文件夹的列表
        if owner?.activePane === self { owner?.preReadCurrentFolder() }
        if let action = afterNextLoad { afterNextLoad = nil; action() }
    }

    /// 把一组 URL 对齐到列表里同一路径的那个 URL 实例，列表里没有的丢掉。
    /// 文件操作引擎给的文件夹 URL 不带结尾斜杠、列表里的带（见 URL.selectionKey），不能用集合交集。
    nonisolated static func align(_ urls: Set<URL>, to list: [FileItem]) -> Set<URL> {
        guard !urls.isEmpty else { return [] }
        let want = Set(urls.map(\.selectionKey))
        var out = Set<URL>()
        for it in list where want.contains(it.url.selectionKey) { out.insert(it.url) }
        return out
    }

    /// 排序比较器。nonisolated：大目录在后台线程排完再回主线程赋值（1 万 40～60 ms，5 万 250～390 ms）。
    nonisolated static func sort(_ items: inout [FileItem], key: SortKey, asc sortAsc: Bool) {
        items.sort { a, b in
            // 名称/大小/类型排序：文件夹归到一起（贴合 Finder 习惯）。
            // 时间排序：文件与文件夹混排——否则文件夹永远压在最上，用户真正想看的「最新文件」被埋。
            if !key.isDateLike, a.isDir != b.isDir { return a.isDir }
            let byName = a.name.localizedStandardCompare(b.name) == .orderedAscending
            let asc: Bool
            switch key {
            case .name: asc = byName
            case .size: asc = a.sortSize == b.sortSize ? byName : a.sortSize < b.sortSize
            case .kind: asc = a.kind == b.kind ? byName : (a.kind.localizedStandardCompare(b.kind) == .orderedAscending)
            case .date: asc = a.created == b.created ? byName : a.created < b.created
            case .modified: asc = a.modified == b.modified ? byName : a.modified < b.modified
            case .added: asc = a.added == b.added ? byName : a.added < b.added
            case .location: asc = byName   // 只在搜索结果里排（SearchOrder）；文件夹列表里同一个位置，退回名称
            }
            return sortAsc ? asc : !asc
        }
    }

    /// 按当前排序重排。小目录同步；大目录挪到后台，期间列表版本变了（刷新落地、AI 建议写回）就对最新的列表再排一次，
    /// 不能把这次结果丢掉了事——否则到下一次刷新之前，行序和表头箭头对不上。
    func sortItems() {
        let key = sortKey, asc = sortAsc
        if items.count <= 3000 {
            var list = items
            Self.sort(&list, key: key, asc: asc)
            items = list
            return
        }
        resortGen += 1
        let gen = resortGen, rev = itemsRevision
        let snapshot = items
        Task.detached(priority: .userInitiated) { [weak self] in
            var work = snapshot
            PaneState.sort(&work, key: key, asc: asc)
            let sorted = work
            await MainActor.run { [weak self] in
                guard let self, gen == self.resortGen, self.sortKey == key, self.sortAsc == asc else { return }
                if rev != self.itemsRevision { self.sortItems(); return }   // 排的是旧快照：对最新的列表重排
                self.items = sorted
            }
        }
    }
    /// 菜单点排序：同一个键再点翻转方向；日期类首选降序（最新在最前），其余升序。
    func setSort(_ key: SortKey) {
        if search.showsResults { search.setSort(key); return }   // 结果有自己的排序，不动文件夹的每文件夹排序记忆
        if sortKey == key { sortAsc.toggle() } else { sortKey = key; sortAsc = !key.isDateLike }
        sortItems()
        Store.shared.setSort(current, key: sortKey.rawValue, asc: sortAsc)   // 记住这个文件夹的排序
    }
    /// 表头点排序：键和方向都由表头给出，同样写进每文件夹排序记忆
    func applySort(_ key: SortKey, asc: Bool) {
        if search.showsResults { search.applySort(key, asc: asc); return }
        guard key != sortKey || asc != sortAsc else { return }
        sortKey = key; sortAsc = asc
        sortItems()
        Store.shared.setSort(current, key: sortKey.rawValue, asc: sortAsc)
    }
}

/// 通知观察者的生命周期壳：对象释放时自动摘掉观察，免得每个被丢弃的窗格都漏一个观察者。
final class NotificationToken: @unchecked Sendable {
    private let center: NotificationCenter
    private let token: NSObjectProtocol
    init(center: NotificationCenter, name: Notification.Name, object: AnyObject? = nil, using block: @escaping @Sendable (Notification) -> Void) {
        self.center = center
        token = center.addObserver(forName: name, object: object, queue: .main, using: block)
    }
    deinit { center.removeObserver(token) }
}

/// 窗格槽（D 线）：窗格布局里的一个位置，持有这个位置上的一组标签。每个标签就是一个 PaneState（文件夹、历史、排序、
/// 筛选、选中各自独立）；槽只多记「当前是哪个标签」。不变式：tabs 非空。
struct PaneSlot {
    private(set) var tabs: [PaneState]
    private(set) var current = 0
    init(_ tab: PaneState) { tabs = [tab] }
    init(tabs: [PaneState], current: Int) {
        precondition(!tabs.isEmpty, "PaneSlot needs at least one tab")
        self.tabs = tabs
        self.current = min(max(0, current), tabs.count - 1)
    }
    var tab: PaneState { tabs[min(max(0, current), tabs.count - 1)] }
    func index(of p: PaneState) -> Int? { tabs.firstIndex { $0 === p } }
    mutating func select(_ i: Int) { current = min(max(0, i), tabs.count - 1) }
    mutating func insert(_ p: PaneState, at i: Int) {
        let keep = tab   // 插入不改变「当前是哪个标签」，只是它的下标可能右移
        tabs.insert(p, at: min(max(0, i), tabs.count))
        current = tabs.firstIndex { $0 === keep } ?? current
    }
    /// 移除第 i 个标签（至少留一个）；当前标签被移除时由右边的邻居接替（已是最后一个就由左边接替），与浏览器一致。
    @discardableResult
    mutating func remove(at i: Int) -> PaneState? {
        guard tabs.count > 1, tabs.indices.contains(i) else { return nil }
        let p = tabs.remove(at: i)
        if i < current { current -= 1 } else if current >= tabs.count { current = tabs.count - 1 }
        return p
    }
    mutating func move(from: Int, to: Int) {
        guard tabs.indices.contains(from), from != to else { return }
        let keep = tab
        let p = tabs.remove(at: from)
        tabs.insert(p, at: min(max(0, to), tabs.count))
        current = tabs.firstIndex { $0 === keep } ?? 0
    }
}

@MainActor
@Observable
final class BrowserState {
    // 多窗格：slots = 布局里的每个窗格位置（各自一组标签）；panes = 每个窗格当前显示的那个标签（现有调用点照旧用它）
    var slots: [PaneSlot] = []
    var panes: [PaneState] {
        get { slots.map(\.tab) }
        // 整体替换（测试、旧调用点）：已有槽的当前标签原样保留它的整组标签，新出现的窗格各自成一个单标签槽
        set { let old = slots; slots = newValue.map { p in old.first { $0.tab === p } ?? PaneSlot(p) } }
    }
    var activeIndex = 0
    var layout: PaneLayout = .single
    // 最近关闭的标签（⇧⌘T 重新打开，最多 ClosedTab.limit 个，最近的在末尾）
    var closedTabs: [ClosedTab] = []
    // 视图：用户切换列表 / 图标视图时记进当前文件夹的视图记忆（每文件夹记住，见 applyFolderViewMode）
    var viewMode: ViewMode = .list {
        didSet { if !applyingFolderView, viewMode != oldValue { Store.shared.setViewMode(activePane.current, viewMode.rawValue) } }
    }
    @ObservationIgnored var applyingFolderView = false
    // 图标大小 / 右栏模式与显隐 / 计算所有大小：写入即落盘的偏好，集中在 ViewPrefsModel（RightPane.swift），iconSize、showInspector 等是它的转发属性
    let viewPrefs = ViewPrefsModel()
    var showHidden = false
    // 编辑
    var editingRename: URL?
    var renameText: String = ""
    var cutSet: Set<URL> = []
    // 侧栏（收藏由 Store 持有，见 Persistence.swift）
    var volumes: [URL] = []
    var tagFilter: String? = nil
    // 状态
    var status: String = ""
    var hasFDA = true
    var fdaBannerDismissed = false   // 只在本次运行内生效（规格 2.4），不落盘
    // 改名后可顺手归位的文件（非空时主区顶部出「全部归位」条），以及最近一次归位的结果条
    var filingOffer: [FilingCandidate] = []
    var filingResult: FilingResult?
    /// 用户在建议卡点了「保留原名」的文件：本次运行内不再给它命名建议（不落盘，重开 App 恢复）
    var keptOriginalNames: Set<URL> = []
    // 「看示例」请求：startSampleDemo() 导航到这个空目录后，该目录的 EmptyStateView 负责跑示例流程
    var sampleDemoDir: URL?
    // AI：model 直接走 UserDefaults「preferredModel」计算属性，与 WatchAgent / 设置页高级区同一事实源，永不 stale
    // （工具栏模型 picker 已移除，无 View 绑定 s.model，故无需可观察性）
    var model: String {
        get { UserDefaults.standard.string(forKey: "preferredModel") ?? "qwen2.5:7b" }
        set { UserDefaults.standard.set(newValue, forKey: "preferredModel") }
    }
    var ollamaUp = false   // 本地模型(Ollama)是否在跑——没装将来引导下载内置模型
    var scanning = false
    var applying = false
    var progress = 0.0
    var organizeDone = 0              // 整理进度：已读完几个 / 共几个 / 预计还要几秒（nil = 样本太少还不知道）
    var organizeTotal = 0
    var organizeETA: Int?
    @ObservationIgnored var organizeTask: Task<Void, Never>?
    // 键盘 / 地址栏信号（C 线）：值只是触发器，不落盘
    var filterFocusTick = 0           // ⌘F：每加 1，TopBar 把焦点给「筛选当前栏」
    var addressEditPane: UUID?        // ⌘L / 点路径栏空白：正在编辑地址栏的窗格；nil = 都在显示面包屑
    // sheets
    var showGoTo = false
    var showBatchRename = false
    var showConnectServer = false
    // 本会话内经「连接服务器…」挂载的卷：mountPath → 主机名，供侧栏显示名用（v0.7.1 D）。
    // 只存主机名，绝不存用户名/密码；不持久化——只覆盖本会话新挂载的卷，其它卷仍走系统 volumeName。
    var connectedServerHosts: [String: String] = [:]
    // 文件任务（FileOperations.swift）：任务列表本身是全局的 FileTaskCenter.shared（退出保护要看所有窗口），
    // 这里只放本窗口的两个弹窗状态——同名冲突窗口、失败汇总。
    var conflictRequest: ConflictRequest?
    var taskReport: FileTaskReport?

    @ObservationIgnored let thumbs = ThumbnailCache()
    @ObservationIgnored var iconCache: [String: NSImage] = [:]
    @ObservationIgnored var appsCache: [String: [URL]] = [:]
    // 场景识别缓存（v0.7.4 F02）：键含文件指纹 + 语言 + 模型，容量 400 条按最久未用淘汰，不再切目录就清空；
    // 场景卡、「AI 起个好名字」、整理本夹共用；同一文件并发请求只算一次，等待者全走了就取消计算。
    // 测试里可以整个换成带替身计算体的实例。
    @ObservationIgnored var scenarioStore = ScenarioCache()
    // 预读代号：切换目录时自增，后台任务据此判断是否已过期
    @ObservationIgnored var preReadGen = 0

    var dual: Bool { slots.count > 1 }
    var activePane: PaneState {
        if slots.isEmpty { slots = [PaneSlot(PaneState(FileManager.default.homeDirectoryForCurrentUser, owner: self))] }
        return slots[min(activeIndex, slots.count - 1)].tab
    }

    // 委托给当前栏（让现有 s.current / s.selection / ... 继续可用）
    var current: URL { activePane.current }
    var items: [FileItem] { activePane.items }
    var selection: Set<URL> { get { activePane.selection } set { activePane.assignSelection(newValue) } }
    var displayed: [FileItem] { activePane.displayed }
    var selectedItems: [FileItem] { activePane.selectedItems }
    var selectedFileURLs: [URL] { activePane.selectedFileURLs }
    var freeSpace: String { activePane.freeSpace }
    var canUp: Bool { activePane.canUp }
    var canBack: Bool { activePane.canBack }
    var canForward: Bool { activePane.canForward }
    var sortKey: SortKey { activePane.sortKey }
    var sortAsc: Bool { activePane.sortAsc }
    var filterText: String { get { activePane.filterText } set { activePane.filterText = newValue } }

    var previewURL: URL? { selection.count == 1 ? selection.first : nil }
    var suggestedCount: Int { activePane.items.filter { $0.suggestion != nil }.count }
    var acceptCount: Int { activePane.items.filter { $0.accept && $0.suggestion != nil }.count }
    var organizeCounts: OrganizeCounts { OrganizeCounts(activePane.items) }
    var selectedSizeText: String { selectionSize.text }   // 含已知的文件夹大小，见 FolderSizeService.swift
    var tagsInUse: [String] {
        Array(Set(activePane.items.flatMap { $0.tags })).sorted { tagOrder($0) < tagOrder($1) }
    }

    // 记一次已完成的文件操作，供 ⌘Z / 菜单撤销、以及 AI 协作层的操作历史使用。
    // v0.7.1 起撤销的唯一执行源是持久日志 UndoJournal（见该文件），不再靠内存闭包——
    // 闭包不可持久化，10 处调用点其实只有两种反向语义（挪回原位 / 挪进废纸篓），由 kind
    // 机械推导，没有必要各写一份闭包。旧 UndoLog（undo.log）原地保留、不读不删，不再写入。
    // 返回撤销记录是否成功落盘（pairs 为空时视为「无需记录」，同样算成功）。调用方据此决定
    // 展示常规成功文案还是告知用户「操作完成了，但撤销记录没保存住」——不能让落盘失败悄悄
    // 变成一次事后发现的、无法撤销的操作。
    // steps：复合记录的全部步骤（替换 = 旧文件进废纸篓 + 新文件就位，见 UndoStep）；nil = 单步记录。
    @discardableResult
    func pushUndo(_ name: String, kind: UndoKind = .move, pairs: [(from: URL, to: URL)] = [], steps: [UndoStep]? = nil) -> Bool {
        guard !pairs.isEmpty else { return true }
        // 改名 / 移动不改变文件内容：把旧 URL 的场景识别结果迁到新 URL，采纳改名后场景卡不用再等一轮模型。
        // 复制（新文件）和废纸篓（离开视野）不迁。
        if kind == .rename || kind == .move { for pair in pairs { scenarioStore.migrate(from: pair.from, to: pair.to) } }
        let collabTxID = kind.collabKind.flatMap { recordCollaborationTransaction(kind: $0, pairs: pairs) }
        return UndoJournal.shared.recordApplied(name: name, kind: kind, pairs: pairs, steps: steps, collabTxID: collabTxID) != nil
    }

    // 10 处调用点共用：pushUndo 落盘成功照常展示各自的成功文案；失败时统一改成告知用户
    // 「这次操作已经完成，只是撤销记录没保存住」——不能让文件已经动了、状态栏却还在庆祝成功。
    func reportUndoSave(_ saved: Bool, success successMessage: @autoclosure () -> String) {
        status = saved ? successMessage() : L("已完成，但撤销记录未能保存")
    }

    // 操作类型由调用方显式给出。曾经是 `name.contains("改名")` ——拿**给用户看的文案**去推断
    // **结构化数据**，两头都不成立：中文下 `重命名` / `AI 命名` 本来就不含「改名」二字，一直被错记成
    // move；多语言后显示名一翻译，连 `AI 改名` 那条也会断。显示文案随时会改、会被翻译，不是判据。
    // 返回创建的事务 id（供 pushUndo 存进撤销日志的 collabTxID，撤销时用来同步回写 undone）。
    @discardableResult
    private func recordCollaborationTransaction(kind: OpKind, pairs: [(from: URL, to: URL)]) -> String? {
        guard let first = pairs.first, let workspace = try? WorkspaceRegistry.shared.root(containing: first.from) else { return nil }
        let operations = pairs.compactMap { pair -> FilewiseOperation? in
            guard inside(pair.from.path, workspace.path), inside(pair.to.path, workspace.path) else { return nil }
            let from = String(pair.from.path.dropFirst(workspace.path.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let to = String(pair.to.path.dropFirst(workspace.path.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !from.isEmpty, !to.isEmpty else { return nil }
            return FilewiseOperation(kind: kind, from: from, to: to)
        }
        guard !operations.isEmpty else { return nil }
        let transaction = Transaction(planID: "gui-\(UUID().uuidString)", workspaceID: workspace.id, status: "applied", operations: operations)
        try? FilewiseCore.record(transaction)
        CollaborationStore.shared.refresh()
        return transaction.id
    }

    func performUndo() {
        guard UndoJournal.shared.canUndo else { return }
        // 同步触碰一个被 Observation 跟踪的属性：UndoJournal.isUndoing 本身不是 @Observable，
        // 单靠它置位不会让 SwiftUI 立刻重新求值撤销菜单/工具栏的 disabled 状态——这一行让本窗口
        // 立刻重渲染一次，canUndo 随之读到最新的 isUndoing，撤销进行中真正禁用，不只是内部 guard。
        status = L("正在撤销…")
        Telemetry.track(.undo(action: "file"))
        UndoJournal.shared.undoLatest { [weak self] outcome, record in
            guard let self else { return }
            self.softRefresh()
            switch outcome {
            case .full: self.status = L("已撤销：%@", record?.name ?? "")
            case .partial(let done, let skipped, let reason):
                self.status = L("已撤销 %lld 项，%lld 项跳过（%@）", done, skipped, reason ?? L("文件已被移动或原位置被占用"))
            case .none(let reason): self.status = reason
            }
        }
    }
    var canUndo: Bool { UndoJournal.shared.canUndo }
    var undoName: String { UndoJournal.shared.undoName }
}
