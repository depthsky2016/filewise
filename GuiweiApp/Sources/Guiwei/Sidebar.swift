import SwiftUI
import AppKit
import UniformTypeIdentifiers
import FilewiseCore

// 侧栏当前的拖放落点（高亮 / 插入线用）。行 id 形如 "fav:/Users/x/Downloads"，同一路径出现在两个区也不会串。
enum SidebarDropSpot: Equatable {
    case into(String)
    case before(String)
    case after(String)
    case favoritesHeader
}

struct Sidebar: View {
    @Environment(BrowserState.self) private var s
    @State private var store = Store.shared
    @State private var collaboration = CollaborationStore.shared
    @AppStorage("showAICollaboration") private var showAICollaboration = false   // 与设置「显示 AI 协作（实验性）」同一开关：关着就不出现协作分区
    @State private var model = SidebarModel()
    @State private var spot: SidebarDropSpot?
    // 键盘（D 线）：点过侧栏的某一行后侧栏拿到键盘焦点，↑↓ 走行、Return 前往、Tab / Esc 回到文件列表
    @State private var kbRow: String?
    @State private var kbFocused = false
    @State private var focusTick = 0

    var body: some View {
        List {
            favoritesSection
            recentsSection
            if showAICollaboration { collaborationSection }
            cloudSection
            locationsSection
            tagsSection
            Section {
                SidebarFolderRow(id: "trash", url: trashURL, title: L("废纸篓"), icon: "trash", acceptsDrops: false, spot: $spot)
            }
        }
        .listStyle(.sidebar)
        .frame(minWidth: 200)
        .background(SidebarKeyCatcher(focusTick: focusTick, onFocusChange: { kbFocused = $0 }, onKey: handleKey))
        .environment(\.sidebarKeyboardRow, kbFocused ? kbRow : nil)
        .environment(\.sidebarRowClicked, { id in kbRow = id; focusTick += 1 })
        // 缓存刷新：出现时一次，之后每 30 秒一次；卷挂载 / 卸载、导航（最近列表变了）、收藏变了立刻再来。
        // 全在后台线程算，body 只读 model 里的缓存（见 SidebarModel）。
        .task {
            while !Task.isCancelled {
                refreshModel()
                try? await Task.sleep(for: .seconds(30))
            }
        }
        .onChange(of: s.volumes) { refreshModel() }
        .onChange(of: s.current) { refreshModel() }
        .onChange(of: store.favorites) { refreshModel() }
    }

    private func refreshModel() { model.refresh(store: store, volumes: s.volumes) }

    // MARK: 收藏（置顶已并入；可拖入、可拖动排序、可移除）
    private var favoritesSection: some View {
        Section(isExpanded: expanded(.favorites)) {
            ForEach(Array(store.favorites.enumerated()), id: \.element) { idx, path in
                let u = URL(fileURLWithPath: path, isDirectory: true)
                SidebarFolderRow(id: "fav:" + path, url: u, title: displayName(u), icon: locIcon(u),
                                 favoriteIndex: idx, dimmed: model.isMissing(path), draggable: true, spot: $spot, menu: {
                    Button(L("从收藏移除")) { store.removeFavorite(u) }
                    Button(L("在访达中显示")) { s.reveal([u]) }
                })
            }
        } header: {
            // 拖文件夹到「收藏」标题上 = 加到最前；收藏被删光后这里是唯一的拖入口
            Text(L("收藏"))
                .padding(.vertical, 2)
                .background(spot == .favoritesHeader ? Color.accentColor.opacity(0.25) : Color.clear)
                .onDrop(of: [.fileURL, SidebarDrag.favoriteType], delegate: FavoritesHeaderDropDelegate(store: store, spot: $spot))
        }
    }

    @ViewBuilder private var recentsSection: some View {
        if !model.recents.isEmpty {
            Section(isExpanded: expanded(.recents)) {
                ForEach(model.recents, id: \.self) { u in
                    SidebarFolderRow(id: "rec:" + u.path, url: u, title: displayName(u), icon: "clock", spot: $spot, menu: {
                        Button(L("添加到收藏")) { store.addFavorite(u) }
                        Button(L("在访达中显示")) { s.reveal([u]) }
                    })
                }
            } header: { Text(L("最近")) }
        }
    }

    private var collaborationSection: some View {
        Section(isExpanded: expanded(.collab)) {
            Button { collaboration.addCurrentFolder(s.current) } label: {
                Label(L("将当前文件夹授权给协作"), systemImage: "person.2.badge.gearshape")
            }.buttonStyle(.plain)
            ForEach(collaboration.workspaces, id: \.id) { workspace in
                Button { kbRow = "collab:" + workspace.id; focusTick += 1; s.navigate(to: workspace.url) } label: {
                    Label(workspace.name, systemImage: "folder.badge.person.crop")
                }.buttonStyle(.plain)
                .modifier(SidebarKeyboardHighlight(id: "collab:" + workspace.id))
                .contextMenu { Button(L("移除授权"), role: .destructive) { collaboration.remove(workspace) } }
            }
        } header: { Text(L("协作工作区")) }
    }

    @ViewBuilder private var cloudSection: some View {
        if model.iCloud != nil || !model.cloudDrives.isEmpty {
            Section(isExpanded: expanded(.cloud)) {
                if let ic = model.iCloud {
                    SidebarFolderRow(id: "icloud", url: ic, title: L("iCloud 云盘"), icon: "icloud", spot: $spot)
                }
                ForEach(model.cloudDrives, id: \.self) { u in
                    SidebarFolderRow(id: "cloud:" + u.path, url: u, title: cloudDriveName(u), icon: "cloud", spot: $spot, menu: {
                        Button(L("在访达中显示")) { s.reveal([u]) }
                    })
                }
            } header: { Text(L("云盘")) }
        }
    }

    /// 能不能推出：启动盘和内置的固定分区不能（以前每个卷都带推出按钮，点系统盘只会得到一条报错）。
    static func canEject(_ volume: URL) -> Bool {
        if volume.path == "/" { return false }
        let v = try? volume.resourceValues(forKeys: [.volumeIsEjectableKey, .volumeIsRemovableKey, .volumeIsInternalKey, .volumeIsLocalKey])
        if v?.volumeIsEjectable == true || v?.volumeIsRemovable == true { return true }
        if v?.volumeIsLocal == false { return true }          // 网络卷：断开连接
        return v?.volumeIsInternal != true                    // 外置硬盘（不报 ejectable 的也有）
    }

    private var locationsSection: some View {
        Section(isExpanded: expanded(.locations)) {
            Button { s.showConnectServer = true } label: { Label(L("连接服务器…"), systemImage: "network") }
                .buttonStyle(.plain)
            ForEach(s.volumes, id: \.self) { v in
                let name = volumeDisplayName(path: v.path, connectedHosts: s.connectedServerHosts,
                                             systemVolumeName: model.volumeName(v), fallback: displayName(v))
                SidebarFolderRow(id: "vol:" + v.path, url: v, title: name, icon: Self.canEject(v) ? "externaldrive" : "internaldrive", spot: $spot, trailing: {
                    if Self.canEject(v) {
                        Button { s.ejectVolume(v) } label: { Image(systemName: "eject") }
                            .buttonStyle(.plain).help(L("推出 %@", model.volumeName(v) ?? name))
                    }
                })
            }
        } header: { Text(L("位置")) }
    }

    @ViewBuilder private var tagsSection: some View {
        if !s.tagsInUse.isEmpty {
            Section(isExpanded: expanded(.tags)) {
                ForEach(s.tagsInUse, id: \.self) { t in
                    Button { kbRow = "tag:" + t; focusTick += 1; s.tagFilter = (s.tagFilter == t ? nil : t) } label: {
                        HStack {
                            Circle().fill(tagColor(t)).frame(width: 10, height: 10)
                            Text(tagDisplay(t))
                            Spacer()
                            if s.tagFilter == t { Image(systemName: "checkmark").font(.caption) }
                        }
                    }.buttonStyle(.plain)
                    .modifier(SidebarKeyboardHighlight(id: "tag:" + t))
                }
            } header: { Text(L("标签")) }
        }
    }

    // MARK: 折叠与键盘（D 线）

    /// 分区展开状态：折叠的记在 Store（sidebar.json），重启保持
    private func expanded(_ section: SidebarSection) -> Binding<Bool> {
        Binding(get: { !store.isSidebarSectionCollapsed(section.rawValue) },
                set: { store.setSidebarSection(section.rawValue, collapsed: !$0) })
    }

    /// 当前可用键盘走到的行（与界面同序，折叠的分区不在内）
    private var navEntries: [SidebarNavEntry] {
        let all = SidebarNav.entries(favorites: store.favorites, recents: model.recents,
                                     collab: showAICollaboration ? collaboration.workspaces.map { (id: $0.id, url: $0.url) } : [],
                                     iCloud: model.iCloud, cloudDrives: model.cloudDrives, volumes: s.volumes,
                                     tags: s.tagsInUse, trash: trashURL)
        return SidebarNav.visible(all, collapsed: store.collapsedSidebarSections)
    }

    private func handleKey(_ key: SidebarKey) -> Bool {
        let entries = navEntries
        switch key {
        case .up, .down:
            kbRow = SidebarNav.move(from: kbRow, by: key == .up ? -1 : 1, in: entries, current: s.current)
        case .activate:
            guard let id = kbRow, let e = entries.first(where: { $0.id == id }) else { return false }
            switch e.target {
            case .tag(let t): s.tagFilter = (s.tagFilter == t ? nil : t)
            case .folder(let u):
                if id.hasPrefix("fav:"), model.isMissing(u.path) { s.status = L("「%@」不可用：文件夹不存在，或所在磁盘未挂载", displayName(u)) }
                else { s.navigate(to: u) }
            }
        case .leave:
            if let t = PaneTableRegistry.table(for: s.activePane.id), let w = t.window { w.makeFirstResponder(t) }
        }
        return true
    }
}

// MARK: - 侧栏键盘（D 线）

enum SidebarKey: Equatable { case up, down, activate, leave }

private struct SidebarKeyboardRowKey: EnvironmentKey { static var defaultValue: String? { nil } }
private struct SidebarRowClickedKey: EnvironmentKey { static var defaultValue: (String) -> Void { { _ in } } }
extension EnvironmentValues {
    /// 侧栏有键盘焦点时，键盘光标所在行的 id；没焦点 = nil
    var sidebarKeyboardRow: String? {
        get { self[SidebarKeyboardRowKey.self] }
        set { self[SidebarKeyboardRowKey.self] = newValue }
    }
    /// 侧栏某一行被点了：键盘光标落到这一行，侧栏拿到键盘焦点
    var sidebarRowClicked: (String) -> Void {
        get { self[SidebarRowClickedKey.self] }
        set { self[SidebarRowClickedKey.self] = newValue }
    }
}

/// 键盘光标所在行的描边（侧栏有焦点才画）
struct SidebarKeyboardHighlight: ViewModifier {
    @Environment(\.sidebarKeyboardRow) private var kbRow
    let id: String
    func body(content: Content) -> some View {
        content.overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.accentColor, lineWidth: kbRow == id ? 2 : 0))
    }
}

/// 侧栏的键盘接收器：藏在列表背后的 AppKit 视图。SwiftUI 的 onKeyPress 碰上 List 自己的方向键处理并不可靠，
/// 这里和地址栏一样在 AppKit 层拦键（↑↓ / Return / Tab / Esc），其余键原样往上传。
struct SidebarKeyCatcher: NSViewRepresentable {
    let focusTick: Int
    let onFocusChange: (Bool) -> Void
    let onKey: (SidebarKey) -> Bool

    func makeNSView(context: Context) -> SidebarKeyView {
        let v = SidebarKeyView()
        v.lastTick = focusTick
        v.onFocusChange = onFocusChange; v.onKey = onKey
        return v
    }
    func updateNSView(_ v: SidebarKeyView, context: Context) {
        v.onFocusChange = onFocusChange; v.onKey = onKey
        guard focusTick != v.lastTick else { return }
        v.lastTick = focusTick
        DispatchQueue.main.async { [weak v] in   // 别在 SwiftUI 更新过程中改第一响应者
            guard let v, let w = v.window else { return }
            w.makeFirstResponder(v)
        }
    }
}

final class SidebarKeyView: NSView {
    var lastTick = 0
    var onFocusChange: ((Bool) -> Void)?
    var onKey: ((SidebarKey) -> Bool)?

    override var acceptsFirstResponder: Bool { true }
    override func becomeFirstResponder() -> Bool { notify(true); return true }
    override func resignFirstResponder() -> Bool { notify(false); return true }
    private func notify(_ on: Bool) {
        let cb = onFocusChange
        DispatchQueue.main.async { cb?(on) }   // 失焦可能发生在 SwiftUI 更新过程中（视图被移除），改状态挪到下一轮
    }

    /// 键 → 动作（纯函数，可测）。方向键自带 numericPad / function 标记，不算修饰键。
    static func key(for keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> SidebarKey? {
        let mods = modifiers.intersection(.deviceIndependentFlagsMask).subtracting([.numericPad, .function])
        switch keyCode {
        case 126 where mods.isEmpty: return .up
        case 125 where mods.isEmpty: return .down
        case 36 where mods.isEmpty, 76 where mods.isEmpty: return .activate
        case 48 where mods.isEmpty || mods == .shift, 53 where mods.isEmpty: return .leave
        default: return nil
        }
    }

    override func keyDown(with event: NSEvent) {
        if let k = Self.key(for: event.keyCode, modifiers: event.modifierFlags), onKey?(k) == true { return }
        super.keyDown(with: event)
    }
}

// 云盘目录名去掉「-账号」后缀，只留服务名（OneDrive-个人→OneDrive、坚果云-xx@x→坚果云、GoogleDrive-xx→Google Drive）
func cloudDriveName(_ u: URL) -> String {
    var n = u.lastPathComponent
    if let dash = n.firstIndex(of: "-") { n = String(n[..<dash]) }
    return n == "GoogleDrive" ? "Google Drive" : n
}

// MARK: - 一行文件夹条目

/// 侧栏里的文件夹条目（收藏 / 最近 / 云盘 / 位置 / 废纸篓）：点击前往、当前位置高亮、拖放目标。
/// 用 onTapGesture 而不是 Button：Button 会吞掉鼠标按下，和 onDrag（收藏拖动排序）抢手势。
struct SidebarFolderRow<MenuContent: View, TrailingContent: View>: View {
    @Environment(BrowserState.self) private var s
    @Environment(\.sidebarRowClicked) private var rowClicked
    let id: String
    let url: URL
    let title: String
    let icon: String
    var favoriteIndex: Int? = nil
    var dimmed = false
    var acceptsDrops = true
    var draggable = false
    @Binding var spot: SidebarDropSpot?
    let menu: MenuContent
    let trailing: TrailingContent

    init(id: String, url: URL, title: String, icon: String, favoriteIndex: Int? = nil, dimmed: Bool = false,
         acceptsDrops: Bool = true, draggable: Bool = false, spot: Binding<SidebarDropSpot?>,
         @ViewBuilder menu: () -> MenuContent, @ViewBuilder trailing: () -> TrailingContent) {
        self.id = id; self.url = url; self.title = title; self.icon = icon; self.favoriteIndex = favoriteIndex
        self.dimmed = dimmed; self.acceptsDrops = acceptsDrops; self.draggable = draggable
        self._spot = spot; self.menu = menu(); self.trailing = trailing()
    }

    // 纯字符串比较（URL.path 本身不带结尾斜杠）：body 里不做任何文件系统访问；
    // 窗格的 current 和收藏路径入库前都已标准化过。
    private var isCurrent: Bool { url.path == s.current.path }

    var body: some View {
        let hot = spot == .into(id)
        HStack(spacing: 6) {
            Label { Text(title).lineLimit(1) } icon: { Image(systemName: icon) }
            Spacer(minLength: 0)
            trailing
        }
        .padding(.horizontal, 6)
        .frame(height: SidebarMetrics.rowHeight)
        .frame(maxWidth: .infinity, alignment: .leading)
        .opacity(dimmed ? 0.45 : 1)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(hot ? Color.accentColor.opacity(0.32) : (isCurrent ? Color.accentColor.opacity(0.20) : Color.clear))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.accentColor, lineWidth: hot ? 1.5 : 0))
        )
        .modifier(SidebarKeyboardHighlight(id: id))
        .overlay(alignment: .top) { if spot == .before(id) { insertionLine } }
        .overlay(alignment: .bottom) { if spot == .after(id) { insertionLine } }
        .contentShape(Rectangle())
        .onTapGesture {
            rowClicked(id)   // 点过的行 = 键盘光标所在行，侧栏拿到键盘焦点（D 线）
            if dimmed { s.status = L("「%@」不可用：文件夹不存在，或所在磁盘未挂载", title) }
            else { s.navigate(to: url) }
        }
        .contextMenu { menu }
        .modifier(SidebarRowDrag(url: draggable ? url : nil))
        // 收藏排序的私有拖拽类型只有收藏行接收；最近 / 云盘 / 位置 / 废纸篓行连它的存在都看不到
        .onDrop(of: acceptsDrops ? (favoriteIndex != nil ? [UTType.fileURL, SidebarDrag.favoriteType] : [UTType.fileURL]) : [],
                delegate: SidebarRowDropDelegate(
            state: s, store: Store.shared, rowID: id, url: url, favoriteIndex: favoriteIndex, spot: $spot))
        .listRowInsets(EdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8))
        .accessibilityAddTraits(.isButton)
    }

    private var insertionLine: some View { Capsule().fill(Color.accentColor).frame(height: 2) }
}

extension SidebarFolderRow where MenuContent == EmptyView {
    init(id: String, url: URL, title: String, icon: String, favoriteIndex: Int? = nil, dimmed: Bool = false,
         acceptsDrops: Bool = true, draggable: Bool = false, spot: Binding<SidebarDropSpot?>,
         @ViewBuilder trailing: () -> TrailingContent) {
        self.init(id: id, url: url, title: title, icon: icon, favoriteIndex: favoriteIndex, dimmed: dimmed,
                  acceptsDrops: acceptsDrops, draggable: draggable, spot: spot, menu: { EmptyView() }, trailing: trailing)
    }
}
extension SidebarFolderRow where TrailingContent == EmptyView {
    init(id: String, url: URL, title: String, icon: String, favoriteIndex: Int? = nil, dimmed: Bool = false,
         acceptsDrops: Bool = true, draggable: Bool = false, spot: Binding<SidebarDropSpot?>,
         @ViewBuilder menu: () -> MenuContent) {
        self.init(id: id, url: url, title: title, icon: icon, favoriteIndex: favoriteIndex, dimmed: dimmed,
                  acceptsDrops: acceptsDrops, draggable: draggable, spot: spot, menu: menu, trailing: { EmptyView() })
    }
}
extension SidebarFolderRow where MenuContent == EmptyView, TrailingContent == EmptyView {
    init(id: String, url: URL, title: String, icon: String, favoriteIndex: Int? = nil, dimmed: Bool = false,
         acceptsDrops: Bool = true, draggable: Bool = false, spot: Binding<SidebarDropSpot?>) {
        self.init(id: id, url: url, title: title, icon: icon, favoriteIndex: favoriteIndex, dimmed: dimmed,
                  acceptsDrops: acceptsDrops, draggable: draggable, spot: spot, menu: { EmptyView() }, trailing: { EmptyView() })
    }
}

/// 收藏行可拖：拖到别的收藏行的空隙 = 排序。
/// 载荷是私有类型（SidebarDrag.favoriteType），不带文件 URL：列表、面包屑、图标视图、侧栏其他行都只认文件 URL，
/// 手一偏落到它们上面什么都不会发生，不会把真实文件夹移走。
private struct SidebarRowDrag: ViewModifier {
    let url: URL?
    func body(content: Content) -> some View {
        if let url {
            content.onDrag {
                MainActor.assumeIsolated { SidebarDrag.draggingFavoritePath = url.path }
                return SidebarDrag.favoriteProvider(path: url.path)
            }
        } else { content }
    }
}

// MARK: - 拖放

enum SidebarDrag {
    /// 收藏排序拖拽的私有类型。只在本进程内可见（NSItemProvider 的 .ownProcess），访达等别的 App 看不到。
    static let favoriteType = UTType(exportedAs: "fyi.filewise.sidebar-favorite", conformingTo: .data)

    /// 正在被拖动排序的收藏路径（拖拽开始时记下；私有类型的载荷只能异步取，hover / 落下时同步需要它）。
    @MainActor static var draggingFavoritePath: String?

    /// 收藏行的拖拽载荷：只登记私有类型，没有 public.file-url。
    static func favoriteProvider(path: String) -> NSItemProvider {
        let provider = NSItemProvider()
        let data = Data(path.utf8)
        provider.registerDataRepresentation(forTypeIdentifier: favoriteType.identifier, visibility: .ownProcess) { done in
            done(data, nil); return nil
        }
        return provider
    }

    /// 拖放进行中，同步从拖拽剪贴板读出被拖的文件 URL（DropInfo 只能异步取，hover 时来不及）。
    static func urls() -> [URL] {
        (NSPasteboard(name: .drag).readObjects(forClasses: [NSURL.self],
                                               options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }

    // hover 每次鼠标移动都会问一遍「是不是全是文件夹」，同一批 URL 只探一次
    @MainActor private static var probed: (urls: [URL], allFolders: Bool) = ([], false)
    @MainActor static func allFolders(_ urls: [URL]) -> Bool {
        guard !urls.isEmpty else { return false }
        if probed.urls == urls { return probed.allFolders }
        let all = urls.allSatisfy { (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true }
        probed = (urls, all)
        return all
    }

    /// 从 NSItemProvider 异步取文件 URL（拖拽剪贴板读不到时的兜底）
    static func loadFileURL(_ p: NSItemProvider) async -> URL? {
        await withCheckedContinuation { cont in
            p.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                if let d = item as? Data { cont.resume(returning: URL(dataRepresentation: d, relativeTo: nil)) }
                else if let u = item as? URL { cont.resume(returning: u) }
                else { cont.resume(returning: nil) }
            }
        }
    }
}

/// 「移入某个文件夹」时侧栏显示的光标，和实际执行的操作同一套规则（DropRules / TransferOp）：
/// ⌥ 拷贝、⌘ 移动，都不按则同卷移动、跨卷拷贝；来源本来就在目标里 = 不可放。被拖的东西还读不到时保守显示移动。
func sidebarIntoOperation(modifiers: NSEvent.ModifierFlags, sources: [URL], destination: URL) -> DropOperation {
    guard !sources.isEmpty else { return .move }
    let op = DropRules.dragOperation(modifiers: modifiers, sources: sources, destination: destination)
    if op == .copy { return .copy }
    if op == .move { return .move }
    return .forbidden
}

/// 一行的拖放：落点三分（见 sidebarDropZone）。
struct SidebarRowDropDelegate: DropDelegate {
    let state: BrowserState
    let store: Store
    let rowID: String
    let url: URL
    let favoriteIndex: Int?
    @Binding var spot: SidebarDropSpot?

    /// 综合「被拖的是什么」和「落在行的哪个位置」定落点。urls 为空（还读不到）时保守地当作移入。
    @MainActor private func zone(_ urls: [URL], y: CGFloat) -> SidebarDropZone {
        let favs = Set(store.favorites)
        let reordering = !urls.isEmpty && urls.allSatisfy { favs.contains($0.standardizedFileURL.path) }
        return sidebarDropZone(y: y, height: SidebarMetrics.rowHeight, isFavoriteRow: favoriteIndex != nil,
                               foldersOnly: SidebarDrag.allFolders(urls), reordering: reordering)
    }

    private func isReorder(_ info: DropInfo) -> Bool { info.hasItemsConforming(to: [SidebarDrag.favoriteType]) }

    func validateDrop(info: DropInfo) -> Bool {
        // 收藏排序只在收藏行之间有意义；落到别的行一律拒收
        if isReorder(info) { return favoriteIndex != nil }
        return info.hasItemsConforming(to: [.fileURL])
    }

    func dropEntered(info: DropInfo) { _ = dropUpdated(info: info) }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        if isReorder(info) {
            guard let z = sidebarReorderZone(y: info.location.y, height: SidebarMetrics.rowHeight, isFavoriteRow: favoriteIndex != nil) else {
                if spot != nil { spot = nil }
                return DropProposal(operation: .forbidden)
            }
            let next: SidebarDropSpot = z == .before ? .before(rowID) : .after(rowID)
            if spot != next { spot = next }
            return DropProposal(operation: .move)
        }
        let urls = SidebarDrag.urls()
        let z = MainActor.assumeIsolated { zone(urls, y: info.location.y) }
        let next: SidebarDropSpot = z == .before ? .before(rowID) : (z == .after ? .after(rowID) : .into(rowID))
        // 光标与实际操作一致：移入走和列表 / 面包屑同一套规则（⌥ 拷贝、⌘ 移动，其余同卷移动、跨卷拷贝，来源已在目标里 = 不可放）；
        // 加入收藏用「拷贝」光标（带 +）
        // 带文件承诺的（照片 / 邮件……）移入走承诺 = 拷贝，光标照实显示
        let op: DropOperation = z == .into
            ? (MainActor.assumeIsolated { FilePromiseIntake.dragHasPromises() } ? .copy
               : sidebarIntoOperation(modifiers: NSEvent.modifierFlags, sources: urls, destination: url))
            : .copy
        let hotSpot: SidebarDropSpot? = op == .forbidden ? nil : next
        if spot != hotSpot { spot = hotSpot }
        return DropProposal(operation: op)
    }

    func dropExited(info: DropInfo) {
        if spot == .into(rowID) || spot == .before(rowID) || spot == .after(rowID) { spot = nil }
    }

    func performDrop(info: DropInfo) -> Bool {
        let y = info.location.y
        spot = nil
        if isReorder(info) {
            let path = MainActor.assumeIsolated { () -> String? in defer { SidebarDrag.draggingFavoritePath = nil }; return SidebarDrag.draggingFavoritePath }
            guard let path, let z = sidebarReorderZone(y: y, height: SidebarMetrics.rowHeight, isFavoriteRow: favoriteIndex != nil) else { return false }
            let target = (favoriteIndex ?? store.favorites.count) + (z == .after ? 1 : 0)
            MainActor.assumeIsolated { store.insertFavorites([URL(fileURLWithPath: path, isDirectory: true)], at: target) }
            return true
        }
        let urls = SidebarDrag.urls()
        let op = TransferOp.fromModifiers(NSEvent.modifierFlags)
        // 承诺要在松手这一刻同步读；移入时有承诺就走承诺，见 acceptDrop
        let promises: [PromisedFileSource] = FilePromiseIntake.dragPromises()
        if !urls.isEmpty || !promises.isEmpty {
            MainActor.assumeIsolated { apply(urls, y: y, promises: promises, operation: op) }
            return true
        }
        let providers = info.itemProviders(for: [.fileURL])
        guard !providers.isEmpty else { return false }
        Task { @MainActor in
            var loaded: [URL] = []
            for p in providers { if let u = await SidebarDrag.loadFileURL(p) { loaded.append(u) } }
            if !loaded.isEmpty { apply(loaded, y: y, promises: [], operation: op) }   // 走到这里说明松手时没有承诺
        }
        return true
    }

    @MainActor private func apply(_ urls: [URL], y: CGFloat, promises: [PromisedFileSource], operation: TransferOp) {
        switch zone(urls, y: y) {
        case .into:
            state.acceptDrop(into: url, urls: urls, promises: promises, operation: operation)
        case .before:
            store.insertFavorites(urls, at: favoriteIndex ?? store.favorites.count)
        case .after:
            store.insertFavorites(urls, at: (favoriteIndex ?? store.favorites.count - 1) + 1)
        }
    }
}

/// 「收藏」标题：拖文件夹进来 = 加到最前。
struct FavoritesHeaderDropDelegate: DropDelegate {
    let store: Store
    @Binding var spot: SidebarDropSpot?

    func validateDrop(info: DropInfo) -> Bool { info.hasItemsConforming(to: [.fileURL, SidebarDrag.favoriteType]) }
    func dropEntered(info: DropInfo) { _ = dropUpdated(info: info) }
    func dropUpdated(info: DropInfo) -> DropProposal? {
        // 收藏条目拖到标题上 = 移到最前
        let ok = info.hasItemsConforming(to: [SidebarDrag.favoriteType]) || MainActor.assumeIsolated { SidebarDrag.allFolders(SidebarDrag.urls()) }
        let next: SidebarDropSpot? = ok ? .favoritesHeader : nil
        if spot != next { spot = next }
        return DropProposal(operation: ok ? .copy : .forbidden)
    }
    func dropExited(info: DropInfo) { if spot == .favoritesHeader { spot = nil } }
    func performDrop(info: DropInfo) -> Bool {
        spot = nil
        if info.hasItemsConforming(to: [SidebarDrag.favoriteType]) {
            let path = MainActor.assumeIsolated { () -> String? in defer { SidebarDrag.draggingFavoritePath = nil }; return SidebarDrag.draggingFavoritePath }
            guard let path else { return false }
            MainActor.assumeIsolated { store.insertFavorites([URL(fileURLWithPath: path, isDirectory: true)], at: 0) }
            return true
        }
        let urls = SidebarDrag.urls()
        guard MainActor.assumeIsolated({ SidebarDrag.allFolders(urls) }) else { return false }
        MainActor.assumeIsolated { store.insertFavorites(urls, at: 0) }
        return true
    }
}
