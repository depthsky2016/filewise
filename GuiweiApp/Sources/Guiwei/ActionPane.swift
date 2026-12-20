import SwiftUI
import AppKit
import FilewiseCore

// 单个动作卡片（大、显眼、带图标和文字）
struct ActionButton: View {
    let icon: String
    let label: String
    var tint: Color = .accentColor
    var hero: Bool = false
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            if hero {
                HStack(spacing: 10) {
                    Image(systemName: icon).font(.system(size: 18, weight: .semibold))
                    Text(label).font(.body).bold()
                    Spacer()
                }
                .padding(.horizontal, 16).padding(.vertical, 13)
                .frame(maxWidth: .infinity)
                .background(tint.opacity(hover ? 0.28 : 0.18))
                .foregroundStyle(tint)
                .clipShape(RoundedRectangle(cornerRadius: 12))
            } else {
                VStack(spacing: 7) {
                    Image(systemName: icon).font(.system(size: 19))
                    Text(label).font(.caption)
                }
                .frame(maxWidth: .infinity).padding(.vertical, 14)
                .background(tint.opacity(hover ? 0.18 : 0.10))
                .foregroundStyle(tint)
                .clipShape(RoundedRectangle(cornerRadius: 11))
            }
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

/// 建议卡里对当前文件的两个次要选择。文字不许截断：一行只放两个，各占一半。
struct SuggestionChoiceRow: View {
    let edit: () -> Void
    let keep: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button(action: edit) { Text(L("修改后再用")).lineLimit(1).frame(maxWidth: .infinity) }
            Button(action: keep) { Text(L("保留原名")).lineLimit(1).frame(maxWidth: .infinity) }
        }
        .font(.caption)
    }
}

struct ActionPane: View {
    @Environment(BrowserState.self) private var s
    private let cols = [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)]

    @State private var apps: [URL] = []
    @State private var match: ScenarioMatch?
    @State private var thinking = false
    // 手动「AI 起个好名字」按钮的本地反馈（独立于自动场景卡）：点了必有反馈——转圈→建议名/诚实「读不懂」
    @State private var naming = false
    @State private var proposal: Proposal?
    @State private var proposedURL: URL?
    @State private var loadGen = 0
    @State private var dl = ModelDownload.shared
    // 场景卡「建议命名」的待定状态：只要 renameOffered 打过点、还没被「采用」或「保留原名」处理掉，
    // 就记着 kind/url；一旦选中切到别的文件（load() 里检测）仍未处理，算隐式跳过。
    @State private var offeredRenameKind: String?
    @State private var offeredRenameURL: URL?
    // 「修改后再用」内联编辑：复用同一份建议文本，用户可在应用前手改
    @State private var editingSuggested = false
    @State private var suggestedEdit = ""
    // 清空后点「应用」不再静默丢弃：留在编辑态，恢复原建议名，下方提示一行（P2-3）
    @State private var suggestedEditEmptyWarning = false
    // 「分享」按钮的弹出锚点：系统分享面板要锚在按钮自己的 NSView 上
    @State private var shareAnchor = ShareAnchor()
    private var item: FileItem? { s.selection.count == 1 ? s.selectedItems.first : nil }   // selectedItems 在搜索结果里也取得到（items 只含当前文件夹）

    var body: some View {
        content.task(id: s.previewURL) { await load() }
    }

    @ViewBuilder private var content: some View {
        if s.selection.isEmpty {
            empty
        } else if s.selection.count > 1 {
            multi
        } else if let it = item {
            single(it)
        } else {
            empty
        }
    }

    private func load() async {
        loadGen += 1
        let gen = loadGen
        // 选中切走时，若上一个文件的「建议命名」既没被采用也没被显式跳过 → 算隐式跳过。
        // （ActionPane 没有专门的「忽略此建议」按钮，见「保留原名」按钮和这里的兜底两条路径。）
        // 12-09：隐式跳过单独标 |implicit。28 天数据里 76% 的「拒绝」其实是方向键 / 点下一个文件扫过去，
        // 和用户点「跳过」混在一起，让「建议被拒」看起来比真实严重得多。
        if let offeredURL = offeredRenameURL, offeredURL != item?.url {
            Telemetry.track(.renameRejected(kind: (offeredRenameKind ?? "unknown") + "|implicit"))
        }
        offeredRenameKind = nil; offeredRenameURL = nil; editingSuggested = false; suggestedEditEmptyWarning = false
        apps = []; match = nil; thinking = false; naming = false; proposal = nil; proposedURL = nil
        guard let it = item, !it.isDir else { return }
        let url = it.url
        // 「用其他 App 打开」菜单与场景卡互不等待：几毫秒的事，不进防抖
        let appsTask = Task.detached { appsForURL(url) }
        Task { let list = await appsTask.value; if gen == loadGen { apps = list } }
        // 缓存里已有 → 立刻出卡；没有 → 先转圈，250 ms 防抖后才开跑（快速方向键扫过时中间的文件不会开跑），
        // 选中切走（.task 取消）时放弃，并把取消传给还在抽取 / OCR / 排队的识别。
        if let hit = s.cachedScenario(for: url) { match = hit } else { thinking = true }
        let m = await s.scenarioForSelection(url)
        guard gen == loadGen, !Task.isCancelled, let m else { return }   // 选中已切走 → 丢弃过期结果，不写界面
        thinking = false
        match = m
    }

    // 没选中东西时讲「当前文件夹」（2026-11-16）：名字、项数、整理这个文件夹；不再是一只空手
    private var empty: some View {
        let pane = s.activePane
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: s.current.path))
                    .resizable().frame(width: 40, height: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text(displayName(s.current)).font(.headline).lineLimit(1).truncationMode(.middle)
                    if pane.phase == .loaded { Text(pane.countText).font(.caption).foregroundStyle(.secondary) }
                }
            }
            if !s.inSearchResults {
                ActionButton(icon: "wand.and.stars", label: L("整理这个文件夹"), tint: .fwCobalt, hero: true) {
                    Task { await s.organize() }
                }
                .disabled(s.scanning || pane.items.isEmpty)
            }
            Text(L("选中文件后，这里给出下一步：打开、改名、移走、分享。"))
                .font(.caption).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear { Telemetry.emptyState(.noSuggestion) }   // 无选中/无建议摩擦事件：同一进程只发一次
    }

    @ViewBuilder private var aiSetupCard: some View {
        switch LocalBrain.status(ollamaUp: s.ollamaUp) {
        case .preparing, .failed:
            EmptyView()   // 下载进度与失败只在顶部横幅（BrainStatusView）里写一处，右栏不再重复
        case .needsSetup:
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "brain").foregroundStyle(.purple)
                    Text(L("准备本地大脑")).font(.subheadline).bold().foregroundStyle(.primary)
                    Spacer()
                }
                Text(L("Filewise 用一个纯本地小模型读懂文件内容、自动起名。一次性准备，全程本地、绝不上传。"))
                    .font(.caption).foregroundStyle(.secondary)
                ActionButton(icon: "arrow.down.circle", label: L("准备本地大脑"), tint: .purple, hero: true) {
                    LocalBrain.prepareOrUpgrade()
                }
            }
            .padding(12)
            .background(Color.purple.opacity(0.09)).clipShape(RoundedRectangle(cornerRadius: 12))
        case .ready:
            EmptyView()
        }
    }

    private func single(_ it: FileItem) -> some View {
        ScrollView {
            VStack(spacing: 14) {
                Thumb(url: it.url, size: 132, thumbnail: true, isDir: it.isDir)
                    .frame(height: 132)
                VStack(spacing: 4) {
                    Text(it.name).font(.headline).multilineTextAlignment(.center).lineLimit(3)
                    Text("\(it.kind)\(it.isDir ? "" : " · " + sizeStr(it.size)) · \(shortDate(it.modified))")
                        .font(.caption).foregroundStyle(.secondary)
                    if !it.tags.isEmpty { TagDots(tags: it.tags) }
                }
                if !it.isDir {
                    if !s.aiAvailable { aiSetupCard }
                    scenarioCard(it)
                    if s.aiAvailable {
                        HStack(spacing: 4) {
                            Image(systemName: "checkmark.seal.fill").foregroundStyle(.green).font(.caption2)
                            Text(LocalBrain.label(ollamaUp: s.ollamaUp))
                                .font(.caption2).foregroundStyle(.secondary)
                            Spacer()
                        }
                    }
                }
                Divider()
                HStack { Text(L("下一步")).font(.subheadline).foregroundStyle(.secondary); Spacer() }

                if it.isDir {
                    ActionButton(icon: "wand.and.stars", label: L("进入并整理"), hero: true) {
                        s.enterAndOrganize(it.url)   // 等新文件夹的列表落地再整理（切目录会先清空旧列表）
                    }
                    LazyVGrid(columns: cols, spacing: 10) {
                        ActionButton(icon: "folder", label: L("打开"), tint: .blue) { s.open(it) }
                        ActionButton(icon: "terminal", label: L("在终端打开"), tint: .primary) { s.openInTerminal(it.url) }
                        shareButton([it.url])
                        ActionButton(icon: "pencil", label: L("重命名"), tint: .blue) { s.startRename(it) }
                        ActionButton(icon: "archivebox", label: L("压缩"), tint: .orange) { s.contextSelect(it); s.compress([it.url]) }
                        ActionButton(icon: "doc.on.doc", label: L("拷贝"), tint: .blue) { s.contextSelect(it); s.copySel() }
                        ActionButton(icon: "arrow.up.forward.app", label: L("在访达显示"), tint: .primary) { s.reveal([it.url]) }
                        ActionButton(icon: "trash", label: L("移到废纸篓"), tint: .red) { s.contextSelect(it); s.trashSelection() }
                    }
                } else {
                    ActionButton(icon: "wand.and.stars", label: naming ? L("AI 正在读…") : L("整理这个文件"), hero: true) {
                        guard !naming else { return }
                        let u = it.url
                        naming = true; proposal = nil; proposedURL = nil
                        Task {
                            // 与场景卡共用缓存：卡片已经读过这个文件的话，这里不再从头抽取 + 推理一遍
                            let analysis = await s.scenarioStore.analysis(for: u, model: s.model, refreshIfModelSlotMissing: s.aiAvailable)
                            let p = await Core.propose(u, model: s.model, analysis: analysis)
                            guard item?.url == u else { return }   // 选中已切走 → 丢弃过期结果
                            naming = false; proposal = p; proposedURL = u
                        }
                    }
                    namingResult(it)
                    LazyVGrid(columns: cols, spacing: 10) {
                        ActionButton(icon: "arrow.up.right.square", label: L("打开"), tint: .blue) { s.open(it) }
                        ActionButton(icon: "eye", label: L("快速查看"), tint: .blue) { s.contextSelect(it); QuickLook.toggle([it.url]) }
                        shareButton([it.url])
                        ActionButton(icon: "pencil", label: L("重命名"), tint: .blue) { s.startRename(it) }
                        ActionButton(icon: "doc.on.doc", label: L("拷贝"), tint: .blue) { s.contextSelect(it); s.copySel() }
                        // 压缩包：「解压」占「压缩」的位，网格保持偶数格（对压缩包再压缩基本无用，右键菜单里仍有「压缩」）
                        if FileMenuModel.isArchive(it) {
                            ActionButton(icon: "archivebox.fill", label: L("解压"), tint: .orange) { s.extract(it.url) }
                        } else {
                            ActionButton(icon: "archivebox", label: L("压缩"), tint: .orange) { s.contextSelect(it); s.compress([it.url]) }
                        }
                        ActionButton(icon: "arrow.up.forward.app", label: L("在访达显示"), tint: .primary) { s.reveal([it.url]) }
                        ActionButton(icon: "trash", label: L("移到废纸篓"), tint: .red) { s.contextSelect(it); s.trashSelection() }
                    }
                    if !apps.isEmpty {
                        Menu {
                            ForEach(apps.prefix(8), id: \.self) { app in
                                Button(app.deletingPathExtension().lastPathComponent) { s.openWith(it.url, app: app) }
                            }
                        } label: {
                            HStack { Image(systemName: "square.and.arrow.up.on.square"); Text(L("用其他 App 打开")); Spacer(); Image(systemName: "chevron.down").font(.caption) }
                                .padding(.horizontal, 14).padding(.vertical, 11)
                                .frame(maxWidth: .infinity)
                                .background(Color.secondary.opacity(0.08)).clipShape(RoundedRectangle(cornerRadius: 11))
                        }.menuStyle(.borderlessButton)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(16)
        }
    }

    // 系统分享面板（隔空投送 / 邮件 / 信息……），锚在按钮下方弹出
    private func shareButton(_ urls: [URL]) -> some View {
        ActionButton(icon: "square.and.arrow.up", label: L("分享"), tint: .blue) { shareAnchor.show(urls) }
            .background(ShareAnchorView(anchor: shareAnchor))
    }

    // 手动「AI 起个好名字」的就地反馈：保证点了一定看见结果（转圈 → 建议名+采用，或诚实「读不懂」+原因）
    @ViewBuilder private func namingResult(_ it: FileItem) -> some View {
        if naming {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(L("AI 正在读这个文件…")).font(.caption).foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 12).padding(.vertical, 9)
            .background(Color.purple.opacity(0.08)).clipShape(RoundedRectangle(cornerRadius: 11))
        } else if let p = proposal, proposedURL == it.url {
            VStack(alignment: .leading, spacing: 8) {
                if p.changed {
                    NamingTierHeader(ready: s.aiAvailable, readyTitle: L("建议命名"), compact: true)
                    Text(p.newName).font(.subheadline).bold().textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    ActionButton(icon: "checkmark.circle.fill", label: L("应用此命名"), tint: .purple, hero: true) {
                        OnboardingFlags.markAcceptedRename(); OnboardingFlags.noteFirstWin(demo: false, ai: s.aiAvailable)
                        s.rename(it.url, to: p.newName); proposal = nil
                    }
                } else {
                    Label(p.reason.isEmpty ? L("没读出可命名的内容，已保留原名") : p.reason, systemImage: "info.circle")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.purple.opacity(0.07)).clipShape(RoundedRectangle(cornerRadius: 11))
        }
    }

    // 场景卡：「它认出了什么」——改名稳赢先给，归位高置信才给，证件打仅本地徽标
    @ViewBuilder private func scenarioCard(_ it: FileItem) -> some View {
        if thinking {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(L("AI 正在读这个文件…")).font(.caption).foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 12).padding(.vertical, 9)
            .background(Color.purple.opacity(0.08)).clipShape(RoundedRectangle(cornerRadius: 11))
        } else if let m = match, m.hit {
            let tint: Color = m.sensitive ? .pink : .purple
            let keptName = s.keptOriginalNames.contains(it.url)
            VStack(alignment: .leading, spacing: 9) {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "doc.text.magnifyingglass").foregroundStyle(tint).font(.caption2)
                    Text(L("读到")).font(.caption2).foregroundStyle(tint.opacity(0.8))
                }
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: m.kind.icon).foregroundStyle(tint)
                    Text(m.recognized).font(.subheadline).bold().fixedSize(horizontal: false, vertical: true)
                    Spacer()
                }
                HStack(spacing: 6) {
                    Text(m.kind.label).font(.caption2)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(tint.opacity(0.15)).clipShape(Capsule()).foregroundStyle(tint)
                    confLabel(m.conf)
                    if m.sensitive { Label(L("仅本地·未上传"), systemImage: "lock.fill").font(.caption2).foregroundStyle(.green) }
                    Spacer()
                }
                if !m.note.isEmpty { Text(m.note).font(.caption).foregroundStyle(.secondary) }
                if m.renameReady {
                    let composed = composedScenarioName(it, m)
                    if composed == it.name {
                        Label(L("已是这个名字"), systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green).font(.callout)
                    } else if editingSuggested {
                        VStack(alignment: .leading, spacing: 6) {
                            TextField("", text: $suggestedEdit).textFieldStyle(.roundedBorder).font(.caption)
                                .onSubmit { applySuggestion(it, original: composed, kind: m.kind.rawValue) }
                            if suggestedEditEmptyWarning {
                                Text(L("名字不能为空")).font(.caption2).foregroundStyle(.secondary)
                            }
                            HStack(spacing: 10) {
                                Button(L("取消")) {
                                    editingSuggested = false
                                    suggestedEditEmptyWarning = false   // 只是退回建议卡，不算拒绝
                                }.controlSize(.small)
                                Spacer()
                                Button(L("应用")) { applySuggestion(it, original: composed, kind: m.kind.rawValue) }
                                    .controlSize(.small).buttonStyle(.borderedProminent)
                            }
                        }
                    } else if keptName {
                        HStack(spacing: 6) {
                            Label(L("已保留原名"), systemImage: "checkmark.circle").font(.caption).foregroundStyle(.secondary)
                            Spacer(minLength: 4)
                            Button(L("恢复建议")) { s.keptOriginalNames.remove(it.url) }
                                .buttonStyle(.plain).font(.caption).foregroundStyle(tint)
                        }
                    } else {
                        Text(L("建议命名：%@", composed)).font(.caption).lineLimit(2).textSelection(.enabled)
                            .onAppear {
                                guard offeredRenameURL != it.url else { return }   // 从编辑态退回来，不重复算一次「给出建议」
                                Telemetry.track(.renameOffered(kind: m.kind.rawValue))
                                offeredRenameKind = m.kind.rawValue; offeredRenameURL = it.url
                            }
                        ActionButton(icon: "wand.and.stars", label: L("应用此命名"), tint: tint, hero: true) {
                            Telemetry.track(.renameAccepted(kind: m.kind.rawValue))
                            OnboardingFlags.markAcceptedRename(); OnboardingFlags.noteFirstWin(demo: false, ai: s.aiAvailable)
                            s.rename(it.url, to: composed)
                            offeredRenameKind = nil; offeredRenameURL = nil
                        }
                        // 一行只放两个、各占一半：右栏最窄 270 时中英文都要放得下（SuggestionCardTests 守着）
                        SuggestionChoiceRow(edit: {
                            suggestedEdit = composed; editingSuggested = true; suggestedEditEmptyWarning = false
                        }, keep: {
                            Telemetry.track(.renameRejected(kind: m.kind.rawValue))
                            offeredRenameKind = nil; offeredRenameURL = nil
                            s.keptOriginalNames.insert(it.url)
                        })
                    }
                }
                if m.filingReady, let folder = m.folderHint {
                    let renames = m.renameReady && !keptName   // 选了保留原名 → 只移动、不改名
                    let final = renames ? composedScenarioName(it, m) : nil
                    ActionButton(icon: "folder.badge.gearshape", label: renames ? L("改名并归入「%@」", folder) : L("归入「%@」", folder), tint: tint, hero: true) {
                        s.fileScenario(it.url, folder: folder, finalName: final, kind: m.kind.rawValue)
                    }
                }
                // 一张张点太慢：一键把整个文件夹读一遍，结果在列表里勾好，顶部「应用」一次改完。
                // 管的是整个文件夹，和当前文件的取舍分开，单独一行放在卡片最底部
                if m.renameReady, !s.inSearchResults {
                    Divider()
                    Button { Task { await s.organize() } } label: {
                        Label(L("整理整个文件夹"), systemImage: "folder")
                            .font(.caption).foregroundStyle(tint)
                            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).disabled(s.scanning)
                }
            }
            .padding(12)
            .background(tint.opacity(0.09)).clipShape(RoundedRectangle(cornerRadius: 12))
        }
    }

    @ViewBuilder private func confLabel(_ c: ScenarioMatch.Conf) -> some View {
        let pair: (String, Color) = c == .high ? (L("高把握"), .green) : (c == .medium ? (L("中把握"), .orange) : (L("低把握"), .secondary))
        Text(pair.0).font(.caption2).foregroundStyle(pair.1)
    }

    private func composedScenarioName(_ it: FileItem, _ m: ScenarioMatch) -> String {
        // 统一走命名模板，日期位置/格式/分隔符由模板决定
        NamingTemplate.current.render(base: m.base, date: m.datePrefix, ext: it.url.pathExtension)
    }

    // 「修改后再用」提交：与原始建议一字不差 → 仍算采用；有差异 → 记编辑分桶。
    // 清空后点「应用」不静默丢弃（P2-3）：不改名、不打点，留在编辑态，把输入框恢复成原建议名并提示。
    private func applySuggestion(_ it: FileItem, original: String, kind: String) {
        let trimmed = suggestedEdit.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            suggestedEdit = original
            suggestedEditEmptyWarning = true
            return
        }
        suggestedEditEmptyWarning = false
        editingSuggested = false
        offeredRenameKind = nil; offeredRenameURL = nil
        OnboardingFlags.markAcceptedRename(); OnboardingFlags.noteFirstWin(demo: false, ai: s.aiAvailable)
        if trimmed == original {
            Telemetry.track(.renameAccepted(kind: kind))
        } else {
            Telemetry.track(.renameEdited(kind: kind, editBucket: Self.editBucket(from: original, to: trimmed)))
        }
        s.rename(it.url, to: trimmed)
    }

    // editBucket：0 无差异 / 1 差 1-3 字 / 2 差 4-10 字 / 3 差 >10 字（简单字符差异，Levenshtein 距离）
    static func editBucket(from a: String, to b: String) -> Int {
        switch levenshtein(a, b) {
        case 0: return 0
        case 1...3: return 1
        case 4...10: return 2
        default: return 3
        }
    }

    static func levenshtein(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count)
        var curr = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            curr[0] = i
            for j in 1...b.count {
                curr[j] = a[i - 1] == b[j - 1] ? prev[j - 1] : 1 + min(prev[j - 1], prev[j], curr[j - 1])
            }
            swap(&prev, &curr)
        }
        return prev[b.count]
    }

    private var multi: some View {
        let urls = Array(s.selection)
        let files = s.selectedFileURLs
        let total = s.selectedItems.reduce(Int64(0)) { $0 + $1.size }
        return ScrollView {
            VStack(spacing: 14) {
                Image(systemName: "square.stack.3d.up.fill").font(.system(size: 44)).foregroundStyle(.secondary)
                VStack(spacing: 4) {
                    Text(L("%lld 个项目", urls.count)).font(.headline)
                    Text(L("共 %@", sizeStr(total))).font(.caption).foregroundStyle(.secondary)
                }
                Divider()
                HStack { Text(L("批量动作")).font(.subheadline).foregroundStyle(.secondary); Spacer() }
                if !files.isEmpty {
                    ActionButton(icon: "wand.and.stars", label: L("AI 批量起名（%lld 个文件）", files.count), hero: true) {
                        Task { await s.organizeSelected() }
                    }
                }
                LazyVGrid(columns: cols, spacing: 10) {
                    ActionButton(icon: "archivebox", label: L("压缩为 ZIP"), tint: .orange) { s.compress(urls) }
                    ActionButton(icon: "folder.badge.plus", label: L("归入新文件夹"), tint: .blue) { s.newFolderWithSelection() }
                    ActionButton(icon: "doc.on.doc", label: L("拷贝"), tint: .blue) { s.copySel() }
                    shareButton(urls)
                    ActionButton(icon: "arrow.up.forward.app", label: L("在访达显示"), tint: .primary) { s.reveal(urls) }
                    ActionButton(icon: "trash", label: L("移到废纸篓"), tint: .red) { s.trashSelection() }
                }
                Spacer(minLength: 0)
            }
            .padding(16)
        }
    }
}

func shortDate(_ d: Date) -> String {
    if d == .distantPast { return "" }
    let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
    return f.string(from: d)
}
