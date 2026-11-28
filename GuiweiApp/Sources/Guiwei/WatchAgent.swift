import Foundation
import AppKit
import CoreServices
import Observation
import FilewiseCore

// 后台盯梢：FSEvents 盯 Downloads/Desktop，文件一落地就读内容、备好命名方案进待办队列。
// 全本地、永不自动改名——只「备方案」，用户一眼确认才动。默认关，菜单栏一键开。
@MainActor
@Observable
final class WatchAgent {
    static let shared = WatchAgent()

    struct Item: Identifiable, Equatable {
        let id = UUID()
        let url: URL
        let oldName: String
        let newName: String
        let recognized: String
        let kind: String        // ScenarioKind.rawValue，遥测用（英文 token）
        let kindLabel: String   // 中文展示用
        var lastError: String?  // 采用失败时的错误文案；非 nil 时该条留在待确认列表里，供用户看到原因、重试或忽略
        static func == (a: Item, b: Item) -> Bool { a.url == b.url && a.newName == b.newName }
    }

    private(set) var pending: [Item] = []
    var enabled: Bool {
        get { UserDefaults.standard.bool(forKey: "agentEnabled") }
        set { UserDefaults.standard.set(newValue, forKey: "agentEnabled"); newValue ? start() : stop() }
    }
    /// 当前盯梢文件夹列表（计算属性，从 UserDefaults 读取；供内部 start/stop 使用）
    var watchedFolders: [URL] {
        let fm = FileManager.default
        // 键存在（哪怕空数组）= 用户显式设定，照用（清空 = 不盯任何文件夹，不擅自恢复）；只有键缺失（首次）才回退默认
        if let paths = UserDefaults.standard.stringArray(forKey: "watchedFolderPaths") {
            return paths.map { URL(fileURLWithPath: $0) }
                .filter { fm.fileExists(atPath: $0.path) }
        }
        let h = fm.homeDirectoryForCurrentUser
        return [h.appendingPathComponent("Downloads"), h.appendingPathComponent("Desktop")]
            .filter { fm.fileExists(atPath: $0.path) }
    }

    /// 供设置页读取当前盯梢文件夹列表（语义同 watchedFolders）
    var watchedFolderURLs: [URL] { watchedFolders }

    /// 供设置页添加一个盯梢文件夹（去重后持久化；若已启用则立即重挂监听）
    func addWatchedFolder(_ url: URL) {
        var paths = UserDefaults.standard.stringArray(forKey: "watchedFolderPaths")
            ?? defaultFolderPaths()
        let p = url.path
        guard !paths.contains(p) else { return }
        paths.append(p)
        UserDefaults.standard.set(paths, forKey: "watchedFolderPaths")
        if enabled { start() }
    }

    /// 供设置页移除一个盯梢文件夹（持久化；若已启用则立即重挂监听）
    func removeWatchedFolder(_ url: URL) {
        var paths = UserDefaults.standard.stringArray(forKey: "watchedFolderPaths")
            ?? defaultFolderPaths()
        let p = url.path
        paths.removeAll { $0 == p }
        UserDefaults.standard.set(paths, forKey: "watchedFolderPaths")
        if enabled { start() }
    }

    /// 首次无 UserDefaults 值时的默认路径列表（内部辅助，不对外暴露）
    private func defaultFolderPaths() -> [String] {
        let h = FileManager.default.homeDirectoryForCurrentUser
        return [h.appendingPathComponent("Downloads").path,
                h.appendingPathComponent("Desktop").path]
    }

    @ObservationIgnored private var streams: [FSEventStreamRef] = []
    @ObservationIgnored private var seen = Set<String>()
    @ObservationIgnored private var model: String { UserDefaults.standard.string(forKey: "preferredModel") ?? "qwen2.5:7b" }

    func bootIfEnabled() { if enabled { start() } }

    func start() {
        stop()
        // 提前触发 Downloads/Desktop 的 TCC 授权框（开启时弹，而不是等第一个文件读时才弹）
        let folders = watchedFolders
        Task.detached { for f in folders { _ = try? FileManager.default.contentsOfDirectory(atPath: f.path) } }
        for f in folders { watch(f) }
    }
    func stop() {
        for s in streams { FSEventStreamStop(s); FSEventStreamInvalidate(s); FSEventStreamRelease(s) }
        streams = []
    }

    private func watch(_ folder: URL) {
        let cb: FSEventStreamCallback = { _, info, count, pathsPtr, flagsPtr, _ in
            let agent = Unmanaged<WatchAgent>.fromOpaque(info!).takeUnretainedValue()
            let paths = Unmanaged<CFArray>.fromOpaque(pathsPtr).takeUnretainedValue() as NSArray
            let flags = UnsafeBufferPointer(start: flagsPtr, count: count)
            var hits: [String] = []
            for i in 0..<count {
                let fl = flags[i]
                let isFile = fl & UInt32(kFSEventStreamEventFlagItemIsFile) != 0
                let created = fl & UInt32(kFSEventStreamEventFlagItemCreated) != 0
                let renamed = fl & UInt32(kFSEventStreamEventFlagItemRenamed) != 0
                if isFile && (created || renamed), let path = paths.object(at: i) as? String { hits.append(path) }
            }
            if !hits.isEmpty { Task { @MainActor in for p in hits { agent.onNewFile(URL(fileURLWithPath: p)) } } }
        }
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                       retain: nil, release: nil, copyDescription: nil)
        // IgnoreSelf：跳过本进程自己产生的文件系统事件（如 accept() 里的改名），
        // 避免改名后再被自己的写回触发一轮不必要的重复抽取/LLM 推理。有 seen 去重 + 2s 去抖兜底，非死循环隐患，纯优化。
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagIgnoreSelf)
        guard let stream = FSEventStreamCreate(nil, cb, &ctx, [folder.path] as CFArray,
                FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 1.0, flags) else { return }
        FSEventStreamSetDispatchQueue(stream, DispatchQueue.global(qos: .utility))
        FSEventStreamStart(stream)
        streams.append(stream)
    }

    private func onNewFile(_ url: URL) {
        let p = url.path
        let name = url.lastPathComponent
        guard !seen.contains(p), !name.hasPrefix(".") else { return }
        // 安全修复：跳过源码、开发目录内文件，避免对 .py/.h/.c 等产生改名建议
        if FileFilter.shouldSkipForNaming(url) { return }
        let ext = url.pathExtension.lowercased()
        if ["crdownload", "part", "download", "tmp", "partial"].contains(ext) { return }   // 跳过下载中间态
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))   // 等写完/下载完
            guard FileManager.default.fileExists(atPath: p), !seen.contains(p) else { return }
            var isDir: ObjCBool = false
            FileManager.default.fileExists(atPath: p, isDirectory: &isDir)
            if isDir.boolValue { return }
            seen.insert(p)
            await process(url)
        }
    }

    private func process(_ url: URL) async {
        let (text, src) = await Extractor.extract(url)
        let m = await ScenarioDetector.detect(url: url, text: text, src: src, model: model)
        guard m.hit, m.renameReady, !m.base.isEmpty, m.conf != .low else { return }   // 只收有把握的
        let newName = NamingTemplate.current.render(base: m.base, date: m.datePrefix, ext: url.pathExtension)
        guard newName != url.lastPathComponent, !pending.contains(where: { $0.url == url }) else { return }
        pending.insert(Item(url: url, oldName: url.lastPathComponent, newName: newName,
                            recognized: m.recognized, kind: m.kind.rawValue, kindLabel: m.kind.label), at: 0)
        AppHooks.shared.onAgentPending(pending.count)
    }

    // 采用：就地改名，可撤销（若有打开的窗口，撤销并入那个窗口的栈）。
    // 移动失败不再静默当作已处理——留在待确认列表，写错误文案供用户看到原因、重试或手动忽略。
    func accept(_ item: Item) {
        let dir = item.url.deletingLastPathComponent()
        var taken = Set<String>()
        let target = FileOps.collisionFreeName(dir, item.newName, &taken)
        let dst = dir.appendingPathComponent(target)
        guard FileManager.default.fileExists(atPath: item.url.path), dst != item.url else { dismiss(item); return }
        let from = item.url
        let moveFlow = Telemetry.flow(.fileMove)
        do {
            try FileManager.default.moveItem(at: from, to: dst)
            if let s = AppHooks.shared.active {
                if !s.pushUndo(L("盯梢改名"), kind: .rename, pairs: [(from: from, to: dst)]) {
                    s.status = L("已完成，但撤销记录未能保存")
                }
                s.softRefresh()
            }
            Telemetry.track(.fileFiled(kind: item.kind, success: true))
            moveFlow.finish(ok: true)
            dismiss(item)
        } catch {
            if let idx = pending.firstIndex(where: { $0.id == item.id }) {
                pending[idx].lastError = L("移动失败：%@", error.localizedDescription)
            }
            Telemetry.track(.fileFiled(kind: item.kind, success: false))
            moveFlow.finish(ok: false, reason: Telemetry.classifyFileMoveError(error))
        }
    }
    func acceptAll() { for it in pending { accept(it) } }
    func dismiss(_ item: Item) {
        pending.removeAll { $0.id == item.id }
        AppHooks.shared.onAgentPending(pending.count)
    }
    func clear() { pending = []; AppHooks.shared.onAgentPending(0) }
}
