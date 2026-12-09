import SwiftUI
import AppKit
import FilewiseCore

struct BrowserKey: FocusedValueKey { typealias Value = BrowserState }
extension FocusedValues {
    var browser: BrowserState? {
        get { self[BrowserKey.self] }
        set { self[BrowserKey.self] = newValue }
    }
}

// 入口在 main.swift（第一行要先处理权限探针子进程，见 Permissions/PermissionGuide.swift）
struct GuiweiApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var loc = Loc.shared

    // App 生命周期里能拿到的最早钩子：先上报上次崩溃标记，再装本次的崩溃标记处理器。
    // 顺序很重要：install() 会 O_TRUNC 打开标记文件，若先装后报，上次崩溃内容会在读到前被清零。
    // （install() 内部也补了同一道读取+上报逻辑，这里的调用顺序是第二道保险。）
    init() {
        CrashMarker.reportPendingCrashIfAny()
        CrashMarker.install()
    }

    var body: some Scene {
        WindowGroup("Filewise", id: AppHooks.mainWindowID) {
            RootView().id(loc.language)
        }
        .commands { GuiweiCommands(); GuiweiFileOpsCommands() }
        Window(L("关于 Filewise"), id: "about") { AboutView().id(loc.language) }   // 唯一的关于页（设置里不再另放一份）
            .windowResizability(.contentSize)
        Settings { SettingsView().id(loc.language) }   // 标准 ⌘, 设置窗口
    }
}

// 每个窗口拥有独立的 BrowserState（支持多窗口：在两个文件夹间拖拽/复制）
struct RootView: View {
    @State private var s = BrowserState()
    var body: some View {
        ContentView()
            .environment(s)
            .frame(minWidth: RightPaneLayout.windowMinWidth(rightPaneVisible: s.rightPaneVisible), minHeight: RightPaneLayout.windowMinHeight)
            .focusedSceneValue(\.browser, s)
            .background(NavEventBridge(state: s))   // 鼠标侧键 / 触控板轻扫 = 后退前进（NavMemory.swift）
            .onAppear {
                s.bootstrap(); AppHooks.shared.register(s)   // 接收「用 Filewise 打开文件夹」
                guard OnboardingRenderer.outputDir == nil else { return }   // 截图渲染进程：不预热、不下载、不打点
                // 上次替换 / 改名被打断留下的暂存原件：窗口出来之后再提示（只在本次启动检查一次）
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { TempLedger.checkLeftoversOnce() }
                OnboardingFlags.primeFirstWin()   // 首胜遥测：先定这台算不算新装，再有任何改名
                Telemetry.track(.launch(mode: "cold", channel: Telemetry.installChannel(), lang: Telemetry.langToken(Loc.shared.language)))
                Telemetry.track(.dailyActive(foldersBucket: 0, filesBucket: 0))
                // 新模型 / 3B 已就绪而旧的 1.7B / 0.5B 档还在：清一次；新模型已跑通而旧 3B 还在：也清（只删精确文件名，见 LegacyModelCleanup）
                Task.detached(priority: .utility) { LegacyModelCleanup.removeIfReady() }
                // 后台预热本地模型：只在这个版本第一次启动时跑一次（Metal 现编有系统缓存），闲置 3 分钟后自动释放；
                // 平时启动不预热，第一次整理时再装（约 1～3 秒），不再让 2 GB 模型从启动挂到退出
                let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "dev"
                if LocalLLM.shouldWarmupAtLaunch(currentBuild: build, lastWarmedBuild: UserDefaults.standard.string(forKey: LocalLLM.lastWarmedBuildKey)) {
                    UserDefaults.standard.set(build, forKey: LocalLLM.lastWarmedBuildKey)
                    Task.detached(priority: .utility) {
                        if await LocalLLM.shared.available { await LocalLLM.shared.warmup() }
                    }
                }
                // 精简版：首启无任何模型且无系统模型 → 自动下默认本地大脑（eligible Mac 有系统模型则跳过，免 2.7 GB 下载）
                if !LocalLLM.hasBaseModel && !SystemModel.isAvailable && !UserDefaults.standard.bool(forKey: "autoModelTried") {
                    UserDefaults.standard.set(true, forKey: "autoModelTried")
                    ModelDownload.shared.start(.defaultModel)
                } else if LocalLLM.needsDefaultModelUpgrade {
                    // 0.9.0：存量 Qwen2.5-3B 用户 → 后台下 Qwen3.5-4B（断点续传，每次启动都会接着下）。
                    // 下载期间、失败或中断时旧 3B 照常在用；新模型校验落地并跑通一次后才删旧 3B（LegacyModelCleanup ②）。
                    ModelDownload.shared.start(.defaultModel)
                } else {
                    // 上次下载被中断（断网 / 退出 / 崩溃）留下了半成品：自动续传，不再依赖只试一次的标记
                    ModelDownload.shared.resumeInterruptedIfAny()
                }
            }
    }
}

struct GuiweiCommands: Commands {
    @FocusedValue(\.browser) private var s
    @Environment(\.openWindow) private var openWindow

    private var closeTitle: String {
        guard let s else { return L("关闭窗口") }
        if s.activeTabCount > 1 { return L("关闭标签页") }
        return s.dual ? L("关闭窗格") : L("关闭窗口")
    }

    var body: some Commands {
        // 把「开一个主窗口」交给 AppDelegate：窗口全关后点程序坞图标要能把窗口叫回来（见 applicationShouldHandleReopen）
        let _ = (AppHooks.shared.openMainWindow = { [openWindow] in openWindow(id: AppHooks.mainWindowID) })
        CommandGroup(replacing: .appInfo) {
            Button(L("关于 Filewise")) { openWindow(id: "about") }
            if Updater.shared.pending.isReady {
                Button(L("重启以更新到 %@", Updater.shared.pending.readyVersion ?? "")) { Updater.shared.restartToUpdate() }
                    .disabled(Updater.shared.pending.installing)
            } else if Updater.isConfigured {
                Button(L("检查更新…")) { Updater.shared.checkForUpdates() }
            }
        }
        CommandGroup(after: .newItem) {
            // MARK: D 标签页（⌘T 归还给「新建标签页」，与访达 / 浏览器的肌肉记忆一致；切换窗格布局挪到 ⌥⌘T）
            Button(L("新建标签页")) { s?.newTab() }.keyboardShortcut("t", modifiers: .command)
            Button(L("重新打开关闭的标签页")) { s?.reopenClosedTab() }.keyboardShortcut("t", modifiers: [.command, .shift])
                .disabled(!(s?.canReopenTab ?? false))
            Button(L("显示下一个标签页")) { s?.cycleTab(by: 1) }.keyboardShortcut(.tab, modifiers: .control)
                .disabled((s?.activeTabCount ?? 1) < 2)
            Button(L("显示上一个标签页")) { s?.cycleTab(by: -1) }.keyboardShortcut(.tab, modifiers: [.control, .shift])
                .disabled((s?.activeTabCount ?? 1) < 2)
            Divider()
            Button(L("切换窗格布局")) { s?.cycleLayout() }.keyboardShortcut("t", modifiers: [.command, .option])
            Menu(L("窗格布局")) {
                Button(L("单栏")) { s?.setLayout(.single) }.keyboardShortcut("1", modifiers: [.command, .control])
                Button(L("双栏")) { s?.setLayout(.dual) }.keyboardShortcut("2", modifiers: [.command, .control])
                Button(L("品字（三栏）")) { s?.setLayout(.triPin) }.keyboardShortcut("3", modifiers: [.command, .control])
                Button(L("田字（四宫格）")) { s?.setLayout(.quad) }.keyboardShortcut("4", modifiers: [.command, .control])
            }
            // ⌘W：多个标签 = 关当前标签；只剩一个标签 = 只收起这一个窗格（别的窗格和标签不动，见 closePane），单栏关窗口
            Button(closeTitle) {
                if let s, s.closeActiveTabOrPane() { return }
                NSApp.keyWindow?.performClose(nil)
            }.keyboardShortcut("w", modifiers: .command)
            Divider()
            Button(L("新建文件夹")) { if s?.folderActionAllowed() ?? true { s?.newFolder() } }.keyboardShortcut("n", modifiers: [.command, .shift])
            Button(L("以选中项新建文件夹")) { if s?.folderActionAllowed() ?? true { s?.newFolderWithSelection() } }
                .keyboardShortcut("n", modifiers: [.command, .control])
        }

        CommandGroup(replacing: .undoRedo) {
            // 不能 .disabled(!canUndo)：禁用的菜单项不吞按键，⌘Z 会落到文本框的 keyDown 上被当成无效按键。
            // 常开 + 动作里判断：文本框里撤文字，否则有文件操作可撤才撤。
            Button(L("撤销 %@", s?.undoName ?? "")) { fwRouteUndo { if let s, s.canUndo { s.performUndo() } } }
                .keyboardShortcut("z", modifiers: .command)
        }

        CommandGroup(replacing: .pasteboard) {
            Button(L("拷贝")) { fwRouteEdit(#selector(NSText.copy(_:))) { s?.copySel() } }.keyboardShortcut("c", modifiers: .command)
            Button(L("剪切")) { fwRouteEdit(#selector(NSText.cut(_:))) { s?.cutSel() } }.keyboardShortcut("x", modifiers: .command)
            Button(L("粘贴")) { fwRouteEdit(#selector(NSText.paste(_:))) { if s?.folderActionAllowed() ?? true { s?.paste() } } }.keyboardShortcut("v", modifiers: .command)
            Button(L("粘贴为移动")) { fwRouteEdit(#selector(NSText.paste(_:))) { if s?.folderActionAllowed() ?? true { s?.paste(forceMove: true) } } }.keyboardShortcut("v", modifiers: [.command, .option])
            Menu(L("拷贝路径")) {
                // ⌘⌥C 是完整路径；其余三种写法只在菜单里
                ForEach(PathCopyStyle.allCases, id: \.self) { style in
                    if style == .full {
                        Button(style.title) { s?.copyPath(style: style) }.keyboardShortcut("c", modifiers: [.command, .option])
                    } else {
                        Button(style.title) { s?.copyPath(style: style) }
                    }
                }
            }.disabled(s?.selection.isEmpty ?? true)
            Divider()
            Button(L("重复")) { s?.duplicateSel() }.keyboardShortcut("d", modifiers: .command).disabled(s?.selection.isEmpty ?? true)
            Divider()
            // 实测（SwiftUI 探针导出主菜单）：replacing: .pasteboard 会把系统的 剪切 / 拷贝 / 粘贴 / 删除 / 全选 整组去掉，
            // 之前 ⌘A 就是这样丢的（文件列表和所有文本框都不能全选）。自己补回：文本框里全选文字，否则全选文件。
            Button(L("全选")) { fwRouteEdit(#selector(NSText.selectAll(_:))) { s?.activePane.selectAll() } }.keyboardShortcut("a", modifiers: .command)
            Button(L("反向选择")) { s?.activePane.invertSelection() }
        }

        CommandMenu(L("文件")) {
            Button(L("显示简介")) { s?.showInspector = true }.keyboardShortcut("i", modifiers: .command).disabled(s?.selection.isEmpty ?? true)
            Button(L("压缩")) { if let s { s.compress(Array(s.selection)) } }.disabled(s?.selection.isEmpty ?? true)
            Button(L("打开")) { s?.openSelection() }.keyboardShortcut("o", modifiers: .command).disabled(s?.selection.isEmpty ?? true)
            Divider()
            Button(L("移到废纸篓")) {
                fwRouteEdit(#selector(NSResponder.deleteToBeginningOfLine(_:))) { if let s, s.editingRename == nil { s.trashSelection() } }
            }
                .keyboardShortcut(.delete, modifiers: .command).disabled(s?.selection.isEmpty ?? true)
            Button(L("清空废纸篓…")) { s?.emptyTrash() }.keyboardShortcut(.delete, modifiers: [.command, .shift])
        }

        CommandMenu(L("显示")) {
            Button(L("以列表显示")) { s?.viewMode = .list }.keyboardShortcut("1", modifiers: .command)
            Button(L("以图标显示")) { s?.viewMode = .icon }.keyboardShortcut("2", modifiers: .command)
            Divider()
            // MARK: E 线：右栏 / 图标大小 / 文件夹大小
            Menu(L("右栏")) {
                Button(L("动作")) { s?.showRightPane(.actions) }.keyboardShortcut("1", modifiers: [.command, .option])
                Button(L("简介")) { s?.showRightPane(.info) }.keyboardShortcut("2", modifiers: [.command, .option])
                Button(L("预览")) { s?.showRightPane(.preview) }.keyboardShortcut("3", modifiers: [.command, .option])
                Divider()
                Button((s?.rightPaneVisible ?? true) ? L("隐藏右栏") : L("显示右栏")) { s?.toggleRightPane() }
                    .keyboardShortcut("0", modifiers: [.command, .option])
            }
            Button(L("放大图标")) { s?.zoomIcons(by: ViewPrefs.iconSizeStep) }.keyboardShortcut("+", modifiers: .command)
                .disabled(s?.viewMode != .icon)
            Button(L("缩小图标")) { s?.zoomIcons(by: -ViewPrefs.iconSizeStep) }.keyboardShortcut("-", modifiers: .command)
                .disabled(s?.viewMode != .icon)
            Toggle(L("计算所有大小"), isOn: Binding(get: { s?.showAllSizes ?? false }, set: { s?.showAllSizes = $0 }))
            Divider()
            Button(L("刷新")) { s?.refresh() }.keyboardShortcut("r", modifiers: .command)
            Toggle(L("显示隐藏文件"), isOn: Binding(get: { s?.showHidden ?? false }, set: { s?.setShowHidden($0) }))
                .keyboardShortcut(".", modifiers: [.command, .shift])
            Divider()
            Menu(L("排序方式")) {
                // 勾选态跟窗格的真实排序走（与表头箭头同一份状态）；再点同一项翻转方向
                ForEach(FileMenuModel.sortChoices, id: \.key) { choice in
                    Toggle(choice.title(), isOn: Binding(get: { s?.sortKey == choice.key }, set: { _ in s?.setSort(choice.key) }))
                }
            }
        }

        CommandMenu(L("前往")) {
            Button(L("后退")) { s?.goBack() }.keyboardShortcut("[", modifiers: .command).disabled(!(s?.canBack ?? false))
            Button(L("前进")) { s?.goForward() }.keyboardShortcut("]", modifiers: .command).disabled(!(s?.canForward ?? false))
            Button(L("上层文件夹")) { s?.goUp() }.keyboardShortcut(.upArrow, modifiers: .command).disabled(!(s?.canUp ?? false))
            Button(L("打开")) { s?.openSelection() }.keyboardShortcut(.downArrow, modifiers: .command).disabled(s?.selection.isEmpty ?? true)
            Divider()
            Button(L("编辑路径")) { if let s { s.addressEditPane = s.activePane.id } }
                .keyboardShortcut("l", modifiers: .command)
            Button(L("前往文件夹…")) { s?.showGoTo = true }.keyboardShortcut("g", modifiers: [.command, .shift])
            Button(L("连接服务器…")) { s?.showConnectServer = true }.keyboardShortcut("k", modifiers: .command)
            Divider()
            // 位置快捷键与访达一致
            let home = FileManager.default.homeDirectoryForCurrentUser
            Button(L("个人")) { s?.navigate(to: home) }.keyboardShortcut("h", modifiers: [.command, .shift])
            Button(L("桌面")) { s?.navigate(to: home.appendingPathComponent("Desktop")) }.keyboardShortcut("d", modifiers: [.command, .shift])
            Button(L("文稿")) { s?.navigate(to: home.appendingPathComponent("Documents")) }.keyboardShortcut("o", modifiers: [.command, .shift])
            Button(L("下载")) { s?.navigate(to: home.appendingPathComponent("Downloads")) }.keyboardShortcut("l", modifiers: [.command, .option])
            Button(L("应用程序")) { s?.navigate(to: URL(fileURLWithPath: "/Applications")) }.keyboardShortcut("a", modifiers: [.command, .shift])
            Button(L("实用工具")) { s?.navigate(to: URL(fileURLWithPath: "/Applications/Utilities")) }.keyboardShortcut("u", modifiers: [.command, .shift])
            Divider()
            Button(L("将当前文件夹加入收藏")) { if let s { s.addFavorite(s.current) } }
        }

        // MARK: 整理（0.8.0）：动词定死——「整理」＝给出建议（不动文件），「应用」＝执行改名（可撤销）
        CommandMenu(L("整理")) {
            let selected = s?.selectedFileURLs.count ?? 0
            let checked = s?.acceptCount ?? 0
            let scanning = s?.scanning ?? false
            Button(L("整理本夹")) { if let s { Task { await s.organize() } } }
                .keyboardShortcut("o", modifiers: [.command, .option]).disabled(s == nil || scanning)
            Button(L("整理选中（%lld）", selected)) { if let s { Task { await s.organizeSelected() } } }
                .keyboardShortcut("o", modifiers: [.command, .option, .shift]).disabled(selected == 0 || scanning)
            Button(L("取消整理")) { s?.cancelOrganize() }.disabled(!scanning)
            Divider()
            Button(L("应用改名（%lld）", checked)) { s?.applyRenames() }
                .keyboardShortcut(.return, modifiers: [.command, .option]).disabled(checked == 0)
            Button(L("清除建议")) { s?.clearSuggestions() }.disabled((s?.suggestedCount ?? 0) == 0)
        }

        // MARK: F 线：统一搜索
        CommandMenu(L("搜索")) {
            Button(L("搜索")) { s?.focusSearch() }.keyboardShortcut("f", modifiers: .command)
            Button(L("搜索文件内容…")) { s?.searchContents() }
                .keyboardShortcut("f", modifiers: [.command, .shift])
            Menu(L("搜索范围")) {
                ForEach(SearchScope.allCases, id: \.self) { scope in
                    Toggle(scope.title, isOn: Binding(get: { s?.activePane.search.scope == scope }, set: { _ in s?.setSearchScope(scope) }))
                }
            }
            Button(L("退出搜索")) { s?.exitSearch() }.disabled(!(s?.activePane.search.isEngaged ?? false))
        }
    }
}

// G 线（2026-10-06）：新建文件、制作替身 / 符号链接、显示原身、放回原处。单独一个 Commands，不和 GuiweiCommands 里别的线的改动挤在一起。
struct GuiweiFileOpsCommands: Commands {
    @FocusedValue(\.browser) private var s

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Menu(L("新建文件")) {
                // ⌥⌘N = 最常用的文本文档；其余种类在这个子菜单里
                ForEach(NewFileKind.allCases, id: \.self) { kind in
                    if kind == .text {
                        Button(kind.title) { s?.newFile(kind) }.keyboardShortcut("n", modifiers: [.command, .option])
                    } else {
                        Button(kind.title) { s?.newFile(kind) }
                    }
                }
            }
            // 废纸篓里不建替身 / 链接（右键菜单同样不给，见 FileMenuModel 的 linkEntries）
            Button(L("制作替身")) { if let s { s.makeAliases(s.selectedItems.map(\.url)) } }
                .keyboardShortcut("a", modifiers: [.command, .control]).disabled(s.map { !$0.linkActionAllowed } ?? true)
            Button(L("创建符号链接")) { if let s { s.makeSymlinks(s.selectedItems.map(\.url)) } }.disabled(s.map { !$0.linkActionAllowed } ?? true)
            Button(L("显示原身")) { if let s, let it = s.selectedItems.first, it.isLink { s.revealOriginal(of: it.url) } }
                .disabled(s.map { $0.selectedItems.count != 1 || !($0.selectedItems.first?.isLink ?? false) } ?? true)
            Button(L("放回原处")) { if let s { s.putBack(s.selectedItems.map(\.url)) } }
                .disabled(s.map { !FileOps.isTrashLocation($0.current) || $0.selection.isEmpty } ?? true)
            Divider()
        }
    }
}

// 正在编辑文本框时 ⌘Z 撤的是文字，不是上一次文件操作：直接问字段编辑器自己的 undoManager。
@MainActor func fwRouteUndo(else fileAction: () -> Void) {
    if let r = NSApp.keyWindow?.firstResponder, r is NSText {
        r.undoManager?.undo()
    } else {
        fileAction()
    }
}

// 正在编辑文本框（重命名/搜索/前往等）时，把 拷贝/剪切/粘贴 交给文本框；否则作用于文件。
// SwiftUI TextField 的字段编辑器是 NSTextView（NSText 子类），据此判断。
@MainActor func fwRouteEdit(_ sel: Selector, else fileAction: () -> Void) {
    if let r = NSApp.keyWindow?.firstResponder, r is NSText {
        NSApp.sendAction(sel, to: nil, from: nil)
    } else {
        fileAction()
    }
}
