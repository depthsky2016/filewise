import SwiftUI
import AppKit
import FilewiseCore

// F 线：统一搜索的界面。
//  · PaneSearchField：顶栏里的搜索框（⌘F 聚焦；Return 把焦点交给结果列表；Esc 退出搜索）
//  · PaneSearchBar：搜索框下一行——范围（四选一）+ 筛选条件（种类 / 修改时间 / 大小）
//  · SearchResultsArea：窗格主体在结果模式下的内容（结果表格 + 空态 / 说明；文件内容范围且索引没开时是说明页）
//  · SearchStatusStrip：窗格底部的状态条（结果数、搜索中、显示更多、退出）

/// 把键盘焦点交给窗格的表格。表格可能刚被重建（进出结果模式时整张换新），等一拍再找。
@MainActor
func focusPaneTable(_ pane: PaneState, selectFirstIfNone: Bool) {
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
        guard let t = PaneTableRegistry.table(for: pane.id), let w = t.window else { return }
        w.makeFirstResponder(t)
        if selectFirstIfNone, t.selectedRowIndexes.isEmpty, t.numberOfRows > 0 {
            t.selectRowIndexes([0], byExtendingSelection: false)
            t.scrollRowToVisible(0)
        }
    }
}

struct PaneSearchField: View {
    @Environment(BrowserState.self) private var s
    @FocusState private var focused: Bool

    var body: some View {
        let pane = s.activePane
        let search = pane.search
        HStack(spacing: 4) {
            Image(systemName: search.scope == .content ? "text.magnifyingglass" : "magnifyingglass")
                .font(.caption).foregroundStyle(.secondary)
            TextField(search.scope.placeholder, text: Binding(get: { pane.filterText }, set: { pane.filterText = $0 }))
                .textFieldStyle(.plain).frame(width: 210)
                .focused($focused)
                .onSubmit { focusPaneTable(pane, selectFirstIfNone: true) }
                .onExitCommand { search.exit(); focusPaneTable(pane, selectFirstIfNone: false) }
            if !pane.filterText.isEmpty {
                Button { pane.filterText = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(Color(NSColor.controlBackgroundColor)).clipShape(Capsule())
        .onChange(of: s.filterFocusTick) { focused = true }
        .onChange(of: focused) { _, now in
            let search = s.activePane.search
            if now { search.barVisible = true; return }
            // 失焦且什么都没搜：范围条收起，别一直挂在文件列表上面（点范围 / 条件不抢焦点，不会误收）
            if s.activePane.filterText.isEmpty, !search.showsResults, !search.filters.isActive { search.barVisible = false }
        }
    }
}

struct PaneSearchBar: View {
    @Environment(BrowserState.self) private var s

    var body: some View {
        let search = s.activePane.search
        if search.barVisible || search.showsResults || search.filters.isActive {
          VStack(spacing: 0) {
            // 窗口窄时（右栏隐藏后最小宽度只有 740）范围分段控件换成下拉，保证右端的「退出」不被挤出可视区
            ViewThatFits(in: .horizontal) {
                row(search, compact: false)
                row(search, compact: true)
            }
            .controlSize(.small)
            .padding(.horizontal).padding(.vertical, 6)
            Divider()
          }
        }
    }

    private func row(_ search: PaneSearch, compact: Bool) -> some View {
        HStack(spacing: 10) {
            scopePicker(search, compact: compact)

            Divider().frame(height: 14)

            filterMenu(L("种类"), shown: search.filters.kind?.title) {
                Picker(L("种类"), selection: Binding(get: { search.filters.kind }, set: { v in setFilter(search) { f in f.kind = v } })) {
                    Text(L("不限")).tag(SearchKind?.none)
                    ForEach(SearchKind.allCases, id: \.self) { Text($0.title).tag(SearchKind?.some($0)) }
                }.pickerStyle(.inline)
            }
            filterMenu(L("修改时间"), shown: search.filters.age?.title) {
                Picker(L("修改时间"), selection: Binding(get: { search.filters.age }, set: { v in setFilter(search) { f in f.age = v } })) {
                    Text(L("不限")).tag(SearchAge?.none)
                    ForEach(SearchAge.allCases, id: \.self) { Text($0.title).tag(SearchAge?.some($0)) }
                }.pickerStyle(.inline)
            }
            filterMenu(L("大小"), shown: search.filters.minSizeMB.map { L("大于 %lld MB", $0) }) {
                Picker(L("大小"), selection: Binding(get: { search.filters.minSizeMB }, set: { v in setFilter(search) { f in f.minSizeMB = v } })) {
                    Text(L("不限")).tag(Int?.none)
                    ForEach([1, 10, 100, 500, 1000], id: \.self) { Text(L("大于 %lld MB", $0)).tag(Int?.some($0)) }
                }.pickerStyle(.inline)
            }
            if search.filters.isActive {
                Button(L("清除条件")) { search.setFilters(SearchFilters()) }.buttonStyle(.link)
            }
            Spacer(minLength: 0)
            Button { search.exit(); focusPaneTable(s.activePane, selectFirstIfNone: false) } label: { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(.plain).foregroundStyle(.tertiary)
                .help(L("退出搜索（Esc）"))
        }
    }

    @ViewBuilder private func scopePicker(_ search: PaneSearch, compact: Bool) -> some View {
        let binding = Binding(get: { search.scope }, set: { search.setScope($0) })
        if compact {
            Picker(L("搜索范围"), selection: binding) { ForEach(SearchScope.allCases, id: \.self) { Text($0.title).tag($0) } }
                .pickerStyle(.menu).labelsHidden().fixedSize()
        } else {
            Picker(L("搜索范围"), selection: binding) { ForEach(SearchScope.allCases, id: \.self) { Text($0.title).tag($0) } }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
        }
    }

    private func setFilter(_ search: PaneSearch, _ edit: (inout SearchFilters) -> Void) {
        var f = search.filters
        edit(&f)
        search.setFilters(f)
    }

    @ViewBuilder private func filterMenu<Content: View>(_ title: String, shown: String?, @ViewBuilder content: () -> Content) -> some View {
        Menu {
            content()
        } label: {
            Text(shown ?? title).foregroundStyle(shown == nil ? Color.primary : Color.accentColor)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }
}

/// 窗格主体（结果模式）：结果仍是同一张原生表格（打开 / 快速查看 / 拖出 / 右键菜单 / 改名 / 废纸篓全部照常），
/// 没结果时在上面盖一层说明（不挡点击，空白处右键仍有「退出搜索」）。
struct SearchResultsArea: View {
    let pane: PaneState

    var body: some View {
        let search = pane.search
        if search.contentIndexOff {
            ContentIndexOffView()
        } else {
            FileListView(pane: pane)
                .overlay {
                    if search.results.isEmpty { emptyState(search).allowsHitTesting(false) }
                }
        }
    }

    @ViewBuilder private func emptyState(_ search: PaneSearch) -> some View {
        VStack(spacing: 8) {
            if !search.canRun {
                prompt(search.scope)
            } else if search.phase == .searching {
                ProgressView().controlSize(.small)
                Text(L("正在搜索…")).font(.callout).foregroundStyle(.secondary)
            } else if case .failed(let message) = search.phase {
                Image(systemName: "exclamationmark.triangle").font(.system(size: 30)).foregroundStyle(.orange)
                Text(message).font(.callout).foregroundStyle(.secondary)
            } else {
                Image(systemName: "questionmark.folder").font(.system(size: 34)).foregroundStyle(.tertiary)
                Text(L("没有找到匹配文件")).font(.headline)
                Text(noResultHint(search.scope)).font(.callout).foregroundStyle(.secondary)
            }
        }
        .multilineTextAlignment(.center)
        .padding(24)
    }

    @ViewBuilder private func prompt(_ scope: SearchScope) -> some View {
        Image(systemName: scope == .content ? "sparkle.magnifyingglass" : "magnifyingglass")
            .font(.system(size: 34)).foregroundStyle(.tertiary)
        switch scope {
        case .content:
            Text(L("搜索你记得的关键词，不必记得文件名")).font(.headline)
            Text(L("例如“违约金”“杭州盈阳酒店”“招商银行”")).font(.callout).foregroundStyle(.secondary)
        case .thisMac:
            Text(L("在这台 Mac 上搜索")).font(.headline)
            Text(L("按文件名和文件里的文字查找，由系统的聚焦搜索（Spotlight）提供")).font(.callout).foregroundStyle(.secondary)
        default:
            Text(L("搜索「%@」和它的所有子文件夹", displayName(pane.current))).font(.headline)
            Text(L("输入文件名；支持拼音首字母和全拼，例如 zgbg 能找到「中国报告」")).font(.callout).foregroundStyle(.secondary)
        }
    }

    private func noResultHint(_ scope: SearchScope) -> String {
        switch scope {
        case .content: return L("可以换一个更短的关键词，或到设置里确认索引文件夹。")
        default: return L("换一个更短的关键词，或放宽上面的筛选条件。")
        }
    }
}

/// 窗格底部：结果数 / 搜索中 / 上限与「显示更多」/ 退出搜索
struct SearchStatusStrip: View {
    let pane: PaneState
    @State private var index = ContentIndex.shared

    var body: some View {
        let search = pane.search
        HStack(spacing: 8) {
            if search.phase == .searching { ProgressView().controlSize(.mini) }
            Text(summary(search)).font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
            if search.truncated {
                Button(L("显示更多")) { search.showMore() }.controlSize(.mini).disabled(search.phase == .searching)
            }
            Spacer()
            if search.scope == .content, !search.contentIndexOff { indexStatus }
            Button(L("退出搜索")) { search.exit(); focusPaneTable(pane, selectFirstIfNone: false) }
                .controlSize(.mini)
                .help(L("回到文件夹（Esc）"))
        }
        .padding(.horizontal, 10).padding(.vertical, 3)
    }

    private func summary(_ search: PaneSearch) -> String {
        let scopeText: String
        switch search.scope {
        case .subfolders: scopeText = L("在「%@」及其子文件夹中", displayName(pane.current))
        case .thisMac: scopeText = L("在这台 Mac 上")
        case .content: scopeText = L("在文件内容中")
        case .folder: scopeText = ""
        }
        let n = search.results.count
        switch search.phase {
        case .idle: return scopeText
        case .searching: return scopeText + " · " + L("正在搜索… 已找到 %lld 项", n)
        case .failed(let m): return m
        case .done:
            let count = n == 1 ? L("1 个结果") : L("%lld 个结果", n)
            return scopeText + " · " + (search.truncated ? L("已显示前 %lld 项", n) : count)
        }
    }

    @ViewBuilder private var indexStatus: some View {
        if index.isIndexing {
            Text(L("正在建立索引… %lld%%", Int(index.progress * 100))).font(.caption2).foregroundStyle(.tertiary)
        } else if let at = index.lastIndexedAt {
            Text(L("已索引 %lld 个文件 · 最近更新 %@", index.indexedCount, at.formatted(date: .abbreviated, time: .shortened)))
                .font(.caption2).foregroundStyle(.tertiary)
        } else {
            Text(L("索引准备中…")).font(.caption2).foregroundStyle(.tertiary)
        }
    }
}
