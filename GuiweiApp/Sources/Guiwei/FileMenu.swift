import SwiftUI
import AppKit
import UniformTypeIdentifiers
import FilewiseCore

// 共享右键菜单：列表视图（AppKit NSMenu）和图标视图（SwiftUI contextMenu）都从这里生成。
// 以前是两套手写：列表视图只有 6～7 项（没有拷贝 / 剪切 / 粘贴 / 压缩 / 标签 / 打开方式，空白处右键什么都没有），
// 图标视图那套全一些却只在单栏图标视图里出现。现在「有哪些项」由 FileMenuModel 一处决定（纯函数，可测），
// 两个渲染器只负责把它变成 NSMenu / SwiftUI 视图，点击都走 FileMenuActions，调用 BrowserState 已有函数。

enum FileMenuAction: Hashable {
    // 项目菜单
    case open, openWith, quickLook, rename, copy, cut, paste, duplicate
    case compress, extract, tags, aiName, aiNameDownload
    case share, reveal, copyPath, openInTerminal, addToFavorites, removeFromFavorites, trash
    // 空白处菜单
    case newFolder, showInfo, sort, toggleHidden, refresh, revealCurrent, openCurrentInTerminal
    // D 线：标签页
    case openInNewTab
    // G 线（2026-10-06）：新建文件（子菜单，空白处）、制作替身 / 符号链接 / 显示原身、放回原处（废纸篓里）
    case newFile, makeAlias, makeSymlink, revealOriginal, putBack
}

enum FileMenuEntry: Equatable {
    case action(FileMenuAction)
    case separator
}

enum FileMenuModel {
    // 能不能解压只认引擎那张表（FileOps.archiveKind），菜单和右栏不再各写一份扩展名清单——
    // 之前菜单只认 zip / tar / gz / tgz，引擎已支持的 .tar.bz2 / .tar.xz 右键里看不到「解压」。
    static func isArchive(_ item: FileItem) -> Bool {
        !item.isDir && FileOps.archiveKind(of: item.url) != nil
    }

    /// 点在项目上的菜单。items = 被操作的全部项目（点在已选中的多项之一 = 整个选区；点在未选中的行 = 那一行）。
    /// isFavorite：这个文件夹是不是已经在收藏里（已收藏的显示「从收藏移除」，不再显示点了没反应的「添加到收藏」）。
    static func entries(for items: [FileItem], isFavorite: (FileItem) -> Bool = { _ in false }) -> [FileMenuEntry] {
        guard !items.isEmpty else { return blankEntries() }
        let single = items.count == 1
        let allFiles = items.allSatisfy { !$0.isDir }          // 包算文件
        let singleDir = single && items[0].isDir
        var out: [FileMenuEntry] = [.action(.open)]
        out += tabEntries(for: items)
        if allFiles { out.append(.action(.openWith)) }
        out.append(.action(.quickLook))
        out.append(.separator)
        if single { out.append(.action(.rename)) }
        out += [.action(.copy), .action(.cut), .action(.paste), .action(.duplicate)]
        out += linkEntries(for: items)
        out.append(.separator)
        out.append(.action(.compress))
        if items.allSatisfy(isArchive) { out.append(.action(.extract)) }
        out.append(.action(.tags))
        // AI 命名只对「真文件」有意义：文件夹、包都不参与。单个云盘在线文件走显式「下载并读内容」入口。
        if single, items[0].isOnline { out.append(.action(.aiNameDownload)) }
        else if items.contains(where: { !$0.isDir && !$0.isPackage }) { out.append(.action(.aiName)) }
        out += [.separator, .action(.share), .action(.reveal), .action(.copyPath)]
        if singleDir { out += [.separator, .action(.openInTerminal), .action(isFavorite(items[0]) ? .removeFromFavorites : .addToFavorites)] }
        out += [.separator, .action(.trash)]
        // 废纸篓里的项：最前面加「放回原处」
        if items.allSatisfy({ FileOps.isInTrash($0.url) }) { out = [.action(.putBack), .separator] + out }
        return out
    }

    // MARK: G 线：替身与符号链接

    /// 制作替身 / 创建符号链接；单个替身或链接再加「显示原身」。废纸篓里的项不能做（建在废纸篓里没有意义）。
    static func linkEntries(for items: [FileItem]) -> [FileMenuEntry] {
        guard !items.allSatisfy({ FileOps.isInTrash($0.url) }) else { return [] }
        var out: [FileMenuEntry] = [.action(.makeAlias), .action(.makeSymlink)]
        if items.count == 1, items[0].isLink { out.append(.action(.revealOriginal)) }
        return out
    }

    /// 空白处菜单。
    static func blankEntries() -> [FileMenuEntry] {
        [.action(.newFolder), .action(.newFile), .action(.paste), .separator,
         .action(.showInfo), .action(.sort), .action(.toggleHidden), .separator,
         .action(.refresh), .separator,
         .action(.revealCurrent), .action(.openCurrentInTerminal)]
    }

    static func title(_ a: FileMenuAction) -> String {
        switch a {
        case .open: return L("打开")
        case .openWith: return L("打开方式")
        case .quickLook: return L("快速查看")
        case .rename: return L("重命名")
        case .copy: return L("拷贝")
        case .cut: return L("剪切")
        case .paste: return L("粘贴")
        case .duplicate: return L("重复")
        case .compress: return L("压缩")
        case .extract: return L("解压")
        case .tags: return L("标签")
        case .aiName: return L("AI 命名建议")
        case .aiNameDownload: return L("☁︎ 下载并读内容起名")
        case .share: return L("分享…")
        case .reveal: return L("在访达中显示")
        case .copyPath: return L("拷贝路径")
        case .openInTerminal: return L("在终端打开")
        case .addToFavorites: return L("添加到收藏")
        case .removeFromFavorites: return L("从收藏移除")
        case .trash: return L("移到废纸篓")
        case .newFolder: return L("新建文件夹")
        case .showInfo: return L("显示简介")
        case .sort: return L("排序方式")
        case .toggleHidden: return L("显示隐藏文件")
        case .refresh: return L("刷新")
        case .revealCurrent: return L("在访达中打开当前文件夹")
        case .openCurrentInTerminal: return L("在终端打开当前文件夹")
        case .openInNewTab: return L("在新标签页打开")
        case .newFile: return L("新建文件")
        case .makeAlias: return L("制作替身")
        case .makeSymlink: return L("创建符号链接")
        case .revealOriginal: return L("显示原身")
        case .putBack: return L("放回原处")
        }
    }

    /// 排序方式子菜单的项（顺序即显示顺序）
    static let sortChoices: [(key: SortKey, title: () -> String)] = [
        (.name, { L("名称") }), (.size, { L("大小") }), (.kind, { L("类型") }),
        (.modified, { L("修改日期") }), (.date, { L("创建日期") }), (.added, { L("添加日期") }),
    ]
}

/// 一次菜单操作的上下文
@MainActor
struct FileMenuContext {
    let state: BrowserState
    let pane: PaneState
    let items: [FileItem]                     // 被操作的项目；空白处菜单为空
    var table: FileNSTableView? = nil         // 来自列表视图时给 Quick Look 用（方向键跟随列表选中）
    var share: ([URL]) -> Void = { _ in }     // 弹分享面板（各视图自己决定锚点）

    var urls: [URL] { items.map(\.url) }

    /// 动作前把窗格激活、选区对齐到被操作的项目（BrowserState 的拷贝 / 压缩 / 废纸篓都读 selection）。
    func prepare() {
        state.activeIndex = state.indexOf(pane)
        if !items.isEmpty, pane.selection != Set(urls) { pane.selection = Set(urls) }
    }
    /// 剪贴板里有文件，或者有图片 / 文本（⌘V 会把它们存成文件）
    var canPaste: Bool {
        NSPasteboard.general.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
            || ClipboardFile.canRead(from: .general)
    }

    /// 「打开方式」可选的 App：第一个项目的候选里，对其余项目的类型也都能打开的那些；默认应用排第一。
    func openWithApps() -> (apps: [URL], defaultApp: URL?) {
        guard let first = items.first else { return ([], nil) }
        var apps = state.appsFor(first.url)
        for other in items.dropFirst() where other.url.pathExtension.lowercased() != first.url.pathExtension.lowercased() {
            let ok = Set(state.appsFor(other.url).map(\.path))
            apps = apps.filter { ok.contains($0.path) }
        }
        let def = NSWorkspace.shared.urlForApplication(toOpen: first.url)
        if let def, let i = apps.firstIndex(where: { $0.path == def.path }) { apps.remove(at: i); apps.insert(def, at: 0) }
        return (apps, apps.contains(where: { $0.path == def?.path }) ? def : nil)
    }

    /// 标签的勾选态：所有项目都有 = on，都没有 = off，参差 = mixed
    func tagState(_ tag: String) -> NSControl.StateValue {
        let have = items.filter { $0.tags.contains(tag) }.count
        return have == 0 ? .off : (have == items.count ? .on : .mixed)
    }
}

@MainActor
enum FileMenuActions {
    static func perform(_ a: FileMenuAction, _ c: FileMenuContext) {
        c.prepare()
        let s = c.state
        switch a {
        case .open:
            if c.items.count == 1 { s.open(c.items[0]) } else { s.openSelection() }
        case .openWith: break   // 子菜单，由 openWith(app:) 执行
        case .quickLook: QuickLook.toggle(c.urls, table: c.table)
        case .rename: if let it = c.items.first { s.startRename(it) }
        case .copy: s.copySel()
        case .cut: s.cutSel()
        case .paste: s.paste()
        case .duplicate: s.duplicateSel()
        case .compress: s.compress(c.urls)
        case .extract: for it in c.items where FileMenuModel.isArchive(it) { s.extract(it.url) }
        case .tags: break       // 子菜单，由 toggleTag 执行
        case .aiName:
            let urls = c.items.filter { !$0.isDir && !$0.isPackage }.map(\.url)
            Task { await s.organizeURLs(urls) }
        case .aiNameDownload:
            if let u = c.items.first?.url { Task { await s.organizeWithDownload(u) } }
        case .share: c.share(c.urls)
        case .reveal: s.reveal(c.urls)
        case .copyPath: s.copyPath()   // 子菜单（见 copyPath(_:_:)）；快捷键 ⌘⌥C 走完整路径
        case .openInTerminal: if let it = c.items.first { s.openInTerminal(it.navigationURL) }
        case .addToFavorites: if let it = c.items.first { s.addFavorite(it.navigationURL) }
        case .removeFromFavorites: if let it = c.items.first { s.removeFavorite(it.navigationURL) }
        case .trash: s.trashSelection()
        case .newFolder: s.newFolder()
        case .showInfo: s.showInspector = true
        case .sort: break       // 子菜单
        case .toggleHidden: s.setShowHidden(!s.showHidden)   // 走 C 线的开关：持久化 + 刷新，菜单勾选和磁盘上存的值一致
        case .refresh: c.pane.refresh()
        case .revealCurrent: NSWorkspace.shared.open(c.pane.current)
        case .openCurrentInTerminal: s.openInTerminal(c.pane.current)
        case .openInNewTab: if let it = c.items.first, it.isDir { s.openInNewTab(it.navigationURL, from: c.pane) }
        case .newFile: break    // 子菜单，由 newFile(_:_:) 执行
        case .makeAlias: s.makeAliases(c.urls)
        case .makeSymlink: s.makeSymlinks(c.urls)
        case .revealOriginal: if let it = c.items.first { s.revealOriginal(of: it.url) }
        case .putBack: s.putBack(c.urls)
        }
    }

    /// 「新建文件」子菜单的某一项
    static func newFile(_ kind: NewFileKind, _ c: FileMenuContext) {
        c.prepare()
        c.state.newFile(kind)
    }

    /// 「拷贝路径」子菜单的某一种写法
    static func copyPath(_ style: PathCopyStyle, _ c: FileMenuContext) {
        c.prepare()
        c.state.copyPath(style: style)
    }

    static func openWith(_ app: URL, _ c: FileMenuContext) {
        c.prepare()
        NSWorkspace.shared.open(c.urls, withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    }

    /// 「其他…」：自己选一个 App 来打开
    static func openWithOther(_ c: FileMenuContext) {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = L("选一个 App 来打开所选项目")
        guard panel.runModal() == .OK, let app = panel.url else { return }
        openWith(app, c)
    }

    /// 标签：都有 → 全部去掉；没有或参差 → 补齐到都有。（BrowserState.toggleTag 是逐个翻转，直接对参差选区用会越翻越乱。）
    static func toggleTag(_ tag: String, _ c: FileMenuContext) {
        c.prepare()
        let withTag = c.items.filter { $0.tags.contains(tag) }
        let urls = withTag.count == c.items.count ? c.urls : c.items.filter { !$0.tags.contains(tag) }.map(\.url)
        c.state.toggleTag(tag, on: urls)
    }

    static func setSort(_ key: SortKey, _ c: FileMenuContext) {
        c.prepare()
        c.pane.setSort(key)
    }
}

// MARK: - D 线：在新标签页打开

extension FileMenuModel {
    /// 单个文件夹（含指向文件夹的替身 / 符号链接）才有「在新标签页打开」，紧跟在「打开」后面
    static func tabEntries(for items: [FileItem]) -> [FileMenuEntry] {
        items.count == 1 && items[0].isDir ? [.action(.openInNewTab)] : []
    }
}

// MARK: - AppKit 渲染（列表视图）

final class ClosureMenuItem: NSMenuItem {
    private var handler: (() -> Void)?
    init(title: String, keyEquivalent: String = "", handler: @escaping () -> Void) {
        super.init(title: title, action: #selector(fire), keyEquivalent: keyEquivalent)
        self.handler = handler
        self.target = self
    }
    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }
    @objc private func fire() { handler?() }
}

@MainActor
enum FileMenuBuilder {
    static func nsMenu(_ entries: [FileMenuEntry], ctx: FileMenuContext) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for e in entries {
            switch e {
            case .separator: menu.addItem(.separator())
            case .action(let a): menu.addItem(item(a, ctx))
            }
        }
        return menu
    }

    private static func item(_ a: FileMenuAction, _ c: FileMenuContext) -> NSMenuItem {
        let title = FileMenuModel.title(a)
        func plain(_ key: String = "", _ mask: NSEvent.ModifierFlags = [.command]) -> NSMenuItem {
            let mi = ClosureMenuItem(title: title, keyEquivalent: key) { FileMenuActions.perform(a, c) }
            if !key.isEmpty { mi.keyEquivalentModifierMask = mask }
            return mi
        }
        switch a {
        case .copy: return plain("c")
        case .cut: return plain("x")
        case .paste: let mi = plain("v"); mi.isEnabled = c.canPaste; return mi
        case .duplicate: return plain("d")
        case .copyPath: return copyPathItem(title, c)
        case .newFile: return newFileItem(title, c)
        case .trash: return plain("\u{8}", [.command])
        case .toggleHidden: let mi = plain(".", [.command, .shift]); mi.state = c.state.showHidden ? .on : .off; return mi
        case .newFolder: return plain("n", [.command, .shift])
        case .openWith: return openWithItem(title, c)
        case .tags: return tagsItem(title, c)
        case .sort: return sortItem(title, c)
        default: return plain()
        }
    }

    private static func openWithItem(_ title: String, _ c: FileMenuContext) -> NSMenuItem {
        let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let sub = NSMenu(); sub.autoenablesItems = false
        let (apps, def) = c.openWithApps()
        for app in apps {
            var name = FileManager.default.displayName(atPath: app.path).replacingOccurrences(of: ".app", with: "")
            if app.path == def?.path { name = L("%@（默认）", name) }
            let mi = ClosureMenuItem(title: name) { FileMenuActions.openWith(app, c) }
            if let icon = NSWorkspace.shared.icon(forFile: app.path).copy() as? NSImage {   // 复制一份再改尺寸，别动系统缓存里的那张
                icon.size = NSSize(width: 16, height: 16)
                mi.image = icon
            }
            sub.addItem(mi)
            if app.path == def?.path, apps.count > 1 { sub.addItem(.separator()) }
        }
        if !apps.isEmpty { sub.addItem(.separator()) }
        sub.addItem(ClosureMenuItem(title: L("其他…")) { FileMenuActions.openWithOther(c) })
        parent.submenu = sub
        return parent
    }

    private static func tagsItem(_ title: String, _ c: FileMenuContext) -> NSMenuItem {
        let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let sub = NSMenu(); sub.autoenablesItems = false
        for t in TAG_NAMES {
            let mi = ClosureMenuItem(title: tagDisplay(t)) { FileMenuActions.toggleTag(t, c) }
            mi.state = c.tagState(t)
            mi.image = tagDot(t)
            sub.addItem(mi)
        }
        parent.submenu = sub
        return parent
    }

    private static func newFileItem(_ title: String, _ c: FileMenuContext) -> NSMenuItem {
        let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let sub = NSMenu(); sub.autoenablesItems = false
        for kind in NewFileKind.allCases {
            sub.addItem(ClosureMenuItem(title: kind.title) { FileMenuActions.newFile(kind, c) })
        }
        parent.submenu = sub
        return parent
    }

    private static func copyPathItem(_ title: String, _ c: FileMenuContext) -> NSMenuItem {
        let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let sub = NSMenu(); sub.autoenablesItems = false
        for style in PathCopyStyle.allCases {
            let mi = ClosureMenuItem(title: style.title) { FileMenuActions.copyPath(style, c) }
            if style == .full { mi.keyEquivalent = "c"; mi.keyEquivalentModifierMask = [.command, .option] }
            sub.addItem(mi)
        }
        parent.submenu = sub
        return parent
    }

    private static func sortItem(_ title: String, _ c: FileMenuContext) -> NSMenuItem {
        let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let sub = NSMenu(); sub.autoenablesItems = false
        for choice in FileMenuModel.sortChoices {
            let mi = ClosureMenuItem(title: choice.title()) { FileMenuActions.setSort(choice.key, c) }
            mi.state = c.pane.sortKey == choice.key ? .on : .off
            sub.addItem(mi)
        }
        parent.submenu = sub
        return parent
    }

    /// 标签颜色小圆点（与图标视图 TagDots 同一套配色）
    static func tagDot(_ name: String) -> NSImage {
        let size = NSSize(width: 12, height: 12)
        let img = NSImage(size: size, flipped: false) { rect in
            NSColor(tagColor(name)).setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1)).fill()
            return true
        }
        return img
    }
}

// MARK: - SwiftUI 渲染（图标视图）

struct FileMenuView: View {
    let entries: [FileMenuEntry]
    let ctx: FileMenuContext

    var body: some View {
        ForEach(Array(entries.enumerated()), id: \.offset) { _, e in
            switch e {
            case .separator: Divider()
            case .action(let a): row(a)
            }
        }
    }

    @ViewBuilder private func row(_ a: FileMenuAction) -> some View {
        let title = FileMenuModel.title(a)
        switch a {
        case .openWith:
            Menu(title) {
                let (apps, def) = ctx.openWithApps()
                ForEach(apps, id: \.self) { app in
                    let name = FileManager.default.displayName(atPath: app.path).replacingOccurrences(of: ".app", with: "")
                    Button(app.path == def?.path ? L("%@（默认）", name) : name) { FileMenuActions.openWith(app, ctx) }
                }
                Divider()
                Button(L("其他…")) { FileMenuActions.openWithOther(ctx) }
            }
        case .tags:
            Menu(title) {
                ForEach(TAG_NAMES, id: \.self) { t in
                    Button { FileMenuActions.toggleTag(t, ctx) } label: {
                        Label(tagDisplay(t), systemImage: ctx.tagState(t) == .off ? "circle.fill" : "checkmark.circle.fill")
                    }
                }
            }
        case .newFile:
            Menu(title) {
                ForEach(NewFileKind.allCases, id: \.self) { kind in
                    Button(kind.title) { FileMenuActions.newFile(kind, ctx) }
                }
            }
        case .copyPath:
            Menu(title) {
                ForEach(PathCopyStyle.allCases, id: \.self) { style in
                    Button(style.title) { FileMenuActions.copyPath(style, ctx) }
                }
            }
        case .sort:
            Menu(title) {
                ForEach(FileMenuModel.sortChoices, id: \.key) { choice in
                    Button { FileMenuActions.setSort(choice.key, ctx) } label: {
                        if ctx.pane.sortKey == choice.key { Label(choice.title(), systemImage: "checkmark") } else { Text(choice.title()) }
                    }
                }
            }
        case .paste:
            Button(title) { FileMenuActions.perform(a, ctx) }.disabled(!ctx.canPaste)
        case .toggleHidden:
            Button { FileMenuActions.perform(a, ctx) } label: {
                if ctx.state.showHidden { Label(title, systemImage: "checkmark") } else { Text(title) }
            }
        case .trash:
            Button(title, role: .destructive) { FileMenuActions.perform(a, ctx) }
        default:
            Button(title) { FileMenuActions.perform(a, ctx) }
        }
    }
}
