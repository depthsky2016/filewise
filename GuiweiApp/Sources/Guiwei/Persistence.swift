import Foundation
import Observation
import FilewiseCore

// 本地留存层：常用(frecency)、收藏、会话恢复、每文件夹排序记忆。全部存 Application Support，纯本地。
@MainActor
@Observable
final class Store {
    static let shared = Store()

    struct Recent: Codable, Sendable { var path: String; var last: Date; var hits: Int }
    /// 会话。panes = 每个窗格当前标签的路径（旧版只有这一项，照常能读）；tabs / tabActive 是标签页（D 线）加的，
    /// 旧版本读到新文件时忽略这两项、按 panes 恢复，新版本读到旧文件时每个窗格一个标签。
    struct Session: Codable, Sendable {
        var panes: [String]; var layout: String; var active: Int
        var tabs: [[String]]? = nil
        var tabActive: [Int]? = nil
    }
    /// 每文件夹视图记忆。sortKey 为空串 = 只记了视图、没记排序（旧版本读到空串时 SortKey(rawValue:) 为 nil，照常忽略）。
    struct FView: Codable, Sendable { var sortKey: String; var asc: Bool; var last: Date = Date(); var viewMode: String? = nil }
    /// 侧栏分区的折叠状态（D 线）
    struct SidebarPrefs: Codable, Sendable { var collapsed: [String] }
    /// 收藏落盘格式。文件存在 = 默认项已经播种过；之后用户删掉默认项，不会再被补回。
    struct FavoritesFile: Codable, Sendable { var items: [String] }

    private(set) var recents: [Recent] = []
    /// 侧栏「收藏」（有序，路径字符串，已标准化）。由旧「置顶」迁移合并而来，旧 pins.json 只在首次迁移时读一次、之后不再碰。
    private(set) var favorites: [String] = []
    var session: Session?
    @ObservationIgnored private var folderViews: [String: FView] = [:]
    /// 折叠着的侧栏分区 id（favorites / recents / collab / cloud / locations / tags）
    private(set) var collapsedSidebarSections: Set<String> = []

    // 与 FilewiseCore 同一个根：测试设 FILEWISE_HOME 指向临时目录，就不会把最近访问 / 收藏 / 会话写进用户真实数据。
    @ObservationIgnored private let dir: URL
    private func u(_ f: String) -> URL { dir.appendingPathComponent(f) }

    /// 首次出现（没有 favorites.json）时的默认收藏：个人 / 桌面 / 文稿 / 下载 / 应用程序（只留存在的）。
    nonisolated static func systemDefaultFavoritePaths() -> [String] {
        let fm = FileManager.default
        let h = fm.homeDirectoryForCurrentUser
        return [h, h.appendingPathComponent("Desktop"), h.appendingPathComponent("Documents"),
                h.appendingPathComponent("Downloads"), URL(fileURLWithPath: "/Applications")]
            .filter { fm.fileExists(atPath: $0.path) }
            .map { $0.standardizedFileURL.path }
    }

    convenience init() { self.init(dir: FilewisePaths.base) }

    /// defaultFavoritePaths 仅测试注入；nil = 取系统默认五项。
    init(dir: URL, defaultFavoritePaths: [String]? = nil) {
        self.dir = dir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        recents = decode("recents.json") ?? []
        folderViews = decode("folderviews.json") ?? [:]
        session = decode("session.json")
        if let sp: SidebarPrefs = decode("sidebar.json") { collapsedSidebarSections = Set(sp.collapsed) }
        if let f: FavoritesFile = decode("favorites.json") {
            favorites = f.items
        } else {
            // 首次：默认项 + 旧置顶并入（保序去重）。立刻落盘——之后「文件存在」就是「已播种」的唯一事实源。
            var items = defaultFavoritePaths ?? Self.systemDefaultFavoritePaths()
            let oldPins: [String] = decode("pins.json") ?? []
            for p in oldPins where !items.contains(p) { items.append(p) }
            favorites = items
            saveFavorites()
        }
    }
    private func decode<T: Decodable>(_ f: String) -> T? {
        guard let d = try? Data(contentsOf: u(f)) else { return nil }
        return try? JSONDecoder().decode(T.self, from: d)
    }
    private func persist<T: Encodable>(_ v: T, _ f: String) {
        guard let d = try? JSONEncoder().encode(v) else { return }
        let url = u(f)
        Task.detached { try? d.write(to: url, options: .atomic) }   // 编码在主线程(小)，原子落盘移后台
    }

    // MARK: 常用（frecency = 命中数 × 时间衰减，半衰期 30 天）
    private func score(_ r: Recent) -> Double {
        let ageDays = Date().timeIntervalSince(r.last) / 86400
        return Double(r.hits) * pow(0.5, max(0, ageDays) / 30)
    }
    func recordVisit(_ url: URL) {
        let p = url.path
        if p == FileManager.default.homeDirectoryForCurrentUser.path { return }   // 不记 home（侧栏已有）
        if let i = recents.firstIndex(where: { $0.path == p }) { recents[i].hits += 1; recents[i].last = Date() }
        else { recents.append(Recent(path: p, last: Date(), hits: 1)) }
        if recents.count > 300 { recents = recents.sorted { score($0) > score($1) }.prefix(300).map { $0 } }
        persist(recents, "recents.json")
    }
    /// 按 frecency 排好序、已去掉收藏里有的路径；不碰文件系统（存在性由调用方在后台线程过滤）。
    func rankedRecentPaths() -> [String] {
        let fav = Set(favorites)
        return recents.filter { !fav.contains($0.path) }.sorted { score($0) > score($1) }.map { $0.path }
    }
    func clearRecents() { recents = []; persist(recents, "recents.json") }

    // MARK: 收藏
    private func favKey(_ url: URL) -> String { url.standardizedFileURL.path }
    func isFavorite(_ url: URL) -> Bool { favorites.contains(favKey(url)) }
    /// 追加到末尾；已在收藏里则不动。
    func addFavorite(_ url: URL) {
        let p = favKey(url)
        guard !favorites.contains(p) else { return }
        favorites.append(p); saveFavorites()
    }
    func removeFavorite(_ url: URL) {
        let p = favKey(url)
        guard favorites.contains(p) else { return }
        favorites.removeAll { $0 == p }; saveFavorites()
    }
    /// 拖放：把 urls 插到 index（0...count）。新项加入；已在收藏里的项移动到该位置（拖动排序走同一条路径）。
    /// index 以插入前的列表为准：先移除再插入时自动补偿「被移走的项在目标位置之前」的偏移。
    func insertFavorites(_ urls: [URL], at index: Int) {
        var list = favorites
        var at = max(0, min(index, list.count))
        for url in urls {
            let p = favKey(url)
            if let old = list.firstIndex(of: p) {
                list.remove(at: old)
                if old < at { at -= 1 }
            }
            list.insert(p, at: at)
            at += 1
        }
        guard list != favorites else { return }
        favorites = list; saveFavorites()
    }
    // 收藏是用户的一次编辑动作、体量几百字节：同步原子写。异步写在连续两次拖动排序时可能乱序落盘，
    // 同步写还让「写完即落盘、重启不丢」成为确定性（测试也能直接回读）。
    private func saveFavorites() {
        guard let d = try? JSONEncoder().encode(FavoritesFile(items: favorites)) else { return }
        try? d.write(to: u("favorites.json"), options: .atomic)
    }

    // 「用户自己加的收藏」= 收藏里去掉五个系统默认项（置顶早已并入收藏）。设置页的「清除」只动这一部分。
    var userAddedFavoriteURLs: [URL] {
        let defaults = Set(Self.systemDefaultFavoritePaths())
        return favorites.filter { !defaults.contains($0) }.map { URL(fileURLWithPath: $0, isDirectory: true) }
    }
    func clearUserAddedFavorites() {
        let defaults = Set(Self.systemDefaultFavoritePaths())
        favorites = favorites.filter { defaults.contains($0) }; saveFavorites()
    }
    func isPinned(_ url: URL) -> Bool { isFavorite(url) }
    func togglePin(_ url: URL) { if isFavorite(url) { removeFavorite(url) } else { addFavorite(url) } }

    // MARK: 会话恢复
    func saveSession(panes: [String], layout: String, active: Int, tabs: [[String]]? = nil, tabActive: [Int]? = nil) {
        session = Session(panes: panes, layout: layout, active: active, tabs: tabs, tabActive: tabActive)
        persist(session, "session.json")
    }

    // MARK: 每文件夹排序记忆
    func sortFor(_ url: URL) -> FView? { folderViews[url.path] }
    func setSort(_ url: URL, key: String, asc: Bool) {
        folderViews[url.path] = FView(sortKey: key, asc: asc, viewMode: folderViews[url.path]?.viewMode)   // 视图记忆一并保留
        saveFolderViews()
    }
    /// 每文件夹视图（列表 / 图标）记忆：和排序记忆同一张表、同一份文件；只存在 Filewise 自己的数据里，不碰文件夹本身（修改日期不变）
    func viewModeFor(_ url: URL) -> String? { folderViews[url.path]?.viewMode }
    func setViewMode(_ url: URL, _ mode: String) {
        let old = folderViews[url.path]
        guard old?.viewMode != mode else { return }
        folderViews[url.path] = FView(sortKey: old?.sortKey ?? "", asc: old?.asc ?? true, viewMode: mode)
        saveFolderViews()
    }
    private func saveFolderViews() {
        if folderViews.count > 600 {   // 限量，保留最近 500
            folderViews = Dictionary(uniqueKeysWithValues: folderViews.sorted { $0.value.last > $1.value.last }.prefix(500).map { ($0.key, $0.value) })
        }
        persist(folderViews, "folderviews.json")
    }

    // MARK: 侧栏分区折叠（D 线）
    func isSidebarSectionCollapsed(_ id: String) -> Bool { collapsedSidebarSections.contains(id) }
    func setSidebarSection(_ id: String, collapsed: Bool) {
        guard collapsedSidebarSections.contains(id) != collapsed else { return }
        if collapsed { collapsedSidebarSections.insert(id) } else { collapsedSidebarSections.remove(id) }
        // 体量几十字节的用户动作：同步原子写，重启不丢（同收藏）
        guard let d = try? JSONEncoder().encode(SidebarPrefs(collapsed: collapsedSidebarSections.sorted())) else { return }
        try? d.write(to: u("sidebar.json"), options: .atomic)
    }
}

// 撤销日志：每次 apply（改名/移动/归档...）把绝对路径映射落盘为一行 JSON（JSONL），
// 兑现「全程可逆」承诺——进程重启后历史不丢，用户仍能凭日志手动核对/复原。
// 与内存 undoStack（闭包，即时体验、有 60 步上限）并行：日志是持久记录，不是唯一的撤销执行路径。
struct UndoLogEntry: Codable, Sendable {
    let op: String       // 操作名，如「重命名」「移动」「AI 改名」
    let from: String     // 绝对路径（操作前）
    let to: String       // 绝对路径（操作后）
    let ts: Date
}

@MainActor
final class UndoLog {
    static let shared = UndoLog()

    private let dir = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Filewise", isDirectory: true)
    private var fileURL: URL { dir.appendingPathComponent("undo.log") }
    // 单行写入串行化，避免并发 apply 时交错写坏 JSONL
    private let queue = DispatchQueue(label: "fyi.filewise.undolog")

    init() { try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }

    /// 追加一批映射（一次 apply 可能改了多个文件，各写一行）
    func append(op: String, pairs: [(from: URL, to: URL)]) {
        guard !pairs.isEmpty else { return }
        let ts = Date()
        let lines = pairs.compactMap { p -> String? in
            let entry = UndoLogEntry(op: op, from: p.from.path, to: p.to.path, ts: ts)
            guard let d = try? JSONEncoder().encode(entry), let s = String(data: d, encoding: .utf8) else { return nil }
            return s
        }
        guard !lines.isEmpty else { return }
        let blob = (lines.joined(separator: "\n") + "\n")
        let url = fileURL
        queue.async {
            guard let data = blob.data(using: .utf8) else { return }
            if let h = FileHandle(forWritingAtPath: url.path) {
                h.seekToEndOfFile(); h.write(data); try? h.close()
            } else {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    /// 读回全部日志（供设置页/诊断查看，也是启动后仍能核对历史的手段）
    func readAll() -> [UndoLogEntry] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        let decoder = JSONDecoder()
        return data.split(separator: UInt8(ascii: "\n")).compactMap { line in
            try? decoder.decode(UndoLogEntry.self, from: Data(line))
        }
    }
}
