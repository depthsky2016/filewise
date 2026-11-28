import SwiftUI
import AppKit
import UniformTypeIdentifiers
import FilewiseCore

// 窗格级标签页（D 线，QSpace 的「窗格标签栏」模型）：每个窗格有自己的一组标签，只有一个标签时不显示标签栏。
// 每个标签是一个独立的 PaneState（文件夹、后退 / 前进历史、排序、筛选、选中都各管各的），窗格槽 PaneSlot 只记当前是哪个标签。
// 滚动位置在切走时记下、切回来时由新建的表格恢复（NavMemory.swift）。

/// 关掉的标签（⇧⌘T 重新打开用）：只存值，不留 PaneState 本身（它的监听、列举任务随关闭一起停掉）。
struct ClosedTab {
    static let limit = 10
    var folder: URL
    var back: [URL]
    var forward: [URL]
    var sortKey: SortKey
    var sortAsc: Bool
    var filterText: String
    var selection: Set<URL>
    var scroll: ScrollAnchor?
    var slot: Int
    var index: Int
}

/// 标签标题：文件夹名；同一组里不同路径的文件夹同名时补上级名区分（还撞就再往上补，最多 4 层）。
/// 同一个文件夹开了两个标签不算撞名——它们本来就是同一个地方。
func tabTitles(_ folders: [URL]) -> [String] {
    let names = folders.map { displayName($0) }
    var keysByName: [String: Set<String>] = [:]
    for (n, f) in zip(names, folders) { keysByName[n, default: []].insert(f.selectionKey) }
    func ancestors(_ u: URL, _ depth: Int) -> [String] {
        var out: [String] = []; var cur = u.standardizedFileURL
        for _ in 0..<depth {
            let parent = cur.deletingLastPathComponent().standardizedFileURL
            if parent.path == cur.path { break }
            out.insert(displayName(parent), at: 0); cur = parent
        }
        return out
    }
    return zip(names, folders).map { n, f in
        guard let keys = keysByName[n], keys.count > 1 else { return n }
        let rivals = zip(names, folders).filter { $0.0 == n && $0.1.selectionKey != f.selectionKey }.map(\.1)
        var depth = 1
        while depth < 4, rivals.contains(where: { ancestors($0, depth) == ancestors(f, depth) }) { depth += 1 }
        let trail = ancestors(f, depth)
        return trail.isEmpty ? n : n + " — " + trail.joined(separator: "/")
    }
}

@MainActor
extension BrowserState {
    var activeSlotIndex: Int { slots.isEmpty ? 0 : min(activeIndex, slots.count - 1) }
    /// 激活窗格里的标签数
    var activeTabCount: Int { slots.isEmpty ? 1 : slots[activeSlotIndex].tabs.count }
    var canReopenTab: Bool { !closedTabs.isEmpty }

    /// ⌘T / 「+」/ 双击标签栏空白：在窗格 slot（缺省 = 激活窗格）当前标签的右边开一个新标签，folder 缺省 = 当前标签的文件夹。
    /// 新标签不带历史（与访达一致）。activate = false 时开在后台，第一次切过去才列目录。
    @discardableResult
    func newTab(_ folder: URL? = nil, in slot: Int? = nil, activate: Bool = true) -> PaneState {
        _ = activePane   // 没有任何窗格时先建一个
        let si = min(max(0, slot ?? activeSlotIndex), slots.count - 1)
        let base = slots[si].tab
        let t = PaneState(folder ?? base.current, owner: self)
        slots[si].insert(t, at: slots[si].current + 1)
        if activate { switchTo(slot: si, tab: t) { t.go(t.current, record: false) } }
        else { t.deferredLoad = true; saveSession() }
        return t
    }

    /// 右键「在新标签页打开」/ ⌘ 双击文件夹：在 from 所在的窗格开新标签并切过去
    func openInNewTab(_ folder: URL, from pane: PaneState? = nil) {
        newTab(folder, in: pane.map(indexOf) ?? activeSlotIndex)
    }

    /// 标签右键「复制标签页」：连同历史、排序、筛选、选中、滚动位置一起复制
    func duplicateTab(at i: Int, in slot: Int) {
        guard slots.indices.contains(slot), slots[slot].tabs.indices.contains(i) else { return }
        let src = slots[slot].tabs[i]
        let t = PaneState(src.current, owner: self)
        t.back = src.back; t.forward = src.forward; t.filterText = src.filterText
        t.pendingSelection = src.selection
        let scroll = src.captureScrollAnchor()
        slots[slot].insert(t, at: i + 1)
        switchTo(slot: slot, tab: t) {
            t.go(t.current, record: false)
            t.sortKey = src.sortKey; t.sortAsc = src.sortAsc   // 列表落地时若与列举所用的排序不同会补排一次
            if let scroll { t.scrollRestore = PendingScrollRestore(folderKey: t.current.selectionKey, anchor: scroll) }
        }
    }

    /// 点标签 / ⌃Tab：切到窗格 slot 的第 i 个标签，并激活这个窗格
    func selectTab(_ i: Int, in slot: Int) {
        guard slots.indices.contains(slot), slots[slot].tabs.indices.contains(i) else { return }
        switchTo(slot: slot, tab: slots[slot].tabs[i])
    }

    /// ⌃Tab（+1）/ ⌃⇧Tab（-1）：在激活窗格里循环切换
    func cycleTab(by delta: Int) {
        let si = activeSlotIndex
        guard slots.indices.contains(si), slots[si].tabs.count > 1 else { return }
        let n = slots[si].tabs.count
        selectTab(((slots[si].current + delta) % n + n) % n, in: si)
    }

    /// 关闭窗格 slot 的第 i 个标签（窗格里只剩一个标签时不关，⌘W 那条路另有收起窗格 / 关窗口的处理）
    func closeTab(at i: Int, in slot: Int) {
        guard slots.indices.contains(slot), slots[slot].tabs.count > 1, slots[slot].tabs.indices.contains(i) else { return }
        let wasCurrent = slots[slot].current == i
        let t = slots[slot].tabs[i]
        retire(t, slot: slot, index: i)
        slots[slot].remove(at: i)
        if wasCurrent { activateCurrent(of: slot) } else { saveSession() }
    }

    /// 标签右键「关闭其他标签页」
    func closeOtherTabs(keeping i: Int, in slot: Int) {
        guard slots.indices.contains(slot), slots[slot].tabs.indices.contains(i), slots[slot].tabs.count > 1 else { return }
        let keep = slots[slot].tabs[i]
        for (j, t) in slots[slot].tabs.enumerated() where t !== keep { retire(t, slot: slot, index: j) }
        slots[slot] = PaneSlot(keep)
        activateCurrent(of: slot)
    }

    /// ⌘W：激活窗格有多个标签 = 关当前标签；只剩一个标签、还有别的窗格 = 只收起这一个窗格（closePane）；
    /// 单栏单标签 = 返回假（调用方去关窗口）。
    /// 旧行为是「收起为单栏」：留下激活窗格、把其余窗格连同整组标签一起停掉——用户按的是「关这一个」，丢的却是
    /// 另一栏的全部标签，而且 ⇧⌘T 找不回来（2026-10-06 复审 D-1）。
    @discardableResult
    func closeActiveTabOrPane() -> Bool {
        let si = activeSlotIndex
        if slots.indices.contains(si), slots[si].tabs.count > 1 { closeTab(at: slots[si].current, in: si); return true }
        if dual { closePane(at: si); return true }
        return false
    }

    /// 收起窗格 si：布局少一栏（四 → 三 → 二 → 一），其余窗格连同各自的标签原样留着；
    /// 收起的窗格里的标签进「最近关闭」（⇧⌘T 重开到激活窗格里）。激活的换成右边的邻居（已是最后一个就左边）。
    /// 不套用文件夹视图记忆：留下的窗格本来就在显示，换激活窗格不改视图（见 setActivePane）。
    func closePane(at si: Int) {
        guard slots.count > 1, slots.indices.contains(si) else { return }
        retire(group: slots[si].tabs.map { (tab: $0, slot: si) })
        slots.remove(at: si)
        layout = PaneLayout.allCases.first { $0.count == slots.count } ?? .single
        activeIndex = min(si, slots.count - 1)
        let t = slots[activeIndex].tab
        if t.deferredLoad { t.go(t.current, record: false) }
        saveSession()
        focusTable(of: t)
    }

    /// ⇧⌘T：重新打开最近关闭的标签——回到原来的窗格和位置（那个窗格已收起就开在激活窗格），历史、排序、筛选、选中、滚动都还原
    func reopenClosedTab() {
        guard let c = closedTabs.popLast() else { return }
        _ = activePane
        let si = slots.indices.contains(c.slot) ? c.slot : activeSlotIndex
        let t = PaneState(c.folder, owner: self)
        t.back = c.back; t.forward = c.forward; t.filterText = c.filterText
        t.pendingSelection = c.selection
        slots[si].insert(t, at: c.index)
        switchTo(slot: si, tab: t) {
            t.go(c.folder, record: false)
            t.sortKey = c.sortKey; t.sortAsc = c.sortAsc
            if let a = c.scroll { t.scrollRestore = PendingScrollRestore(folderKey: t.current.selectionKey, anchor: a) }
        }
    }

    /// 拖动排序
    func moveTab(in slot: Int, from: Int, to: Int) {
        guard slots.indices.contains(slot) else { return }
        slots[slot].move(from: from, to: to)
        saveSession()
    }

    // MARK: 内部

    /// 切到 tab（它已经在 slot 里）：记下旧标签的滚动位置、激活窗格、首次切到的后台标签补列目录、套用文件夹视图记忆、焦点给新表格。
    /// load 非空 = 新开的标签，由调用方决定怎么列（新开 / 复制 / 重开各不相同）。
    private func switchTo(slot si: Int, tab t: PaneState, load: (() -> Void)? = nil) {
        guard let ti = slots[si].index(of: t) else { return }
        let old = slots[si].tab
        if old !== t { old.rememberScrollForSwitch() }
        slots[si].select(ti)
        activeIndex = si
        if let load { load() }
        else if t.deferredLoad { t.go(t.current, record: false) }
        applyFolderViewMode(for: t)
        saveSession()
        focusTable(of: t)
    }

    /// 关闭后让窗格当前的标签就位（它可能是从没列过的后台标签）
    private func activateCurrent(of si: Int) {
        let t = slots[si].tab
        activeIndex = si
        if t.deferredLoad { t.go(t.current, record: false) }
        applyFolderViewMode(for: t)
        saveSession()
        focusTable(of: t)
    }

    /// 关掉一个标签：留一份值快照给 ⇧⌘T，停掉它的监听和列举。limit：这次之后最多留几个（一次收掉一整组时放宽，见 retire(group:)）。
    /// 滚动位置：表格还在就读表格；后台标签没有表格，用它切走时挂好的恢复请求（2026-10-06 复审 D-3）。
    private func retire(_ t: PaneState, slot: Int, index: Int, limit: Int = ClosedTab.limit) {
        let pending = t.scrollRestore.flatMap { $0.folderKey == t.current.selectionKey ? $0.anchor : nil }
        closedTabs.append(ClosedTab(folder: t.current, back: t.back, forward: t.forward, sortKey: t.sortKey, sortAsc: t.sortAsc,
                                    filterText: t.filterText, selection: t.selection, scroll: t.captureScrollAnchor() ?? pending,
                                    slot: slot, index: index))
        if closedTabs.count > limit { closedTabs.removeFirst(closedTabs.count - limit) }
        t.shutDown()
    }

    /// 一次收掉一整组标签（收起窗格、换成更少栏的布局）：每个都进「最近关闭」，这一组不受 10 个的上限裁剪——
    /// 一次操作丢掉的都要找得回来（更早的照常被挤掉）。group = (标签, 它原来所在的窗格下标)。
    func retire(group: [(tab: PaneState, slot: Int)]) {
        let limit = max(ClosedTab.limit, group.count)
        for (tab, slot) in group {
            retire(tab, slot: slot, index: slots.indices.contains(slot) ? (slots[slot].index(of: tab) ?? 0) : 0, limit: limit)
        }
    }

    /// 新表格要等 SwiftUI 这一轮更新把它建出来，所以稍等再给焦点；几百毫秒内没出现（图标视图、出错页）就算了。
    /// 焦点正在某个文本框里（筛选框、地址栏）时不抢。
    private func focusTable(of t: PaneState) {
        let id = t.id
        Task { @MainActor in
            for _ in 0..<20 {
                if let table = PaneTableRegistry.table(for: id), let w = table.window {
                    if !(w.firstResponder is NSText) { w.makeFirstResponder(table) }
                    return
                }
                try? await Task.sleep(for: .milliseconds(25))
            }
        }
    }
}

// MARK: - 标签栏

struct TabBar: View {
    @Environment(BrowserState.self) private var s
    let slot: Int

    var body: some View {
        if s.slots.indices.contains(slot), s.slots[slot].tabs.count > 1 {
            let sl = s.slots[slot]
            let titles = tabTitles(sl.tabs.map(\.current))
            HStack(spacing: 0) {
                ForEach(Array(sl.tabs.enumerated()), id: \.element.id) { i, tab in
                    TabItemView(slot: slot, index: i, tab: tab, title: titles[i], isCurrent: i == sl.current)
                    Divider().frame(height: 14)
                }
                // 标签栏空白处：双击新建标签（访达同款）
                Color.clear
                    .frame(minWidth: 20, maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { s.newTab(in: slot) }
                Button { s.newTab(in: slot) } label: { Image(systemName: "plus").font(.system(size: 11, weight: .medium)) }
                    .buttonStyle(.borderless)
                    .help(L("新建标签页"))
                    .padding(.horizontal, 6)
            }
            .frame(height: 26)
            .background(Color(NSColor.underPageBackgroundColor).opacity(0.5))
        }
    }
}

struct TabItemView: View {
    @Environment(BrowserState.self) private var s
    let slot: Int
    let index: Int
    let tab: PaneState
    let title: String
    let isCurrent: Bool
    @State private var hovering = false
    @State private var dropHot = false

    var body: some View {
        HStack(spacing: 4) {
            // 关闭按钮：悬停才出现（位置一直留着，标题不会跟着左右跳）
            Button { s.closeTab(at: index, in: slot) } label: {
                Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).frame(width: 14, height: 14)
            }
            .buttonStyle(.borderless)
            .opacity(hovering ? 1 : 0)
            .help(L("关闭标签页"))
            Text(title)
                .font(.callout)
                .foregroundStyle(isCurrent ? .primary : .secondary)
                .lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: .infinity)
            Color.clear.frame(width: 14, height: 14)   // 与左边的关闭按钮对称，标题居中
        }
        .padding(.horizontal, 6)
        .frame(minWidth: 64, maxWidth: 220, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 5)
                .fill(dropHot ? Color.accentColor.opacity(0.30)
                      : (isCurrent ? Color(NSColor.controlBackgroundColor) : (hovering ? Color.primary.opacity(0.05) : Color.clear)))
                .padding(.vertical, 2)
        )
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        // onTapGesture 而不是 Button：Button 会吞掉鼠标按下，和 onDrag（拖动排序）抢手势
        .onTapGesture { s.selectTab(index, in: slot) }
        .help(tab.current.path)
        .contextMenu {
            Button(L("新建标签页")) { s.newTab(in: slot) }
            Button(L("复制标签页")) { s.duplicateTab(at: index, in: slot) }
            Divider()
            Button(L("关闭标签页")) { s.closeTab(at: index, in: slot) }
            Button(L("关闭其他标签页")) { s.closeOtherTabs(keeping: index, in: slot) }
        }
        .onDrag {
            MainActor.assumeIsolated { TabDrag.dragging = (slot, tab.id) }
            return TabDrag.provider(id: tab.id)
        }
        .onDrop(of: [UTType.fileURL, TabDrag.type], delegate: TabDropDelegate(state: s, slot: slot, index: index, tab: tab, hot: $dropHot))
        .accessibilityAddTraits(isCurrent ? [.isButton, .isSelected] : .isButton)
    }
}

// MARK: - 拖放

enum TabDrag {
    /// 标签拖动排序的私有类型（只在本进程可见）。不带文件 URL：落到列表 / 侧栏上什么都不会发生。
    static let type = UTType(exportedAs: "fyi.filewise.pane-tab", conformingTo: .data)
    @MainActor static var dragging: (slot: Int, id: UUID)?
    static func provider(id: UUID) -> NSItemProvider {
        let provider = NSItemProvider()
        let data = Data(id.uuidString.utf8)
        provider.registerDataRepresentation(forTypeIdentifier: type.identifier, visibility: .ownProcess) { done in
            done(data, nil); return nil
        }
        return provider
    }
    /// 拖着文件在某个标签上停住约 1 秒 = 切到那个标签（弹簧标签，访达同款）
    @MainActor static var springWork: DispatchWorkItem?
}

/// 标签上的落点：别的标签拖过来 = 排序；文件拖过来 = 移入 / 拷入这个标签的文件夹（与列表、面包屑、侧栏同一套 ⌥ / ⌘ 规则）。
struct TabDropDelegate: DropDelegate {
    let state: BrowserState
    let slot: Int
    let index: Int
    let tab: PaneState
    @Binding var hot: Bool

    private func isReorder(_ info: DropInfo) -> Bool { info.hasItemsConforming(to: [TabDrag.type]) }

    func validateDrop(info: DropInfo) -> Bool {
        if isReorder(info) { return MainActor.assumeIsolated { TabDrag.dragging?.slot == slot } }   // 只在同一个窗格里排序
        return info.hasItemsConforming(to: [.fileURL])
    }
    func dropEntered(info: DropInfo) {
        _ = dropUpdated(info: info)
        guard !isReorder(info) else { return }
        MainActor.assumeIsolated {
            TabDrag.springWork?.cancel()
            let (s, sl, i) = (state, slot, index)
            let work = DispatchWorkItem { MainActor.assumeIsolated { s.selectTab(i, in: sl) } }
            TabDrag.springWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
        }
    }
    func dropUpdated(info: DropInfo) -> DropProposal? {
        if isReorder(info) {
            let ok = MainActor.assumeIsolated { TabDrag.dragging?.slot == slot }
            return DropProposal(operation: ok ? .move : .forbidden)
        }
        let urls = SidebarDrag.urls()
        // 带文件承诺的（照片 / 邮件……）落下去走承诺 = 拷贝，光标照实显示
        let op = MainActor.assumeIsolated {
            FilePromiseIntake.dragHasPromises() ? .copy : sidebarIntoOperation(modifiers: NSEvent.modifierFlags, sources: urls, destination: tab.current)
        }
        let on = op != .forbidden
        if hot != on { hot = on }
        return DropProposal(operation: op)
    }
    func dropExited(info: DropInfo) {
        if hot { hot = false }
        MainActor.assumeIsolated { TabDrag.springWork?.cancel(); TabDrag.springWork = nil }
    }
    func performDrop(info: DropInfo) -> Bool {
        hot = false
        MainActor.assumeIsolated { TabDrag.springWork?.cancel(); TabDrag.springWork = nil }
        if isReorder(info) {
            return MainActor.assumeIsolated { () -> Bool in
                defer { TabDrag.dragging = nil }
                guard let d = TabDrag.dragging, d.slot == slot, state.slots.indices.contains(slot),
                      let from = state.slots[slot].tabs.firstIndex(where: { $0.id == d.id }) else { return false }
                state.moveTab(in: slot, from: from, to: index)
                return true
            }
        }
        let urls = SidebarDrag.urls()
        let dest = tab.current
        let op = TransferOp.fromModifiers(NSEvent.modifierFlags)
        // 承诺要在松手这一刻同步读（之后拖拽剪贴板就换成下一次拖拽的了）；有承诺就走承诺，见 acceptDrop
        let promises: [PromisedFileSource] = FilePromiseIntake.dragPromises()
        if !urls.isEmpty || !promises.isEmpty {
            MainActor.assumeIsolated { state.acceptDrop(into: dest, urls: urls, promises: promises, operation: op) }
            return true
        }
        let providers = info.itemProviders(for: [.fileURL])
        guard !providers.isEmpty else { return false }
        Task { @MainActor in
            var loaded: [URL] = []
            for p in providers { if let u = await SidebarDrag.loadFileURL(p) { loaded.append(u) } }
            if !loaded.isEmpty { state.acceptDrop(into: dest, urls: loaded, promises: [], operation: op) }
        }
        return true
    }
}
