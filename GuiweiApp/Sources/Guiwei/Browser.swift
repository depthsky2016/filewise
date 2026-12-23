import Foundation
import AppKit
import SwiftUI
import FilewiseCore
import UniformTypeIdentifiers

let kShowHiddenKey = "showHiddenFiles"

private let kNAUIOptionKey = "UIOption" as CFString
private let kNAUIOptionNoUI = "NoUI" as CFString

@_silgen_name("NetFSMountURLSync")
private func NetFSMountURLSync(
    _ url: CFURL,
    _ mountpath: CFURL?,
    _ user: CFString?,
    _ password: CFString?,
    _ openOptions: CFArray?,
    _ mountOptions: CFArray?,
    _ actualMountpath: UnsafeMutablePointer<Unmanaged<CFURL>?>?
) -> Int32

// NetFSMountURLSync 返回码 → 四类文案（v0.7.1 D）。它返回的是标准 POSIX errno 值，不是自定义码表。
// 未知码保留原始数字，方便用户反馈时定位具体原因。纯函数，可测。
func classifyMountFailure(_ rc: Int32) -> String {
    switch rc {
    case ECANCELED: return L("已取消连接")
    case EAUTH, EACCES, EPERM: return L("连接失败：用户名或密码不对")
    case ETIMEDOUT, ECONNREFUSED, ENETDOWN, ENETUNREACH, EHOSTUNREACH, EHOSTDOWN:
        return L("连接失败：网络不通，请检查网络连接")
    case ENOENT, EINVAL:
        return L("连接失败：地址或路径不对")
    default:
        return L("连接失败（错误码 %lld）", Int64(rc))
    }
}

/// 完全磁盘访问探针：读 TCC.db（需 FDA 才能读，且读失败只是 EPERM、不会弹框）。
/// FDA 授权记在「系统库」那份且它永远存在 → 用它做权威判断；「用户库」那份在新机/未授权
/// 时可能根本不存在（读不到 ≠ 没授权），故仅作兜底。任一可读即视为已授权。
/// 非 MainActor：引导窗的轮询（PermissionCheck.fullDiskAccessProvider）和 checkFDA 共用这一份。
enum FDAProbe {
    static func hasAccess() -> Bool {
        let sys = URL(fileURLWithPath: "/Library/Application Support/com.apple.TCC/TCC.db")
        let usr = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support/com.apple.TCC/TCC.db")
        return (try? Data(contentsOf: sys)) != nil || (try? Data(contentsOf: usr)) != nil
    }
}

@MainActor
extension BrowserState {

    // MARK: 侧栏数据
    func bootstrap() {
        checkFDA()
        let h = FileManager.default.homeDirectoryForCurrentUser
        // 收藏由 Store 持有并持久化（默认五项只在首次播种，见 Store.init）；这里不再每次启动重置。
        showHidden = UserDefaults.standard.bool(forKey: kShowHiddenKey)   // 在窗格首次列目录之前恢复
        loadVolumes()
        // NSWorkspace 的挂载 / 卸载通知只发在它自己的通知中心，注册到 NotificationCenter.default 永远收不到
        // （此前侧栏的卷列表从未被外部插拔触发刷新）。
        let wsCenter = NSWorkspace.shared.notificationCenter
        wsCenter.addObserver(forName: NSWorkspace.didMountNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.loadVolumes() }
        }
        wsCenter.addObserver(forName: NSWorkspace.didUnmountNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.loadVolumes() }
        }
        let restore = UserDefaults.standard.object(forKey: "launchRestore") as? Bool ?? true
        if slots.isEmpty {
            if restore, let sess = Store.shared.session, !sess.panes.isEmpty {   // 启动回到上次的窗格布局 / 标签 / 路径
                restoreSession(sess, home: h)
            } else {
                slots = [PaneSlot(PaneState(h, owner: self))]; activeIndex = 0
            }
        }
        startTabs()
        Task { ollamaUp = await Namer.probeOllama() }
        ContentIndex.shared.startIfNeeded()
    }
    func recheckModel() { Task { ollamaUp = await Namer.probeOllama() } }
    func saveSession() {
        // panes 仍写每个窗格当前标签的路径：旧版本读这份会话照样能恢复窗格
        Store.shared.saveSession(panes: slots.map { $0.tab.current.path }, layout: layout.rawValue, active: activeIndex,
                                 tabs: slots.map { $0.tabs.map { $0.current.path } }, tabActive: slots.map(\.current))
    }
    /// 只列各窗格当前显示的标签；后台标签第一次切过去时再列（见 TabBar.swift 的 selectTab）
    func startTabs() {
        for slot in slots {
            for t in slot.tabs { t.owner = self; t.deferredLoad = t !== slot.tab }
            slot.tab.go(slot.tab.current, record: false)
        }
    }
    /// 按会话重建窗格与标签（不列目录）。旧格式（没有 tabs）= 每个窗格一个标签；
    /// 不存在的路径：窗格级（旧格式）回到个人文件夹，标签级直接丢掉，整组都没了才回到个人文件夹。
    func restoreSession(_ sess: Store.Session, home h: URL) {
        let fm = FileManager.default
        layout = PaneLayout(rawValue: sess.layout) ?? .single
        var built: [PaneSlot] = []
        for (i, path) in sess.panes.enumerated() {
            if let tabs = sess.tabs, tabs.indices.contains(i), !tabs[i].isEmpty {
                let want = sess.tabActive.flatMap { $0.indices.contains(i) ? $0[i] : nil } ?? 0
                var kept: [PaneState] = []
                var current = 0
                for (j, tp) in tabs[i].enumerated() where fm.fileExists(atPath: tp) {
                    if j <= want { current = kept.count }
                    kept.append(PaneState(URL(fileURLWithPath: tp), owner: self))
                }
                built.append(kept.isEmpty ? PaneSlot(PaneState(h, owner: self)) : PaneSlot(tabs: kept, current: current))
            } else {
                built.append(PaneSlot(PaneState(fm.fileExists(atPath: path) ? URL(fileURLWithPath: path) : h, owner: self)))
            }
        }
        slots = built
        activeIndex = min(max(0, sess.active), slots.count - 1)
    }
    // AI 命名是否可用：Ollama 在跑，或内置模型已下载
    var aiAvailable: Bool { LocalBrain.isReady(ollamaUp: ollamaUp) }   // 含完整版内置 0.5B（此前漏判，只看 1.7B）

    func loadVolumes() {
        let keys: [URLResourceKey] = [.volumeNameKey, .volumeIsRemovableKey, .volumeIsEjectableKey]
        volumes = (FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? [])
    }
    func mountedVolumePaths() -> Set<String> {
        Set((FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [], options: [.skipHiddenVolumes]) ?? []).map { $0.path })
    }

    // 最近连过的服务器地址（连接框里可一键重连）
    var recentServers: [String] {
        get { UserDefaults.standard.stringArray(forKey: "recentServers") ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: "recentServers") }
    }

    @MainActor
    func connectToServer(_ raw: String) {
        connectToServer(raw, user: nil, password: nil)
    }

    @MainActor
    func connectToServer(_ raw: String, user: String?, password: String?) {
        var str = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !str.isEmpty else { return }
        if !str.contains("://") { str = "smb://" + str }
        guard let url = URL(string: str), url.host != nil else {
            status = L("地址格式不对（例：smb://192.168.1.2/共享）")
            return
        }
        var recents = recentServers
        recents.removeAll { $0 == str }
        recents.insert(str, at: 0)
        recentServers = Array(recents.prefix(8))
        status = L("正在连接 %@…", url.host ?? str)

        // NetFSMountURLSync 是同步调用：挂载期间、主机不可达等超时期间会一直阻塞。旧版在 MainActor 上跑，
        // 整个界面冻结到超时；现在放后台线程，状态栏显示「正在连接…」，界面照常可用。
        DispatchQueue.global(qos: .userInitiated).async {
            var mountPath: Unmanaged<CFURL>? = nil
            let rc = NetFSMountURLSync(url as CFURL, nil, user.map { $0 as CFString }, password.map { $0 as CFString }, nil, nil, &mountPath)
            let newVol: URL? = rc == 0 ? mountPath.map { $0.takeRetainedValue() as URL } : nil
            Task { @MainActor in
                self.loadVolumes()
                if let newVol {
                    if let host = url.host { self.connectedServerHosts[newVol.path] = host }
                    self.navigate(to: newVol)
                    self.status = L("已连接 %@", newVol.lastPathComponent)
                } else {
                    self.status = classifyMountFailure(rc)
                }
            }
        }
    }

    func addFavorite(_ url: URL) { Store.shared.addFavorite(url) }
    func removeFavorite(_ url: URL) { Store.shared.removeFavorite(url) }
    func ejectVolume(_ url: URL) {
        let name = (try? url.resourceValues(forKeys: [.volumeNameKey]))?.volumeName ?? displayName(url)
        // 关键：若有窗格正停在这个卷里（带 FSWatcher 监听），卷会被占用→推不出。先撤离 + 停监听。
        let home = FileManager.default.homeDirectoryForCurrentUser
        for p in allTabs where p.current.path == url.path || p.current.path.hasPrefix(url.path + "/") {   // 后台标签的监听同样会占住卷
            p.watcher?.stop(); p.watcher = nil
            p.go(home, record: false)
        }
        status = L("正在推出 %@…", name)
        // 旧版 unmountAndEjectDevice 同步在主线程，磁盘忙时整个界面冻结。改用 FileManager 的异步卸载：
        // 可推出 / 可移除的卷连同整块盘一起推出（U 盘、移动硬盘、磁盘镜像），网络卷等只卸载。
        let v = try? url.resourceValues(forKeys: [.volumeIsEjectableKey, .volumeIsRemovableKey])
        let ejectDisk = (v?.volumeIsEjectable ?? false) || (v?.volumeIsRemovable ?? false)
        FileManager.default.unmountVolume(at: url, options: ejectDisk ? [.allPartitionsAndEjectDisk] : []) { error in
            Task { @MainActor in
                guard error != nil else { self.loadVolumes(); self.status = L("已推出 %@", name); return }
                // 回退 diskutil（磁盘镜像 / 偶发占用时系统接口处理不了），同样在后台
                DispatchQueue.global(qos: .userInitiated).async {
                    let r = FileOps.runTool("/usr/sbin/diskutil", ["eject", url.path], control: nil)
                    Task { @MainActor in
                        self.loadVolumes()
                        self.status = r.status == 0 ? L("已推出 %@", name) : L("无法推出 %@（可能仍有文件被占用）", name)
                    }
                }
            }
        }
    }

    // MARK: 权限
    func checkFDA() {
        hasFDA = FDAProbe.hasAccess()
        Telemetry.track(.permissionState(fda: hasFDA))
        Telemetry.permission(.fda, hasFDA ? .granted : .denied)
    }
    /// 要「完全磁盘访问」的唯一入口（引导第 1 步 / 主界面横幅 / 目录报错页共用），走共用件 PermissionGuide：
    /// 系统设置拉到最前 + 旁边的引导窗（可拖图标）+ 每秒轮询，授权到手后重检并回调 onGranted。
    func requestFDA(reason: String, onGranted: @escaping () -> Void = {}) {
        FilewisePermissions.ensureFDA(reason: reason, onGranted: { [weak self] in
            self?.checkFDA()
            onGranted()
        })
    }

    // MARK: 多窗格
    /// 换激活窗格（Tab / 侧键 / 轻扫 / 点路径栏……）。不套用文件夹视图记忆：视图是整个窗口共用的，按新激活窗格的
    /// 文件夹去翻会把另一栏一起翻掉，而且点表格激活（FileTableView.activate）本来就不翻——两条路要一致（2026-10-06 复审 D-2）。
    /// 视图记忆只在激活窗格换了文件夹时套用（导航、切标签）。
    func setActivePane(_ i: Int) {
        guard slots.indices.contains(i) else { return }
        activeIndex = i; saveSession()
    }
    /// p 所在窗格的下标（p 可以是窗格里任何一个标签）
    func indexOf(_ p: PaneState) -> Int { slots.firstIndex { $0.index(of: p) != nil } ?? 0 }
    /// 所有窗格的所有标签（推出卷、刷新时后台标签也要顾到）
    var allTabs: [PaneState] { slots.flatMap(\.tabs) }

    // 切换布局：按需增/减窗格，始终保留当前激活栏（连同它的整组标签）。
    // 收掉的窗格里的每个标签都进「最近关闭」，⇧⌘T 找得回来（2026-10-06 复审 D-1：⌃⌘1 / 顶栏布局选择器原来直接停掉、找不回）。
    func setLayout(_ l: PaneLayout) {
        let want = l.count
        let keep = activePane
        if slots.count < want {
            let folder = keep.current
            while slots.count < want {
                let p = PaneState(folder, owner: self)
                slots.append(PaneSlot(p))
                p.go(folder, record: false)
            }
        } else if slots.count > want {
            let keepIdx = indexOf(keep)
            var kept: [PaneSlot] = [slots[keepIdx]]
            for (i, sl) in slots.enumerated() where i != keepIdx && kept.count < want { kept.append(sl) }
            let keptIDs = Set(kept.flatMap { $0.tabs.map(ObjectIdentifier.init) })
            var dropped: [(tab: PaneState, slot: Int)] = []
            for (i, sl) in slots.enumerated() { for t in sl.tabs where !keptIDs.contains(ObjectIdentifier(t)) { dropped.append((tab: t, slot: i)) } }
            retire(group: dropped)
            slots = kept
        }
        layout = l
        activeIndex = min(indexOf(keep), slots.count - 1)
        saveSession()
    }
    func cycleLayout() {
        let all = PaneLayout.allCases
        let i = all.firstIndex(of: layout) ?? 0
        setLayout(all[(i + 1) % all.count])
    }
    func toggleDual() { setLayout(layout == .single ? .dual : .single) }

    // 导航 / 列目录：转发给当前激活栏（每栏各自维护历史和监听）
    func navigate(to folder: URL) {
        // 场景缓存键里带文件指纹，内容变了自动失效，所以切目录不再清空（回到刚看过的文件夹结果还在）。
        // 预读不在这里触发——此刻 items 还没异步加载完，会拿到上一个文件夹的列表；
        // 改由 rebuild 完成、items 真正落地后回调 preReadCurrentFolder()。
        activePane.navigate(to: folder)
    }
    func goUp() { activePane.goUp() }
    func goBack() { activePane.goBack() }
    func goForward() { activePane.goForward() }
    func refresh() { activePane.refresh() }
    func sortItems() { activePane.sortItems() }
    func setSort(_ key: SortKey) { activePane.setSort(key) }
    // 文件操作后刷新所有栏（移动会同时影响来源栏和目标栏）。各窗格当前显示的标签马上重列；列过的后台标签只记「过期」，
    // 切过去时再列（见 PaneState.rebuild）——同一个大文件夹开十几个标签时，一次文件操作不再触发十几次同时列举（复审 4 #1）
    func softRefresh() { for p in allTabs where !p.deferredLoad { p.rebuild(preserveSelection: true) } }

    /// 按解析结果导航：文件夹 → 进入；文件 → 进入父文件夹并选中该文件。pane 缺省 = 当前激活栏。
    /// 返回是否导航成功（.empty / .notFound 不动）。
    @discardableResult
    func goTo(_ r: PathResolution, in pane: PaneState? = nil) -> Bool {
        let p = pane ?? activePane
        // 前往的就是当前所在文件夹：沿用窗格自己的 URL 对象（URL 的 == 对结尾斜杠敏感，否则会多记一条重复历史）
        func target(_ u: URL) -> URL { u.standardizedFileURL.path == p.current.standardizedFileURL.path ? p.current : u }
        switch r {
        case .folder(let u):
            // 前往的就是当前文件夹（⌘L 后没改路径直接 Return）：等于刷新，选中不能丢
            if u.standardizedFileURL.path == p.current.standardizedFileURL.path { p.refresh(); return true }
            p.navigate(to: target(u)); return true
        case .file(let parent, let file): p.navigate(to: target(parent), selecting: [file]); return true
        case .empty, .notFound: return false
        }
    }
    /// 外部「在 Filewise 中显示」（AppHooks.openExternal）：进 folder 并选中 files。
    /// 已经在这个文件夹、列表已落地且文件都在列表里 → 直接选中，不重列（列表不闪、滚动不丢）；否则导航并在列表落地后选中。
    /// 结果模式下选不到本文件夹的项，先退出搜索。键盘焦点交给表格：选中项以高亮色显示并滚进视野，而不是失焦的灰色一条。
    func locate(_ files: [URL], in folder: URL) {
        let p = activePane
        if p.search.showsResults { p.search.endForNavigation() }
        let want = Set(files.map(\.selectionKey))
        let present = p.items.filter { want.contains($0.url.selectionKey) }.map(\.url)
        if folder.selectionKey == p.current.selectionKey, p.phase == .loaded, present.count == want.count {
            p.selection = Set(present)
        } else {
            p.navigate(to: folder, selecting: files)
        }
        focusPaneTable(p, selectFirstIfNone: false)
    }

    /// 字符串入口（~、相对路径、粘贴的完整路径都认）。失败时在状态栏提示；地址栏 / 前往弹窗走 PathEntryModel，失败就地提示。
    @discardableResult
    func goToPath(_ raw: String) -> Bool {
        let r = PathInput.resolve(raw, relativeTo: current)
        if goTo(r) { return true }
        if case .notFound(let u) = r { status = L("路径不存在：%@", u.path) }
        return false
    }
    // 隐藏文件开关：持久化，下次启动保持
    func setShowHidden(_ on: Bool) {
        showHidden = on
        UserDefaults.standard.set(on, forKey: kShowHiddenKey)
        softRefresh()
    }

    /// 「进入并 AI 整理」：进入文件夹，等它的列表落地再整理。切目录会立刻清空旧列表，
    /// 紧接着整理只会读到 0 个文件。organizeAction 仅测试用，默认是 organize()。
    func enterAndOrganize(_ folder: URL, organizeAction: (@MainActor (BrowserState) async -> Void)? = nil) {
        let pane = activePane
        pane.navigate(to: folder) { [weak self, weak pane] in
            guard let self, let pane, self.activePane === pane else { return }   // 落地前用户切走了窗格：不替他整理别的窗格
            Task { @MainActor in
                if let organizeAction { await organizeAction(self) } else { await self.organize() }
            }
        }
    }

    func open(_ item: FileItem) {
        // 文件夹（含指向文件夹的符号链接 / 替身）进入目标；包（.app、.pages…）和文件一样交给系统打开 / 启动
        if item.isDir { navigate(to: item.navigationURL) } else { NSWorkspace.shared.open(item.url) }
    }
    /// ⌘↓ / ⌘O：单个文件夹 = 进入；其余全部打开。
    func openSelection() {
        let sel = selectedItems   // 结果模式下选中的是搜索结果，不在本文件夹的 items 里
        if sel.count == 1 { open(sel[0]); return }
        // 多选里的文件夹各开一个标签（以前交给访达开窗口，人被带出 Filewise）；文件照常交给系统
        for it in sel {
            if it.isDir { _ = newTab(it.navigationURL, activate: false) } else { NSWorkspace.shared.open(it.url) }
        }
    }

    func moveSelection(_ delta: Int) {
        let list = displayed
        guard !list.isEmpty else { return }
        // 多选时从选区的边缘出发：往下取最靠下的一项，往上取最靠上的一项
        let idxs = list.indices.filter { selection.contains(list[$0].url) }
        if let edge = delta >= 0 ? idxs.last : idxs.first {
            selection = [list[max(0, min(list.count - 1, edge + delta))].url]
        } else {
            selection = [list[0].url]
        }
    }

    /// 每个都长得不一样、必须按路径取真实图标的文件夹：个人、桌面、文稿、下载、应用程序、系统目录、卷根。
    static func isSpecialFolder(_ url: URL) -> Bool {
        let p = url.standardizedFileURL.path
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if p == home { return true }
        if url.deletingLastPathComponent().standardizedFileURL.path == home,
           ["Desktop", "Documents", "Downloads", "Movies", "Music", "Pictures", "Public", "Library", "Applications", "Sites"].contains(url.lastPathComponent) { return true }
        if ["/Applications", "/Library", "/System", "/Users", "/Volumes", "/usr", "/bin", "/sbin", "/etc", "/var", "/tmp", "/private", "/opt"].contains(p) { return true }
        let comps = url.standardizedFileURL.pathComponents
        return comps.count == 3 && comps[1] == "Volumes"   // 卷的挂载根
    }

    /// 图标：App、链接（带箭头角标）、特殊文件夹按路径取真实图标；其他包同扩展名同图标；
    /// 普通文件夹与普通文件按类型缓存。旧版所有文件夹共用 `__dir__` 键 = 第一个遇到的文件夹的图标
    /// （桌面、下载、各种包全长一个样）。
    func icon(_ url: URL, isDir: Bool = false, isPackage: Bool = false, isLink: Bool = false) -> NSImage {
        let ext = url.pathExtension.lowercased()
        if ext == "app" || isLink || (isDir && Self.isSpecialFolder(url)) {
            let key = "path:" + url.path
            if let c = iconCache[key] { return c }
            if iconCache.count > 1500 { iconCache = iconCache.filter { !$0.key.hasPrefix("path:") } }   // 按路径的缓存设上限
            let img = NSWorkspace.shared.icon(forFile: url.path); iconCache[key] = img; return img
        }
        if isPackage {
            let key = "pkg:" + ext
            if let c = iconCache[key] { return c }
            let img = NSWorkspace.shared.icon(forFile: url.path); iconCache[key] = img; return img
        }
        let key = isDir ? "__dir__" : (ext.isEmpty ? "__file__" : "ext:\(ext)")
        if let c = iconCache[key] { return c }
        let img: NSImage
        if isDir { img = NSWorkspace.shared.icon(for: .folder) }
        else if let ut = UTType(filenameExtension: ext) { img = NSWorkspace.shared.icon(for: ut) }
        else { img = NSWorkspace.shared.icon(forFile: url.path) }
        iconCache[key] = img
        return img
    }
    func targets(for item: FileItem) -> [URL] {
        selection.contains(item.url) && selection.count > 1 ? Array(selection) : [item.url]
    }

    // MARK: 剪贴板
    func copySel() {
        let urls = Array(selection); guard !urls.isEmpty else { return }
        cutSet = []
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects(urls.map { $0 as NSURL })
        status = urls.count == 1 ? L("已复制 1 项") : L("已复制 %lld 项", urls.count)
    }
    func cutSel() {
        let urls = Array(selection); guard !urls.isEmpty else { return }
        cutSet = selection
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects(urls.map { $0 as NSURL })
        status = urls.count == 1 ? L("已剪切 1 项") : L("已剪切 %lld 项", urls.count)
    }
    /// 拷贝路径。style = 完整路径（默认）/ ~ 缩写 / 带引号 / 仅文件名（子菜单，见 PathCopyStyle）。按列表顺序，一行一个。
    func copyPath(style: PathCopyStyle = .full, pasteboard: NSPasteboard = .general) {
        let urls = selectedItems.map(\.url); guard !urls.isEmpty else { return }
        pasteboard.clearContents()
        pasteboard.setString(style.render(urls), forType: .string)
        status = style == .name ? L("已拷贝文件名") : L("已拷贝路径")
    }
    func paste(forceMove: Bool = false) {
        guard folderActionAllowed() else { return }   // 搜索结果里没有「当前文件夹」：守卫在函数里，所有入口（菜单、右键、右栏）共用
        guard let objs = NSPasteboard.general.readObjects(forClasses: [NSURL.self],
              options: [.urlReadingFileURLsOnly: true]) as? [URL], !objs.isEmpty else {
            pasteClipboardAsFile()   // 剪贴板里没有文件：图片 / 文本变成文件（FileCommands.swift）
            return
        }
        let dir = current
        let isMove = forceMove || (!cutSet.isEmpty && Set(objs) == cutSet)
        // 同夹剪切后粘贴：什么都不做并提示（旧版会静默改名成「名称 2」）；同夹拷贝后粘贴：生成「名称 副本」（同 ⌘D）。
        // 都由 planTransfer 判定。剪切标记在真正开始移动时才清——停止或无事可做时保留，换个文件夹还能粘。
        startTransfer(objs, into: dir, mode: isMove ? .move : .copy,
                      undoName: isMove ? L("移动") : L("粘贴"), verb: isMove ? L("移动") : L("粘贴"), selectResult: true,
                      success: { isMove ? L("已移动 %lld 项", Int64($0)) : L("已粘贴 %lld 项", Int64($0)) },
                      onStarted: isMove ? { [weak self] in self?.cutSet = [] } : nil)
    }

    func duplicateSel() {
        let urls = Array(selection); guard !urls.isEmpty else { return }
        // 每项拷进它自己所在的文件夹 → planTransfer 走「名称 副本」命名（与访达 ⌘D 一致），不会弹冲突窗口
        for (dir, members) in Dictionary(grouping: urls, by: { $0.deletingLastPathComponent() }) {
            startTransfer(members, into: dir, mode: .copy, undoName: L("重复"), verb: L("重复"), selectResult: true,
                          success: { L("已重复 %lld 项", Int64($0)) })
        }
    }

    // MARK: 废纸篓
    func trash(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        // 逐项移到废纸篓、逐项拿结果（旧版丢掉 recycle 的 error，全部失败也报「已移到废纸篓 N 项」）。
        // 成功后选中原列表里的下一项（没有下一项就选上一项），键盘流程不断。
        let pane = activePane
        let folder = pane.current
        let next = FileOps.neighborAfterRemoving(Set(urls), from: pane.displayed.map(\.url), style: Habits.selectAfterDelete)
        let retry: ([URL]) -> Void = { [weak self] in self?.trash($0) }   // 存进失败汇总，弱引用免得窗口关了还被它拽着
        FileTaskCenter.shared.run(title: L("正在移到废纸篓"), work: { control in
            FileOps.runTrash(urls, control: control)
        }) { outcome in
            self.finishFileTask(outcome, undoName: L("移到废纸篓"), preferred: .trash, verb: L("移到废纸篓"), select: false,
                                success: { L("已移到废纸篓 %lld 项", Int64($0)) },
                                retry: retry)
            if !outcome.completed.isEmpty, let next, pane.current == folder { pane.selection = [next] }
        }
    }
    func trashSelection() { trash(Array(selection)) }
    func emptyTrash() {
        // 让访达清空废纸篓。旧版 NSAppleScript 同步在主线程执行，访达弹确认框时整个界面冻结到用户点完；
        // 现在在后台线程直接发 Apple Event（AESendMessage 线程安全），界面不冻结。
        status = L("正在清空废纸篓…")
        DispatchQueue.global(qos: .userInitiated).async {
            let code = BrowserState.sendFinderEmptyTrash()
            Task { @MainActor in
                switch code {
                case 0: self.status = L("已清空废纸篓")
                case -128: self.status = L("已取消清空废纸篓")                    // userCanceledErr
                case -1743: self.status = L("清空废纸篓需在系统设置授权自动化")     // errAEEventNotPermitted
                default: self.status = L("清空废纸篓失败（错误码 %lld）", Int64(code))
                }
            }
        }
    }
    /// tell application "Finder" to empty trash（事件码取自访达 sdef：fndr / empt，直接参数可省）。返回 0 或 OSStatus。
    nonisolated static func sendFinderEmptyTrash() -> Int {
        func code(_ s: String) -> FourCharCode { s.utf8.reduce(0) { ($0 << 8) | FourCharCode($1) } }
        let event = NSAppleEventDescriptor(eventClass: code("fndr"), eventID: code("empt"),
                                           targetDescriptor: NSAppleEventDescriptor(bundleIdentifier: "com.apple.finder"),
                                           returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        do {
            let reply = try event.sendEvent(options: [.defaultOptions], timeout: 600)
            return Int(reply.paramDescriptor(forKeyword: code("errn"))?.int32Value ?? 0)
        } catch {
            return (error as NSError).code
        }
    }

    // MARK: 压缩/解压
    func compress(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        let retry: @MainActor () -> Void = { [weak self] in self?.compress(urls) }
        FileTaskCenter.shared.run(title: L("正在压缩"), work: { control in
            Result { try FileOps.compress(urls, control: control) }
        }) { result in
            switch result {
            case .success(let zip):
                self.softRefresh(); self.selection = [zip]
                let saved = self.pushUndo(L("压缩"), kind: .create, pairs: [(from: urls[0], to: zip)])
                self.reportUndoSave(saved, success: L("已压缩为 %@", zip.lastPathComponent))
            case .failure(let error) where FileOps.isCancellation(error):
                self.status = L("已取消压缩")
            case .failure(let error):
                let reason = FileOps.describe(error)
                self.reportSingleFailure(L("压缩失败"), statusText: L("压缩失败：%@", reason), url: urls[0], reason: reason,
                                         retry: retry)
            }
        }
    }
    func extract(_ url: URL) {
        let retry: @MainActor () -> Void = { [weak self] in self?.extract(url) }
        FileTaskCenter.shared.run(title: L("正在解压"), work: { control in
            Result { try FileOps.extract(url, control: control) }
        }) { result in
            switch result {
            case .success(let out):
                self.softRefresh(); self.selection = [out]
                let saved = self.pushUndo(L("解压"), kind: .create, pairs: [(from: url, to: out)])
                self.reportUndoSave(saved, success: L("已解压到 %@", out.lastPathComponent))
            case .failure(let error) where FileOps.isCancellation(error):
                self.status = L("已取消解压")
            case .failure(let error):
                let reason = FileOps.describe(error)
                self.reportSingleFailure(L("解压失败"), statusText: L("解压失败：%@", reason), url: url, reason: reason,
                                         retry: retry)
            }
        }
    }

    // MARK: 标签
    func tagOrder(_ t: String) -> Int {
        ["Red", "Orange", "Yellow", "Green", "Blue", "Purple", "Gray"].firstIndex(of: t) ?? 99
    }
    func toggleTag(_ tag: String, on urls: [URL]) {
        guard !urls.isEmpty else { return }
        // 逐项翻转，记下每一项改之前和改之后的标签：撤销按「这次增了哪些、删了哪些」反着做（见 UndoKind.tags）
        FileTaskCenter.shared.run(title: L("正在设置标签"), work: { _ -> (failures: [FileFailure], changes: [FileAction]) in
            var failures: [FileFailure] = []
            var changes: [FileAction] = []
            for u in urls {
                // 读不到当前标签就当没有标签：随后的写入若也失败，会如实记成失败
                let before = FileOps.tagNames(of: u)
                var names = before
                if names.contains(tag) { names.removeAll { $0 == tag } } else { names.append(tag) }
                do {
                    try FileOps.setTagNames(u, names)
                    changes.append(FileAction(kind: .tags, from: u, to: u, tagsBefore: before, tagsAfter: names))
                } catch {
                    failures.append(FileFailure(url: u, reason: FileOps.describe(error)))
                }
            }
            return (failures, changes)
        }) { result in
            self.softRefresh()
            if let payload = FileOps.undoPayload(result.changes, preferred: .tags),
               !self.pushUndo(L("设置标签"), kind: payload.kind, pairs: payload.pairs, steps: payload.steps) {
                self.status = L("已完成，但撤销记录未能保存")
            }
            let failures = result.failures
            guard !failures.isEmpty else { return }
            self.status = L("有 %lld 项的标签没设置成功", Int64(failures.count))
            // 与其他文件任务同一条汇报通道：⌘Q 等待期间要收集失败；发起窗口已关时转给开着的窗口
            FileTaskCenter.shared.noteFailures(failures)
            FileTaskCenter.shared.reportHost(for: self).taskReport = FileTaskReport(title: L("有 %lld 项的标签没设置成功", Int64(failures.count)), failures: failures, retry: nil)
        }
    }

    // MARK: 新建/重命名
    func newFolder() {
        guard folderActionAllowed() else { return }   // 同上：所有入口共用这一道
        let dir = current
        // 建文件夹放后台（网络卷上 fileExists 循环 + createDirectory 会卡住主线程）。
        // 建失败不再照常进入改名（旧版 try? 吞错后仍进改名态）；建成功选中它、进入改名，并记入撤销。
        FileTaskCenter.shared.run(title: L("正在新建文件夹"), work: { _ in
            Result { try FileOps.makeFolder(in: dir) { $0 == 1 ? L("未命名文件夹") : L("未命名文件夹 %lld", Int64($0)) } }
        }) { result in
            switch result {
            case .success(let url):
                self.softRefresh()
                if self.current == dir { self.selection = [url]; self.startRenameURL(url) }
                if !self.pushUndo(L("新建文件夹"), kind: .create, pairs: [(from: url, to: url)]) {
                    self.status = L("已完成，但撤销记录未能保存")
                }
            case .failure(let error):
                let reason = FileOps.describe(error)
                self.reportSingleFailure(L("新建文件夹失败"), statusText: L("新建文件夹失败：%@", reason), url: dir, reason: reason)
            }
        }
    }
    func newFolderWithSelection() {
        // 右栏「归入新文件夹」直接调这里：在结果里会把散在各处的结果移进搜索起点（复审 4 #2）。守卫在函数里，所有入口共用
        guard folderActionAllowed() else { return }
        let sel = Array(selection); guard !sel.isEmpty else { newFolder(); return }
        let parent = current
        // 新建 + 移入是一条复合撤销记录（撤销 = 移回原处 + 空文件夹进废纸篓）；单项移入失败不连坐，如实汇报。
        FileTaskCenter.shared.run(title: L("正在移动"), work: { control -> (URL?, FileTaskOutcome) in
            let dir: URL
            do { dir = try FileOps.makeFolder(in: parent) { $0 == 1 ? L("新建文件夹") : L("新建文件夹 %lld", Int64($0)) } }
            catch { return (nil, FileTaskOutcome(failures: [FileFailure(url: parent, reason: FileOps.describe(error))])) }
            let plan = FileOps.planTransfer(sel, into: dir, mode: .move)
            var out = FileOps.runTransfer(plan.entries, mode: .move, control: control)
            out.actions.insert(FileAction(kind: .create, from: dir, to: dir), at: 0)
            out.failures += plan.blocked
            return (dir, out)
        }) { result in
            let (dir, outcome) = result
            self.finishFileTask(outcome, undoName: L("以选中项新建文件夹"), preferred: .move, verb: L("以选中项新建文件夹"), select: false,
                                success: { L("已移动 %lld 项", Int64($0)) })
            // 与访达一致：留在原处，选中新文件夹并进入改名（旧版会跳进新文件夹）
            if let dir, self.current == parent { self.selection = [dir]; self.startRenameURL(dir) }
        }
    }
    // 直接重命名（NSTableView 内联编辑提交用）
    func rename(_ url: URL, to newName: String) {
        let n = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty, !n.contains("/"), !n.contains(":") else { status = L("名字不合法（不能含 / 或 :）"); return }
        guard n != url.lastPathComponent else { status = L("已经是这个名字了"); return }
        // 文件系统调用放后台（网络卷上 fileExists + moveItem 会卡主线程），回主线程再刷新、选中、记撤销。
        // 只改大小写（readme.md → README.md）由 renameItem 按 inode 判断，不再被当成「已存在同名」。
        FileTaskCenter.shared.run(title: L("正在重命名"), work: { _ in FileOps.renameResult(url, to: n) }) { result in
            switch result {
            case .success(let dst):
                self.softRefresh(); self.selection = [dst]
                let saved = self.pushUndo(L("重命名"), kind: .rename, pairs: [(from: url, to: dst)])
                self.reportUndoSave(saved, success: L("已重命名为 %@", n))
            case .failure(.missing): self.status = L("原文件已不在（可能已移动/改名），请刷新")
            case .failure(.exists): self.status = L("已存在同名文件：%@", n)
            case .failure(.failed(let reason)): self.status = L("重命名失败：%@", reason)
            }
        }
    }

    func startRename(_ item: FileItem) { startRenameURL(item.url) }
    func startRenameURL(_ url: URL) { editingRename = url; renameText = url.lastPathComponent }
    func commitRename() {
        guard let url = editingRename else { return }
        let newName = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        editingRename = nil
        let oldName = url.lastPathComponent
        guard !newName.isEmpty, newName != oldName,
              !newName.contains("/"), !newName.contains(":") else { return }
        FileTaskCenter.shared.run(title: L("正在重命名"), work: { _ in FileOps.renameResult(url, to: newName) }) { result in
            switch result {
            case .success(let dst):
                self.softRefresh(); self.selection = [dst]
                // 这条路径原本成功时不改 status（保留调用前的状态栏内容），所以只在撤销记录没保存住时
                // 才提示，不像其它调用点那样统一走 reportUndoSave（那会在成功时也覆盖 status）。
                if !self.pushUndo(L("重命名"), kind: .rename, pairs: [(from: url, to: dst)]) {
                    self.status = L("已完成，但撤销记录未能保存")
                }
            case .failure(.exists): self.status = L("已存在同名")
            case .failure: self.status = L("重命名失败")
            }
        }
    }

    // MARK: Quick Look / 集成
    func quicklook() {
        let urls = !selection.isEmpty ? Array(selection) : (previewURL.map { [$0] } ?? [])
        guard !urls.isEmpty else { return }
        QuickLook.toggle(urls)
    }
    func reveal(_ urls: [URL]) { if !urls.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(urls) } }
    func appsFor(_ url: URL) -> [URL] {
        let key = url.pathExtension.lowercased()
        if !key.isEmpty, let c = appsCache[key] { return c }
        let apps = NSWorkspace.shared.urlsForApplications(toOpen: url)
        var seen = Set<String>(); var out: [URL] = []
        for a in apps { let id = a.lastPathComponent; if !seen.contains(id) { seen.insert(id); out.append(a) } }
        out.sort { $0.deletingPathExtension().lastPathComponent.localizedStandardCompare($1.deletingPathExtension().lastPathComponent) == .orderedAscending }
        if !key.isEmpty { appsCache[key] = out }
        return out
    }
    func openWith(_ file: URL, app: URL) {
        NSWorkspace.shared.open([file], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    }
    func openInTerminal(_ dir: URL) {
        let ids = ["com.googlecode.iterm2", "com.mitchellh.ghostty", "com.apple.Terminal"]
        for id in ids {
            if let term = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
                NSWorkspace.shared.open([dir], withApplicationAt: term, configuration: NSWorkspace.OpenConfiguration())
                return
            }
        }
    }

    // MARK: 预读（进文件夹后台低并发预跑场景识别，点击即出）
    func preReadCurrentFolder() {
        // 仅当用户开启预读开关时执行
        guard UserDefaults.standard.bool(forKey: "preReadEnabled") else { return }
        preReadGen += 1
        let gen = preReadGen
        // 取当前激活栏非目录文件，跳过源码/开发文件及已缓存的
        let targets = activePane.items.filter {
            !$0.isDir && !$0.isPackage   // 包（.rtfd、.pvm、.utm…）以系统的 isPackageKey 为准，不靠扩展名清单
                && !FileFilter.shouldSkipForNaming($0.url)
                && scenarioStore.peek($0.url, model: model) == nil
        }.map { $0.url }
        guard !targets.isEmpty else { return }
        // 低优先级顺序执行，避免并发打爆 CPU / 模型
        Task.detached(priority: .utility) {
            for url in targets {
                // 检查是否已因目录切换而过期
                let isCurrent = await MainActor.run { gen == self.preReadGen }
                guard isCurrent else { return }
                // scenario(for:) 内部写缓存，此处只需 await 触发
                _ = await self.scenario(for: url)
            }
        }
    }

    // MARK: AI 整理（保留并入撤销栈）
    // 整理本夹时跳过源码/开发文件（batch 全扫，不想污染开发目录）
    func organize() async { await organizeURLs(items.filter { !$0.isDir && !$0.isPackage && !FileFilter.shouldSkipForNaming($0.url) }.map { $0.url }) }
    func organizeSelected() async { await organizeURLs(selectedFileURLs) }
    // 云盘在线文件的显式入口：用户主动要求才下载并读内容起名（默认路径 allowDownload=false，绝不偷偷下载）
    func organizeWithDownload(_ url: URL) async {
        status = L("☁︎ 正在下载在线文件…")
        await organizeURLs([url], allowDownload: true)
    }
    /// 整理（给出建议，不动文件）。可取消：调用方的任务被取消，或界面点「取消整理」（cancelOrganize），
    /// 已经读完的结果保留在列表里，没读的恢复原样。
    func organizeURLs(_ urls: [URL], allowDownload: Bool = false) async {
        guard !urls.isEmpty, !scanning else { return }
        let work = Task { await self.runOrganize(urls, allowDownload: allowDownload) }
        organizeTask = work
        await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        organizeTask = nil
    }

    func cancelOrganize() { organizeTask?.cancel() }

    private func runOrganize(_ urls: [URL], allowDownload: Bool) async {
        let tier = ollamaUp ? "ollama" : (LocalLLM.hasBaseModel ? "builtin_qwen" : "regex")   // 含完整版内置 0.5B
        Telemetry.track(.modelUsed(tier: tier, msBucket: 0))
        let pane = activePane   // 结果写回开始整理的那一栏，中途切标签也不串
        scanning = true; progress = 0
        let model = self.model
        let aiReady = aiAvailable   // 显式整理：缓存里当时没用上模型的结果，在模型可用时重算
        let total = urls.count; var done = 0
        organizeDone = 0; organizeTotal = total; organizeETA = nil
        let started = Date()
        let pending = Set(urls)
        pane.items = pane.items.map { var it = $0; if pending.contains(it.url) { it.organizing = true }; return it }
        status = L("正在整理 %lld / %lld", 0, total)
        var idx = 0
        while idx < urls.count && !Task.isCancelled {
            let batch = Array(urls[idx..<min(idx + 3, urls.count)])
            var map: [URL: Proposal] = [:]
            await withTaskGroup(of: Proposal?.self) { group in
                for u in batch {
                    group.addTask {
                        // 与场景卡共用缓存：点开过的文件不再重抽取、重推理；这里算出来的，场景卡也直接用
                        let analysis = await self.scenarioStore.analysis(for: u, model: model, allowDownload: allowDownload, refreshIfModelSlotMissing: aiReady)
                        if Task.isCancelled { return nil }
                        return await Core.propose(u, model: model, allowDownload: allowDownload, analysis: analysis)
                    }
                }
                for await p in group {
                    guard let p else { continue }
                    map[p.url] = p; done += 1
                    self.progress = Double(done) / Double(max(total, 1))
                }
            }
            // 结果边出边写进列表：这一批读完就能在对照表里看到
            pane.items = pane.items.map { item in
                guard let p = map[item.url] else { return item }
                var it = item; it.organizing = false; it.conf = p.confidence; it.reason = p.reason
                if p.changed { it.suggestion = p.newName; it.accept = p.defaultAccept } else { it.suggestion = nil; it.accept = false }
                return it
            }
            organizeDone = done
            let elapsed = Date().timeIntervalSince(started)
            organizeETA = done >= 3 && elapsed >= 2 ? Int((elapsed / Double(done) * Double(total - done)).rounded(.up)) : nil
            status = Self.organizingStatus(done: done, total: total, eta: organizeETA)
            idx += 3
        }
        let cancelled = Task.isCancelled
        pane.items = pane.items.map { var it = $0; it.organizing = false; return it }   // 没轮到的恢复原样
        scanning = false
        organizeETA = nil
        let counts = OrganizeCounts(pane.items)
        if cancelled {
            status = L("已取消整理，已读到的 %lld 个建议保留", counts.suggested)
        } else if counts.suggested > 0 {
            status = counts.summary
        } else if counts.kept > 0 {
            status = L("看过 %lld 个文件：都已是合适的名字，或没读出可命名的内容（原因见「读到」列）", counts.kept)
        }
    }

    static func organizingStatus(done: Int, total: Int, eta: Int?) -> String {
        var s = L("正在整理 %lld / %lld", done, total)
        if let eta { s += " · " + BrainViewState.etaText(eta) }
        return s + " · " + L("结果边读边出，随时可以取消，已读到的建议会保留")
    }
    // MARK: 场景识别（文件是某瞬间的残留 → 认出场景 → 改名稳赢/归位谨慎）
    // 缓存 / 同文件并发合并 / 取消传播都在 ScenarioCache 里（见该文件头部说明）。
    // 这里只做「读取时」才该做的事：归宿优先复用用户既有目录轴——用户随时可能新建「财务」之类的文件夹，
    // 所以不能固化进缓存；埋点每条缓存项只上报一次。
    private func presentScenario(_ analysis: ScenarioAnalysis, url: URL, report: Bool) -> ScenarioMatch {
        var m = analysis.match
        if report, m.hit, scenarioStore.claimReport(url) {
            Telemetry.track(.scenarioDetected(kind: m.kind.rawValue, conf: m.conf.rawValue, signals: 1))
        }
        if let b = existingBucket(matching: m.bucketKeywords) { m.folderHint = b }
        return m
    }

    /// 预读 / 演示用：不防抖、不随调用方取消而放弃（调用方取消时若别人还在等，计算照常完成）。
    func scenario(for url: URL) async -> ScenarioMatch {
        guard let analysis = await scenarioStore.analysis(for: url, model: model) else { return ScenarioMatch() }
        return presentScenario(analysis, url: url, report: true)
    }

    /// 缓存里已有这个文件的结果就同步返回（不计算、不上报）。场景卡据此决定是直接出卡还是先转圈。
    func cachedScenario(for url: URL) -> ScenarioMatch? {
        scenarioStore.peek(url, model: model).map { presentScenario($0, url: url, report: false) }
    }

    /// 选中某个文件后的场景识别（v0.7.4 F01）：命中缓存立刻返回；否则先等 `debounce`（键盘快速扫过一串文件时
    /// 中间的文件根本不会开跑），再识别。调用方的 Task 在任一阶段被取消（选中切走）就返回 nil——
    /// 调用方不得把 nil 当成「没识别出来」写进界面；若这是最后一个等待者，正在跑的抽取 / OCR / 模型调用也会被取消。
    func scenarioForSelection(_ url: URL, debounce: Duration = .milliseconds(250)) async -> ScenarioMatch? {
        if let analysis = scenarioStore.peek(url, model: model) { return presentScenario(analysis, url: url, report: true) }
        guard (try? await Task.sleep(for: debounce)) != nil, !Task.isCancelled else { return nil }
        guard let analysis = await scenarioStore.analysis(for: url, model: model), !Task.isCancelled else { return nil }
        return presentScenario(analysis, url: url, report: true)
    }
    // 当前目录里有没有用户已建的、语义匹配的子文件夹 → 优先用它，不另造一套
    func existingBucket(matching keys: [String]) -> String? {
        guard !keys.isEmpty else { return nil }
        for it in activePane.items where it.isDir {
            if keys.contains(where: { it.name.localizedCaseInsensitiveContains($0) }) { return it.name }
        }
        return nil
    }
    // 按场景归档：用业务日期拼好的完整名直接落到子文件夹，可撤销
    func fileScenario(_ url: URL, folder folderName: String, finalName: String?, kind: String = "unknown") {
        var dest = current
        for comp in folderName.split(separator: "/") where !comp.isEmpty { dest = dest.appendingPathComponent(String(comp)) }
        let destDir = dest
        Task.detached {
            let moveFlow = Telemetry.flow(.fileMove)
            do {
                try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
                var taken = Set<String>()
                let target = (finalName?.isEmpty == false) ? finalName! : url.lastPathComponent
                let to = destDir.appendingPathComponent(FileOps.collisionFreeName(destDir, target, &taken))
                let from = url
                try FileManager.default.moveItem(at: from, to: to)   // 失败即抛，不再假成功
                Telemetry.track(.fileFiled(kind: kind, success: true))
                moveFlow.finish(ok: true)
                await MainActor.run {
                    self.softRefresh()
                    let saved = self.pushUndo(L("归档"), pairs: [(from: from, to: to)])
                    self.reportUndoSave(saved, success: L("已归入 %@", folderName))
                    self.filingResult = FilingResult(count: 1, folderLabel: folderName, folderURL: destDir, fileURL: to)
                }
            } catch {
                Telemetry.track(.fileFiled(kind: kind, success: false))
                moveFlow.finish(ok: false, reason: Telemetry.classifyFileMoveError(error))
                await MainActor.run { self.status = L("归档失败：%@", error.localizedDescription) }
            }
        }
    }

    // MARK: 改名后顺手归位（2026-12-09 首日路径）
    // 改名只是「好名字」，用户要亲眼看到的是「文件去了对的地方」。归宿只取场景识别高把握给出的（filingReady），
    // 和右栏单张卡「改名并归入」同一判据；不自动移动——改名完成后在主区顶部给一条「全部归位（可撤销）」，用户点了才动。

    /// 改名前取一次：哪些文件有高把握归宿（场景结果按 URL 缓存，改名后 URL 就变了，所以必须先取）。
    func filingPlan(_ urls: [URL]) -> [URL: (folder: String, kind: String)] {
        var plan: [URL: (folder: String, kind: String)] = [:]
        for u in urls {
            guard let m = cachedScenario(for: u), m.hit, m.filingReady, let f = m.folderHint, !f.isEmpty else { continue }
            plan[u] = (f, m.kind.rawValue)
        }
        return plan
    }

    /// 改名完成后：把真的改成功的、有归宿的文件挂成归位候选（没有就什么也不出）。
    func offerFiling(_ plan: [URL: (folder: String, kind: String)], _ outcome: FileTaskOutcome) {
        guard !plan.isEmpty else { return }
        var offer: [FilingCandidate] = []
        for (src, dst) in zip(outcome.completedSources, outcome.completed) {
            if let p = plan[src] { offer.append(FilingCandidate(url: dst, folder: p.folder, kind: p.kind)) }
        }
        guard !offer.isEmpty else { return }
        filingResult = nil
        filingOffer = offer
        for c in offer { Telemetry.track(.renameOffered(kind: "filing_\(c.kind)")) }
    }

    func dismissFilingOffer() {
        for c in filingOffer { Telemetry.track(.renameRejected(kind: "filing_\(c.kind)")) }
        filingOffer = []
    }

    /// 「全部归位」：逐个移到各自目录下的归宿子文件夹（缺则建），一条撤销记录，完成后出结果条。
    func fileAllOffered() {
        let offer = filingOffer
        guard !offer.isEmpty else { return }
        filingOffer = []
        Task.detached {
            var pairs: [(from: URL, to: URL)] = []
            var firstDir: URL?; var firstLabel = ""
            var failed = 0
            var takenByDir: [URL: Set<String>] = [:]
            for c in offer {
                let moveFlow = Telemetry.flow(.fileMove)
                var destDir = c.url.deletingLastPathComponent()
                for comp in c.folder.split(separator: "/") where !comp.isEmpty { destDir = destDir.appendingPathComponent(String(comp)) }
                do {
                    try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
                    var taken = takenByDir[destDir] ?? []
                    let to = destDir.appendingPathComponent(FileOps.collisionFreeName(destDir, c.url.lastPathComponent, &taken))
                    takenByDir[destDir] = taken
                    try FileManager.default.moveItem(at: c.url, to: to)
                    pairs.append((from: c.url, to: to))
                    if firstDir == nil { firstDir = destDir; firstLabel = c.folder }
                    Telemetry.track(.fileFiled(kind: c.kind, success: true))
                    moveFlow.finish(ok: true)
                } catch {
                    failed += 1
                    Telemetry.track(.fileFiled(kind: c.kind, success: false))
                    moveFlow.finish(ok: false, reason: Telemetry.classifyFileMoveError(error))
                }
            }
            let done = pairs
            let dir = firstDir, label = firstLabel, failures = failed
            await MainActor.run {
                self.softRefresh()
                guard let dir, let first = done.first else {
                    self.status = L("归位失败：%lld 个文件没能移动", Int64(failures)); return
                }
                let saved = self.pushUndo(L("归位（%lld 个）", Int64(done.count)), kind: .move, pairs: done)
                var msg = L("已归位 %lld 个（可撤销）", Int64(done.count))
                if failures > 0 { msg += L("，失败 %lld 项", Int64(failures)) }
                self.reportUndoSave(saved, success: msg)
                self.filingResult = FilingResult(count: done.count, folderLabel: label, folderURL: dir, fileURL: first.to)
            }
        }
    }

    /// 「去看看」：进到归宿文件夹并选中刚放进去的文件
    func revealFilingResult() {
        guard let r = filingResult else { return }
        filingResult = nil
        activePane.navigate(to: r.folderURL, selecting: [r.fileURL])
    }

    /// 不授予「完全磁盘访问」也能用：用户在打开面板里亲手选的文件夹，macOS 允许读写（含 Downloads / Desktop / Documents）。
    /// 选完直接进去，并在右栏留下「整理这个文件夹」的入口。返回是否选了。
    @discardableResult
    func pickFolderWithoutFDA() -> Bool {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = L("整理这个文件夹")
        panel.message = L("选一个想整理的文件夹（比如「下载」）。不授予完全磁盘访问也行，Filewise 只读你选的这个。")
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
        guard panel.runModal() == .OK, let url = panel.url else { return false }
        Telemetry.permission(.fda, .limited)   // fda.limited = 没给完全磁盘访问、改走「只选一个文件夹」
        fdaBannerDismissed = true
        navigate(to: url)
        return true
    }

    // MARK: AI 冷启动演示（拖文件进空文件夹 → 读内容 → before→after → 一键应用，可撤销）
    func composeName(_ url: URL, _ m: ScenarioMatch) -> String {
        // 统一走命名模板，日期位置/格式/分隔符由模板决定
        NamingTemplate.current.render(base: m.base, date: m.datePrefix, ext: url.pathExtension)
    }
    func demoProposals(_ urls: [URL]) async -> [DemoItem] {
        var out: [DemoItem] = []
        for u in urls.prefix(12) {
            let m = await scenario(for: u)
            guard m.hit, m.renameReady, !m.base.isEmpty else { continue }
            let nn = composeName(u, m)
            if nn != u.lastPathComponent {
                out.append(DemoItem(url: u, oldName: u.lastPathComponent, newName: nn, recognized: m.recognized))
            }
        }
        return out
    }
    func applyDemo(_ items: [DemoItem]) {
        // 逐个 moveItem 放后台（旧版在主线程串行改名，网络卷上会冻结界面）；撤销记录与文案照旧
        let jobs = items.filter(\.accept).map { (url: $0.url, newName: $0.newName) }
        guard !jobs.isEmpty else { return }
        let plan = filingPlan(jobs.map(\.url))
        Telemetry.track(.renameAccepted(kind: "demo"))   // 示例 / 拖入文件的一键应用（此前不打点，漏斗里看不见）
        FileTaskCenter.shared.run(title: L("正在重命名"), work: { control in
            FileOps.batchRename(jobs, control: control)
        }) { outcome in
            guard !outcome.actions.isEmpty || !outcome.failures.isEmpty else { self.softRefresh(); return }
            self.finishFileTask(outcome, undoName: L("改名（%lld 个）", jobs.count), preferred: .rename, verb: L("改名"), select: false,
                                success: { L("已重命名 %lld 个（可撤销）", Int64($0)) })
            self.offerFiling(plan, outcome)
        }
    }

    func setAccept(_ url: URL, _ v: Bool) { if let i = activePane.items.firstIndex(where: { $0.url == url }) { activePane.items[i].accept = v } }
    func setSuggestion(_ url: URL, _ v: String) { if let i = activePane.items.firstIndex(where: { $0.url == url }) { activePane.items[i].suggestion = v } }
    func clearSuggestions() { activePane.items = activePane.items.map { var it = $0; it.suggestion = nil; it.accept = false; it.conf = "—"; it.reason = ""; it.organizing = false; return it } }

    func applyRenames() {
        // 批量 moveItem 放后台（旧版主线程串行 N 次改名，网络卷上冻结界面）。applying 的联动照旧：
        // 开始时置真、全部改完回到主线程再置假，期间「应用改名」按钮的禁用逻辑不变。
        let jobs = activePane.items.compactMap { item -> (url: URL, newName: String)? in
            guard item.accept, let sug = item.suggestion, sug != item.name else { return nil }
            return (url: item.url, newName: sug)
        }
        applying = true
        let plan = filingPlan(jobs.map(\.url))
        if !jobs.isEmpty {
            // 整理本夹的「应用 · n」此前不打点：漏斗只看得到右栏单张卡的采用，批量这条主路径是盲区
            Telemetry.track(.renameAccepted(kind: "batch"))
            OnboardingFlags.markAcceptedRename(); OnboardingFlags.noteFirstWin(demo: false, ai: aiAvailable)
        }
        FileTaskCenter.shared.run(title: L("正在重命名"), work: { control in
            FileOps.batchRename(jobs, control: control)
        }) { outcome in
            self.applying = false
            guard !outcome.actions.isEmpty || !outcome.failures.isEmpty else { self.softRefresh(); return }
            self.finishFileTask(outcome, undoName: L("改名（%lld 个）", jobs.count), preferred: .rename, verb: L("改名"), select: false,
                                success: { L("已改名 %lld 个（可撤销）", Int64($0)) })
            self.offerFiling(plan, outcome)
        }
    }

    // 批量规则改名 → 写入 suggestion，复用 AI 预览/应用
    func applyBatchRule(find: String, replace: String, prefix: String, addSeq: Bool) {
        var seq = 1
        // 选了两个以上就只改选中的；没选或只选一个（多半是顺手点到的）才是整个文件夹
        let scope: Set<URL>? = activePane.selection.count > 1 ? activePane.selection : nil
        activePane.items = activePane.items.map { it in
            if it.isDir || it.isPackage { return it }   // 包是整体，名字不拆
            if let scope, !scope.contains(it.url) { return it }
            var base = (it.name as NSString).deletingPathExtension
            let ext = (it.name as NSString).pathExtension
            if !find.isEmpty { base = base.replacingOccurrences(of: find, with: replace) }
            if !prefix.isEmpty { base = prefix + base }
            if addSeq { base = base + String(format: "_%03d", seq); seq += 1 }
            let newName = ext.isEmpty ? base : base + "." + ext
            var n = it
            n.suggestion = newName != it.name ? newName : nil
            n.accept = newName != it.name
            n.conf = "high"; n.reason = L("批量规则")
            return n
        }
        status = L("批量规则已生成建议，检查后点应用")
    }
}
