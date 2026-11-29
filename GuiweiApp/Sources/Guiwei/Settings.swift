import SwiftUI
import AppKit
import FilewiseCore

struct SettingsView: View {
    // 默认隐藏：AI 协作是面向外部 AI/终端的实验性接口，绝大多数用户永远用不到；
    // 通用设置里有开关，唯一入口就是这个 tab 本身，隐藏 tab 即隐藏了全部入口。
    @AppStorage("showAICollaboration") private var showAICollaboration = false
    var body: some View {
        TabView {
            GeneralSettings().tabItem { Label(L("通用"), systemImage: "gearshape") }
            HabitSettings().tabItem { Label(L("使用习惯"), systemImage: "hand.tap") }
            AISettings().tabItem { Label(L("智能助手"), systemImage: "wand.and.stars") }
            if showAICollaboration {
                AICollaborationSettings().tabItem { Label(L("AI 协作"), systemImage: "person.2.badge.gearshape") }
            }
            IntegrationSettings().tabItem { Label(L("系统集成"), systemImage: "macwindow.on.rectangle") }
            ExploreSettings().tabItem { Label(L("探索"), systemImage: "sparkles") }
        }
        .frame(width: 660, height: 560)
    }
}

// MARK: 通用
struct GeneralSettings: View {
    @AppStorage("launchRestore") private var launchRestore = true
    @AppStorage("preReadEnabled") private var preRead = false
    @AppStorage("optInEnabled") private var optInEnabled = false
    @AppStorage("optInEmail") private var optInEmail = ""
    @AppStorage("menuBarAgentVisible") private var menuBarAgentVisible = true
    @AppStorage("showAICollaboration") private var showAICollaboration = false
    @AppStorage(FolderSizePolicy.networkDefaultsKey) private var folderSizeOnNetwork = false   // E 线：网络卷上算不算文件夹大小
    @State private var store = Store.shared
    @State private var agent = WatchAgent.shared
    @State private var contentIndex = ContentIndex.shared
    @State private var showingContentIndexClearConfirmation = false
    @State private var showingClearFavoritesConfirmation = false
    @Bindable private var naming = NamingStore.shared   // 单一可观察源：didSet 自动落盘，无需 onChange，与工具栏开关实时同步
    @StateObject private var loc = Loc.shared
    @StateObject private var family = FamilyCardModel.live()

    var body: some View {
        Form {
            FamilyCard(model: family)   // 家族导流标准卡：第一屏顶部；没有可显示的作品时整块不出现
            Section(L("界面语言")) {
                Picker(L("语言"), selection: Binding(
                    get: { loc.override ?? "system" },
                    set: { loc.setOverride($0 == "system" ? nil : $0) }
                )) {
                    Text(L("跟随系统")).tag("system")
                    Text(verbatim: "简体中文").tag("zh-Hans")   // loc:keep（语言名恒显示为自身文字，不翻译）
                    Text(verbatim: "English").tag("en")
                }
                Text(L("界面立即切换；系统菜单栏（关于 / 退出 / 编辑）下次启动后跟随。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section(L("命名模板")) {
                Picker(L("日期位置"), selection: $naming.template.datePosition) {
                    ForEach(NamingTemplate.DatePosition.allCases) { pos in
                        Text(pos.label).tag(pos)
                    }
                }

                Picker(L("日期格式"), selection: $naming.template.dateStyle) {
                    ForEach(NamingTemplate.DateStyle.allCases) { style in
                        Text("\(style.label)（\(style.sample)）").tag(style)
                    }
                }
                .disabled(naming.template.datePosition == .none)

                Picker(L("分隔符"), selection: $naming.template.separator) {
                    ForEach(NamingTemplate.Separator.allCases) { sep in
                        Text(sep.label).tag(sep)
                    }
                }

                Text(L("预览：%@", naming.template.preview))
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)

                Text(L("AI 命名按此结构组装。日期取业务日期（发票日 / 签署日…），无业务日期时退回文件日期。新窗口生效。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section(L("启动")) {
                Toggle(L("启动时回到上次的窗口和文件夹"), isOn: $launchRestore)
                Text(L("关掉则每次打开个人文件夹。")).font(.caption).foregroundStyle(.secondary)

                HStack {
                    Text(L("首启引导"))
                    Spacer()
                    Button(L("重新显示首启引导")) { replayOnboarding() }
                }
                Text(L("重新走一遍「授权 → 准备本地大脑 → 看示例」三步。")).font(.caption).foregroundStyle(.secondary)
            }
            Section(L("后台盯梢")) {
                Toggle(L("在菜单栏显示盯梢"), isOn: Binding(
                    get: { menuBarAgentVisible },
                    set: {
                        menuBarAgentVisible = $0
                        AppHooks.shared.setMenuBarAgentVisible($0)
                    }))
                Text(L("关闭后只隐藏菜单栏入口，不会停止后台盯梢；需要时可在这里重新打开。"))
                    .font(.caption).foregroundStyle(.secondary)

                Toggle(L("启用后台盯梢，盯着 Downloads / Desktop"), isOn: Binding(
                    get: { agent.enabled }, set: { agent.enabled = $0 }))
                Text(L("文件一落地就在本地读内容、备好命名方案。全本地 · 永不自动改名 · 永不删除。首次会请求访问 Downloads/Desktop。"))
                    .font(.caption).foregroundStyle(.secondary)

                if !agent.watchedFolderURLs.isEmpty {
                    ForEach(agent.watchedFolderURLs, id: \.absoluteString) { url in
                        HStack {
                            Text(url.lastPathComponent)
                                .help(url.path)
                            Spacer()
                            Button(L("移除")) { agent.removeWatchedFolder(url) }
                                .buttonStyle(.borderless)
                                .foregroundStyle(.red)
                        }
                    }
                }

                Button(L("添加文件夹…")) {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    panel.allowsMultipleSelection = false
                    if panel.runModal() == .OK, let url = panel.url {
                        agent.addWatchedFolder(url)
                    }
                }

                Text(L("盯梢只看这些文件夹；源码 / 开发目录里的文件会自动跳过，不打扰你。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section(L("本地内容搜索")) {
                Toggle(L("建立本地内容索引"), isOn: Binding(
                    get: { contentIndex.enabled },
                    set: { contentIndex.setEnabled($0) }))
                Text(L("在本机抽取 PDF、OCR 图片、Office 和文本正文，支持按内容搜索。文件内容、文件名和路径不会上传。默认关闭，避免首次启动时占用 CPU / 磁盘。"))
                    .font(.caption).foregroundStyle(.secondary)

                if contentIndex.enabled {
                    HStack {
                        if contentIndex.isIndexing {
                            ProgressView(value: contentIndex.progress).frame(width: 100)
                            Text(L("正在建立索引… %lld%%", Int(contentIndex.progress * 100)))
                                .font(.caption).foregroundStyle(.secondary)
                        } else {
                            Text(L("已索引 %lld 个文件", contentIndex.indexedCount))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(L("重建")) { contentIndex.rebuild() }
                            .controlSize(.small).disabled(contentIndex.isIndexing)
                    }

                    ForEach(contentIndex.roots, id: \.path) { url in
                        HStack {
                            Image(systemName: "folder").foregroundStyle(.secondary)
                            Text(url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent)
                                .help(url.path)
                            Spacer()
                            Button(L("移除")) { contentIndex.removeRoot(url) }
                                .buttonStyle(.borderless).foregroundStyle(.red)
                        }
                    }

                    Button(L("添加索引文件夹…")) { addContentIndexRoot() }
                    if !contentIndex.lastError.isEmpty {
                        Text(contentIndex.lastError).font(.caption).foregroundStyle(.orange)
                    }
                }
            }
                Text(L("关闭只暂停索引；已保存的抽取文本和搜索记录会继续留在本机。需要删除时，请使用下方清除操作。"))
                    .font(.caption).foregroundStyle(.secondary)
                Button(L("清除本地索引数据…"), role: .destructive) {
                    showingContentIndexClearConfirmation = true
                }
                .disabled(contentIndex.isIndexing)
                .confirmationDialog(L("清除本地索引数据？"), isPresented: $showingContentIndexClearConfirmation, titleVisibility: .visible) {
                    Button(L("清除已抽取文本与搜索记录"), role: .destructive) {
                        contentIndex.clearStoredData()
                    }
                } message: {
                    Text(L("这会删除 Filewise 本机保存的内容索引、命中片段与搜索记录，不能撤销；不会删除你的原始文件或文件夹。"))
                }
            Section(L("预读")) {
                Toggle(L("进入文件夹时后台预读，点文件即出建议"), isOn: $preRead)
                Text(L("提前在后台读内容、备好命名；更跟手，但会多用些 CPU / 电量。默认关。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section(L("文件夹大小")) {   // E 线
                Toggle(L("在网络卷上也计算文件夹大小"), isOn: $folderSizeOnNetwork)
                Text(L("「显示」菜单里打开「计算所有大小」后，列表会在后台算出每个文件夹的大小。共享盘上递归一遍可能很慢、也占网络，所以默认只算本地磁盘。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section(L("侧栏数据")) {
                HStack {
                    Text(L("最近 %lld 项 · 自己添加的收藏 %lld 项", store.recents.count, store.userAddedFavoriteURLs.count))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(L("清除最近记录")) { store.clearRecents() }
                    Button(L("清除自己添加的收藏…")) { showingClearFavoritesConfirmation = true }
                        .disabled(store.userAddedFavoriteURLs.isEmpty)
                }
                .confirmationDialog(L("清除自己添加的收藏？"), isPresented: $showingClearFavoritesConfirmation, titleVisibility: .visible) {
                    Button(L("清除收藏"), role: .destructive) { store.clearUserAddedFavorites() }
                } message: {
                    Text(L("侧栏「收藏」里你自己加的文件夹会被移除，个人、桌面、文稿、下载、应用程序这些默认项保留。不会删除任何文件夹本身。"))
                }
                Text(L("全部只存本机（~/Library/Application Support/Filewise），从不上传。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section(L("隐私与改进")) {
                if Telemetry.isConfigured {
                    Toggle(L("发送匿名使用统计，帮助改进 Filewise"), isOn: Binding(
                        get: { Telemetry.isEnabled }, set: { Telemetry.isEnabled = $0 }))
                    Text(L("只发事件类型、版本、系统、随机设备 ID；绝不上传文件名、路径或内容。默认开，随时可关。"))
                        .font(.caption).foregroundStyle(.secondary)

                    Toggle(L("愿意听说开发者的新工具"), isOn: $optInEnabled)
                    if optInEnabled {
                        TextField(L("你的邮箱"), text: $optInEmail)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { submitOptInIfValid() }
                            .onChange(of: optInEnabled) { _, v in if v { submitOptInIfValid() } }
                        Text(L("仅用于不定期分享开发者的其他工具，不做其他用途。"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    Text(L("这个版本没有配置统计地址，不会发送任何匿名统计，也不会发送你填写的邮箱。"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section(L("实验性功能")) {
                Toggle(L("显示 AI 协作（实验性）"), isOn: $showAICollaboration)
                Text(L("面向终端与 AI 工具的只读协作接口，仍在试验中。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped).padding()
    }

    /// 把完成标记置回 false：主窗口的 @AppStorage 监听到即重新弹出 sheet。
    private func replayOnboarding() {
        UserDefaults.standard.set(false, forKey: OnboardingFlags.completed)
        NSApp.activate(ignoringOtherApps: true)
        NSApp.windows.first { ($0.identifier?.rawValue ?? "").hasPrefix(AppHooks.mainWindowID) }?.makeKeyAndOrderFront(nil)   // 标题现在是文件夹名
    }

    /// 邮箱基础格式校验（含 @ 和 .）通过才发；不做正则库级别的严格校验。
    private func addContentIndexRoot() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            contentIndex.addRoot(url)
        }
    }

    private func submitOptInIfValid() {
        let email = optInEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        guard email.contains("@"), email.contains(".") else { return }
        Telemetry.submitOptIn(email: email)
    }
}

// MARK: 使用习惯（2026-10-06 G 线）
// 只开放少数高频分歧项，默认值都等于一直以来的行为（见 Habits.swift）。
struct HabitSettings: View {
    @AppStorage(Habits.Key.returnKey) private var returnKey = Habits.ReturnKey.rename.rawValue
    @AppStorage(Habits.Key.dropDefault) private var dropDefault = Habits.DropDefault.auto.rawValue
    @AppStorage(Habits.Key.selectAfterDelete) private var selectAfterDelete = Habits.SelectAfterDelete.next.rawValue
    @AppStorage(Habits.Key.sizeUnit) private var sizeUnit = Habits.SizeUnit.decimal.rawValue
    @AppStorage(Habits.Key.clickToRename) private var clickToRename = true
    @AppStorage(Habits.Key.hideDSStore) private var hideDSStore = true
    @AppStorage(Habits.Key.dockProgress) private var dockProgress = true

    var body: some View {
        Form {
            Section(L("键盘")) {
                Picker(L("Return 键"), selection: $returnKey) {
                    Text(L("重命名")).tag(Habits.ReturnKey.rename.rawValue)
                    Text(L("打开")).tag(Habits.ReturnKey.open.rawValue)
                }
                Text(L("选「打开」后，重命名改用 F2。")).font(.caption).foregroundStyle(.secondary)
            }
            Section(L("拖放与删除")) {
                Picker(L("拖放默认操作"), selection: $dropDefault) {
                    Text(L("自动（同一个磁盘移动，不同磁盘拷贝）")).tag(Habits.DropDefault.auto.rawValue)
                    Text(L("总是移动")).tag(Habits.DropDefault.move.rawValue)
                    Text(L("总是拷贝")).tag(Habits.DropDefault.copy.rawValue)
                }
                Text(L("按住 ⌥ 拖放永远是拷贝，按住 ⌘ 永远是移动。")).font(.caption).foregroundStyle(.secondary)
                if dropDefault == Habits.DropDefault.move.rawValue {
                    // 复审 G-4：跨磁盘的「移动」= 拷过去再移除原盘上的文件，选这一项的人未必想到
                    Text(L("「总是移动」在不同磁盘之间也会移动：拷到这边之后，原来那个磁盘上的文件会被移除。"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Picker(L("移到废纸篓后选中"), selection: $selectAfterDelete) {
                    Text(L("下一项")).tag(Habits.SelectAfterDelete.next.rawValue)
                    Text(L("上一项")).tag(Habits.SelectAfterDelete.previous.rawValue)
                    Text(L("不选")).tag(Habits.SelectAfterDelete.none.rawValue)
                }
            }
            Section(L("显示")) {
                Picker(L("文件大小单位"), selection: $sizeUnit) {
                    Text(L("1000 字节 = 1 KB（与访达一致）")).tag(Habits.SizeUnit.decimal.rawValue)
                    Text(L("1024 字节 = 1 KB")).tag(Habits.SizeUnit.binary.rawValue)
                }
                .onChange(of: sizeUnit) { _, _ in Habits.notifyChanged(Habits.Key.sizeUnit) }
                Toggle(L("显示隐藏文件时仍隐藏 .DS_Store"), isOn: $hideDSStore)
                    .onChange(of: hideDSStore) { _, _ in Habits.notifyChanged(Habits.Key.hideDSStore) }
                Text(L(".DS_Store 是访达自动生成的视图缓存，几乎每个文件夹里都有。")).font(.caption).foregroundStyle(.secondary)
            }
            Section(L("重命名")) {
                Toggle(L("单击已选中项的名称进入重命名"), isOn: $clickToRename)
                    .onChange(of: clickToRename) { _, _ in Habits.notifyChanged(Habits.Key.clickToRename) }
                Text(L("先选中、再单击名称，稍等片刻即进入重命名；双击仍然是打开，拖动不会触发。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section(L("任务")) {
                Toggle(L("在 Dock 图标上显示文件任务进度"), isOn: $dockProgress)
            }
        }
        .formStyle(.grouped).padding()
    }
}

// MARK: AI 模型
struct AISettings: View {
    @AppStorage("ollamaEndpoint") private var endpoint = "http://localhost:11434"
    @AppStorage("preferredModel") private var preferredModel = "qwen2.5:7b"
    @State private var dl = ModelDownload.shared
    @State private var ollamaUp: Bool? = nil
    @State private var ollamaModels: [String] = []

    private var brainStatus: LocalBrain.Status {
        LocalBrain.status(ollamaUp: ollamaUp ?? false)
    }

    var body: some View {
        Form {
            Section(L("本地大脑")) {
                BrainStatusView(state: BrainViewState.live(ollamaUp: ollamaUp ?? false), style: .card,
                                actions: BrainStatusActions(start: { LocalBrain.prepareOrUpgrade() },
                                                            retry: { LocalBrain.prepareOrUpgrade() },
                                                            cancel: { dl.cancel() }))
                if case .ready = brainStatus, LocalBrain.canUpgrade {
                    upgradeButton
                }
                Text(L("Filewise 自动用最合适的本地引擎，名字始终在本机生成、绝不上传。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                DisclosureGroup(L("高级（可选）")) {
                    HStack {
                        TextField(L("Ollama 地址"), text: $endpoint).textFieldStyle(.roundedBorder)
                        Button(L("检测")) {
                            Task {
                                ollamaUp = await Namer.probeOllama()
                                if ollamaUp == true {
                                    ollamaModels = await Namer.availableModels()
                                }
                            }
                        }
                    }
                    if let up = ollamaUp {
                        Label(up ? L("已连接") : L("未检测到"), systemImage: up ? "checkmark.circle.fill" : "xmark.circle")
                            .font(.caption).foregroundStyle(up ? .green : .secondary)
                    }
                    if ollamaUp == true {
                        let models = ollamaModels.isEmpty ? [preferredModel] : (ollamaModels.contains(preferredModel) ? ollamaModels : ollamaModels + [preferredModel])
                        Picker(L("模型"), selection: $preferredModel) {
                            ForEach(models, id: \.self) { Text($0).tag($0) }
                        }
                    }
                    modelManagementRow
                    Text(L("没装 Ollama 也能用——这里只给想要更高质量的高级用户。"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped).padding()
        .onChange(of: dl.state) { _, _ in }
        .task {
            ollamaUp = await Namer.probeOllama()
            if ollamaUp == true {
                ollamaModels = await Namer.availableModels()
            }
        }
    }

    @ViewBuilder private var upgradeButton: some View {
        if LocalBrain.isPreparing {
            switch dl.state {
            case .downloading(let f):
                ProgressView(value: f) { Text(L("下载中 %lld%%", Int(f * 100))) }
                Button(L("取消")) { dl.cancel() }
            case .verifying:
                ProgressView { Text(L("校验中…")) }
            default:
                ProgressView { Text(L("正在准备…")) }
            }
        } else if case .failed = dl.state {
            BrainStatusView(state: BrainViewState(phase: .failed(dl.failureKind), downloadedMB: dl.downloadedMB, totalMB: dl.totalMB), style: .card,
                            actions: BrainStatusActions(retry: { LocalBrain.prepareOrUpgrade() }))
        } else {
            Button(L("升级到 Qwen3.5-4B（命名更准，约 2.7GB）")) { LocalBrain.prepareOrUpgrade() }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
        }
    }

    /// 高级区只留「当前是哪个本地模型」；下载 / 失败 / 升级的状态都在上面的本地大脑卡与升级按钮里，不在这里再画一份。
    @ViewBuilder private var modelManagementRow: some View {
        if LocalLLM.hasDefaultModel {
            Label(L("本地大脑：Qwen3.5-4B（约 2.7GB，本机离线运行）"), systemImage: "checkmark.seal.fill").foregroundStyle(.green)
        }
    }
}

// MARK: 系统集成
struct IntegrationSettings: View {
    @State private var inApps = Integration.isInApplications
    @State private var fileViewer = Integration.isDefaultFileViewer
    @State private var login = Integration.loginEnabled
    @State private var moveFailed = false

    var body: some View {
        Form {
            Section {
                (Text(L("macOS 把 Finder 设为系统文件查看器，第三方 App ")) + Text(L("无法替代")).bold() + Text(L(" —— 在访达里双击文件夹永远开 Finder。但可以让 Filewise 成为你的日常入口：")))
                    .font(.callout).foregroundStyle(.secondary)
            }
            if !inApps {
                Section {
                    Label(L("先把 Filewise 装进「应用程序」文件夹"), systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(L("下面的系统集成需要 Filewise 在 /Applications 且已签名才可靠。"))
                        .font(.caption).foregroundStyle(.secondary)
                    Button(L("移到应用程序文件夹并重启")) {
                        let ok = Integration.installToApplications()
                        if !ok { moveFailed = true }
                    }
                    if moveFailed {
                        Text(L("自动移动失败，请手动把 Filewise.app 拖进「应用程序」文件夹。"))
                            .font(.caption).foregroundStyle(.red)
                    }
                }
            }
            Section(L("让 Filewise 更顺手")) {
                Toggle(L("让其他 App 的「在访达中显示」打开 Filewise"), isOn: $fileViewer)
                    .disabled(!inApps)
                    .onChange(of: fileViewer) { _, v in Integration.userWantsDefault = v; Integration.setDefaultFileViewer(v) }
                Text(L("VS Code、浏览器、截图工具等点「Reveal in Finder」时，文件就在 Filewise 里打开并选中。"))
                    .font(.caption).foregroundStyle(.secondary)

                Toggle(L("开机自动启动"), isOn: $login)
                    .disabled(!inApps)
                    .onChange(of: login) { _, v in try? Integration.setLogin(v); login = Integration.loginEnabled }

                LabeledContent(L("用 Filewise 打开任意文件夹")) {
                    Text(L("右键文件夹 → 打开方式 → Filewise")).font(.caption).foregroundStyle(.secondary)
                }
            }
            Section {
                Button(L("全部交还给访达")) {
                    Integration.userWantsDefault = false; Integration.setDefaultFileViewer(false); fileViewer = false
                }
                Text(L("随时一键恢复 Finder 为默认，互不绑架。")).font(.caption).foregroundStyle(.tertiary)
            }
        }
        .formStyle(.grouped).padding()
        .onAppear {
            inApps = Integration.isInApplications
            fileViewer = Integration.userWantsDefault || Integration.isDefaultFileViewer
            login = Integration.loginEnabled
        }
    }
}

// MARK: 探索
struct ExploreSettings: View {
    var body: some View {
        Form {
            Section(L("来自 Gatheon")) {
                Text(L("Filewise 来自 Gatheon —— 一个做「纯本地、读得懂你内容」的小工具家族。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                productRow(icon: "camera.viewfinder", name: "Shotbox", desc: L("截图即归档，自动读懂内容、命名收纳"))
                productRow(icon: "calendar.badge.clock", name: "SnapCal", desc: L("截图识别日程，一键加进日历"))
                productRow(icon: "note.text", name: "ScreenNote", desc: L("截图驱动笔记，AI 整理成结构化记录"))
            }
            Section {
                Link(destination: URL(string: "https://gatheon.com")!) {
                    HStack {
                        Text(L("查看全部 Gatheon 产品")).font(.callout)
                        Spacer()
                        Image(systemName: "arrow.up.right.square").foregroundStyle(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped).padding()
    }

    private func productRow(icon: String, name: String, desc: String) -> some View {
        Link(destination: URL(string: "https://gatheon.com")!) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.title3)
                    .foregroundStyle(.purple)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).font(.headline)
                    Text(desc).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "arrow.up.right.square").foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain)
    }
}

// MARK: 关于
/// 全 App 唯一的「关于」（菜单「关于 Filewise」打开；设置里不再另放一份）。
/// 六要素：真图标、名称、版本（build）、开源许可声明、官网 / 隐私 / 反馈三链接、© 版权；另有可拷贝的诊断 ID。
struct AboutView: View {
    private var version: String { (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.8.0" }
    private var build: String { (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "34" }
    /// 反馈入口：mailto，主题带版本号，方便收件时直接定位版本
    private var feedbackURL: URL {
        let subject = L("Filewise 反馈 v%@", version)
        let encoded = subject.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "Filewise"
        return URL(string: "mailto:filewise@gatheon.com?subject=\(encoded)") ?? URL(string: "mailto:filewise@gatheon.com")!
    }
    private var privacyURL: URL {
        URL(string: Loc.shared.language == "en" ? "https://filewise.gatheon.com/en/privacy" : "https://filewise.gatheon.com/privacy")!
    }
    /// 诊断 ID：随机安装标识前 8 位 + 版本 + 系统；用户报障时贴给我们即可对账，不含任何个人信息。
    var diagnosticsID: String {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return "ID \(Telemetry.deviceID.prefix(8).lowercased()) · v\(version) (\(build)) · macOS \(os.majorVersion).\(os.minorVersion)"
    }
    private var noticesURL: URL? { Bundle.main.url(forResource: "THIRD-PARTY-NOTICES", withExtension: "md") }
    @State private var copied = false

    var body: some View {
        VStack(spacing: 10) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 96, height: 96)
            Text("Filewise").font(.title).bold()
            Text(L("版本 %@（%@）", version, build)).foregroundStyle(.secondary).monospacedDigit()
            Text(L("你只管做事，文件自己归位。")).font(.callout).foregroundStyle(.secondary).padding(.top, 2)
            Text(L("文件整理工具 · 永不删除 · 纯本地")).font(.caption).foregroundStyle(.tertiary)
            Divider().padding(.vertical, 6)
            Text(L("开源许可：llama.cpp、Sparkle 为 MIT；本地大脑 Qwen3.5-4B 为 Apache-2.0（版权 Alibaba Cloud）。"))
                .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            if let noticesURL {
                Button(L("查看开源许可与 Notice")) { NSWorkspace.shared.open(noticesURL) }.buttonStyle(.link).font(.caption)
            }
            HStack(spacing: 16) {
                Link(L("官网"), destination: URL(string: "https://filewise.gatheon.com")!)
                Link(L("隐私政策"), destination: privacyURL)
                Link(L("反馈问题"), destination: feedbackURL)
            }.font(.caption).padding(.top, 2)
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(diagnosticsID, forType: .string)
                copied = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
            } label: {
                Text(copied ? L("已拷贝") : diagnosticsID).font(.system(size: 10, design: .monospaced)).foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain).help(L("点击拷贝诊断 ID，反馈问题时贴给我们"))
            Spacer(minLength: 0)
            Text("© 2026 Gatheon").font(.caption2).foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 28).padding(.top, 28).padding(.bottom, 16)
        .frame(width: 400, height: 470)
    }
}
