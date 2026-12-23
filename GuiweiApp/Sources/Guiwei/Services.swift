import Foundation
import AppKit
import QuickLookThumbnailing
import UniformTypeIdentifiers
import FilewiseCore

/// 目录为什么没列出来
enum DirectoryListError: Equatable, Sendable {
    case notFound            // 路径不存在（或不是文件夹）
    case permissionDenied    // 无权限，含系统隐私（TCC）拦截
    case volumeUnavailable   // 所在卷已经卸载 / 设备没了（确定回不来，除非重新挂载）
    case temporarilyUnavailable   // 网络卷超时 / 断连、磁盘偶发 I/O 错误：多半过一会儿就好，不能当成「不存在」
    case other(String)       // 其他读取失败，带系统给的原因
    /// 路径确定已经没了，窗格应自动回退到最近存在的上层。
    /// 暂时性错误（temporarilyUnavailable）不在此列：SMB 抖一下就把用户踢到 /Volumes 甚至 /，网络恢复后还得一层层点回去。
    var shouldFallBack: Bool { self == .notFound || self == .volumeUnavailable }
}

struct DirectoryListing: Sendable {
    var items: [FileItem]
    var error: DirectoryListError?   // nil = 列出来了（items 为空就是真的空文件夹）
}

// 目录加载（nonisolated，整体在后台线程跑，避免主线程卡顿）
enum FileLister {
    /// UTType → 系统本地化类型描述的缓存，键是扩展名原样（不转小写，保证与逐文件现查的结果一致）。
    /// 一个目录几千个文件通常只有几十种扩展名，逐文件 `UTType(filenameExtension:)` 是纯浪费。
    /// 只缓存系统给的描述（nil 也缓存，免得反复查不存在的扩展名）；兜底文案「PDF 文件」含 L()，
    /// 界面语言可即时切换，所以每次现拼，不进缓存。
    private final class KindDescriptionCache: @unchecked Sendable {
        private let lock = NSLock()
        private var table: [String: String?] = [:]
        func description(forExtension ext: String) -> String? {
            lock.lock(); defer { lock.unlock() }
            if let hit = table[ext] { return hit }
            let d = UTType(filenameExtension: ext)?.localizedDescription
            table[ext] = .some(d)
            return d
        }
    }
    private static let kindDescriptions = KindDescriptionCache()

    static func kindOf(_ url: URL, isDir: Bool) -> String {
        if isDir { return L("文件夹") }
        let ext = url.pathExtension
        if !ext.isEmpty, let d = kindDescriptions.description(forExtension: ext) { return d }
        return ext.isEmpty ? L("文件") : ext.uppercased() + L(" 文件")
    }

    // 预取键：目录枚举时一次取全，之后逐文件只读 URL 内缓存，不再二次下探。
    // 刻意不含 .ubiquitousItemDownloadingStatusKey：实测它是整个列目录的头号开销——
    // 1,970 个文件 270 ms 里约 220 ms 是它（iCloud 目录里每项约 1.2 ms，166 项的 ~/Documents 要 200 ms），
    // 放进预取键也救不了：预取本身 116 ms，之后逐文件读取还要再付约 94 ms（该键不进 URL 缓存）。
    // 「在线文件」标记只靠 dataless 特征（逻辑大小 > 0 而本地 0 块）：macOS 14 起 iCloud 驱逐的文件
    // 也是 dataless，二者一致；真正决定「会不会读内容 / 触发下载」的闸在 Extractor.isOnlineOnly，
    // 仍然优先看 iCloud 权威状态，不受这里影响。
    // isPackage / isSymbolicLink 决定「当文件还是当文件夹」；addedToDirectoryDate 供「添加日期」列。
    private static let listKeys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .totalFileAllocatedSizeKey,
        .contentModificationDateKey, .creationDateKey, .addedToDirectoryDateKey, .isHiddenKey, .isAliasFileKey,
        .isPackageKey, .isSymbolicLinkKey, .tagNamesKey]
    private static let listKeySet = Set(listKeys)

    /// 兼容旧调用：只要条目，不关心为什么列不出来。
    static func list(_ folder: URL, showHidden: Bool) -> [FileItem] {
        listing(folder, showHidden: showHidden).items
    }

    /// 列目录，并把「真的空」「无权限」「不存在」「卷不可用」区分开（旧版一律吞成空数组，
    /// 窗格会把无权限的文件夹当成空文件夹，弹出「把杂乱的文件拖进来」）。
    /// isCancelled：连续快速导航时，过期的列举尽早放弃（每 256 项问一次）。
    static func listing(_ folder: URL, showHidden: Bool, isCancelled: () -> Bool = { false }) -> DirectoryListing {
        let fm = FileManager.default
        let opts: FileManager.DirectoryEnumerationOptions = showHidden ? [] : [.skipsHiddenFiles]
        let urls: [URL]
        do {
            let all = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: listKeys, options: opts)
            // 显示隐藏文件时仍藏起访达的视图缓存 .DS_Store（使用习惯，默认开）
            urls = showHidden && Habits.hideDSStore ? all.filter { $0.lastPathComponent != ".DS_Store" } : all
        } catch {
            return DirectoryListing(items: [], error: classify(error, folder: folder))
        }
        var out: [FileItem] = []
        out.reserveCapacity(urls.count)
        // 替身要读书签才知道指向哪：失效的网络卷替身可能每个都等很久，整次列举只给 2 秒预算，超了的替身当普通文件
        let aliasDeadline = DispatchTime.now() + .seconds(2)
        for (i, u) in urls.enumerated() {
            if i & 0xFF == 0, isCancelled() { break }
            out.append(makeItem(u, aliasDeadline: aliasDeadline))
        }
        return DirectoryListing(items: out, error: nil)
    }

    static func makeItem(_ u: URL, aliasDeadline: DispatchTime = .distantFuture) -> FileItem {   // 搜索结果（SearchModel）也用它建项
        let v = try? u.resourceValues(forKeys: listKeySet)
        var isDir = v?.isDirectory ?? false
        var isPackage = v?.isPackage ?? false
        let isSymlink = v?.isSymbolicLink ?? false
        let isAlias = v?.isAliasFile ?? false
        var linkTarget: URL? = nil
        // 符号链接 / 替身：isDirectory 不跟随链接，所以要自己看目标。指向文件夹的当文件夹（双击进入目标），
        // 指向包（App 等）的当包，其余当文件。
        if isSymlink || (isAlias && DispatchTime.now() < aliasDeadline) {
            let target: URL? = isSymlink
                ? u.resolvingSymlinksInPath()
                : try? URL(resolvingAliasFileAt: u, options: [.withoutUI, .withoutMounting])
            if let t = target, let tv = try? t.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey]) {
                if tv.isPackage == true { isPackage = true }
                else if tv.isDirectory == true { isDir = true; linkTarget = t }
            }
        }
        if isPackage { isDir = false }   // 包是文件：双击 / ⌘↓ / ⌘O 是打开（启动）
        // 云盘在线文件（dataless）：逻辑大小>0 但本地 0 块（iCloud / 三方 File Provider 通用）。符号链接的「大小」是路径长度，不算。
        let logical = Int64(v?.fileSize ?? 0), alloc = Int64(v?.totalFileAllocatedSize ?? 0)
        let online = !isDir && !isPackage && !isSymlink && logical > 0 && alloc == 0
        let modified = v?.contentModificationDate ?? Date.distantPast
        let created = v?.creationDate ?? v?.contentModificationDate ?? Date.distantPast
        let kind: String
        if isDir { kind = L("文件夹") }
        else if isPackage { kind = packageKind(u) }
        else { kind = kindOf(u, isDir: false) }
        return FileItem(url: u, name: u.lastPathComponent, isDir: isDir,
                        size: logical > 0 ? logical : alloc,   // 在线文件用逻辑大小显示，别显示 0
                        modified: modified,
                        created: created,
                        added: v?.addedToDirectoryDate ?? created,
                        kind: kind,
                        tags: v?.tagNames ?? [],
                        isHidden: v?.isHidden ?? false,
                        isAlias: isAlias,
                        isOnline: online,
                        isPackage: isPackage,
                        isSymlink: isSymlink,
                        linkTarget: linkTarget)
    }

    /// 包的真实种类（「应用程序」「Pages 文稿」…），读不到就退回按扩展名。
    private static func packageKind(_ u: URL) -> String {
        if let d = (try? u.resourceValues(forKeys: [.localizedTypeDescriptionKey]))?.localizedTypeDescription, !d.isEmpty { return d }
        return kindOf(u, isDir: false)
    }

    /// 把 contentsOfDirectory 抛出的错误归类。取 POSIX errno（Cocoa 错误的 underlying 里也有）和 Cocoa 码一起判断。
    /// volumeRootExists 可注入，测试里不用真的拔盘。
    static func classify(_ error: Error, folder: URL, volumeRootExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> DirectoryListError {
        let ns = error as NSError
        var errno_: Int32?
        if ns.domain == NSPOSIXErrorDomain { errno_ = Int32(ns.code) }
        else if let u = ns.userInfo[NSUnderlyingErrorKey] as? NSError, u.domain == NSPOSIXErrorDomain { errno_ = Int32(u.code) }
        let cocoa: CocoaError.Code? = ns.domain == NSCocoaErrorDomain ? CocoaError.Code(rawValue: ns.code) : nil

        if errno_ == EACCES || errno_ == EPERM || cocoa == .fileReadNoPermission || cocoa == .fileWriteNoPermission {
            return .permissionDenied
        }
        // /Volumes/<卷名>/… 下面出任何读取错误，只要卷根都没了 = 卷被推出，不是文件夹被删、也不是暂时的
        let comps = folder.standardizedFileURL.pathComponents
        let volumeRootGone = comps.count >= 3 && comps[1] == "Volumes" && !volumeRootExists("/Volumes/" + comps[2])
        let deviceGone: [Int32] = [ENXIO, ENODEV]
        let transient: [Int32] = [EIO, ETIMEDOUT, EHOSTDOWN, EHOSTUNREACH, ENOTCONN, ESTALE, ENETDOWN, ENETUNREACH, ECONNRESET]
        if let e = errno_, deviceGone.contains(e) { return .volumeUnavailable }
        if let e = errno_, transient.contains(e) { return volumeRootGone ? .volumeUnavailable : .temporarilyUnavailable }
        if errno_ == ENOENT || errno_ == ENOTDIR || cocoa == .fileReadNoSuchFile || cocoa == .fileNoSuchFile {
            return volumeRootGone ? .volumeUnavailable : .notFound
        }
        return .other(ns.localizedDescription)
    }

    /// 最近存在的上层文件夹（目录被删 / 卷被推出后窗格回退的落点）。到根为止。
    static func nearestExistingAncestor(of url: URL) -> URL {
        let fm = FileManager.default
        var u = url.standardizedFileURL
        while u.path != "/" {
            u = u.deletingLastPathComponent().standardizedFileURL
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: u.path, isDirectory: &isDir), isDir.boolValue { return u }
        }
        return URL(fileURLWithPath: "/")
    }

    static func freeSpace(_ folder: URL) -> String {
        // 新建 URL：NSURL 会缓存它已经读过的资源值，同一个 URL 对象反复读，可用空间可能一直是第一次的数
        let fresh = URL(fileURLWithPath: folder.path)
        if let cap = (try? fresh.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage {
            return sizeStr(Int64(cap)) + L(" 可用")
        }
        return ""
    }
}

// 缩略图缓存（actor，url+size 键，QL 生成，generic icon 兜底）。
// v0.7.4 F11：原来是一个只增不减的字典，翻几千个图片文件夹内存就一路涨；现在用 NSCache 设上限
// （数量 ≈400、总成本 ≈64 MB，成本 = 像素 × 4 字节，内存吃紧时系统还会再清），
// 并且同一个键的并发请求只生成一次（网格里同一屏的格子、详情面板和列表会同时要同一张图）。
actor ThumbnailCache {
    /// 生成器可注入：测试用替身，不碰 QuickLook。返回 nil = 生成失败（上层回退通用图标）。
    typealias Generator = @Sendable (URL, CGFloat, CGFloat) async -> NSImage?

    private let cache = NSCache<NSString, NSImage>()
    private var inFlight: [String: Task<NSImage?, Never>] = [:]
    private let generate: Generator

    init(countLimit: Int = 400, totalCostLimit: Int = 64 * 1024 * 1024,
         generate: @escaping Generator = ThumbnailCache.quickLookGenerator) {
        cache.countLimit = countLimit
        cache.totalCostLimit = totalCostLimit
        self.generate = generate
    }

    static let quickLookGenerator: Generator = { url, size, scale in
        let req = QLThumbnailGenerator.Request(
            fileAt: url,
            size: CGSize(width: size, height: size),
            scale: max(scale, 1),
            representationTypes: .thumbnail)
        if let rep = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: req) {
            return rep.nsImage
        }
        return nil
    }

    /// 缓存成本：按最大那份表示的像素数 × 4 字节；没有像素信息的矢量表示退回点尺寸估算。至少为 1。
    nonisolated static func cost(of image: NSImage) -> Int {
        let pixels = image.representations.map { $0.pixelsWide * $0.pixelsHigh }.max() ?? 0
        let bytes = (pixels > 0 ? pixels : Int(image.size.width * image.size.height)) * 4
        return max(bytes, 1)
    }

    /// 键里带修改时间和字节数：文件被改过（重新导出的图、编辑过的文稿）就是另一个键，不再一直显示旧图。
    nonisolated static func cacheKey(_ url: URL, size: CGFloat) -> String {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return "\(url.path)|\(Int(size))" }
        return "\(url.path)|\(Int(size))|\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)|\(info.st_size)"
    }

    func thumbnail(_ url: URL, size: CGFloat, scale: CGFloat) async -> NSImage? {
        let key = Self.cacheKey(url, size: size)
        if let img = cache.object(forKey: key as NSString) { return img }
        // 同键已在生成：直接等那一次的结果（生成体跑在 actor 之外，等待期间别的键照常进出）
        if let running = inFlight[key] { return await running.value }
        let generate = self.generate
        let task = Task<NSImage?, Never> { await generate(url, size, scale) }
        inFlight[key] = task
        let img = await task.value
        inFlight[key] = nil
        if let img { cache.setObject(img, forKey: key as NSString, cost: Self.cost(of: img)) }
        return img
    }
}

// 目录监听（DispatchSource）。去抖在自己的后台队列上做，绝不按事件数淹没主线程。
final class FSWatcher {
    private var source: DispatchSourceFileSystemObject?
    private var fd: Int32 = -1
    private let onChange: () -> Void
    private let queue = DispatchQueue(label: "filewise.fswatcher")
    private var work: DispatchWorkItem?

    init?(_ url: URL, onChange: @escaping () -> Void) {
        self.onChange = onChange
        fd = open(url.path, O_EVTONLY)
        guard fd >= 0 else { return nil }
        let s = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .rename, .delete],
            queue: queue)
        s.setEventHandler { [weak self] in self?.schedule() }
        let capturedFd = fd
        s.setCancelHandler { close(capturedFd) }
        source = s
        s.resume()
    }

    // 在 queue 上反复取消+重排，只有安静 0.5s 后才 hop 一次主线程
    // 持续写入的目录（下载中、日志、解压）永远安静不下来：从第一条没送出的事件起最多等 maxWait 就刷新一次。
    private var firstPending: DispatchTime?
    static let maxWait: TimeInterval = 2
    private func schedule() {
        work?.cancel()
        let cb = onChange
        let now = DispatchTime.now()
        let first = firstPending ?? now
        firstPending = first
        let item = DispatchWorkItem { [weak self] in
            self?.firstPending = nil
            DispatchQueue.main.async { cb() }
        }
        work = item
        queue.asyncAfter(deadline: min(now + 0.5, first + Self.maxWait), execute: item)
    }

    func stop() { source?.cancel(); source = nil; work?.cancel() }
    deinit { source?.cancel() }
}

// 文件操作引擎：命名工具在这里，转移 / 废纸篓 / 压缩解压 / 改名的执行体在 FileOperations.swift（extension FileOps）。
// 旧的 copy / move / duplicate / zip / extract 遇错整批中止、调用方再 try? 吞错，2026-10-05 起整体换掉。
// 「名字被占用」一律按 lstat 判断（exists）：坏掉的替身 / 符号链接 fileExists 说不存在，实际却占着名字。
enum FileOps {
    static func collisionFree(_ dir: URL, _ name: String) -> URL {
        let first = dir.appendingPathComponent(name)
        if !exists(first) { return first }
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var n = 2
        while true {
            let nn = ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)"
            let u = dir.appendingPathComponent(nn)
            if !exists(u) { return u }
            n += 1
        }
    }

    static func collisionFreeName(_ dir: URL, _ name: String, _ taken: inout Set<String>) -> String {
        func free(_ n: String) -> Bool { !taken.contains(n) && !exists(dir.appendingPathComponent(n)) }
        if free(name) { return name }
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var n = 2
        while true {
            let nn = ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)"
            if free(nn) { return nn }
            n += 1
        }
    }
}
