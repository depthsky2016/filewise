import SwiftUI
import AppKit
import FilewiseCore

struct ContentView: View {
    @Environment(BrowserState.self) private var s
    @State private var dl = ModelDownload.shared
    @State private var installFailed = false
    @AppStorage(OnboardingFlags.completed) private var onboardingCompleted = false
    @State private var showOnboarding = false
    @State private var onboardingStep: OnboardingStep = .permission
    @State private var showFirstWin = false

    var body: some View {
        @Bindable var s = s
        NavigationSplitView {
            Sidebar()
                .navigationSplitViewColumnWidth(min: 200, ideal: 220, max: 320)
        } detail: {
            VStack(spacing: 0) {
                if !Integration.isInApplications { installBanner }
                else if !s.hasFDA && !s.fdaBannerDismissed { fdaBanner }
                if showFirstWin {
                    FirstWinBanner(onTry: { showFirstWin = false; s.startSampleDemo() },
                                   onDismiss: { showFirstWin = false })
                }
                modelDownloadBanner
                // 2026-11-16 重新设计：原来的自绘工具条整行拿掉，按钮进窗口原生工具条（MainToolbar），文件列表直接顶上来。
                // 搜索范围 + 条件只在搜索进行中出现（PaneSearchBar 自带分隔线）
                PaneSearchBar()
                AIBar()   // 只在整理中 / 有整理结果时出现（含自己的分隔线）；平时文件列表直接顶到工具条下面
                FilingBar()   // 改名后「全部归位」/ 归位结果（12-09 首日路径），平时不占位
                panesArea
                Divider()
                StatusBar()
            }
            .withRightPane()   // 右栏（动作 / 简介 / 预览，可隐藏可拖宽）挂在主区右侧，见 RightPane.swift
            .toolbar { MainToolbar() }
        }
        // 窗口标题 = 当前文件夹名（和访达一样回答「我在哪」）；找主窗口一律按 identifier，不按标题
        .navigationTitle(s.inSearchResults ? L("搜索结果") : displayName(s.current))
        .background(QuickLookHost())
        .sheet(isPresented: $s.showGoTo) { GoToSheet() }
        .sheet(isPresented: $s.showBatchRename) { BatchRenameSheet() }
        .sheet(isPresented: $s.showConnectServer) { ConnectServerSheet() }
        // onDismiss 覆盖所有关闭方式（× 按钮 / Esc / 系统手势），不止「正常路径」的显式调用——
        // 否则用户按 Esc 关闭，onboardingCompleted 永远不会被置位，下次启动还会再弹一次。
        .sheet(isPresented: $showOnboarding, onDismiss: { finishOnboardingIfNotAlready() }) {
            OnboardingSheet(step: $onboardingStep) { showOnboarding = false }
        }
        // bootstrap 的 FDA 检测与 Ollama 探测都要一瞬，等它们落定再决定要不要打扰用户，
        // 否则「两件事都已就绪的老用户」会先被弹一下引导再被判定为无需引导。
        .task {
            try? await Task.sleep(for: .milliseconds(600))
            decideOnboarding()
        }
        // 设置页「重新显示首启引导」把标记置回 false → 这里立刻重新弹出，从第 1 步开始
        .onChange(of: onboardingCompleted) { _, done in
            if !done { onboardingStep = .permission; showOnboarding = true }
        }
        // 大脑由「准备中」变「就绪」，且用户还没赢过一次 → 首胜横幅，只出现一次（规格 2.2）
        .onChange(of: brainReady) { _, ready in
            guard ready, !OnboardingFlags.hadFirstWin,
                  !UserDefaults.standard.bool(forKey: OnboardingFlags.firstWinShown) else { return }
            UserDefaults.standard.set(true, forKey: OnboardingFlags.firstWinShown)
            showFirstWin = true
        }
    }

    private var brainReady: Bool { LocalBrain.isReady(ollamaUp: s.ollamaUp) }

    /// 触发条件（规格 2.1）：没走完引导，且 FDA 或本地大脑还缺一样。
    /// 两样都齐的老用户升级后直接标记完成，不打扰。
    private func decideOnboarding() {
        guard !onboardingCompleted else { return }
        if !OnboardingRenderer.isForced, s.hasFDA, brainReady { onboardingCompleted = true; return }
        onboardingStep = .permission
        showOnboarding = true
    }

    /// sheet 关闭时的兜底（P1-2）：× 按钮 / firstWin 步的「我自己来」/ 用示例文件，都会在
    /// OnboardingSheet 内部先 markCompleted() 再触发关闭，所以走到这里时 onboardingCompleted
    /// 已经是 true——用它本身当「已经在正常路径打过点」的标志，天然防重。
    /// 只有 Esc / 系统手势等未经这些正常路径的关闭，onboardingCompleted 才还是 false，
    /// 这里补标记完成 + 为当前步打一条 done:false 的离开事件，不然下次启动还会再弹一次。
    private func finishOnboardingIfNotAlready() {
        guard !onboardingCompleted else { return }
        Telemetry.track(.onboardingStep(step: onboardingStep.rawValue, done: false))
        OnboardingFlags.markCompleted()
    }

    @ViewBuilder private var panesArea: some View {
        let panes = s.panes   // 每个窗格当前显示的标签
        switch s.layout {
        case .single:
            if let p = panes.first { PaneColumn(pane: p, index: 0) }
        case .dual:
            if panes.count >= 2 {
                HSplitView {
                    PaneColumn(pane: panes[0], index: 0).frame(minWidth: 240)
                    PaneColumn(pane: panes[1], index: 1).frame(minWidth: 240)
                }
            }
        case .triPin:   // 品字：上一栏 + 下两栏
            if panes.count >= 3 {
                VSplitView {
                    PaneColumn(pane: panes[0], index: 0).frame(minHeight: 130)
                    HSplitView {
                        PaneColumn(pane: panes[1], index: 1).frame(minWidth: 220)
                        PaneColumn(pane: panes[2], index: 2).frame(minWidth: 220)
                    }.frame(minHeight: 130)
                }
            }
        case .quad:     // 田字：2×2
            if panes.count >= 4 {
                VSplitView {
                    HSplitView {
                        PaneColumn(pane: panes[0], index: 0).frame(minWidth: 220)
                        PaneColumn(pane: panes[1], index: 1).frame(minWidth: 220)
                    }.frame(minHeight: 130)
                    HSplitView {
                        PaneColumn(pane: panes[2], index: 2).frame(minWidth: 220)
                        PaneColumn(pane: panes[3], index: 3).frame(minWidth: 220)
                    }.frame(minHeight: 130)
                }
            }
        }
    }

    // 顶部横幅与状态 chip 共用 LocalBrain.status：一旦就绪（含 Ollama 起来 / 有任意本地模型）就消失，不再与 chip 矛盾
    // LocalBrain.status 内部读 ModelDownload.shared.state（@Observable），body 求值时自动建立订阅，无需显式引用 dl
    @ViewBuilder private var modelDownloadBanner: some View {
        switch LocalBrain.status(ollamaUp: s.ollamaUp) {
        case .preparing, .failed:
            // 主窗口里下载状态只在这一处出现（0.8.0）：右栏卡片、工具条小标都不再各画一份
            BrainStatusView(state: BrainViewState.live(ollamaUp: s.ollamaUp), style: .banner,
                            actions: BrainStatusActions(start: { LocalBrain.prepareOrUpgrade() },
                                                        retry: { LocalBrain.prepareOrUpgrade() },
                                                        cancel: { ModelDownload.shared.cancel() }))
        default:
            EmptyView()   // .ready 不挂横幅；.needsSetup 由 ActionPane 卡引导
        }
    }

    private var installBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "app.badge").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 1) {
                Text(L("先把 Filewise 装进「应用程序」文件夹（点一下自动完成）")).font(.callout)
                if installFailed {
                    Text(L("自动移动失败，请手动把 Filewise.app 拖进「应用程序」文件夹。")).font(.caption).foregroundStyle(.red)
                } else {
                    Text(L("FDA 授权、开机启动等系统集成功能需要 Filewise 在 /Applications 且已签名才可靠。")).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button(L("一键装好并重启")) {
                let ok = Integration.installToApplications()
                if !ok { installFailed = true }
            }
        }
        .padding(.horizontal).padding(.vertical, 8)
        .background(Color.orange.opacity(0.12))
    }

    private var fdaBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "lock.shield").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 1) {
                Text(L("授予「完全磁盘访问」，Filewise 才读得到文件内容")).font(.callout)
                Text(L("没有这个权限，Filewise 读不到 Downloads / Desktop 里的文件内容。在「完全磁盘访问」列表里勾选 Filewise（不是「文件和文件夹」）。")).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            // 不想给完全磁盘访问的人也有路：只选一个文件夹（12-09）
            Button(L("只整理一个文件夹")) { s.pickFolderWithoutFDA() }
            Button(L("打开设置")) {
                // PermissionGuide 引导窗；授权到手：横幅随 hasFDA 自己消失（requestFDA 内部已重检），并重扫当前目录
                s.requestFDA(reason: L("读取文件内容来起名")) { s.refresh() }
            }
            Button {
                s.fdaBannerDismissed = true   // 只在本次运行内生效，下次冷启动未授权仍显示（规格 2.4）
            } label: { Image(systemName: "xmark") }.buttonStyle(.plain)
        }
        .padding(.horizontal).padding(.vertical, 8)
        .background(Color.orange.opacity(0.12))
    }

}

// 一栏：自己的导航条 + 文件列表，双栏时左右各一个
struct PaneColumn: View {
    @Environment(BrowserState.self) private var s
    let pane: PaneState
    let index: Int
    private var active: Bool { s.activeIndex == index }

    var body: some View {
        VStack(spacing: 0) {
            TabBar(slot: index)   // 窗格标签栏：多于一个标签才出现（TabBar.swift）
            PaneNav(pane: pane, index: index)
            if s.dual { Rectangle().fill(active ? Color.accentColor : Color.clear).frame(height: 2) }
            Divider()
            content
            if pane.search.showsResults {
                Divider()
                SearchStatusStrip(pane: pane)
            } else if s.layout != .single, pane.phase == .loaded, !pane.items.isEmpty {   // 单栏时项数写在窗口底部状态栏，不再多一条
                Divider()
                HStack {
                    Text(pane.countText).font(.caption2).foregroundStyle(.tertiary)
                    Spacer()
                }
                .padding(.horizontal, 10).padding(.vertical, 3)
            }
        }
        .background(active && s.dual ? Color.accentColor.opacity(0.04) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture { s.setActivePane(index) }
    }

    // 列不出来（无权限等）与「真的空文件夹」分开：只有真的空才出空状态；
    // 切目录后列表落地前是 loading，不会闪空状态，超过 200 ms 才亮加载指示。
    @ViewBuilder private var content: some View {
        if pane.search.showsResults {
            SearchResultsArea(pane: pane)   // 搜索结果（含位置列）；见 SearchResultsView.swift
        } else {
            switch pane.phase {
            case .failed(let err):
                DirectoryIssueView(pane: pane, error: err)
            case .loaded where pane.items.isEmpty && pane.filterText.isEmpty && !pane.search.filters.isActive:
                EmptyStateView(pane: pane)
            default:
                listOrIcon.overlay {
                    if pane.phase == .loading && pane.showLoadingIndicator { ProgressView().controlSize(.small) }
                }
            }
        }
    }

    @ViewBuilder private var listOrIcon: some View {
        switch s.viewMode {
        case .list: FileListView(pane: pane)
        // 多窗格也能用图标视图（原来双栏以上被强制成列表）。和列表一样一个标签一份视图：切标签 = 换一份新的，
        // 选中锚点、框选、焦点、滚动偏移不从上一个标签带过来（2026-10-06 复审 D-4）
        case .icon: FileIconView(pane: pane).id(pane.id)
        }
    }
}

// 每栏自己的后退/前进/上层/刷新 + 路径栏（面包屑 / 可编辑地址栏，见 AddressBar.swift）
struct PaneNav: View {
    @Environment(BrowserState.self) private var s
    let pane: PaneState
    let index: Int

    var body: some View {
        if s.layout == .single {
            // 单栏：后退 / 前进在窗口工具条上，上层 = ⌘↑ 或点面包屑，刷新 = ⌘R；这里只剩一条细路径（点一下可输入）
            PathBar(pane: pane, index: index)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10).padding(.vertical, 4)
        } else {
            multiPaneNav
        }
    }

    // 多窗格：每栏有自己的历史，导航按钮跟着栏走
    private var multiPaneNav: some View {
        // 顶对齐：地址栏编辑态下面会展开补全下拉，按钮留在第一行不跟着往下掉
        HStack(alignment: .top, spacing: 6) {
            HistoryButton(symbol: "chevron.left", entries: pane.history.backMenu, enabled: pane.canBack,
                          step: { s.setActivePane(index); pane.goBack() },
                          jump: { s.setActivePane(index); pane.jumpBack($0) })
                .frame(height: 22)
            HistoryButton(symbol: "chevron.right", entries: pane.history.forwardMenu, enabled: pane.canForward,
                          step: { s.setActivePane(index); pane.goForward() },
                          jump: { s.setActivePane(index); pane.jumpForward($0) })
                .frame(height: 22)
            Button { s.setActivePane(index); pane.goUp() } label: { Image(systemName: "chevron.up") }
                .buttonStyle(.borderless).disabled(!pane.canUp).frame(height: 22)
            Button { pane.refresh() } label: { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.borderless).frame(height: 22)
            Divider().frame(height: 14).frame(height: 22)
            PathBar(pane: pane, index: index)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
    }
}

// 窗口原生工具条（2026-11-16 重新设计）：一行，和标题栏合一。
// 左：后退 / 前进（作用于当前窗格，按住出历史）；标题 = 当前文件夹名；右：整理 · 视图 · 更多 · 右栏 · 搜索。
// 偶尔才用的（窗格布局、新建文件夹、刷新）收进「更多」，菜单栏与快捷键照旧。
struct MainToolbar: ToolbarContent {
    @Environment(BrowserState.self) private var s

    var body: some ToolbarContent {
        @Bindable var s = s
        let pane = s.activePane
        ToolbarItemGroup(placement: .navigation) {
            HistoryButton(symbol: "chevron.left", entries: pane.history.backMenu, enabled: pane.canBack,
                          step: { pane.goBack() }, jump: { pane.jumpBack($0) })
                .help(L("后退（⌘[）"))
            HistoryButton(symbol: "chevron.right", entries: pane.history.forwardMenu, enabled: pane.canForward,
                          step: { pane.goForward() }, jump: { pane.jumpForward($0) })
                .help(L("前进（⌘]）"))
        }
        // 新版已在后台下载好：亮一个「重启以更新」，点了立即装好并重启；不点则下次退出时自动装（Updater.swift）
        if Updater.shared.pending.isReady {
            ToolbarItem(placement: .primaryAction) { RestartToUpdateButton() }
        }
        ToolbarItem(placement: .primaryAction) { OrganizeMenu() }
        ToolbarItem(placement: .primaryAction) {
            Picker(L("视图"), selection: $s.viewMode) {
                Label(L("列表"), systemImage: "list.bullet").tag(ViewMode.list)
                Label(L("图标"), systemImage: "square.grid.2x2").tag(ViewMode.icon)
            }
            .pickerStyle(.segmented).labelsHidden()
            .help(L("列表 / 图标"))
        }
        ToolbarItem(placement: .primaryAction) { MoreMenu() }
        ToolbarItem(placement: .primaryAction) {
            Button { s.toggleRightPane() } label: { Label(L("右栏"), systemImage: "sidebar.right") }
                .help(s.rightPaneVisible ? L("隐藏右栏（⌥⌘0）") : L("显示右栏：动作 / 简介 / 预览（⌥⌘0）"))
        }
        ToolbarItem(placement: .primaryAction) { PaneSearchField() }
    }
}

// 工具条上的「重启以更新」：只在新版已下载好时出现。只放强调色图标——带字的胶囊在常见窗口宽度下会把搜索框挤进溢出菜单；
// 文字提示在底部状态栏（UpdateReadyLink），两处点哪个都行。
struct RestartToUpdateButton: View {
    var body: some View {
        let pending = Updater.shared.pending
        Button { Updater.shared.restartToUpdate() } label: {
            Label(pending.buttonTitle, systemImage: "arrow.triangle.2.circlepath.circle.fill")
                .labelStyle(.iconOnly)
                .foregroundStyle(Color.accentColor)
        }
        .disabled(pending.installing)
        .help(pending.helpText)
    }
}

// 状态栏右侧的文字提示：「新版 x 已下载好 · 重启以更新」
struct UpdateReadyLink: View {
    var body: some View {
        let pending = Updater.shared.pending
        if pending.isReady {
            Button { Updater.shared.restartToUpdate() } label: {
                Label(pending.statusText, systemImage: "arrow.triangle.2.circlepath").font(.caption)
            }
            .buttonStyle(.plain).foregroundStyle(Color.accentColor)
            .disabled(pending.installing)
            .help(pending.helpText)
        }
    }
}

// 「更多」：不常用、但要找得到的东西
struct MoreMenu: View {
    @Environment(BrowserState.self) private var s
    var body: some View {
        Menu {
            Button { s.newFolder() } label: { Label(L("新建文件夹"), systemImage: "folder.badge.plus") }
                .disabled(s.inSearchResults)
            Button { s.refresh() } label: { Label(L("刷新"), systemImage: "arrow.clockwise") }
            Divider()
            Picker(L("窗格布局"), selection: Binding(get: { s.layout }, set: { s.setLayout($0) })) {
                Text(L("单栏")).tag(PaneLayout.single)
                Text(L("双栏")).tag(PaneLayout.dual)
                Text(L("品字（三栏）")).tag(PaneLayout.triPin)
                Text(L("田字（四宫格）")).tag(PaneLayout.quad)
            }
            .pickerStyle(.inline)
        } label: {
            Label(L("更多"), systemImage: "ellipsis.circle")
        }
        .menuIndicator(.hidden)
        .help(L("新建文件夹、刷新、窗格布局"))
    }
}

// 「整理」入口（2026-11-02）：整理 / 批量改名 / 日期前缀 / 本地大脑状态收进一个下拉按钮，不再占一整行。
// 作者：顶上几个模块太显眼、文件反而不显眼。整理是核心功能，但它是「偶尔按一下」的动作，不是时时要盯的状态——
// 常驻的只留一个入口；进度和「应用」只在整理中 / 有结果时出现（见 AIBar）。菜单栏「整理」菜单与快捷键照旧。
struct OrganizeMenu: View {
    @Environment(BrowserState.self) private var s
    var body: some View {
        @Bindable var s = s
        Menu {
            Button { Task { await s.organize() } } label: { Label(L("整理本夹"), systemImage: "wand.and.stars") }
                .disabled(s.scanning || s.inSearchResults)
            Button(L("整理选中（%lld）", s.selectedFileURLs.count)) { Task { await s.organizeSelected() } }
                .disabled(s.selectedFileURLs.isEmpty || s.scanning)
            if s.scanning { Button(L("取消整理")) { s.cancelOrganize() } }
            Divider()
            Button(L("批量改名")) { s.showBatchRename = true }.disabled(s.scanning)
            Toggle(L("日期前缀"), isOn: Binding(
                get: { NamingStore.shared.template.datePosition != .none },
                set: { on in
                    var t = NamingStore.shared.template
                    t.datePosition = on ? NamingStore.shared.lastDatePosition : .none   // 开→恢复上次位置(前/后)、关→不加；与设置页编辑器同一数据源，不再各写各的
                    NamingStore.shared.template = t
                }))
            Divider()
            brainRow
        } label: {
            Label(L("整理"), systemImage: "wand.and.stars")
                .labelStyle(.titleAndIcon)   // 核心动作带字：工具条默认只出图标，一根魔杖认不出是「整理」
        }
        .fixedSize()
        .help(L("整理：按内容给出改名建议、批量改名、日期前缀，以及本地大脑状态"))
    }

    /// 本地大脑一行：就绪 / 准备中 / 失败 / 未准备，文案与 ModelStatusView 同源
    @ViewBuilder private var brainRow: some View {
        switch LocalBrain.status(ollamaUp: s.ollamaUp) {
        case .ready:      Button(L("本地大脑就绪")) { s.recheckModel() }
        case .preparing:  Button(L("准备中")) {}.disabled(true)
        case .failed:     Button(L("准备失败，重试")) { LocalBrain.prepareOrUpgrade() }
        case .needsSetup: Button(L("准备本地大脑")) { LocalBrain.prepareOrUpgrade() }
        }
    }
}

// 整理条：只在整理中（进度 + 取消）或有整理结果（几个有建议 / 清除 / 应用）时出现；平时不占位。
struct AIBar: View {
    @Environment(BrowserState.self) private var s
    var body: some View {
        if s.scanning || s.suggestedCount > 0 || s.acceptCount > 0 {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    if s.scanning {
                        Button { s.cancelOrganize() } label: { Label(L("取消整理"), systemImage: "xmark.circle") }
                        ProgressView(value: s.progress).frame(width: 150)
                        Text(s.organizeETA.map { "\(s.organizeDone) / \(s.organizeTotal) · \(BrainViewState.etaText($0))" }
                             ?? "\(s.organizeDone) / \(s.organizeTotal)")
                            .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    } else {
                        Image(systemName: "wand.and.stars").foregroundStyle(.secondary)
                        Text(s.organizeCounts.summary).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    if !s.scanning, s.suggestedCount > 0 { Button { s.clearSuggestions() } label: { Text(L("清除建议")) } }
                    Button { s.applyRenames() } label: { Label(L("应用 · %lld", s.acceptCount), systemImage: "checkmark.circle") }
                        .buttonStyle(.borderedProminent).tint(.fwCobalt)
                        .disabled(s.acceptCount == 0 || s.scanning)   // 整理还在跑时先不让应用：结果没出齐，勾选还会变
                }
                .padding(.horizontal).padding(.vertical, 7)
                .background(Color.fwCobalt.opacity(0.06))
                Divider()
            }
        }
    }
}

// 归位条：改名完成后，若有高把握归宿的文件 → 「全部归位（可撤销）」；归位完成 → 结果 + 去看看 / 撤销。
struct FilingBar: View {
    @Environment(BrowserState.self) private var s
    var body: some View {
        if !s.filingOffer.isEmpty {
            bar(tint: .fwCobalt) {
                Image(systemName: "folder.badge.gearshape").foregroundStyle(Color.fwCobalt)
                Text(offerText).font(.callout).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button(L("不用了")) { s.dismissFilingOffer() }
                Button { s.fileAllOffered() } label: { Label(L("全部归位（可撤销）"), systemImage: "checkmark.circle") }
                    .buttonStyle(.borderedProminent).tint(.fwCobalt)
            }
        } else if let r = s.filingResult {
            bar(tint: .green) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text(r.count == 1 ? L("已归入「%@」", r.folderLabel) : L("已归位 %lld 个，第一个在「%@」", Int64(r.count), r.folderLabel))
                    .font(.callout).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button(L("撤销")) { s.filingResult = nil; s.performUndo() }
                Button { s.revealFilingResult() } label: { Label(L("去看看"), systemImage: "arrow.right.circle") }
                    .buttonStyle(.borderedProminent).tint(.green)
                Button { s.filingResult = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain)
            }
        }
    }

    private var offerText: String {
        let first = s.filingOffer[0]
        let dest = "\(first.folder)/\(first.url.lastPathComponent)"
        if s.filingOffer.count == 1 { return L("还可以把它放到对的位置：%@", dest) }
        return L("还可以把 %lld 个文件放到对的位置，比如：%@", Int64(s.filingOffer.count), dest)
    }

    private func bar<C: View>(tint: Color, @ViewBuilder _ content: () -> C) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) { content() }
                .padding(.horizontal).padding(.vertical, 7)
                .background(tint.opacity(0.08))
            Divider()
        }
    }
}

// 精确反映窗格排列的小图标：单=1 / 双=左右 / 品=上一下二 / 田=2×2
struct LayoutGlyph: View {
    let layout: PaneLayout
    var body: some View {
        let w: CGFloat = 16, h: CGFloat = 13, g: CGFloat = 1.8
        ZStack(alignment: .topLeading) {
            ForEach(Array(rects(w, h, g).enumerated()), id: \.offset) { _, r in
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color.primary)
                    .frame(width: r.width, height: r.height)
                    .offset(x: r.minX, y: r.minY)
            }
        }
        .frame(width: w, height: h)
    }
    private func rects(_ w: CGFloat, _ h: CGFloat, _ g: CGFloat) -> [CGRect] {
        switch layout {
        case .single:
            return [CGRect(x: 0, y: 0, width: w, height: h)]
        case .dual:
            let cw = (w - g) / 2
            return [CGRect(x: 0, y: 0, width: cw, height: h), CGRect(x: cw + g, y: 0, width: cw, height: h)]
        case .triPin:
            let th = (h - g) / 2, cw = (w - g) / 2
            return [CGRect(x: 0, y: 0, width: w, height: th),
                    CGRect(x: 0, y: th + g, width: cw, height: h - th - g),
                    CGRect(x: cw + g, y: th + g, width: cw, height: h - th - g)]
        case .quad:
            let cw = (w - g) / 2, ch = (h - g) / 2
            return [CGRect(x: 0, y: 0, width: cw, height: ch), CGRect(x: cw + g, y: 0, width: cw, height: ch),
                    CGRect(x: 0, y: ch + g, width: cw, height: ch), CGRect(x: cw + g, y: ch + g, width: cw, height: ch)]
        }
    }
}

// 本地大脑状态：单一 chip，由 LocalBrain.status 统一表达
struct ModelStatusView: View {
    @Environment(BrowserState.self) private var s
    @State private var dl = ModelDownload.shared   // 订阅下载进度变化，触发视图刷新

    var body: some View {
        switch LocalBrain.status(ollamaUp: s.ollamaUp) {
        case .ready:
            chip(.green, L("本地大脑就绪"),
                 help: L("读文件内容、本地起名，绝不上传（点击重检 Ollama）")) { s.recheckModel() }
        case .preparing:
            HStack(spacing: 5) {   // 进度只在顶部横幅里写，这里退成一个小字，不出现第二份进度
                ProgressView().controlSize(.mini)
                Text(L("准备中")).font(.caption2).foregroundStyle(.secondary)
            }
        case .failed:
            chip(.red, L("准备失败，重试"),
                 help: L("本地大脑准备失败，点击重试")) { LocalBrain.prepareOrUpgrade() }
        case .needsSetup:
            chip(.orange, L("准备本地大脑"),
                 help: L("点击下载并准备本地大脑，AI 命名绝不上传文件内容")) { LocalBrain.prepareOrUpgrade() }
        }
    }

    @ViewBuilder private func chip(_ c: Color, _ t: String, help: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Circle().fill(c).frame(width: 7, height: 7)
                Text(t).font(.caption2).foregroundStyle(.secondary)
            }
        }.buttonStyle(.plain).help(help)
    }
}

// 窗口底部唯一的一条（2026-11-16）：左边「我在看什么」（项数 / 选中项与大小 / 刚做完的操作），右边撤销、大脑（只在没就绪时）、可用空间。
struct StatusBar: View {
    @Environment(BrowserState.self) private var s
    var body: some View {
        HStack(spacing: 12) {
            Text(leadText).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            FileTaskIndicator()   // 文件任务进度（跑满 0.5 秒才出现），点开是任务列表
            if let t = s.tagFilter {
                Button { s.tagFilter = nil } label: { Label(L("标签:%@", tagDisplay(t)), systemImage: "xmark.circle.fill").font(.caption) }.buttonStyle(.plain)
            }
            Spacer()
            UpdateReadyLink()   // 新版已下载好时才出现
            if s.canUndo {   // 平时不抢眼，要用时在状态栏右侧（⌘Z / 编辑菜单照旧）
                Button { s.performUndo() } label: { Label(L("撤销%@", s.undoName), systemImage: "arrow.uturn.backward").font(.caption) }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
            }
            if LocalBrain.status(ollamaUp: s.ollamaUp) != .ready { ModelStatusView() }   // 就绪是常态，不占位；没就绪才提示
            if !s.freeSpace.isEmpty { Text(s.freeSpace).font(.caption).foregroundStyle(.tertiary) }
        }
        .padding(.horizontal).padding(.vertical, 5)
        .modifier(FreeSpaceRefresh())   // 增删文件后过一会儿重读可用空间
        // 操作提示（已改名、已撤销…）停 8 秒后让位给项数，不在底部一直挂着
        .task(id: s.status) {
            guard !s.status.isEmpty else { return }
            try? await Task.sleep(for: .seconds(8))
            if !Task.isCancelled { s.status = "" }
        }
        // 文件任务的弹窗（同名冲突、失败汇总）挂在状态栏上，两者共用一个 sheet（见 FileTaskSheetHost）
        .modifier(FileTaskSheetHost())
    }

    private var leadText: String {
        let counts = s.organizeCounts
        if !s.scanning, counts.suggested > 0 { return counts.summary }   // 有整理结果：几个有建议、勾了几个，随勾选实时变
        if !s.status.isEmpty { return s.status }
        if !s.selection.isEmpty { return s.selectionSize.statusText(count: s.selection.count) }   // 含已知的文件夹大小
        let pane = s.activePane
        if s.layout == .single, !pane.search.showsResults, pane.phase == .loaded { return pane.countText }
        return ""
    }
}
