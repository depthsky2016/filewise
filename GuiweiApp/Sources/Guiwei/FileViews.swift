import SwiftUI
import AppKit
import FilewiseCore

let SIZE_W: CGFloat = 74
let KIND_W: CGFloat = 96
let DATE_W: CGFloat = 132

// 拖放 / 粘贴进某个文件夹时的操作语义。拖放入口（列表、图标、面包屑、侧栏）按修饰键决定：
// ⌥ = 拷贝，⌘ = 移动，不按 = 自动（同一卷移动、跨卷拷贝，与访达一致）。
enum TransferOp: Sendable { case move, copy, auto
    /// 由拖放时按住的修饰键推出操作：⌥ 拷贝、⌘ 移动、都不按走自动。
    static func fromModifiers(_ flags: NSEvent.ModifierFlags) -> TransferOp {
        if flags.contains(.option) { return .copy }
        if flags.contains(.command) { return .move }
        return .auto
    }
    /// 自动语义落地：源与目标在同一卷 → 移动，否则拷贝。「使用习惯」里可改成总是移动 / 总是拷贝（只管不按修饰键的拖放）。
    /// 来源在另一个 App 的库里、目标在库外（见 isInAnotherAppsLibrary）：不按修饰键一律拷贝，「总是移动」也不例外。
    func resolved(source: URL, destination: URL) -> TransferOp {
        guard self == .auto else { return self }
        if Self.isInAnotherAppsLibrary(source, destination: destination) { return .copy }
        switch Habits.dropDefault {
        case .move: return .move
        case .copy: return .copy
        case .auto: break
        }
        let a = try? source.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier as? NSObject
        let b = try? destination.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier as? NSObject
        if let a, let b, a.isEqual(b) { return .move }
        return .copy
    }

    /// 来源是不是另一个 App 的库里的东西，而目标在那个库外面（2026-10-06 复审 G-2）：
    ///   · 在某个「包」里（照片图库 .photoslibrary、音乐资料库……），目标不在同一个包里；
    ///   · 在 ~/Library 下（邮件、各 App 的容器……；iCloud 云盘 Mobile Documents 与 CloudStorage 下的云盘除外），目标不在 ~/Library 下。
    /// 这类来源同卷「移动」等于把原件从对方的库里拿走、弄坏对方的库，所以不按修饰键时只拷贝（⌘ 是用户明说要移动，照旧）。
    /// 照片 / 邮件通常给的是文件承诺，已在 acceptDrop 先走了承诺；这里兜住只带文件地址的来源。
    /// 只看路径和带扩展名的上级（包都有扩展名），拖动时每次光标移动都会问一遍，不能一层层去问文件系统。
    static func isInAnotherAppsLibrary(_ source: URL, destination: URL, home: String = NSHomeDirectory()) -> Bool {
        let src = source.standardizedFileURL, dst = destination.standardizedFileURL
        var dir = src.deletingLastPathComponent()
        while dir.pathComponents.count > 1 {
            if !dir.pathExtension.isEmpty, FileOps.isPackage(dir) { return !FileOps.isSameOrInside(dst, dir) }
            dir = dir.deletingLastPathComponent()
        }
        let library = URL(fileURLWithPath: home).appendingPathComponent("Library").standardizedFileURL
        guard FileOps.isSameOrInside(src, library) else { return false }
        for cloud in ["Mobile Documents", "CloudStorage"] where FileOps.isSameOrInside(src, library.appendingPathComponent(cloud)) { return false }
        return !FileOps.isSameOrInside(dst, library)
    }
}

@MainActor
extension BrowserState {
    /// 拖放进某个文件夹，走与粘贴同一套任务引擎（冲突窗口、进度、取消、失败汇总、只记实际完成项的撤销）。
    /// 文件夹拖回它自己身上是手滑，安静地什么都不做；拖进它自己的子文件夹会被拦下并说明原因；
    /// 在原文件夹里松手（移动）什么都不做，⌥ 拖回原处（拷贝）生成「名称 副本」，与访达一致。
    /// 不按修饰键时每一项分别判断（m3）：搜索结果 / 访达里混着不同卷的多选，同卷的移动、跨卷的拷贝——
    /// 旧版只看第一项，第一项同卷就把整批都「移动」，跨卷的那些被拷完删源。
    func dropInto(_ dir: URL, _ urls: [URL], operation: TransferOp = .auto) {
        let target = dir.standardizedFileURL
        let incoming = urls.filter { $0.standardizedFileURL != target }
        guard !incoming.isEmpty else { return }
        let byMode = Dictionary(grouping: incoming) { operation.resolved(source: $0, destination: dir) == .copy ? TransferMode.copy : .move }
        for mode in [TransferMode.move, .copy] {
            guard let members = byMode[mode] else { continue }
            startTransfer(members, into: dir, mode: mode,
                          undoName: mode == .copy ? L("拷贝") : L("移动"), verb: mode == .copy ? L("拷贝") : L("移动"),
                          selectResult: target == current.standardizedFileURL, quietNoop: true,
                          success: { mode == .copy ? L("已拷贝 %lld 项", Int64($0)) : L("已移动 %lld 项", Int64($0)) })
        }
    }
    /// 所有拖放落点（列表、图标视图、标签栏、侧栏、面包屑、空文件夹）的共用入口（2026-10-06 复审 G-2）：
    /// 拖拽里有文件承诺就走承诺——拷贝语义，对方现写新文件，绝不移动来源；同时带着文件地址的也一样（照片 / 邮件
    /// 为了让不认识承诺的 App 也能用，会顺带放指向自己库里原件的文件地址，按地址走同卷就是「移动」，原件被搬出对方的库）。
    /// 没有承诺才按文件地址走 dropInto（⌥ 拷贝、⌘ 移动、其余同卷移动跨卷拷贝；另一个 App 库里的来源只拷贝）。
    /// pasteboard = 这次拖拽的剪贴板，必须在松手回调里同步读（SwiftUI 的落点拿不到 NSDraggingInfo，读 NSPasteboard(name: .drag)）。
    func acceptDrop(into dir: URL, urls: [URL], pasteboard: NSPasteboard, operation: TransferOp) {
        acceptDrop(into: dir, urls: urls, promises: FilePromiseIntake.receivers(from: pasteboard), operation: operation)
    }

    /// 同上，承诺已经读出来了（测试直接传替身）
    func acceptDrop(into dir: URL, urls: [URL], promises: [PromisedFileSource], operation: TransferOp) {
        if !promises.isEmpty { receivePromises(promises, into: dir); return }
        dropInto(dir, urls, operation: operation)
    }

    func contextSelect(_ item: FileItem) {
        if !selection.contains(item.url) { selection = [item.url] }
    }
}

// 图标视图的右键菜单：项目由 FileMenuModel 决定（与列表视图同源，见 FileMenu.swift）
struct FileContext: ViewModifier {
    @Environment(BrowserState.self) private var s
    let item: FileItem
    let pane: PaneState
    @State private var share = ShareAnchor()   // 「分享…」面板锚在被右键的格子上
    func body(content: Content) -> some View {
        content.background(ShareAnchorView(anchor: share)).contextMenu { menu }
    }

    @ViewBuilder var menu: some View {
        // 点在已选中的多项之一 = 整个选区；点在未选中的格子 = 只有这一格
        let targets = (pane.selection.contains(item.url) && pane.selection.count > 1) ? pane.selectedItems : [item]
        let ctx = FileMenuContext(state: s, pane: pane, items: targets, table: nil, share: { urls in share.showAfterMenu(urls) })
        FileMenuView(entries: FileMenuModel.entries(for: targets, isFavorite: { Store.shared.isFavorite($0.navigationURL) }), ctx: ctx)
    }
}
extension View { func fileContext(_ item: FileItem, pane: PaneState) -> some View { modifier(FileContext(item: item, pane: pane)) } }

// 列表视图：原生 NSTableView（选中/键盘/双击/重命名/拖拽/排序/Quick Look 全原生）
struct FileListView: View {
    @Environment(BrowserState.self) private var s
    let pane: PaneState
    var body: some View {
        // 一张表格只服务一个窗格（标签）：切标签 = 换一张新表格，不把上一个标签的行、选中、注册表条目带过来（D 线）
        FileTableView(pane: pane, state: s).id(pane.id)
    }
}

// 图标网格视图（每个窗格各一份，多窗格也能用）。
// 键盘：方向键在网格里移动（上下按行、左右按列），⇧ 连选，Return 改名（「使用习惯」可改成打开）、F2 改名，Space 快速查看，
// Esc 退出搜索，⌘↓ / ⌘A / ⌘C 等走菜单；
// 鼠标：点选、⌘ 切换、⇧ 连选、空白处拖出框选；底部滑块调图标大小（⌘+ / ⌘− 同效，持久化）。
// 格子大小固定，位置全靠 IconGridLayout 算（见 IconGrid.swift），所以键盘与框选不依赖屏幕上画出了哪些格子。
struct FileIconView: View {
    @Environment(BrowserState.self) private var s
    let pane: PaneState
    @FocusState private var focused: Bool
    @State private var anchorKey: String?
    @State private var leadKey: String?
    @State private var rubber: CGRect?
    @State private var rubberBase: Set<Int> = []
    @State private var rubberAdditive = false

    var body: some View {
        @Bindable var s = s
        VStack(spacing: 0) {
            GeometryReader { geo in
                // 「始终显示滚动条」（系统设置，或接了鼠标）时滚动条占一条固定宽度：内容要让出来，
                // 否则内容比可视区宽，SwiftUI 不画竖向滚动条，最右一列也会被压在滚动条下面
                let contentWidth = max(geo.size.width - IconGridLayout.legacyScrollerWidth, 1)
                let lay = IconGridLayout(iconSize: s.iconSize, width: Double(contentWidth))
                let items = pane.displayed
                ScrollViewReader { proxy in
                    ScrollView {
                        ZStack(alignment: .topLeading) {
                            LazyVGrid(columns: Array(repeating: GridItem(.fixed(lay.cellWidth), spacing: IconGridLayout.columnSpacing), count: lay.columns),
                                      alignment: .leading, spacing: IconGridLayout.rowSpacing) {
                                ForEach(items) { item in
                                    IconCell(item: item, pane: pane, layout: lay) { it, mods in click(it, mods) }
                                }
                            }
                            .padding(IconGridLayout.padding)
                            if let r = rubber {
                                Rectangle().fill(Color.accentColor.opacity(0.12))
                                    .overlay(Rectangle().strokeBorder(Color.accentColor.opacity(0.7), lineWidth: 1))
                                    .frame(width: r.width, height: r.height)
                                    .offset(x: r.minX, y: r.minY)
                                    .allowsHitTesting(false)
                            }
                        }
                        .frame(width: contentWidth, height: max(lay.contentHeight(count: items.count), geo.size.height), alignment: .topLeading)
                        .contentShape(Rectangle())
                        .coordinateSpace(name: "iconGrid")
                        .gesture(rubberBand(lay))
                        .onTapGesture { activate(); focused = true; setSelection([], anchor: nil, lead: nil) }   // 空白处点一下：取消选中
                        .dropDestination(for: URL.self) { urls, _ in
                            s.acceptDrop(into: pane.current, urls: urls, pasteboard: NSPasteboard(name: .drag),
                                         operation: TransferOp.fromModifiers(NSEvent.modifierFlags)); return true
                        }
                        // 空白处右键：新建文件夹 / 粘贴 / 显示简介 / 排序 / 隐藏文件 / 刷新……（格子上的右键走各自的项目菜单）
                        .contextMenu {
                            let ctx = FileMenuContext(state: s, pane: pane, items: [])
                            FileMenuView(entries: FileMenuModel.blankEntries(), ctx: ctx)
                        }
                    }
                    .scrollIndicators(.visible, axes: .vertical)
                    .focusable()
                    .focused($focused)
                    .focusEffectDisabled()
                    .onKeyPress(phases: [.down, .repeat]) { press in handleKey(press, lay, proxy) }
                    .onAppear {
                        // 切到图标视图 / 新开窗格后键盘直接可用；正在文本框里打字（地址栏、搜索框）时不抢焦点
                        if s.activePane === pane, !(NSApp.keyWindow?.firstResponder is NSText) { focused = true }
                    }
                    .onChange(of: s.editingRename) { _, new in
                        // 改完名键盘回到网格。改名框是 AppKit 的文本框，焦点在它那里时 SwiftUI 的 focused 仍然是 true，
                        // 直接再赋 true 不会有动作，所以先放掉再要回来
                        guard new == nil, s.activePane === pane else { return }
                        focused = false
                        DispatchQueue.main.async { focused = true }
                    }
                }
            }
            iconSizeBar
        }
    }

    // MARK: 底部的图标大小滑块

    private var iconSizeBar: some View {
        @Bindable var s = s
        return HStack(spacing: 6) {
            Spacer()
            Image(systemName: "square.grid.3x3").font(.system(size: 9)).foregroundStyle(.secondary)
            Slider(value: $s.iconSize, in: ViewPrefs.iconSizeRange).controlSize(.mini).frame(width: 110)
                .help(L("图标大小（⌘+ / ⌘−）"))
            Image(systemName: "square.grid.2x2").font(.system(size: 12)).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10).padding(.vertical, 3)
        .background(.bar)
    }

    // MARK: 选择

    private func activate() { s.activeIndex = s.indexOf(pane) }

    private func indexMap(_ items: [FileItem]) -> [String: Int] {
        Dictionary(items.enumerated().map { ($1.url.selectionKey, $0) }, uniquingKeysWith: { a, _ in a })
    }
    private func selectedIndices(_ items: [FileItem]) -> Set<Int> {
        let map = indexMap(items)
        return Set(pane.selection.compactMap { map[$0.selectionKey] })
    }
    private func setSelection(_ idx: Set<Int>, anchor: Int?, lead: Int?) {
        let items = pane.displayed
        pane.selection = Set(idx.compactMap { items.indices.contains($0) ? items[$0].url : nil })
        anchorKey = anchor.flatMap { items.indices.contains($0) ? items[$0].url.selectionKey : nil }
        leadKey = lead.flatMap { items.indices.contains($0) ? items[$0].url.selectionKey : nil }
    }
    private func apply(_ r: IconSelectionResult) { setSelection(r.selected, anchor: r.anchor, lead: r.lead) }

    private func click(_ item: FileItem, _ mods: NSEvent.ModifierFlags) {
        activate(); focused = true
        let items = pane.displayed
        let map = indexMap(items)
        guard let i = map[item.url.selectionKey] else { return }
        let command = mods.contains(.command), shift = mods.contains(.shift)
        let r = IconSelection.click(i, command: command, shift: shift, current: (command || shift) ? selectedIndices(items) : [],
                                    anchor: anchorKey.flatMap { map[$0] })
        apply(r)
    }

    // MARK: 键盘

    private func handleKey(_ press: KeyPress, _ lay: IconGridLayout, _ proxy: ScrollViewProxy) -> KeyPress.Result {
        let m = press.modifiers
        // ⌘ / ⌥ / ⌃ 组合是菜单快捷键（⌘↓ 打开、⌘A 全选、⌘⌫ 删除…），交还给菜单
        if m.contains(.command) || m.contains(.option) || m.contains(.control) { return .ignored }
        guard s.editingRename == nil else { return .ignored }
        let items = pane.displayed
        let shift = m.contains(.shift)
        let dir: GridDirection?
        switch press.key {
        case .leftArrow: dir = .left
        case .rightArrow: dir = .right
        case .upArrow: dir = .up
        case .downArrow: dir = .down
        default: dir = nil
        }
        if let dir {
            guard !items.isEmpty else { return .handled }
            activate()
            let map = indexMap(items)
            let r = IconSelection.move(dir, shift: shift, current: selectedIndices(items), anchor: anchorKey.flatMap { map[$0] },
                                       lead: leadKey.flatMap { map[$0] }, layout: lay, count: items.count)
            apply(r)
            if let lead = r.lead, items.indices.contains(lead) { proxy.scrollTo(items[lead].id) }   // 不给锚点 = 最小滚动，只在看不见时才动
            return .handled
        }
        // Return / F2 / 空格 / Esc：与列表视图同一套「使用习惯」（见 IconKeys）
        guard let action = IconKeys.action(press.key.character, returnKey: Habits.returnKey, searchEngaged: pane.search.isEngaged) else { return .ignored }
        switch action {
        case .rename:   // 只对单个选中项（多选时什么都不做，免得随机改其中一个，与列表一致）
            let sel = pane.selectedItems
            if sel.count == 1, s.activePane === pane { s.startRename(sel[0]) }
        case .open:
            activate(); s.openSelection()
        case .quickLook:
            let urls = pane.selectedItems.map(\.url)
            if !urls.isEmpty { QuickLook.toggle(urls) }
        case .exitSearch:
            activate(); pane.search.exit()
        }
        return .handled
    }

    // MARK: 框选

    private func rubberBand(_ lay: IconGridLayout) -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .named("iconGrid"))
            .onChanged { v in
                let items = pane.displayed
                if rubber == nil {
                    // 从格子上起手的是拖出文件（格子自己处理），只有从空白处起手才是框选
                    guard lay.index(at: v.startLocation, count: items.count) == nil else { return }
                    activate(); focused = true
                    let mods = NSEvent.modifierFlags
                    rubberAdditive = mods.contains(.command) || mods.contains(.shift)
                    rubberBase = rubberAdditive ? selectedIndices(items) : []
                }
                let rect = CGRect(x: min(v.startLocation.x, v.location.x), y: min(v.startLocation.y, v.location.y),
                                  width: abs(v.location.x - v.startLocation.x), height: abs(v.location.y - v.startLocation.y))
                rubber = rect
                let hits = lay.indices(in: rect, count: items.count)
                setSelection(IconSelection.rubber(base: rubberBase, hits: hits, additive: rubberAdditive), anchor: hits.first, lead: hits.last)
            }
            .onEnded { _ in rubber = nil }
    }
}

/// 图标视图拖出：多选时带上全部选中项（SwiftUI 的 onDrag 一次只能带一个 NSItemProvider），
/// 所以自己起 AppKit 的拖拽会话，每个选中项一条 pasteboard item（访达、其他 App、本 App 的窗格 / 文件夹格都认）。
@MainActor
final class IconDragSource: NSObject, NSDraggingSource {
    static let shared = IconDragSource()
    private(set) static var active = false

    func begin(urls: [URL]) {
        guard !Self.active, !urls.isEmpty, let view = NSApp.keyWindow?.contentView, let event = NSApp.currentEvent else { return }
        let origin = view.convert(event.locationInWindow, from: nil)
        let items = urls.prefix(12).enumerated().map { i, u -> NSDraggingItem in
            let item = NSDraggingItem(pasteboardWriter: u as NSURL)
            let icon = NSWorkspace.shared.icon(forFile: u.path)
            let off = CGFloat(i) * 4   // 多个图标错开叠放，一眼看出拖的是一摞
            item.setDraggingFrame(NSRect(x: origin.x - 24 + off, y: origin.y - 24 - off, width: 48, height: 48), contents: icon)
            return item
        }
        Self.active = true
        view.beginDraggingSession(with: items, event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { [.copy, .move] }
    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) { Self.active = false }
}

struct IconCell: View {
    @Environment(BrowserState.self) private var s
    let item: FileItem
    let pane: PaneState
    let layout: IconGridLayout
    let onClick: (FileItem, NSEvent.ModifierFlags) -> Void
    @State private var dropTargeted = false
    var selected: Bool { pane.selection.contains(item.url) }
    var renaming: Bool { s.activePane === pane && s.editingRename?.selectionKey == item.url.selectionKey }   // 按路径键比：新建 / 改名给的文件夹 URL 没有结尾斜杠
    var body: some View {
        @Bindable var s = s
        VStack(spacing: 6) {
            Thumb(url: item.url, size: s.iconSize, isDir: item.isDir, isPackage: item.isPackage, isLink: item.isLink)
            if renaming {
                IconRenameField(text: $s.renameText, name: item.name, isDir: item.isDir,
                                onCommit: { s.commitRename() }, onCancel: { s.editingRename = nil })
                    .frame(height: 22)
            } else {
                Text(item.name).font(.caption).lineLimit(2).multilineTextAlignment(.center).opacity(item.isHidden ? 0.5 : 1)
                    .frame(maxWidth: .infinity)
            }
            if !item.tags.isEmpty { TagDots(tags: item.tags) }
        }
        .padding(6)
        .frame(width: layout.cellWidth, height: layout.cellHeight, alignment: .top)
        .background(selected ? Color.accentColor.opacity(0.2) : .clear)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        // 拖入文件夹格时高亮（只有文件夹格接收；其余格的拖入落到当前文件夹）
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.accentColor, lineWidth: 2).opacity(dropTargeted && item.isDir ? 1 : 0))
        .contentShape(Rectangle())
        // 单击立刻选中，不等双击间隔（单击 + 双击两个 onTapGesture 叠着写，单击会被压到双击间隔之后才触发，选中有体感延迟）
        .onTapGesture { onClick(item, NSEvent.modifierFlags) }
        .simultaneousGesture(TapGesture(count: 2).onEnded { s.activeIndex = s.indexOf(pane); s.open(item) })
        .fileContext(item, pane: pane)
        .simultaneousGesture(DragGesture(minimumDistance: 6).onChanged { _ in startDrag() })
        .dropDestination(for: URL.self) { urls, _ in
            let op = TransferOp.fromModifiers(NSEvent.modifierFlags)
            s.acceptDrop(into: item.isDir ? item.navigationURL : pane.current, urls: urls, pasteboard: NSPasteboard(name: .drag), operation: op)
            return true
        } isTargeted: { dropTargeted = $0 }
    }
    /// 拖动：被拖的格子已在选区里 → 整个选区一起拖；否则先选中这一格再拖（访达行为）
    private func startDrag() {
        guard !IconDragSource.active else { return }
        if !selected { pane.selection = [item.url] }
        let urls = pane.displayed.filter { pane.selection.contains($0.url) }.map(\.url)
        IconDragSource.shared.begin(urls: urls)
    }
}

/// 图标视图里的重命名框：出现即聚焦并只选主名（扩展名不选），Return 提交，Esc 取消，点别处提交；
/// 中文输入法组字时的 Return 只上屏。原来的 SwiftUI TextField 不自动聚焦、没有 Esc。
struct IconRenameField: NSViewRepresentable {
    @Binding var text: String
    let name: String
    let isDir: Bool
    let onCommit: () -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let f = NSTextField(string: text)
        f.delegate = context.coordinator
        f.alignment = .center
        f.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        f.bezelStyle = .roundedBezel
        f.focusRingType = .exterior
        f.lineBreakMode = .byTruncatingMiddle
        f.cell?.isScrollable = true
        DispatchQueue.main.async {
            guard let w = f.window else { return }
            w.makeFirstResponder(f)
            f.currentEditor()?.selectedRange = RenameRules.mainNameRange(name: f.stringValue, isDir: isDir)
        }
        return f
    }
    func updateNSView(_ f: NSTextField, context: Context) {
        context.coordinator.parent = self
        if f.currentEditor() == nil, f.stringValue != text { f.stringValue = text }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: IconRenameField
        private var finished = false   // 提交 / 取消只算一次（Return 之后控件失焦还会再来一个结束通知）
        init(_ p: IconRenameField) { parent = p }

        func controlTextDidChange(_ n: Notification) {
            if let f = n.object as? NSTextField { parent.text = f.stringValue }
        }
        func controlTextDidEndEditing(_ n: Notification) {
            guard !finished else { return }
            finished = true
            if let f = n.object as? NSTextField { parent.text = f.stringValue }
            parent.onCommit()
        }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
            if sel == #selector(NSResponder.cancelOperation(_:)) {
                guard !finished else { return true }
                finished = true
                parent.onCancel()
                return true
            }
            if sel == #selector(NSResponder.insertNewline(_:)) {
                if textView.hasMarkedText() { textView.unmarkText(); return true }
                guard !finished else { return true }
                finished = true
                parent.text = textView.string
                parent.onCommit()
                return true
            }
            return false
        }
    }
}
