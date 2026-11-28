import Foundation
import Observation
import CoreGraphics
import FilewiseCore

// 侧栏数据缓存（审计 2.13 / 8.A）：
// 以前 Sidebar.body 每次重绘都对最近 / 置顶逐条 fileExists、对云盘列目录并逐项取资源值、对每个卷取卷名，
// 路径落在挂死的网络卷上时整个界面跟着卡住。现在这些都在后台线程算好，body 只读缓存。
// 刷新时机：侧栏出现、卷挂载 / 卸载、导航（最近列表变化）、收藏变化、以及每 30 秒一次（见 Sidebar）。

/// 一次后台扫描的结果。build 只读文件系统、不碰主线程状态，可在后台跑，也可单测。
struct SidebarSnapshot: Sendable, Equatable {
    var recents: [URL] = []
    var iCloud: URL?
    var cloudDrives: [URL] = []
    var existingFavorites: Set<String> = []
    var volumeNames: [String: String] = [:]

    static func build(favorites: [String], rankedRecents: [String], volumes: [URL],
                      home: URL, recentLimit: Int = 5) -> SidebarSnapshot {
        let fm = FileManager.default
        var snap = SidebarSnapshot()
        snap.existingFavorites = Set(favorites.filter { fm.fileExists(atPath: $0) })
        // rankedRecents 已按 frecency 排好；够数就停，不必把 300 条都探一遍
        for p in rankedRecents where snap.recents.count < recentLimit && fm.fileExists(atPath: p) {
            snap.recents.append(URL(fileURLWithPath: p, isDirectory: true))
        }
        let ic = home.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs")
        if fm.fileExists(atPath: ic.path) { snap.iCloud = ic }
        // 三方云盘（Dropbox / Google Drive / OneDrive / 坚果云 等）：现代 macOS 统一挂在 ~/Library/CloudStorage/*。
        // 排除「iCloud Drive」（已单列），其余目录直接作云盘入口，自动发现。
        let base = home.appendingPathComponent("Library/CloudStorage")
        if let items = try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
            snap.cloudDrives = items.filter {
                (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true && $0.lastPathComponent != "iCloud Drive"
            }.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        }
        for v in volumes {
            if let n = (try? v.resourceValues(forKeys: [.volumeNameKey]))?.volumeName { snap.volumeNames[v.path] = n }
        }
        return snap
    }
}

@MainActor
@Observable
final class SidebarModel {
    private(set) var snapshot = SidebarSnapshot()
    /// 第一份快照到手之前不把任何收藏判为「不存在」（否则启动瞬间整排收藏会闪成灰色）
    private(set) var loaded = false
    @ObservationIgnored private var refreshing = false
    @ObservationIgnored private var pending = false

    var recents: [URL] { snapshot.recents }
    var iCloud: URL? { snapshot.iCloud }
    var cloudDrives: [URL] { snapshot.cloudDrives }
    func isMissing(_ favoritePath: String) -> Bool { loaded && !snapshot.existingFavorites.contains(favoritePath) }
    func volumeName(_ v: URL) -> String? { snapshot.volumeNames[v.path] }

    /// 在后台重算快照。同一时刻只跑一个：网络卷挂死时后台任务会卡住，不能让每次触发再堆一个；
    /// 卡住期间又来的触发合并成「做完再来一轮」。
    func refresh(store: Store, volumes: [URL]) {
        guard !refreshing else { pending = true; return }
        refreshing = true
        let favorites = store.favorites
        let ranked = store.rankedRecentPaths()
        let home = FileManager.default.homeDirectoryForCurrentUser
        Task.detached(priority: .utility) {
            let snap = SidebarSnapshot.build(favorites: favorites, rankedRecents: ranked, volumes: volumes, home: home)
            await self.finishRefresh(snap, store: store, volumes: volumes)
        }
    }

    private func finishRefresh(_ snap: SidebarSnapshot, store: Store, volumes: [URL]) {
        if snapshot != snap { snapshot = snap }
        loaded = true
        refreshing = false
        if pending { pending = false; refresh(store: store, volumes: volumes) }
    }
}

// MARK: 侧栏拖放

enum SidebarMetrics {
    static let rowHeight: CGFloat = 28
}

/// 放在收藏行上的三种落点：上沿 / 下沿的空隙 = 加入收藏（插到那里），中间 = 把文件移入 / 拷入这个文件夹。
enum SidebarDropZone: Equatable { case before, into, after }

/// 落点判定（纯函数，可测）。
/// - isFavoriteRow：只有收藏行才有「空隙」语义；最近 / 云盘 / 位置 恒为 .into。
/// - foldersOnly：被拖的全是文件夹才可能加收藏；拖文件只能是 .into。
/// - reordering：被拖的全都已经在收藏里 = 在拖动排序。这时中间区不能是 .into：
///   否则想排序、手一偏就把真实文件夹（比如「下载」）物理移进了另一个收藏夹里。整行一分为二，上半 before、下半 after。
func sidebarDropZone(y: CGFloat, height: CGFloat, isFavoriteRow: Bool, foldersOnly: Bool, reordering: Bool) -> SidebarDropZone {
    guard isFavoriteRow, foldersOnly else { return .into }
    if reordering { return y < height / 2 ? .before : .after }
    let edge = height * 0.28
    if y < edge { return .before }
    if y > height - edge { return .after }
    return .into
}

/// 收藏条目拖动排序的落点（私有拖拽类型）：只有收藏行有意义，且永远是上半 before / 下半 after，绝不是 .into。
/// nil = 不接收（落在最近 / 云盘 / 位置 / 废纸篓行上什么都不发生，不会把真实文件夹移进别处）。
func sidebarReorderZone(y: CGFloat, height: CGFloat, isFavoriteRow: Bool) -> SidebarDropZone? {
    guard isFavoriteRow else { return nil }
    return y < height / 2 ? .before : .after
}

// MARK: 侧栏键盘与折叠（D 线）

/// 可折叠的侧栏分区（id 即落盘的值）
enum SidebarSection: String, CaseIterable {
    case favorites, recents, collab, cloud, locations, tags
}

enum SidebarNavTarget: Equatable {
    case folder(URL)
    case tag(String)
}

/// 侧栏里可用键盘走到的一行。section 为 nil = 不属于可折叠分区（废纸篓）。
struct SidebarNavEntry: Equatable {
    let id: String
    let section: SidebarSection?
    let target: SidebarNavTarget
}

/// 侧栏键盘导航的纯逻辑：行的顺序与界面一致，折叠的分区跳过。
enum SidebarNav {
    /// 按界面顺序排出所有可走到的行。行 id 与 SidebarFolderRow 的 id 一致（"fav:/路径"、"rec:/路径"……）。
    static func entries(favorites: [String], recents: [URL], collab: [(id: String, url: URL)], iCloud: URL?, cloudDrives: [URL],
                        volumes: [URL], tags: [String], trash: URL) -> [SidebarNavEntry] {
        var out: [SidebarNavEntry] = []
        out += favorites.map { SidebarNavEntry(id: "fav:" + $0, section: .favorites, target: .folder(URL(fileURLWithPath: $0, isDirectory: true))) }
        out += recents.map { SidebarNavEntry(id: "rec:" + $0.path, section: .recents, target: .folder($0)) }
        out += collab.map { SidebarNavEntry(id: "collab:" + $0.id, section: .collab, target: .folder($0.url)) }
        if let iCloud { out.append(SidebarNavEntry(id: "icloud", section: .cloud, target: .folder(iCloud))) }
        out += cloudDrives.map { SidebarNavEntry(id: "cloud:" + $0.path, section: .cloud, target: .folder($0)) }
        out += volumes.map { SidebarNavEntry(id: "vol:" + $0.path, section: .locations, target: .folder($0)) }
        out += tags.map { SidebarNavEntry(id: "tag:" + $0, section: .tags, target: .tag($0)) }
        out.append(SidebarNavEntry(id: "trash", section: nil, target: .folder(trash)))
        return out
    }

    static func visible(_ all: [SidebarNavEntry], collapsed: Set<String>) -> [SidebarNavEntry] {
        all.filter { e in e.section.map { !collapsed.contains($0.rawValue) } ?? true }
    }

    /// ↑↓：从 id 出发移动 delta 行，到头停住不绕回（访达同款）。id 不在可见行里（还没走过 / 所在分区刚被折叠）：
    /// 先落到当前文件夹对应的那一行，没有就是第一行（↓）/ 最后一行（↑）。
    static func move(from id: String?, by delta: Int, in entries: [SidebarNavEntry], current: URL?) -> String? {
        guard !entries.isEmpty else { return nil }
        if let id, let i = entries.firstIndex(where: { $0.id == id }) {
            return entries[min(max(0, i + delta), entries.count - 1)].id
        }
        if let current, let hit = entries.first(where: { $0.target == .folder(current) || folderKey($0) == current.selectionKey }) {
            return hit.id
        }
        return delta >= 0 ? entries.first?.id : entries.last?.id
    }

    private static func folderKey(_ e: SidebarNavEntry) -> String? {
        if case .folder(let u) = e.target { return u.selectionKey }
        return nil
    }
}
