import SwiftUI
import AppKit
import Quartz
import FilewiseCore

// 原生 NSTableView 文件列表：选中/多选/键盘/类型搜索/双击/重命名/拖拽/列排序/Quick Look 全部系统原生。
// 每个实例绑定一栏（PaneState），双栏时左右各一份，可互相拖拽。
//
// 列表的几条不变式（QSpace 7 年 152 个版本里一半以上的修复都落在这一层）：
//  · 刷新：列表有没有变由 PaneState.displayedStamp + ListDiff 判断（含大小 / 修改日期 / 标签 / 在线状态），
//    能按行更新就不整表 reload；整表 reload 时保持滚动位置，选中按 URL 重新对齐。
//  · 编辑：行内改名期间外部刷新推迟，编辑结束再补；编辑框里只有真实文件名，装饰全是单元格里的独立小图标。
//  · 选择：程序设置的选中（粘贴、改名、新建、定位、删除后选中下一项）同步到表格并滚动到可见；用户自己点选不滚动。
//  · 焦点：Quick Look 开关、右键菜单都不动第一响应者；⌘A / ⌘C / ⌘R 只有键盘焦点就在这张表格上才处理（见 performKeyEquivalent）。
//  · URL 比较：选中、查行、改名匹配一律比 URL.selectionKey（路径键），不比 URL 本身——文件夹 URL 有没有结尾斜杠、
//    是 /var 还是 /private/var，取决于是谁拼出来的（列表 vs 文件操作引擎）。
//  · 键入跳转：拼音钥匙在后台预算（NameKeyCache.warm），主线程只查表，没算好就先做普通前缀匹配。

// MARK: - 列定义与显隐持久化

enum FileColumn: String, CaseIterable {
    case accept, name, read, suggestion, confidence, location, snippet, size, kind, modified, date, added, tags
    // 整理后的对照表（0.8.0）：accept 勾选 / read 读到 / suggestion 建议名 / confidence 把握。
    // 四列只在有整理结果时出现（见 Coordinator.reload），勾选框与把握圆点都是只读展示 + 一个开关，不能排序。

    var title: String {
        switch self {
        case .accept: return ""
        case .name: return L("名称")
        case .read: return L("读到")
        case .suggestion: return L("建议名")
        case .confidence: return L("把握")
        case .location: return L("位置")
        case .snippet: return L("匹配内容")
        case .size: return L("大小")
        case .kind: return L("类型")
        case .modified: return L("修改日期")
        case .date: return L("创建日期")
        case .added: return L("添加日期")
        case .tags: return L("标签")
        }
    }
    var width: CGFloat {
        switch self {
        case .accept: return 28
        case .name: return 300
        case .read: return 230
        case .suggestion: return 240
        case .confidence: return 64
        case .location: return 220
        case .snippet: return 260
        case .size: return 78
        case .kind: return 100
        case .modified, .date, .added: return 140
        case .tags: return 80
        }
    }
    var minWidth: CGFloat {
        switch self {
        case .accept: return 28
        case .name: return 150
        case .read: return 100
        case .suggestion: return 120
        case .confidence: return 48
        case .location: return 100
        case .snippet: return 120
        case .size: return 56
        case .kind: return 64
        case .modified, .date, .added: return 100
        case .tags: return 48
        }
    }
    /// 点表头能排序的列对应的排序键（AI 建议名、标签不能排）
    var sortKey: SortKey? {
        switch self {
        case .name: return .name
        case .size: return .size
        case .kind: return .kind
        case .modified: return .modified
        case .date: return .date
        case .added: return .added
        case .location: return .location
        case .accept, .read, .suggestion, .confidence, .snippet, .tags: return nil
        }
    }
    var defaultVisible: Bool {
        switch self {
        case .name, .suggestion, .size, .kind, .modified: return true
        case .accept, .read, .confidence, .date, .added, .tags, .location, .snippet: return false
        }
    }
    /// 表头右键菜单里可勾选显隐的列（名称永远在；AI 建议名有建议时自动出现；位置 / 匹配内容只在搜索结果里自动出现）
    var userToggleable: Bool { ![.accept, .name, .read, .suggestion, .confidence, .location, .snippet].contains(self) }
    /// 整理结果对照表的四列：有整理结果时一起出现，没有时一起隐藏
    var isReviewColumn: Bool { self == .accept || self == .read || self == .suggestion || self == .confidence }
}

extension SortKey {
    var column: FileColumn {
        switch self {
        case .name: return .name
        case .size: return .size
        case .kind: return .kind
        case .date: return .date
        case .modified: return .modified
        case .added: return .added
        case .location: return .location
        }
    }
}

extension Notification.Name { static let fileColumnsChanged = Notification.Name("fyi.filewise.fileColumnsChanged") }

/// 列的显隐存 UserDefaults（宽度和顺序交给 NSTableView 的 autosave）。测试里可以换成临时 suite。
enum FileColumnPrefs {
    nonisolated(unsafe) static var defaults: UserDefaults = .standard
    static let key = "fileTableColumnVisibility"
    static func isVisible(_ c: FileColumn) -> Bool {
        (defaults.dictionary(forKey: key) as? [String: Bool])?[c.rawValue] ?? c.defaultVisible
    }
    static func set(_ c: FileColumn, visible: Bool) {
        var d = (defaults.dictionary(forKey: key) as? [String: Bool]) ?? [:]
        d[c.rawValue] = visible
        defaults.set(d, forKey: key)
        NotificationCenter.default.post(name: .fileColumnsChanged, object: nil)
    }

    // 列序与列宽。不用 NSTableView 的 autosaveTableColumns：它连「排序」也一起存，新建表格时恢复上次的排序，
    // 经代理写进窗格，会盖掉每文件夹排序记忆（测试里表现为排序结果隔次翻转）。
    static let layoutKey = "fileTableColumnLayout"
    static func layout() -> (order: [String], widths: [String: CGFloat]) {
        let d = defaults.dictionary(forKey: layoutKey)
        let order = d?["order"] as? [String] ?? []
        let widths = (d?["widths"] as? [String: Double])?.mapValues { CGFloat($0) } ?? [:]
        return (order, widths)
    }
    static func saveLayout(order: [String], widths: [String: CGFloat]) {
        defaults.set(["order": order, "widths": widths.mapValues { Double($0) }] as [String: Any], forKey: layoutKey)
    }
}

/// 每个窗格对应的表格（Tab 切窗格时要把键盘焦点交给目标窗格的表格）
@MainActor
enum PaneTableRegistry {
    private final class Box { weak var table: FileNSTableView?; init(_ t: FileNSTableView) { table = t } }
    private static var boxes: [UUID: Box] = [:]
    static func register(_ id: UUID, _ table: FileNSTableView) {
        boxes = boxes.filter { $0.value.table != nil }
        boxes[id] = Box(table)
    }
    static func table(for id: UUID) -> FileNSTableView? { boxes[id]?.table }
}

// MARK: - 表格

struct FileTableView: NSViewRepresentable {
    let pane: PaneState
    let state: BrowserState

    func makeCoordinator() -> Coordinator { Coordinator(pane: pane, state: state) }

    func makeNSView(context: Context) -> NSScrollView {
        Self.build(coordinator: context.coordinator, pane: pane)
    }

    /// 建表格本体。拆成静态函数是为了测试能不经 SwiftUI 直接搭出一张真表格来验行为。
    @MainActor
    static func build(coordinator c: Coordinator, pane: PaneState) -> NSScrollView {
        let table = FileNSTableView()
        table.coordinator = c
        table.style = .inset
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.allowsColumnReordering = true
        table.rowHeight = 22
        table.dataSource = c
        table.delegate = c
        table.target = c
        table.doubleAction = #selector(Coordinator.doubleClicked(_:))

        for fc in FileColumn.allCases {
            let col = NSTableColumn(identifier: .init(fc.rawValue))
            col.title = fc.title; col.width = fc.width; col.minWidth = fc.minWidth
            if let sk = fc.sortKey {   // 日期类首点降序 = 最新在前
                col.sortDescriptorPrototype = NSSortDescriptor(key: fc.rawValue, ascending: !sk.isDateLike)
            }
            if fc == .accept { col.maxWidth = fc.width; col.resizingMask = [] }
            table.addTableColumn(col)
        }
        table.registerForDraggedTypes([.fileURL] + FilePromiseIntake.draggedTypes)   // 另收照片 / 邮件 / 浏览器的文件承诺
        table.setDraggingSourceOperationMask([.move, .copy], forLocal: false)
        table.setDraggingSourceOperationMask([.move, .copy], forLocal: true)

        // 列宽、列序、显隐都自己存（见 FileColumnPrefs），不用 NSTableView 的 autosave（它会连排序一起恢复并盖掉窗格排序）
        let headerMenu = NSMenu()
        headerMenu.delegate = c
        table.headerView?.menu = headerMenu

        c.table = table
        for fc in FileColumn.allCases where fc.isReviewColumn { table.tableColumn(withIdentifier: .init(fc.rawValue))?.isHidden = true }   // 有整理结果时 reload 才会显示
        for fc in [FileColumn.location, .snippet] { table.tableColumn(withIdentifier: .init(fc.rawValue))?.isHidden = true }   // 搜索结果里 syncSearchColumns 才显示
        c.applyColumnLayout()
        c.applyColumnVisibility()
        c.observeColumnLayout()
        PaneTableRegistry.register(pane.id, table)

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let c = context.coordinator
        c.pane = pane; c.state = state
        c.apply()
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate, NSMenuDelegate {
        var items: [FileItem] = []
        // 行号索引按路径键（URL.selectionKey）建，不按 URL：文件夹 URL 有没有结尾斜杠取决于是谁拼出来的，URL == 对不上
        private(set) var rowByKey: [String: Int] = [:]
        func row(for url: URL) -> Int? { rowByKey[url.selectionKey] }
        var pane: PaneState
        var state: BrowserState
        weak var table: FileNSTableView?

        private var lastStamp = -1
        private var lastFolder: URL?
        private var lastKnownSelection: Set<URL> = []
        private var pendingScroll = false        // 程序设置的选中还没落到可见位置（目标行可能晚一步才出现）
        private var pendingReload = false        // 行内编辑期间被推迟的刷新
        var updatingSelection = false
        private var syncingSort = false
        private var cancelledEdit = false
        private var editingURL: URL?
        private var pendingEditURL: URL?
        private var startingEditURL: URL?
        var typeBuffer = TypeSelectBuffer()
        let nameKeys = NameKeyCache()
        private var springTarget: URL?
        private var springWork: DispatchWorkItem?
        private var columnsToken: NotificationToken?
        private var habitsToken: NotificationToken?
        private var layoutTokens: [NotificationToken] = []
        private var restoringLayout = false
        private var layoutSaveWork: DispatchWorkItem?
        /// 列宽 / 列序落盘的去抖间隔：拖动表头时每一帧都有通知，只在停手之后写一次
        var layoutSaveDelay: TimeInterval = 0.3
        private(set) var layoutWrites = 0
        /// 这次列宽 / 列序变化是不是用户在拖表头。窗口缩放、代码改列宽也会发同样的通知，那些不能存盘
        /// （多个窗格共用一份列设置，被动的变化会盖掉用户自己调好的宽度）。测试里可替换。
        var isUserAdjustingColumns: () -> Bool = { false }
        private var lastSort: (key: SortKey?, asc: Bool)?
        private var lastSearching = false        // 上次刷新时窗格是不是在显示搜索结果（切换 = 整表换内容，滚到顶）
        // 文件夹大小（E 线）：「计算所有大小」开着时，列表落地后把没有大小的文件夹排队去量，见 FolderSizeService.swift
        let sizeDriver = FolderSizeDriver()
        private var lastShowAllSizes = false
        private var sizesAllowedHere = true   // 当前文件夹所在的卷允许量吗（网络卷默认不量）
        private var ready = false                // 第一次 apply 之后才认表头排序（防止任何建表阶段的代理回调被当成用户点击）

        init(pane: PaneState, state: BrowserState) {
            self.pane = pane; self.state = state
            super.init()
            columnsToken = NotificationToken(center: .default, name: .fileColumnsChanged) { [weak self] _ in
                Task { @MainActor in self?.applyColumnVisibility() }
            }
            habitsToken = NotificationToken(center: .default, name: .habitsChanged) { [weak self] note in
                let key = note.userInfo?["key"] as? String
                Task { @MainActor in self?.habitsChanged(key) }
            }
            isUserAdjustingColumns = { [weak self] in
                guard let h = self?.table?.headerView else { return false }
                return h.resizedColumn >= 0 || h.draggedColumn >= 0
            }
        }

        func activate() { state.activeIndex = state.indexOf(pane) }

        // MARK: 刷新

        /// 每次 SwiftUI 更新都会走到这里（含每次选中变化）：先无条件读一遍要订阅的属性，
        /// 保证编辑期间跳过的那部分，之后也仍会被通知到。
        func apply() {
            guard table != nil else { return }
            _ = pane.selection; _ = pane.sortKey; _ = pane.sortAsc
            let search = pane.search
            let searching = search.showsResults
            _ = search.sortKey; _ = search.sortAsc; _ = search.scope
            let displayed = pane.displayed
            let stamp = pane.displayedStamp
            let folder = pane.current
            _ = state.editingRename; _ = state.activeIndex
            let showAllSizes = state.showAllSizes   // 读取即订阅：设置里 / 菜单里切换「计算所有大小」要推到表格
            let editing = isEditing

            syncSortIndicators()
            syncSearchColumns()
            var syncSizes = false
            if stamp != lastStamp || folder != lastFolder || searching != lastSearching {
                if editing && folder == lastFolder && searching == lastSearching { pendingReload = true }   // 编辑中先推迟，编辑结束后再刷新
                else {
                    if folder != lastFolder { sizesAllowedHere = FolderSizePolicy.isAllowed(in: folder, allowNetwork: FolderSizePolicy.allowNetworkFromDefaults) }
                    reload(displayed, stamp: stamp, folder: folder)
                    syncSizes = true
                }
            }
            if showAllSizes != lastShowAllSizes {
                lastShowAllSizes = showAllSizes
                sizesAllowedHere = FolderSizePolicy.isAllowed(in: folder, allowNetwork: FolderSizePolicy.allowNetworkFromDefaults)
                reloadSizeColumn()
                syncSizes = true
            }
            if syncSizes { syncFolderSizes() }
            let cut = state.cutSet   // 读取即订阅：剪切 / 粘贴完成 / 改为拷贝后，可见行的淡化跟着变
            if cut != lastCut { lastCut = cut; syncCutDimming() }
            if !editing { syncSelectionToTable() }
            handleEditingRequest()
            ready = true
        }

        private var lastCut: Set<URL> = []
        private func syncCutDimming() {
            guard let table else { return }
            let col = table.column(withIdentifier: NSUserInterfaceItemIdentifier("name"))
            guard col >= 0 else { return }
            let rows = table.rows(in: table.visibleRect)
            guard rows.length > 0 else { return }
            for r in rows.location..<(rows.location + rows.length) where r < items.count {
                (table.view(atColumn: col, row: r, makeIfNecessary: false) as? NameCellView)?.setCut(lastCut.contains(items[r].url))
            }
        }

        /// 表格里正有一个文本框在编辑（行内改名、AI 建议名）
        var isEditing: Bool {
            guard let table, let ed = table.window?.firstResponder as? NSTextView, let host = ed.delegate as? NSView else { return false }
            return host.isDescendant(of: table)
        }

        private func reload(_ displayed: [FileItem], stamp: Int, folder: URL) {
            guard let table else { return }
            let searching = pane.search.showsResults
            let folderChanged = folder != lastFolder || searching != lastSearching   // 进出搜索结果和换文件夹一样：整表换内容，从顶部开始
            let diff = folderChanged ? ListDiff.reload : ListDiff.compare(old: items, new: displayed)
            lastStamp = stamp; lastFolder = folder; lastSearching = searching; pendingReload = false
            switch diff {
            case .identical:
                break
            case .rows(let idx):
                items = displayed
                updatingSelection = true   // reload 期间系统可能自己改选中并通知，那不是用户操作，不能写回 pane.selection
                table.reloadData(forRowIndexes: idx, columnIndexes: IndexSet(integersIn: 0..<table.numberOfColumns))
                updatingSelection = false
            case .reload:
                let anchor = folderChanged ? nil : scrollAnchor()
                items = displayed
                rowByKey = items.enumerated().reduce(into: [:]) { $0[$1.element.url.selectionKey] = $1.offset }
                warmNameKeys()
                updatingSelection = true
                table.reloadData()
                updatingSelection = false
                if folderChanged { scrollToTop() } else if let a = anchor { restoreScroll(a) }
                // 后退 / 前进 / 切标签回到这里：滚回离开时的位置，且不再因「程序设置的选中」把选中项硬滚进视野（D 线，NavMemory.swift）
                if pane.consumeScrollRestore(on: table, folder: folder) { lastKnownSelection = pane.selection }
                // 换了排序方式：选中项的行号变了，整表按「原来顶部那一行」锚定会把它甩出视野——访达排序后选中项保持可见
                if !folderChanged, let ls = lastSort, ls.key != currentSort.key || ls.asc != currentSort.asc, !pane.selection.isEmpty { pendingScroll = true }
            }
            lastSort = currentSort
            let review = items.contains { $0.suggestion != nil || !$0.reason.isEmpty || $0.organizing }   // 整理过：对照表四列出现（连「保持原样」的原因也在「读到」里）
            for fc in FileColumn.allCases where fc.isReviewColumn {
                if let c = table.tableColumn(withIdentifier: .init(fc.rawValue)), c.isHidden == review { c.isHidden = !review }
            }
        }

        /// 整表 reload 前记下顶部可见行：reload 后把同一行摆回原来的位置，行数变了也不跳。
        private func scrollAnchor() -> (url: URL, delta: CGFloat)? {
            guard let table, !items.isEmpty else { return nil }
            let vis = table.visibleRect
            guard vis.minY > 1 else { return nil }
            let r = table.rows(in: vis)
            guard r.length > 0, items.indices.contains(r.location) else { return nil }
            return (items[r.location].url, table.rect(ofRow: r.location).minY - vis.minY)
        }
        private func scrollToTop() {
            guard let scroll = table?.enclosingScrollView else { return }
            scroll.contentView.scroll(to: NSPoint(x: scroll.contentView.bounds.origin.x, y: -scroll.contentInsets.top))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        private func restoreScroll(_ a: (url: URL, delta: CGFloat)) {
            guard let table, let row = row(for: a.url), let scroll = table.enclosingScrollView else { return }
            let y = max(0, table.rect(ofRow: row).minY - a.delta)
            scroll.contentView.scroll(to: NSPoint(x: scroll.contentView.bounds.origin.x, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
        }

        // MARK: 文件夹大小

        /// 「大小」列的文字：文件是自己的大小；文件夹 / 包默认「--」，开了「计算所有大小」后是算出的值，算出来之前「计算中…」。
        /// 搜索结果里的文件夹不量（散在各处、可能在网络卷上），一律「--」，不挂着永远的「计算中…」（复审 4 #3）
        func sizeCellText(_ item: FileItem) -> String {
            guard item.isDir || item.isPackage else { return sizeStr(item.size) }
            guard state.showAllSizes, sizesAllowedHere, !pane.search.showsResults, FolderSizePolicy.isMeasurable(item) else { return "--" }
            guard let f = item.folderSize else { return L("计算中…") }
            return f >= 0 ? sizeStr(f) : "--"
        }

        private func reloadSizeColumn() {
            guard let table else { return }
            let col = table.column(withIdentifier: .init(FileColumn.size.rawValue))
            guard col >= 0, table.numberOfRows > 0 else { return }
            updatingSelection = true
            table.reloadData(forRowIndexes: IndexSet(integersIn: 0..<table.numberOfRows), columnIndexes: IndexSet(integer: col))
            updatingSelection = false
        }

        /// 把还没有大小的文件夹交给驱动去量（可见行优先）。不在 SwiftUI 更新过程中直接改状态，挪到下一轮 runloop。
        private func syncFolderSizes() {
            // 结果模式：表格里是结果，不是被挡住的文件夹列表——别在后台白白量那个文件夹的子目录；退出搜索后照常续量
            if pane.search.showsResults { sizeDriver.stop(); return }
            var visible: [URL] = []
            if let table, table.numberOfRows > 0 {
                let r = table.rows(in: table.visibleRect)
                for i in r.location..<min(r.location + r.length, items.count) where FolderSizePolicy.isMeasurable(items[i]) { visible.append(items[i].url) }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.sizeDriver.sync(pane: self.pane, enabled: self.state.showAllSizes,
                                     allowNetwork: FolderSizePolicy.allowNetworkFromDefaults, priority: visible)
            }
        }

        // MARK: 选中

        // 选中 → 写回本栏 + 激活本栏
        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !updatingSelection, let table else { return }
            let sel = Set(table.selectedRowIndexes.compactMap { items.indices.contains($0) ? items[$0].url : nil })
            lastKnownSelection = sel; pendingScroll = false   // 用户自己点选的，不滚动
            pane.selection = sel
            if !sel.isEmpty { activate() }
            QuickLook.selectionChanged(in: table, urls: selectedURLs)
        }

        var selectedURLs: [URL] {
            guard let table else { return [] }
            return table.selectedRowIndexes.compactMap { items.indices.contains($0) ? items[$0].url : nil }
        }

        /// pane.selection → 表格。O(选中数)，不再每次对全表过滤。
        /// 选中集合和表格自己的不一样 = 程序设置的（粘贴 / 改名 / 新建 / 定位 / 删除后选中下一项）：选上并滚动到可见。
        /// 目标行可能晚一步才出现（改名后列表还在刷新），所以滚动意图记在 pendingScroll 里，行出现时再兑现。
        func syncSelectionToTable() {
            guard let table else { return }
            let want = pane.selection
            if want != lastKnownSelection { pendingScroll = true; lastKnownSelection = want }
            var idx = IndexSet()
            for u in want { if let r = row(for: u) { idx.insert(r) } }
            if idx != table.selectedRowIndexes {
                updatingSelection = true
                table.selectRowIndexes(idx, byExtendingSelection: false)
                updatingSelection = false
                QuickLook.selectionChanged(in: table, urls: selectedURLs)
            }
            if pendingScroll, let first = idx.first {
                table.scrollRowToVisible(first)
                pendingScroll = false
            }
            if want.isEmpty { pendingScroll = false }
        }

        // MARK: 排序

        /// 当前生效的排序：结果模式用搜索自己的（nil = 引擎给的顺序，文件内容范围的相关度），否则是窗格 / 文件夹的
        private var currentSort: (key: SortKey?, asc: Bool) {
            pane.search.showsResults ? (pane.search.sortKey, pane.search.sortAsc) : (pane.sortKey, pane.sortAsc)
        }

        private func syncSortIndicators() {
            guard let table else { return }
            guard let key = currentSort.key else {   // 相关度排序：表头不显示任何箭头
                if !table.sortDescriptors.isEmpty { syncingSort = true; table.sortDescriptors = []; syncingSort = false }
                return
            }
            let id = key.column.rawValue, asc = currentSort.asc
            if let cur = table.sortDescriptors.first, cur.key == id, cur.ascending == asc { return }
            syncingSort = true
            table.sortDescriptors = [NSSortDescriptor(key: id, ascending: asc)]
            syncingSort = false
        }

        /// 「位置」列只在结果模式里出现；「匹配内容」列只在「文件内容」范围里出现
        private func syncSearchColumns() {
            guard let table else { return }
            let search = pane.search
            let wantLocation = search.showsResults
            let wantSnippet = search.showsResults && search.scope == .content
            if let c = table.tableColumn(withIdentifier: .init(FileColumn.location.rawValue)), c.isHidden == wantLocation { c.isHidden = !wantLocation }
            if let c = table.tableColumn(withIdentifier: .init(FileColumn.snippet.rawValue)), c.isHidden == wantSnippet { c.isHidden = !wantSnippet }
        }

        // 点表头排序：写进本栏，并记入「每文件夹排序记忆」，菜单排序与表头箭头始终是同一份状态
        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard ready, !syncingSort, let d = tableView.sortDescriptors.first, let key = d.key,
                  let col = FileColumn(rawValue: key), let sk = col.sortKey else { return }
            activate()
            pane.applySort(sk, asc: d.ascending)
        }

        // MARK: 列

        /// 套用上次保存的列序与列宽
        func applyColumnLayout() {
            guard let table else { return }
            restoringLayout = true
            defer { restoringLayout = false }
            let saved = FileColumnPrefs.layout()
            for (id, w) in saved.widths {
                if let col = table.tableColumn(withIdentifier: .init(id)) { col.width = max(w, col.minWidth) }
            }
            var target = 0
            for id in saved.order {
                let cur = table.column(withIdentifier: .init(id))
                guard cur >= 0 else { continue }
                if cur != target { table.moveColumn(cur, toColumn: target) }
                target += 1
            }
            // 存档里没有的对照表列：勾选在最左、读到紧跟名称、把握紧跟建议名（没有存档时 allCases 的顺序本来就是这样）
            func place(_ id: String, after anchorID: String?) {
                guard !saved.order.isEmpty, !saved.order.contains(id) else { return }
                let cur = table.column(withIdentifier: .init(id))
                guard cur >= 0 else { return }
                let anchorIdx = anchorID.map { table.column(withIdentifier: .init($0)) } ?? -1
                guard anchorID == nil || anchorIdx >= 0 else { return }
                let want = cur > anchorIdx ? anchorIdx + 1 : anchorIdx
                if cur != want { table.moveColumn(cur, toColumn: want) }
            }
            place(FileColumn.accept.rawValue, after: nil)
            place(FileColumn.read.rawValue, after: FileColumn.name.rawValue)
            place(FileColumn.confidence.rawValue, after: FileColumn.suggestion.rawValue)
            // 存档里没有的搜索专用列（位置、匹配内容）：紧跟在名称列后面。默认会掉到最右边，窗口不宽时就在可视区外了。
            var anchor = table.column(withIdentifier: .init(FileColumn.name.rawValue))
            for id in [FileColumn.location.rawValue, FileColumn.snippet.rawValue] where !saved.order.contains(id) {
                let cur = table.column(withIdentifier: .init(id))
                guard anchor >= 0, cur >= 0 else { continue }
                let want = cur > anchor ? anchor + 1 : anchor
                if cur != want { table.moveColumn(cur, toColumn: want) }
                anchor = want
            }
        }
        /// 用户拖宽 / 拖动列之后保存
        func observeColumnLayout() {
            guard let table else { return }
            layoutTokens = [NSTableView.columnDidResizeNotification, NSTableView.columnDidMoveNotification].map { name in
                NotificationToken(center: .default, name: name, object: table) { [weak self] _ in
                    // 通知在主线程同步送达；「是不是用户在拖表头」必须此刻判断，晚一拍表头的拖动状态已经变了
                    MainActor.assumeIsolated { self?.columnLayoutChanged() }
                }
            }
        }
        /// 列宽 / 列序变了：只有用户拖表头引起的才存，而且去抖（拖动的每一帧都有通知，窗口缩放时更是如此）
        func columnLayoutChanged() {
            guard !restoringLayout, isUserAdjustingColumns() else { return }
            layoutSaveWork?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.saveColumnLayout() }
            layoutSaveWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + layoutSaveDelay, execute: work)
        }
        private func saveColumnLayout() {
            guard !restoringLayout, let table else { return }
            layoutWrites += 1
            let cols = table.tableColumns
            FileColumnPrefs.saveLayout(order: cols.map { $0.identifier.rawValue },
                                       widths: Dictionary(uniqueKeysWithValues: cols.map { ($0.identifier.rawValue, $0.width) }))
        }

        func applyColumnVisibility() {
            guard let table else { return }
            for fc in FileColumn.allCases where fc.userToggleable {
                table.tableColumn(withIdentifier: .init(fc.rawValue))?.isHidden = !FileColumnPrefs.isVisible(fc)
            }
        }

        // 表头右键：勾选列的显隐
        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            for fc in FileColumn.allCases where fc.userToggleable {
                let visible = FileColumnPrefs.isVisible(fc)
                let mi = ClosureMenuItem(title: fc.title) { FileColumnPrefs.set(fc, visible: !visible) }
                mi.state = visible ? .on : .off
                menu.addItem(mi)
            }
        }

        // MARK: 单元格

        func numberOfRows(in tableView: NSTableView) -> Int { items.count }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard items.indices.contains(row), let id = tableColumn?.identifier.rawValue, let fc = FileColumn(rawValue: id) else { return nil }
            let item = items[row]
            let cellID = NSUserInterfaceItemIdentifier(id)
            let cell: NSTableCellView
            switch fc {
            case .name:
                let c = (tableView.makeView(withIdentifier: cellID, owner: self) as? NameCellView) ?? NameCellView(id: cellID, delegate: self)
                c.configure(item, icon: state.icon(item.url, isDir: item.isDir, isPackage: item.isPackage, isLink: item.isLink),
                            cut: state.cutSet.contains(item.url))
                c.setRenameByClick(Habits.clickToRename)
                cell = c
            case .tags:
                let c = (tableView.makeView(withIdentifier: cellID, owner: self) as? TagsCellView) ?? TagsCellView(id: cellID)
                c.dots.tags = item.tags
                cell = c
            case .accept:
                let c = (tableView.makeView(withIdentifier: cellID, owner: self) as? AcceptCellView) ?? AcceptCellView(id: cellID)
                let url = item.url
                c.configure(visible: item.suggestion != nil, checked: item.accept) { [weak self] on in self?.state.setAccept(url, on) }
                cell = c
            default:
                let c = (tableView.makeView(withIdentifier: cellID, owner: self) as? NSTableCellView)
                    ?? makeTextCell(id: cellID, editable: fc == .suggestion, rightAligned: fc == .size)
                cell = c
                switch fc {
                case .suggestion:
                    let sug = item.suggestion ?? ""
                    c.textField?.stringValue = sug
                    // 把握低的建议字色退成灰（默认没勾，提示「这条你自己看着办」）；其余用正文色加粗，不再用蓝字假装是链接
                    c.textField?.textColor = sug.isEmpty || item.conf == "low" ? .secondaryLabelColor : .labelColor
                    c.textField?.font = .systemFont(ofSize: 13, weight: sug.isEmpty || item.conf == "low" ? .regular : .semibold)
                    c.textField?.placeholderString = "—"
                case .read:
                    c.textField?.stringValue = item.organizing ? L("正在读取…") : item.reason
                    c.textField?.toolTip = item.organizing ? nil : item.reason
                    c.textField?.textColor = !item.organizing && item.suggestion != nil && item.conf != "low" ? .fwCobaltText : .secondaryLabelColor
                case .confidence:
                    c.textField?.attributedStringValue = item.suggestion == nil ? NSAttributedString() : Self.confidenceText(item.conf)
                case .size: c.textField?.stringValue = sizeCellText(item)
                case .kind: c.textField?.stringValue = item.kind
                case .modified: c.textField?.stringValue = dateStr(item.modified)
                case .date: c.textField?.stringValue = dateStr(item.created)
                case .added: c.textField?.stringValue = dateStr(item.added)
                case .location:
                    let folderPath = item.url.deletingLastPathComponent()
                    c.textField?.stringValue = SearchPaths.display(folderPath)
                    c.textField?.toolTip = folderPath.path
                    c.textField?.textColor = .secondaryLabelColor
                    c.textField?.lineBreakMode = .byTruncatingHead   // 位置的末尾（离文件最近的几层）比开头更有用
                case .snippet:
                    c.textField?.stringValue = pane.search.snippet(for: item.url) ?? ""
                    c.textField?.textColor = .secondaryLabelColor
                default: break
                }
            }
            cell.alphaValue = item.isHidden ? 0.5 : 1   // 隐藏文件半透明
            return cell
        }

        /// 把握：彩色圆点 + 高 / 中 / 低。颜色与文字同时给，不靠颜色单独传达（色弱友好）。
        static func confidenceText(_ conf: String) -> NSAttributedString {
            let (label, color): (String, NSColor) = switch conf {
            case "high": (L("高"), .systemGreen)
            case "medium": (L("中"), .systemOrange)
            default: (L("低"), .secondaryLabelColor)
            }
            let out = NSMutableAttributedString(string: "● ", attributes: [.foregroundColor: color, .font: NSFont.systemFont(ofSize: 9)])
            out.append(NSAttributedString(string: label, attributes: [.foregroundColor: NSColor.secondaryLabelColor, .font: NSFont.systemFont(ofSize: 12)]))
            return out
        }

        private func makeTextCell(id: NSUserInterfaceItemIdentifier, editable: Bool, rightAligned: Bool) -> NSTableCellView {
            let cell = NSTableCellView(); cell.identifier = id
            let tf = NSTextField(); tf.isBordered = false; tf.drawsBackground = false
            tf.isEditable = editable; tf.delegate = self
            tf.lineBreakMode = .byTruncatingMiddle
            tf.font = .systemFont(ofSize: 13)
            if rightAligned { tf.alignment = .right }
            tf.translatesAutoresizingMaskIntoConstraints = false
            cell.textField = tf; cell.addSubview(tf)
            NSLayoutConstraint.activate([
                tf.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
                tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
            return cell
        }

        // MARK: 使用习惯

        /// 习惯变了，只做改的那一项需要的刷新（key = nil 全做）：.DS_Store 的显隐在列举时决定（重新列一遍），
        /// 大小列的文字要重画，名称格子能不能点进编辑要重新设。
        func habitsChanged(_ key: String? = nil) {
            if key == nil || key == Habits.Key.hideDSStore { pane.rebuild(preserveSelection: true) }
            if key == nil || key == Habits.Key.sizeUnit, !isEditing {
                updatingSelection = true
                table?.reloadData()
                updatingSelection = false
            }
            if key == nil || key == Habits.Key.clickToRename { syncNameEditability() }
        }

        /// 「单击已选中项的名称进入重命名」：AppKit 自带这个行为——点已选中行里可编辑的文本框，等一个双击间隔后进入编辑，
        /// 双击（打开）、拖动、换选中项都会取消。所以开着 = 名称格子保持可编辑（现行为）；关掉 = 格子平时不可编辑，
        /// Return / F2 / 菜单走 beginRename，进入编辑前临时打开、结束后（finishEditing）关回去。
        func syncNameEditability() {
            guard let table else { return }
            let col = table.column(withIdentifier: .init(FileColumn.name.rawValue))
            let vis = table.rows(in: table.visibleRect)
            guard col >= 0, vis.length > 0 else { return }
            let on = Habits.clickToRename
            for r in vis.location..<(vis.location + vis.length) {
                guard let cell = table.view(atColumn: col, row: r, makeIfNecessary: false) as? NameCellView else { continue }
                if cell.textField?.currentEditor() != nil { continue }   // 正在编辑的不动
                cell.setRenameByClick(on)
            }
        }

        // MARK: 打开

        @objc func doubleClicked(_ sender: NSTableView) {
            let row = sender.clickedRow
            guard items.indices.contains(row) else { return }
            activate()
            let it = items[row]
            // ⌘ 双击文件夹 = 在新标签页打开（D 线）
            if it.isDir, NSApp.currentEvent?.modifierFlags.contains(.command) == true { state.openInNewTab(it.navigationURL, from: pane); return }
            if it.isDir { pane.navigate(to: it.navigationURL) } else { NSWorkspace.shared.open(it.url) }   // 包（.app 等）是文件：启动
        }

        // 原生类型跳转已被 FileNSTableView.keyDown 接管（支持拼音），这里留给无障碍等系统路径
        func tableView(_ tableView: NSTableView, typeSelectStringFor tableColumn: NSTableColumn?, row: Int) -> String? {
            items.indices.contains(row) ? items[row].name : nil
        }

        /// 主线程最多当场转这么多个汉字名的拼音（约 100 µs 一个，200 个 ≈ 20 ms）
        static let syncPinyinLimit = 200

        /// 列表落地后在后台把汉字名的拼音钥匙预算好，主线程只查表
        private func warmNameKeys() {
            let snapshot = items
            let cache = nameKeys
            cache.cancelWarm()
            Task.detached(priority: .utility) { cache.warm(snapshot) }
        }

        func typeSelect(_ ch: String, at t: TimeInterval) {
            guard let table else { return }
            let q = typeBuffer.append(ch, at: t)
            let cur = table.selectedRow >= 0 ? table.selectedRow : nil
            // 拼音钥匙由后台预算（见 warmNameKeys）。主线程只在「没算好的汉字名很少」时当场转，大目录里没算完就先做普通前缀匹配，
            // 否则 1 万个中文名第一次敲键要卡约 1 秒
            let convertNow = nameKeys.missingCount(in: items, stopAfter: Self.syncPinyinLimit) <= Self.syncPinyinLimit
            if let row = TypeSelect.firstMatch(in: items, query: q, cache: nameKeys, after: cur, computeMissing: convertNow) {
                table.selectRowIndexes([row], byExtendingSelection: false)
                table.scrollRowToVisible(row)
            }
        }

        // MARK: Tab 切窗格

        func switchPane(reverse: Bool) {
            let n = state.panes.count
            guard n > 1 else { return }   // 单栏时 Tab 不做事
            let next = (state.activeIndex + (reverse ? n - 1 : 1)) % n   // 从激活窗格出发（目标窗格没有表格时焦点留在原表格，也不会卡在两栏之间）
            state.setActivePane(next)
            guard let t = PaneTableRegistry.table(for: state.panes[next].id), let w = t.window else { return }
            w.makeFirstResponder(t)
            if t.selectedRowIndexes.isEmpty, t.numberOfRows > 0 {   // 给键盘一个看得见的落点
                t.selectRowIndexes([0], byExtendingSelection: false)
                t.scrollRowToVisible(0)
            }
        }

        // MARK: 重命名

        /// 新建文件夹（表格观察 editingRename）/ 右栏「重命名」按钮：指向本窗格某行时选中该行、滚到可见、进入编辑。
        /// 这里在 SwiftUI 的更新过程中被调用，而进入编辑会改选中（写 pane.selection）——更新过程中改状态是未定义行为，
        /// 所以真正的 beginRename 挪到下一轮 runloop。
        private func handleEditingRequest() {
            guard let url = state.editingRename, state.activePane === pane,
                  pane.search.showsResults || url.deletingLastPathComponent().selectionKey == pane.current.selectionKey else { return }   // 结果模式：结果散在各个文件夹里
            // 一律按路径键比较：新建 / 改名后引擎给的文件夹 URL 不带结尾斜杠，列表里的带，URL == 永远对不上
            func same(_ a: URL?, _ b: URL) -> Bool { a?.selectionKey == b.selectionKey }
            if same(editingURL, url) || same(startingEditURL, url) { return }   // 已经在编辑 / 已排上队
            if pendingReload { return }                                  // 表格还没跟上最新列表
            guard row(for: url) != nil else {
                // 新建的文件夹要等列表刷新才出现；一直不出现（创建失败）就放弃，别让 editingRename 悬着
                if !same(pendingEditURL, url) {
                    pendingEditURL = url
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                        guard let self, same(self.pendingEditURL, url) else { return }
                        self.pendingEditURL = nil
                        if same(self.state.editingRename, url), !same(self.editingURL, url), self.row(for: url) == nil { self.state.editingRename = nil }
                    }
                }
                return
            }
            pendingEditURL = nil
            startingEditURL = url
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.startingEditURL = nil
                guard same(self.state.editingRename, url), !same(self.editingURL, url), let row = self.row(for: url) else { return }
                self.beginRename(row: row)
            }
        }

        func beginRename(row: Int) {
            guard let table, items.indices.contains(row) else { return }
            let col = table.column(withIdentifier: .init(FileColumn.name.rawValue))
            guard col >= 0 else { return }
            let item = items[row]
            activate()
            if table.selectedRowIndexes != IndexSet(integer: row) { table.selectRowIndexes([row], byExtendingSelection: false) }
            table.scrollRowToVisible(row)
            editingURL = item.url; cancelledEdit = false
            state.editingRename = item.url   // 同时让 ⌘⌫ 等守卫知道正在改名
            (table.view(atColumn: col, row: row, makeIfNecessary: true) as? NameCellView)?.setRenameByClick(true)   // 单击改名关着时格子平时不可编辑，这里临时打开
            table.editColumn(col, row: row, with: nil, select: false)
            // 只选主名（不含扩展名；文件夹与无扩展名的全选）。编辑器可能晚一拍才就位。
            let selectName = { () -> Bool in
                guard let cell = table.view(atColumn: col, row: row, makeIfNecessary: false) as? NSTableCellView,
                      let tf = cell.textField, let ed = tf.currentEditor() else { return false }
                ed.selectedRange = RenameRules.mainNameRange(name: tf.stringValue, isDir: item.isDir)
                return true
            }
            if !selectName() { DispatchQueue.main.async { _ = selectName() } }
        }

        // Esc 取消还原原名；中文输入法组字（marked text）中的 Return 只上屏、不提交
        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                guard let table, let tf = control as? NSTextField else { return false }
                cancelledEdit = true
                let row = table.row(for: tf)
                if items.indices.contains(row) { tf.stringValue = originalText(of: tf, item: items[row]) }
                table.window?.makeFirstResponder(table)
                DispatchQueue.main.async { [weak self] in if self?.editingURL != nil || self?.state.editingRename != nil { self?.finishEditing() } }
                return true
            }
            if commandSelector == #selector(NSResponder.insertNewline(_:)), textView.hasMarkedText() {
                textView.unmarkText()
                return true
            }
            return false
        }

        private func originalText(of tf: NSTextField, item: FileItem) -> String {
            guard let table else { return item.name }
            let ci = table.column(for: tf)
            let isSuggestion = ci >= 0 && ci < table.tableColumns.count && table.tableColumns[ci].identifier.rawValue == FileColumn.suggestion.rawValue
            return isSuggestion ? (item.suggestion ?? "") : item.name
        }

        // 重命名 / suggestion 编辑提交
        func controlTextDidEndEditing(_ obj: Notification) {
            guard let tf = obj.object as? NSTextField, let table else { return }
            let row = table.row(for: tf)
            // 编辑途中表格被整个换掉（导航 / 重建）：文本框已脱离行，没有东西可提交，收尾即可，别让 editingRename 悬着
            guard row >= 0, items.indices.contains(row) else { finishEditing(); return }
            let item = items[row]
            activate()
            let colIdx = table.column(for: tf)
            let isSuggestion = colIdx >= 0 && colIdx < table.tableColumns.count && table.tableColumns[colIdx].identifier.rawValue == FileColumn.suggestion.rawValue
            let movement = (obj.userInfo?["NSTextMovement"] as? Int) ?? 0
            if cancelledEdit || movement == NSTextMovement.cancel.rawValue {
                tf.stringValue = originalText(of: tf, item: item)
                finishEditing()
                return
            }
            if isSuggestion {
                let v = tf.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                state.setSuggestion(item.url, v)
                state.setAccept(item.url, !v.isEmpty && v != item.name)
                finishEditing()
                return
            }
            let newName = tf.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if newName.isEmpty || newName == item.name {   // 空名 / 没改：静默还原，不弹「已经是这个名字了」
                tf.stringValue = item.name
                finishEditing()
                return
            }
            if let change = RenameRules.extensionChange(old: item.name, new: newName, isDir: item.isDir) {
                confirmExtensionChange(item: item, newName: newName, change: change, tf: tf)
            } else {
                commitRename(item: item, newName: newName)
            }
            if movement == NSTextMovement.return.rawValue || movement == NSTextMovement.tab.rawValue || movement == NSTextMovement.backtab.rawValue {
                table.window?.makeFirstResponder(table)
            }
        }

        private func commitRename(item: FileItem, newName: String) {
            state.rename(item.url, to: newName)
            finishEditing()
            // 改名失败（名字不合法 / 重名）时单元格里还留着用户敲的字，稍后按真实列表重画这一行；成功则整行早被刷新替换了
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self, let table = self.table, !self.isEditing, let r = self.row(for: item.url), self.items.indices.contains(r) else { return }
                table.reloadData(forRowIndexes: [r], columnIndexes: IndexSet(integersIn: 0..<table.numberOfColumns))
            }
        }

        /// 改扩展名要用户确认（访达同款）。取消 = 还原原名。
        private func confirmExtensionChange(item: FileItem, newName: String, change: (from: String, to: String), tf: NSTextField) {
            let alert = NSAlert()
            alert.messageText = change.from.isEmpty ? L("要给名称加上扩展名“.%@”吗？", change.to)
                : change.to.isEmpty ? L("要去掉扩展名“.%@”吗？", change.from)
                : L("要将扩展名由“.%@”改为“.%@”吗？", change.from, change.to)
            alert.informativeText = L("改了扩展名，这个文件可能无法再用原来的 App 打开。")
            alert.addButton(withTitle: L("改名"))
            alert.addButton(withTitle: L("取消"))
            guard let window = table?.window else { commitRename(item: item, newName: newName); return }
            tf.stringValue = item.name   // 先还原显示，确认后再按新名字改
            DispatchQueue.main.async { [weak self] in
                alert.beginSheetModal(for: window) { resp in
                    Task { @MainActor in
                        guard let self else { return }
                        if resp == .alertFirstButtonReturn { self.commitRename(item: item, newName: newName) } else { self.finishEditing() }
                    }
                }
            }
        }

        /// 编辑结束：清空 editingRename，补上编辑期间推迟的刷新
        func finishEditing() {
            editingURL = nil; cancelledEdit = false; pendingEditURL = nil
            if state.editingRename != nil { state.editingRename = nil }
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isEditing else { return }
                self.apply()
                self.syncNameEditability()
            }
        }

        // MARK: 拖出

        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
            items.indices.contains(row) ? (items[row].url as NSURL) : nil
        }

        // MARK: 拖入

        private func dragURLs(_ info: NSDraggingInfo) -> [URL]? {
            let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
            return (urls?.isEmpty ?? true) ? nil : urls
        }

        /// 落点：只有落在「名称列」的文件夹行上才进入该文件夹（拖到「大小」等列的空白处不误放进文件夹）；
        /// 其余一律重定向到整表，落到当前文件夹，只有文件夹行才高亮。
        private func dropTarget(_ tableView: NSTableView, info: NSDraggingInfo, row: Int, op: NSTableView.DropOperation, sources: [URL]) -> (row: Int, dest: URL) {
            let pt = tableView.convert(info.draggingLocation, from: nil)
            let ci = tableView.column(at: pt)
            let onName = ci >= 0 && ci < tableView.tableColumns.count && tableView.tableColumns[ci].identifier.rawValue == FileColumn.name.rawValue
            if op == .on, onName, items.indices.contains(row), items[row].isDir, !sources.contains(items[row].url) {
                return (row, items[row].navigationURL)
            }
            return (-1, pane.current)
        }

        func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int, proposedDropOperation op: NSTableView.DropOperation) -> NSDragOperation {
            // 照片 / 邮件 / 浏览器拖出来的是「文件承诺」：落到当前文件夹或文件夹行，拷贝语义（数据是对方现写出来的新文件）。
            // 承诺优先于文件地址：同时带两者的来源（对方想让不认识承诺的 App 也能用）若按文件地址处理，会把它库里的原件移走。
            if FilePromiseIntake.hasPromises(info.draggingPasteboard) {
                let t = dropTarget(tableView, info: info, row: row, op: op, sources: [])
                // 搜索结果不是文件夹：承诺拖入同样只收落在某个文件夹行上的（与文件地址拖入同一条规则）
                if !SearchRules.dropAllowed(inResults: pane.search.showsResults, onFolderRow: t.row >= 0) { return [] }
                tableView.setDropRow(t.row, dropOperation: .on)
                updateSpringLoad(t.row >= 0 ? t.dest : nil)
                return .copy
            }
            guard let urls = dragURLs(info) else { return [] }
            let t = dropTarget(tableView, info: info, row: row, op: op, sources: urls)
            if !SearchRules.dropAllowed(inResults: pane.search.showsResults, onFolderRow: t.row >= 0) { return [] }   // 结果列表不是文件夹：只有落在某个文件夹行上才收（目标明确）
            tableView.setDropRow(t.row, dropOperation: .on)
            updateSpringLoad(t.row >= 0 ? t.dest : nil)
            return DropRules.dragOperation(modifiers: NSEvent.modifierFlags, sources: urls, destination: t.dest)
        }

        func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int, dropOperation op: NSTableView.DropOperation) -> Bool {
            cancelSpringLoad()
            let receivers = FilePromiseIntake.receivers(from: info.draggingPasteboard)
            if !receivers.isEmpty {
                let t = dropTarget(tableView, info: info, row: row, op: op, sources: [])
                if !SearchRules.dropAllowed(inResults: pane.search.showsResults, onFolderRow: t.row >= 0) { return false }
                activate()
                state.acceptDrop(into: t.dest, urls: [], promises: receivers, operation: .copy)
                return true
            }
            guard let urls = dragURLs(info) else { return false }
            activate()
            let t = dropTarget(tableView, info: info, row: row, op: op, sources: urls)
            if !SearchRules.dropAllowed(inResults: pane.search.showsResults, onFolderRow: t.row >= 0) { return false }
            state.acceptDrop(into: t.dest, urls: urls, promises: [], operation: TransferOp.fromModifiers(NSEvent.modifierFlags))
            return true
        }

        // 弹簧文件夹：悬停在文件夹行上约 1 秒自动进入，移开取消
        private func updateSpringLoad(_ folder: URL?) {
            if folder == springTarget { return }
            cancelSpringLoad()
            guard let folder else { return }
            springTarget = folder
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.springTarget == folder else { return }
                self.springTarget = nil
                self.activate()
                self.pane.navigate(to: folder)
            }
            springWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
        }
        func cancelSpringLoad() {
            springWork?.cancel(); springWork = nil; springTarget = nil
        }
    }
}

// MARK: - 单元格

/// 名称单元格：图标 + 文件名（编辑框里只有这个真实文件名）+ 右侧一排独立小图标（标签圆点、链接箭头、云端）。
final class NameCellView: NSTableCellView {
    private let tagDots = TagDotsView()
    private let linkBadge = NSImageView()
    private let cloudBadge = NSImageView()

    init(id: NSUserInterfaceItemIdentifier, delegate: NSTextFieldDelegate) {
        super.init(frame: .zero)
        identifier = id
        let tf = NSTextField(); tf.isBordered = false; tf.drawsBackground = false
        tf.isEditable = true; tf.delegate = delegate
        tf.lineBreakMode = .byTruncatingMiddle
        tf.font = .systemFont(ofSize: 13)
        tf.translatesAutoresizingMaskIntoConstraints = false
        tf.setContentHuggingPriority(.defaultLow, for: .horizontal)
        tf.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textField = tf; addSubview(tf)
        let iv = NSImageView(); iv.translatesAutoresizingMaskIntoConstraints = false
        imageView = iv; addSubview(iv)

        func badge(_ v: NSImageView, symbol: String, tip: String) {
            v.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
            v.symbolConfiguration = .init(pointSize: 10, weight: .regular)
            v.contentTintColor = .secondaryLabelColor
            v.toolTip = tip
            v.isHidden = true
        }
        badge(linkBadge, symbol: "arrowshape.turn.up.right.fill", tip: L("替身 / 符号链接"))
        badge(cloudBadge, symbol: "icloud", tip: L("仅在云端，尚未下载"))
        let stack = NSStackView(views: [tagDots, linkBadge, cloudBadge])
        stack.orientation = .horizontal; stack.spacing = 4; stack.alignment = .centerY
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.setContentHuggingPriority(.required, for: .horizontal)
        stack.setContentCompressionResistancePriority(.required, for: .horizontal)
        addSubview(stack)

        NSLayoutConstraint.activate([
            iv.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            iv.centerYAnchor.constraint(equalTo: centerYAnchor),
            iv.widthAnchor.constraint(equalToConstant: 16), iv.heightAnchor.constraint(equalToConstant: 16),
            tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 6),
            tf.trailingAnchor.constraint(equalTo: stack.leadingAnchor, constant: -4),
            tf.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// 已剪切、等待粘贴的项：图标和名字变淡（和访达一致）
    func setCut(_ cut: Bool) {
        imageView?.alphaValue = cut ? 0.4 : 1
        textField?.alphaValue = cut ? 0.5 : 1
    }

    /// 名称格子能不能直接点进编辑（见 Coordinator.syncNameEditability）。不可编辑时也不可选（否则点文字会选中一段字）。
    func setRenameByClick(_ on: Bool) {
        guard let tf = textField, tf.isEditable != on else { return }
        tf.isEditable = on
        if !on { tf.isSelectable = false }
    }

    func configure(_ item: FileItem, icon: NSImage, cut: Bool = false) {
        imageView?.image = icon
        setCut(cut)
        textField?.stringValue = item.name     // 真实文件名，不带任何装饰
        tagDots.tags = item.tags
        tagDots.isHidden = item.tags.isEmpty
        linkBadge.isHidden = !item.isLink
        cloudBadge.isHidden = !item.isOnline
    }
}

extension NSColor {
    /// AI 的主色（钴蓝）；深色下提亮保证对比度。
    static let fwCobaltText = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(red: 0.40, green: 0.66, blue: 0.98, alpha: 1)
            : NSColor(red: 0x15 / 255.0, green: 0x5F / 255.0, blue: 0xBE / 255.0, alpha: 1)
    }
}

/// 对照表的勾选格：有建议的行才有勾选框；没有建议（保持原样）的行留空。
final class AcceptCellView: NSTableCellView {
    let box = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private var onToggle: (Bool) -> Void = { _ in }
    init(id: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        identifier = id
        box.translatesAutoresizingMaskIntoConstraints = false
        box.target = self; box.action = #selector(toggled)
        box.setAccessibilityLabel(L("应用这条建议"))
        addSubview(box)
        NSLayoutConstraint.activate([
            box.centerXAnchor.constraint(equalTo: centerXAnchor),
            box.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
    func configure(visible: Bool, checked: Bool, onToggle: @escaping (Bool) -> Void) {
        box.isHidden = !visible
        box.state = checked ? .on : .off
        self.onToggle = onToggle
    }
    @objc private func toggled() { onToggle(box.state == .on) }
}

final class TagsCellView: NSTableCellView {
    let dots = TagDotsView()
    init(id: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        identifier = id
        dots.translatesAutoresizingMaskIntoConstraints = false
        addSubview(dots)
        NSLayoutConstraint.activate([
            dots.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            dots.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}

/// 标签圆点（至多 4 个，配色与图标视图的 TagDots 同一套 tagColor）
final class TagDotsView: NSView {
    var tags: [String] = [] {
        didSet { if tags != oldValue { invalidateIntrinsicContentSize(); needsDisplay = true } }
    }
    private let d: CGFloat = 8, gap: CGFloat = 2
    override var intrinsicContentSize: NSSize {
        let n = CGFloat(min(tags.count, 4))
        return NSSize(width: n == 0 ? 0 : n * d + (n - 1) * gap, height: d)
    }
    override func draw(_ dirtyRect: NSRect) {
        for (i, t) in tags.prefix(4).enumerated() {
            NSColor(tagColor(t)).setFill()
            NSBezierPath(ovalIn: NSRect(x: CGFloat(i) * (d + gap), y: (bounds.height - d) / 2, width: d, height: d)).fill()
        }
    }
}

// MARK: - NSTableView 子类

// 键盘：Return→重命名、Space→Quick Look、Tab→切窗格、字母→键入跳转（含拼音）。table 本身就是 firstResponder。
final class FileNSTableView: NSTableView {
    weak var coordinator: FileTableView.Coordinator?
    private var menuRow = -1   // 右键所在行：「分享…」面板锚在这一行上

    override func keyDown(with event: NSEvent) {
        guard let c = coordinator else { super.keyDown(with: event); return }
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        switch event.keyCode {
        case 36 where mods.isEmpty, 76 where mods.isEmpty:   // return → 重命名（只对单个选中项；多选时什么都不做，免得随机改其中一个）；「使用习惯」可改成打开
            if Habits.returnKey == .open { c.activate(); c.state.openSelection() }
            else if selectedRowIndexes.count == 1, let row = selectedRowIndexes.first { c.beginRename(row: row) }
        case 120 where mods.isEmpty:      // F2 → 重命名（Return 改成「打开」之后重命名的入口，两种设置下都可用）
            if selectedRowIndexes.count == 1, let row = selectedRowIndexes.first { c.beginRename(row: row) }
        case 49 where mods.isEmpty:       // space → Quick Look；键入跳转进行中则是查询的一部分（名字里的空格）
            if c.typeBuffer.isActive(at: event.timestamp) { c.typeSelect(" ", at: event.timestamp) }
            else { QuickLook.toggle(c.selectedURLs, table: self) }
        case 48 where mods.isEmpty || mods == .shift:   // tab / ⇧tab → 下一个 / 上一个窗格；单栏什么都不做
            c.switchPane(reverse: mods == .shift)
        case 53 where mods.isEmpty:       // esc → 退出搜索（结果视图 / 搜索栏开着时：清词、清条件，文件夹列表和原选中回来）；没在搜索就交还系统
            if c.pane.search.isEngaged { c.activate(); c.pane.search.exit() } else { super.keyDown(with: event) }
        default:
            let active = c.typeBuffer.isActive(at: event.timestamp)
            if let q = TypeSelect.queryCharacter(characters: event.characters, modifiers: event.modifierFlags, bufferActive: active) {
                c.typeSelect(q, at: event.timestamp)
            } else {
                super.keyDown(with: event)
            }
        }
    }

    // ⌘⌥C 拷贝路径、⌘C 拷贝文件、⌘R 刷新、⌘A 全选。
    // AppKit 先把快捷键发给整棵视图树，每张表格都会收到，不管焦点在哪——所以必须自己确认「键盘焦点就在这张表格上」：
    // 焦点在筛选框 / 地址栏 / 任何文本框（含本表格的行内改名框，它的第一响应者是字段编辑器）时交还给文本框和菜单；
    // 双栏时只有真正有焦点的那一栏处理，并把激活窗格对到它身上。
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard let c = coordinator, window?.firstResponder === self, !c.isEditing else { return super.performKeyEquivalent(with: event) }
        let m = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        switch event.charactersIgnoringModifiers {
        case "c":
            if m == [.command, .option] { c.activate(); ctxCopyPath(); return true }
            if m == [.command] { c.activate(); c.state.copySel(); return true }
        case "r":
            if m == [.command] { c.activate(); c.pane.refresh(); return true }
        case "a":
            if m == [.command] { c.activate(); selectAll(nil); return true }
        default: break
        }
        return super.performKeyEquivalent(with: event)
    }

    // 右键菜单：点在项目上 = 项目菜单（点未选中的行先选中它；点已选中多项之一保持多选）；点空白处 = 空白菜单
    override func menu(for event: NSEvent) -> NSMenu? {
        guard let c = coordinator else { return nil }
        let pt = convert(event.locationInWindow, from: nil)
        let row = self.row(at: pt)
        c.activate()
        menuRow = row
        let share: ([URL]) -> Void = { [weak self] urls in
            guard let self else { return }
            // 锚在右键那一行的名称格上；表格是翻转坐标，maxY = 行的下沿。等菜单彻底收起再弹，见 ShareAnchor.showAfterMenu
            let nameCol = self.column(withIdentifier: .init(FileColumn.name.rawValue))
            let anchor = (self.menuRow >= 0 && self.menuRow < self.numberOfRows && nameCol >= 0)
                ? self.frameOfCell(atColumn: nameCol, row: self.menuRow) : self.visibleRect
            DispatchQueue.main.async { SharePicker.show(urls, relativeTo: anchor, of: self, edge: .maxY) }
        }
        if c.items.indices.contains(row) {
            if !selectedRowIndexes.contains(row) { selectRowIndexes([row], byExtendingSelection: false) }
            let items = selectedRowIndexes.compactMap { c.items.indices.contains($0) ? c.items[$0] : nil }
            let ctx = FileMenuContext(state: c.state, pane: c.pane, items: items, table: self, share: share)
            var entries = FileMenuModel.entries(for: items, isFavorite: { Store.shared.isFavorite($0.navigationURL) })
            guard c.pane.search.showsResults else { return FileMenuBuilder.nsMenu(entries, ctx: ctx) }
            // 搜索结果：没有「粘贴到哪」，去掉粘贴；单个结果多一项「显示所在位置」（进入所在文件夹并选中它）
            entries.removeAll { $0 == .action(.paste) }
            let menu = FileMenuBuilder.nsMenu(entries, ctx: ctx)
            if items.count == 1 {
                let target = items[0].url, state = c.state
                menu.insertItem(ClosureMenuItem(title: L("显示所在位置")) { state.revealInFolder(target) }, at: 0)
                menu.insertItem(.separator(), at: 1)
            }
            return menu
        }
        deselectAll(nil)   // 点空白处：访达同样取消选中
        let ctx = FileMenuContext(state: c.state, pane: c.pane, items: [], table: self, share: share)
        guard c.pane.search.showsResults else { return FileMenuBuilder.nsMenu(FileMenuModel.blankEntries(), ctx: ctx) }
        // 搜索结果的空白处：新建文件夹 / 粘贴 / 「当前文件夹」相关的项都没有明确目标，只留与结果有关的
        let blank = FileMenuBuilder.nsMenu([.action(.toggleHidden), .separator, .action(.refresh)], ctx: ctx)
        let pane = c.pane
        blank.insertItem(ClosureMenuItem(title: L("退出搜索")) { pane.search.exit() }, at: 0)
        blank.insertItem(.separator(), at: 1)
        return blank
    }

    private func ctxCopyPath() {
        guard let c = coordinator else { return }
        let urls = c.selectedURLs; guard !urls.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(urls.map { $0.path }.joined(separator: "\n"), forType: .string)
        c.state.status = L("已拷贝路径")
    }

    // 拖放离开 / 结束：取消弹簧文件夹的计时
    override func draggingExited(_ sender: NSDraggingInfo?) {
        coordinator?.cancelSpringLoad()
        super.draggingExited(sender)
    }
    override func draggingEnded(_ sender: NSDraggingInfo) {
        // 不调 super：NSTableView 没有实现这个可选方法，调了就抛异常，系统的拖放收尾中断，之后再也拖不动（0.9.7 及以前）
        coordinator?.cancelSpringLoad()
    }

    // Quick Look：表格在响应链上时自己接管面板，面板的方向键由代理转回来，选中跟着走
    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        QuickLook.coordinator.urls = coordinator?.selectedURLs ?? []
        QuickLook.coordinator.table = self
        panel.dataSource = QuickLook.coordinator
        panel.delegate = QuickLook.coordinator
    }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        if QuickLook.coordinator.table === self { QuickLook.coordinator.table = nil }
    }
}
