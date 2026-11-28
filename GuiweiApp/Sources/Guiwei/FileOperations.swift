import Foundation
import Darwin
import FilewiseCore

// 文件操作引擎（2026-10-05 文件管理器基本功 A 线，方案 docs/2026-10-05-文件管理器基本功-方案.md）。
//
// 第一性原理：用户眼里「拷贝 120 个文件」是一件事——要么看得到它在走、能叫停、结束时如实告诉我哪几个没成，
// 要么它快到根本不用看。旧实现每个入口各写一份 try FileManager……，遇错整批中止、前面做完的不记撤销、
// 调用方再 try? 吞掉报「已移动 0 项」。这里把粘贴 / 拷贝 / 移动 / 重复 / 拖放 / 压缩 / 解压 / 移到废纸篓
// 收成同一种形状：后台逐项执行 → 单项失败不连坐 → 结果里有「实际完成的动作」，撤销只记这些动作。
//
// 本文件只碰文件系统，不碰界面状态（nonisolated），测试可以在临时目录里直接调用；
// 任务调度 / 冲突窗口 / 撤销落盘在 FileTasks.swift。
//
// 三条硬约束在这里落地：
// 1. 永不删除用户文件。「替换」时被换掉的旧文件进废纸篓；删除只用于两类东西：
//    我们自己刚建的半成品（隐藏临时名，失败 / 取消时清理，removePartial），以及跨卷移动里已经拷贝成功的源
//    （移动语义本身，removeTree；动手前先用 removalBlocker 预检源能否被完整移除，移除半路失败如实记账，见 B1）。
// 2. 绝不覆盖。所有落地都走「先写到隐藏临时名，再 renamex_np(RENAME_EXCL) 换成正式名」：
//    实测 copyfile 递归拷贝时目标若已是文件夹，会把源整个拷「进去」并返回成功，COPYFILE_EXCL 挡不住，
//    所以绝不能让 copyfile 直接写正式名。
// 3. 每一步可撤销：结果里的 actions 按执行顺序记录（替换 = 旧文件进废纸篓 + 新文件就位），原样进撤销日志。

// MARK: - 进度与取消（后台写、主线程读，锁保护）

struct FileTaskProgress: Sendable, Equatable {
    var itemsDone = 0
    var itemsTotal = 0
    var bytesDone: Int64 = 0
    var bytesTotal: Int64 = 0
    var currentName = ""

    /// 0…1。有字节总量按字节算（拷贝），否则按项数（同卷移动、废纸篓）；都没有时 nil = 不定进度（压缩 / 解压）。
    var fraction: Double? {
        if bytesTotal > 0 { return min(1, Double(bytesDone) / Double(bytesTotal)) }
        if itemsTotal > 0 { return min(1, Double(itemsDone) / Double(itemsTotal)) }
        return nil
    }
}

final class FileTaskControl: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var progress = FileTaskProgress()
    private var publishPending = false
    /// 主队列上回调，最多每 50 ms 一次（中间值合并掉）——copyfile 每写一块就回调一次，不能每次都打到主线程。
    /// 必须在任务开始前设好；测试里可以不设。
    var onProgress: ((FileTaskProgress) -> Void)?
    /// 测试钩子：每完成一个顶层条目后在后台线程同步调用，参数是已完成数（用来在批量中途发取消）。
    var onItemFinished: ((Int) -> Void)?
    /// 测试钩子：copyfile 每写完一块数据后在后台线程同步调用，参数是这次拷贝已写的字节数（用来在单个文件拷到一半时发取消）。
    var onBytesCopied: ((Int64) -> Void)?

    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    var snapshot: FileTaskProgress { lock.lock(); defer { lock.unlock() }; return progress }

    func update(_ body: (inout FileTaskProgress) -> Void) {
        lock.lock()
        body(&progress)
        let schedule = onProgress != nil && !publishPending
        if schedule { publishPending = true }
        lock.unlock()
        guard schedule else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [self] in
            lock.lock(); publishPending = false; let p = progress; let cb = onProgress; lock.unlock()
            cb?(p)
        }
    }

    func finishItem() {
        var n = 0
        update { $0.itemsDone += 1; n = $0.itemsDone }
        onItemFinished?(n)
    }
}

// MARK: - 计划、冲突与结果

enum TransferMode: Sendable { case copy, move }

/// 同名冲突的处置。merge 只对「文件夹对文件夹」有意义，其余组合按保留两者处理。
enum ConflictChoice: Sendable, Equatable { case replace, skip, keepBoth, merge }

struct TransferEntry: Sendable {
    let source: URL
    let destination: URL
    /// 拷进源文件夹本身（⌘D、同夹拷贝后粘贴、⌥ 拖回原处）：目标名是「名称 副本」，
    /// 执行时若已被占用就顺延编号，不算冲突、不问用户。
    var isDuplicate = false
}

struct TransferPlan: Sendable {
    var entries: [TransferEntry] = []
    /// 移动到它本来就在的文件夹：什么都不用做（同夹剪切后粘贴不再静默改名成「名称 2」）
    var alreadyThere: [URL] = []
    /// 拦下来的（把文件夹放进它自己或它的子文件夹）及原因
    var blocked: [FileFailure] = []
}

struct FileConflict: Identifiable, Sendable {
    let id = UUID()
    let source: URL
    let destination: URL
    let sourceIsDir: Bool
    let destinationIsDir: Bool
    let sourceSize: Int64
    let destinationSize: Int64
    let sourceDate: Date?
    let destinationDate: Date?

    var sourceIsPackage = false
    var destinationIsPackage = false

    /// 合并只对「普通文件夹对普通文件夹」有意义。包（.app、.photoslibrary、.rtfd……）在用户眼里是一个文件，
    /// 往包里合并会污染它（签名失效、资料库损坏），访达也从不对包提供合并：包冲突只有替换 / 跳过 / 保留两者（M6）。
    var canMerge: Bool { sourceIsDir && destinationIsDir && !sourceIsPackage && !destinationIsPackage }

    enum Age: Sendable { case newer, older, same }
    /// 源相对目标「较新 / 较旧 / 相同」。差 2 秒以内算相同：FAT / SMB 的时间精度只有 1～2 秒，
    /// 同一个文件拷过去再拷回来不该被说成「较新」。
    var sourceAge: Age {
        guard let a = sourceDate, let b = destinationDate else { return .same }
        if abs(a.timeIntervalSince(b)) < 2 { return .same }
        return a > b ? .newer : .older
    }
}

struct ConflictResolution: Sendable {
    /// 逐个冲突的决定，键 = 源 URL
    var decisions: [URL: ConflictChoice] = [:]
    /// 勾了「应用到全部」时的策略：执行时新冒出来的冲突、合并文件夹时的子项冲突都沿用它；nil = 保留两者
    var applyAll: ConflictChoice?
}

/// 一个已经完成的动作——撤销记录的最小单位，按执行顺序排列
struct FileAction: Sendable, Equatable {
    let kind: UndoKind
    let from: URL
    let to: URL
    /// copy 产物落地那一刻的身份（后台线程上取，见 FileIdentity）：撤销前核对，对不上就不碰。
    /// 在引擎里取而不是落盘时取：落盘在主线程，网络卷上成千上万次 lstat 会卡住界面。
    var identity: FileIdentity? = nil
    /// create 记录里「新建的文件」创建时的字节数与修改时间（撤销前核对，见 UndoPair.size / mtime）
    var size: Int64? = nil
    var mtime: Int64? = nil
    /// tags 记录：这次变更前后的标签名（见 UndoPair.tagsBefore）
    var tagsBefore: [String]? = nil
    var tagsAfter: [String]? = nil

    /// 有没有需要经 steps 才能落盘的附加信息（pairs 只是路径对）
    var hasExtras: Bool { identity != nil || size != nil || mtime != nil || tagsBefore != nil || tagsAfter != nil }
}

struct FileFailure: Sendable {
    let url: URL
    let reason: String
    /// 重试时放进哪个文件夹。合并时子项失败 = 目标里对应的那层子文件夹，不是顶层目标（M2：旧版按顶层目标重试，
    /// dst/D/sub/x 被放成 dst/x）。nil = 按原来的目标重试。
    var retryInto: URL? = nil
    /// false = 重试没有意义：内容已经拷到了目标，只是原位置没能移除，再来一次只会撞上目标里那一份。
    var retryable = true
}

struct FileTaskOutcome: Sendable {
    var actions: [FileAction] = []
    /// 完成的顶层条目落地后的位置（粘贴后选中它们）
    var completed: [URL] = []
    var completedSources: [URL] = []
    var failures: [FileFailure] = []
    var skipped: [URL] = []
    /// 用户取消、且确实有条目没做完（最后一项做完之后才点的取消不算）
    var cancelled = false
}

enum FileOpError: LocalizedError {
    case cancelled
    case posix(Int32)
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .cancelled: return L("已取消")
        case .posix(let code): return NSError(domain: NSPOSIXErrorDomain, code: Int(code)).localizedDescription
        case .failed(let message): return message
        }
    }
}

/// 重命名的三类失败，各有固定文案（调用方区分「原文件不在」和「同名已存在」）
enum RenameFailure: Error {
    case missing
    case exists
    case failed(String)
}

// MARK: - 引擎

extension FileOps {
    /// 把一个项目移进废纸篓，返回它在废纸篓里的位置。测试注入替身，不碰真实废纸篓。
    typealias TrashAction = (URL) throws -> URL

    static let systemTrash: TrashAction = { url in
        var resulting: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &resulting)
        guard let out = resulting as URL? else { throw FileOpError.failed(L("无法确认移到废纸篓后的位置")) }
        return out
    }

    static func isCancellation(_ error: Error) -> Bool {
        if let e = error as? FileOpError, case .cancelled = e { return true }
        return false
    }

    static func describe(_ error: Error) -> String {
        if let e = error as? FileOpError { return e.errorDescription ?? "" }
        if case RenameFailure.failed(let m) = error { return m }
        return (error as NSError).localizedDescription
    }

    // MARK: 文件系统小工具（lstat 语义：符号链接本身算存在，坏链接也占着名字）

    static func exists(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0
    }

    static func isDirectory(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR
    }

    /// 两个路径是不是同一个文件（同设备同 inode）。大小写不敏感卷上 a.txt 与 A.txt 是同一个文件。
    static func isSameFile(_ a: URL, _ b: URL) -> Bool {
        var sa = stat(), sb = stat()
        guard lstat(a.path, &sa) == 0, lstat(b.path, &sb) == 0 else { return false }
        return sa.st_dev == sb.st_dev && sa.st_ino == sb.st_ino
    }

    /// 源与目标文件夹在不在同一个卷上（同卷移动 = 改名，跨卷移动 = 拷贝 + 移除源）
    static func sameVolume(_ src: URL, _ dir: URL) -> Bool {
        var sa = stat(), sb = stat()
        guard lstat(src.path, &sa) == 0, stat(dir.path, &sb) == 0 else { return false }
        return sa.st_dev == sb.st_dev
    }

    /// 是不是包（.app、.photoslibrary、.rtfd……）：文件夹形态，在用户眼里是一个文件
    static func isPackage(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isPackageKey]))?.isPackage == true
    }

    /// 能往里合并的普通文件夹：是文件夹（不跟随链接）且不是包
    static func isMergeableFolder(_ url: URL) -> Bool { isDirectory(url) && !isPackage(url) }

    /// 空文件夹（只有访达的 .DS_Store 也算空）。不是文件夹、读不了都算「不空」——宁可不撤，也不碰说不清的东西。
    static func isEmptyFolder(_ url: URL) -> Bool {
        guard isDirectory(url), let names = try? FileManager.default.contentsOfDirectory(atPath: url.path) else { return false }
        return names.allSatisfy { $0 == ".DS_Store" }
    }

    /// 只解析父路径、不解析末级的真实路径：指向文件夹的替身 / 链接不是那个文件夹本身。
    static func physicalPath(_ url: URL) -> String {
        url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
            .appendingPathComponent(url.lastPathComponent).path
    }

    /// url 是不是 folder 本身或在 folder 里面。两边都只解析父路径（见 physicalPath）：源项目、要被替换的项目
    /// 是链接时，说的是链接本身。要把 folder 当「东西会落进去的目标文件夹」时，调用方先自己 resolvingSymlinksInPath()。
    static func isSameOrInside(_ url: URL, _ folder: URL) -> Bool {
        let f = physicalPath(folder)
        let u = physicalPath(url)
        return u == f || u.hasPrefix(f.hasSuffix("/") ? f : f + "/")
    }

    /// 不覆盖地改名：renamex_np(RENAME_EXCL) 原子地「目标已存在就失败」。
    /// 文件系统不支持 RENAME_EXCL（部分网络卷）时退回「先查再改」。
    static func moveNoClobber(_ src: URL, _ dst: URL) throws {
        if renamex_np(src.path, dst.path, UInt32(RENAME_EXCL)) == 0 { return }
        let code = errno
        if code == ENOTSUP || code == EINVAL {
            if exists(dst) { throw FileOpError.posix(EEXIST) }
            if rename(src.path, dst.path) == 0 { return }
            throw FileOpError.posix(errno)
        }
        throw FileOpError.posix(code)
    }

    /// 清理我们自己建的半成品（隐藏临时名）。尽力而为：清不掉也只是留一个隐藏文件，不影响用户文件。
    /// 拷贝会连源的上锁标志、ACL、只读权限一起带过来：半成品里有上锁 / 「禁止删除」/ 只读文件夹时直接删会失败，
    /// 在目标上留下一份删不掉的隐藏拷贝——这时先把这些属性从我们自己的半成品上摘掉再删。
    static func removePartial(_ url: URL) {
        if (try? FileManager.default.removeItem(at: url)) != nil { return }
        unlockOwnCopy(url)
        try? FileManager.default.removeItem(at: url)
    }

    private static func unlockOwnCopy(_ url: URL) {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return }
        if st.st_flags != 0 { lchflags(url.path, 0) }
        clearACL(url)
        guard (st.st_mode & S_IFMT) == S_IFDIR else { return }
        chmod(url.path, (st.st_mode & 0o7777) | S_IRWXU)
        for name in (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? [] { unlockOwnCopy(url.appendingPathComponent(name)) }
    }

    private static func clearACL(_ url: URL) {
        guard let empty = acl_init(0) else { return }
        acl_set_link_np(url.path, ACL_TYPE_EXTENDED, empty)
        acl_free(UnsafeMutableRawPointer(empty))
    }

    /// 把拷好的临时名不覆盖地换成正式名。copyfile 会把源的 ACL 一起拷到临时名上：源带「禁止删除」时
    /// （~/Documents、~/Desktop 这类文件夹默认就有）临时名改不了名，拷贝整项失败、隐藏的临时拷贝还删不掉。
    /// 所以先摘掉临时名自己的 ACL，换成正式名后再原样装回去；换名失败也把 ACL 装回临时名（它可能就是用户的原件）。
    static func installNoClobber(_ tmp: URL, _ dst: URL) throws {
        let acl = acl_get_link_np(tmp.path, ACL_TYPE_EXTENDED)
        defer { if let acl { acl_free(UnsafeMutableRawPointer(acl)) } }
        if acl != nil { clearACL(tmp) }
        do { try moveNoClobber(tmp, dst) } catch {
            if let acl { acl_set_link_np(tmp.path, ACL_TYPE_EXTENDED, acl) }
            throw error
        }
        if let acl { acl_set_link_np(dst.path, ACL_TYPE_EXTENDED, acl) }
    }

    static func tempURL(in dir: URL, _ tag: String) -> URL {
        dir.appendingPathComponent(".fw-\(tag)-\(UUID().uuidString)")
    }

    /// 递归统计字节数（只算普通文件的逻辑大小），给拷贝进度用。慢速卷上的大树要扫很久，途中也查取消（m5）。
    static func measure(_ url: URL, control: FileTaskControl? = nil) -> Int64 {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return 0 }
        guard (st.st_mode & S_IFMT) == S_IFDIR else { return Int64(st.st_size) }
        var total: Int64 = 0
        let keys: [URLResourceKey] = [.fileSizeKey, .isRegularFileKey]
        if let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys, options: []) {
            for case let child as URL in e {
                if control?.isCancelled == true { break }
                if let v = try? child.resourceValues(forKeys: Set(keys)), v.isRegularFile == true { total += Int64(v.fileSize ?? 0) }
            }
        }
        return total
    }

    // MARK: 命名

    /// 「名称 副本」「名称 副本 2」……（与 ⌘D 一致）。taken = 本批已经预留的名字。
    static func duplicateName(for src: URL, in dir: URL? = nil, reserving taken: inout Set<String>) -> String {
        let dir = dir ?? src.deletingLastPathComponent()
        let base = (src.lastPathComponent as NSString).deletingPathExtension
        let ext = (src.lastPathComponent as NSString).pathExtension
        var name = ext.isEmpty ? L("%@ 副本", base) : L("%@ 副本.%@", base, ext)
        var n = 2
        while taken.contains(name) || exists(dir.appendingPathComponent(name)) {
            name = ext.isEmpty ? L("%@ 副本 %lld", base, n) : L("%@ 副本 %lld.%@", base, n, ext)
            n += 1
        }
        taken.insert(name)
        return name
    }

    /// 新建一个文件夹：name(1) 是首选名，被占用就试 name(2)、name(3)……
    static func makeFolder(in dir: URL, name: (Int) -> String) throws -> URL {
        for n in 1...10_000 {
            let url = dir.appendingPathComponent(name(n))
            if exists(url) { continue }
            do {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
                return url
            } catch CocoaError.fileWriteFileExists {
                continue   // 查完到建之间被别人占了，顺延
            }
        }
        throw FileOpError.failed(L("找不到可用的文件夹名"))
    }

    // MARK: 规划（纯函数，主线程可调，只做 lstat）

    static func planTransfer(_ sources: [URL], into dir: URL, mode: TransferMode) -> TransferPlan {
        let dir = dir.standardizedFileURL
        var plan = TransferPlan()
        var seen = Set<String>()
        var reserved = Set<String>()
        for raw in sources {
            let src = raw.standardizedFileURL
            guard seen.insert(src.path).inserted else { continue }
            let name = src.lastPathComponent
            // 目标文件夹按「东西真正落进去的地方」解析到底；源只解析父路径——指向文件夹的链接移进它指向的
            // 文件夹不是「移进自己」（m4）
            if isSameOrInside(dir.resolvingSymlinksInPath(), src) {
                plan.blocked.append(FileFailure(url: src, reason: mode == .move
                    ? L("不能把「%@」移到它自己或它的子文件夹里", name)
                    : L("不能把「%@」拷贝到它自己或它的子文件夹里", name)))
                continue
            }
            let parent = src.deletingLastPathComponent()
            if parent == dir || isSameFile(parent, dir) {
                if mode == .move { plan.alreadyThere.append(src); continue }
                let dupName = duplicateName(for: src, in: dir, reserving: &reserved)
                plan.entries.append(TransferEntry(source: src, destination: dir.appendingPathComponent(dupName), isDuplicate: true))
                continue
            }
            plan.entries.append(TransferEntry(source: src, destination: dir.appendingPathComponent(name)))
        }
        return plan
    }

    /// 预扫同名冲突（执行前问用户用）。副本条目不算冲突；目标就是源本身（换了大小写拼写的同一路径）也不算。
    static func scanConflicts(_ entries: [TransferEntry]) -> [FileConflict] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isPackageKey, .fileSizeKey, .contentModificationDateKey]
        return entries.compactMap { e in
            guard !e.isDuplicate, exists(e.destination), !isSameFile(e.source, e.destination) else { return nil }
            let s = try? e.source.resourceValues(forKeys: keys)
            let d = try? e.destination.resourceValues(forKeys: keys)
            return FileConflict(source: e.source, destination: e.destination,
                                sourceIsDir: s?.isDirectory ?? false, destinationIsDir: d?.isDirectory ?? false,
                                sourceSize: Int64(s?.fileSize ?? 0), destinationSize: Int64(d?.fileSize ?? 0),
                                sourceDate: s?.contentModificationDate, destinationDate: d?.contentModificationDate,
                                sourceIsPackage: s?.isPackage ?? false, destinationIsPackage: d?.isPackage ?? false)
        }
    }

    // MARK: 拷贝（copyfile：同卷 APFS 秒级克隆；保留标签 / 扩展属性 / 权限 / 修改日期；可取消）

    /// copyfile 状态回调的上下文。只在执行 copyfile 的那条后台线程上读写。
    private final class CopyContext {
        let control: FileTaskControl?
        let base: Int64          // 这次拷贝开始时任务已完成的字节数
        var finishedBytes: Int64 = 0
        var errorCode: Int32 = 0
        var cancelled = false
        init(control: FileTaskControl?, base: Int64) { self.control = control; self.base = base }
    }

    private static let copyStatusCallback: copyfile_callback_t = { what, stage, state, src, _, ctx in
        guard let ctx else { return COPYFILE_CONTINUE }
        let c = Unmanaged<CopyContext>.fromOpaque(ctx).takeUnretainedValue()
        if stage == COPYFILE_ERR {
            // 出错的处置按 libcopyfile 源码（copyfile.c 的 copytree / copyfile_xattr）定：
            // · 单个扩展属性写不进（部分 SMB 共享会拒绝某些属性名）：返回 CONTINUE = 跳过这一条，拷贝照常成功；
            //   但 decmpfs / 资源分叉承载的是透明压缩文件的数据本身，写不进就等于文件内容缺失，必须中止。
            // · 文件夹收尾时设不上自己的日期 / 权限：内容已经完整，跳过。
            // · 其余（某个文件拷不了、数据写失败）：整项中止。copytree 里文件级出错若不返回 QUIT 会跳过该文件、
            //   整体仍报成功——那就是静默缺文件；数据阶段返回 CONTINUE 则会重试写同一块，可能一直卡住。
            if what == COPYFILE_COPY_XATTR {
                var namePtr: UnsafePointer<CChar>?
                copyfile_state_get(state, UInt32(COPYFILE_STATE_XATTRNAME), &namePtr)
                let name = namePtr.map { String(cString: $0) } ?? ""
                if name != "com.apple.decmpfs" && name != "com.apple.ResourceFork" { return COPYFILE_CONTINUE }
            }
            if what == COPYFILE_RECURSE_DIR_CLEANUP { return COPYFILE_CONTINUE }
            c.errorCode = errno
            return COPYFILE_QUIT
        }
        if c.control?.isCancelled == true { c.cancelled = true; return COPYFILE_QUIT }
        if what == COPYFILE_COPY_DATA && stage == COPYFILE_PROGRESS {
            var copied: off_t = 0
            copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied)
            let done = c.base + c.finishedBytes + Int64(copied)
            c.control?.update { $0.bytesDone = done }
            c.control?.onBytesCopied?(Int64(copied))
        } else if what == COPYFILE_RECURSE_FILE && stage == COPYFILE_FINISH {
            // 克隆成功时没有数据进度回调，只能在每个文件结束时按它的大小记账
            var st = stat()
            if let src, lstat(src, &st) == 0 { c.finishedBytes += Int64(st.st_size) }
            let done = c.base + c.finishedBytes
            c.control?.update { $0.bytesDone = done }
        }
        return COPYFILE_CONTINUE
    }

    /// 把 src 拷到一个**当前不存在**的 dst：先拷到同目录的隐藏临时名，成功后不覆盖地改成正式名。
    /// 失败 / 取消时清掉临时半成品，抛 FileOpError.cancelled 或具体错误。
    static func copyItem(_ src: URL, to dst: URL, control: FileTaskControl? = nil) throws {
        let tmp = tempURL(in: dst.deletingLastPathComponent(), "copy")
        try copyRaw(src, to: tmp, control: control)
        do { try installNoClobber(tmp, dst) } catch { removePartial(tmp); throw error }
    }

    private static func copyRaw(_ src: URL, to tmp: URL, control: FileTaskControl?) throws {
        let ctx = CopyContext(control: control, base: control?.snapshot.bytesDone ?? 0)
        guard let state = copyfile_state_alloc() else { throw FileOpError.posix(ENOMEM) }
        defer { copyfile_state_free(state) }
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(copyStatusCallback, to: UnsafeRawPointer.self))
        let rc: Int32 = withExtendedLifetime(ctx) {
            copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), Unmanaged.passUnretained(ctx).toOpaque())
            let flags = copyfile_flags_t(COPYFILE_ALL | COPYFILE_RECURSIVE | COPYFILE_CLONE | COPYFILE_EXCL | COPYFILE_NOFOLLOW_SRC)
            return copyfile(src.path, tmp.path, state, flags)
        }
        let code = errno
        if rc == 0 && !ctx.cancelled && ctx.errorCode == 0 { return }
        removePartial(tmp)   // QUIT 时「已经建出来的东西会留着」（man copyfile），是我们的半成品
        if ctx.cancelled || control?.isCancelled == true { throw FileOpError.cancelled }
        throw FileOpError.posix(ctx.errorCode != 0 ? ctx.errorCode : (code != 0 ? code : EIO))
    }

    // MARK: 跨卷移动：源能否被完整移除（B1）

    private static let lockFlags = UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND)

    /// 跨卷移动动手前的预检：源能不能被完整移除。不能就返回原因（点名挡路的那一项），调用方不拷贝、不碰源——
    /// 旧版先拷完再删，删到一半才发现删不掉（上锁文件、只读子目录），源就成了残缺的树。
    /// 只读元数据：卷只读；父文件夹不可写 / 已上锁 / 粘滞位下不属于自己；项目上锁（uchg / schg / uappnd）；
    /// 文件夹逐层往下查（要能读、能写、能进入，才删得掉里面的东西）。ACL 的「禁止删除」这里查不出来，
    /// 由 finishCrossVolumeMove 如实记账兜底。
    static func removalBlocker(_ url: URL, control: FileTaskControl? = nil) -> String? {
        let parent = url.deletingLastPathComponent()
        var fs = statfs()
        if statfs(parent.path, &fs) == 0, (fs.f_flags & UInt32(MNT_RDONLY)) != 0 { return L("原位置所在的卷是只读的") }
        var pst = stat()
        guard lstat(parent.path, &pst) == 0 else { return nil }   // 读不到就交给后面的拷贝去报具体错误
        if access(parent.path, W_OK | X_OK) != 0 || (pst.st_flags & lockFlags) != 0 {
            return L("没有权限从「%@」里移除项目", parent.lastPathComponent)
        }
        return entryBlocker(url, parent: pst, control: control)
    }

    private static func entryBlocker(_ url: URL, parent: stat, control: FileTaskControl?) -> String? {
        if control?.isCancelled == true { return nil }   // 取消了：交给拷贝那一步去收尾
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return nil }
        let name = url.lastPathComponent
        if (st.st_flags & lockFlags) != 0 { return L("「%@」已上锁", name) }
        let me = geteuid()
        if (parent.st_mode & S_ISVTX) != 0, me != 0, st.st_uid != me, parent.st_uid != me {
            return L("「%@」属于其他用户，不能从这里移除", name)
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR else { return nil }
        if access(url.path, R_OK | W_OK | X_OK) != 0 { return L("没有权限移除「%@」里的内容", name) }
        guard let children = try? FileManager.default.contentsOfDirectory(atPath: url.path) else { return L("无法读取「%@」", name) }
        for child in children {
            if let reason = entryBlocker(url.appendingPathComponent(child), parent: st, control: control) { return reason }
        }
        return nil
    }

    /// 移除已经完整拷到另一个卷上的源（跨卷移动、撤销时的跨卷挪回，只用于这两处）：自下而上逐项 unlink / rmdir，遇错即停。
    /// removed = 已经删掉的项数——调用方据此区分「源一项没动」和「源已残缺」，两者的撤销语义完全不同。
    /// 不用 FileManager.removeItem：它删到一半出错时说不清删掉了什么。
    static func removeTree(_ url: URL, removed: inout Int) throws {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { throw FileOpError.posix(errno) }
        if (st.st_mode & S_IFMT) == S_IFDIR {
            for name in try FileManager.default.contentsOfDirectory(atPath: url.path) {
                try removeTree(url.appendingPathComponent(name), removed: &removed)
            }
            guard rmdir(url.path) == 0 else { throw FileOpError.posix(errno) }
        } else {
            guard unlink(url.path) == 0 else { throw FileOpError.posix(errno) }
        }
        removed += 1
    }

    /// 撤销时把 src 挪回当前不存在的 dst。同卷 = 不覆盖地改名；跨卷 = 预检源能否移除 → 拷到隐藏临时名 →
    /// 不覆盖地换成正式名 → 移除源（M4：旧版用 FileManager.moveItem，跨卷时直接往正式名拷贝，被取消或 ⌘Q
    /// 打断就在原位置留下同名的截断文件）。源一项都没能移除时撤掉刚拷回来的那份并抛错，保持撤销前的样子；
    /// 已经移除了一部分时原位置已是完整内容，算撤销完成。
    static func moveBack(_ src: URL, to dst: URL, control: FileTaskControl?) throws {
        let dir = dst.deletingLastPathComponent()
        if sameVolume(src, dir) {
            do { try moveNoClobber(src, dst); return } catch FileOpError.posix(EXDEV) {}
        }
        if let reason = removalBlocker(src, control: control) { throw FileOpError.failed(reason) }
        try copyItem(src, to: dst, control: control)
        var removed = 0
        do { try removeTree(src, removed: &removed) } catch {
            guard removed == 0 else { return }
            removePartial(dst)   // 我们刚拷回来的那份；源完好
            throw error
        }
    }

    // MARK: 执行一次转移

    /// 执行转移：逐项、单项失败不中止、可取消。结果只含实际完成的动作。
    /// isSameVolume 可注入：测试在同一个盘上模拟跨卷（真实的第二个卷另有磁盘镜像测试）。
    static func runTransfer(_ entries: [TransferEntry], mode: TransferMode, resolution: ConflictResolution = ConflictResolution(),
                            control: FileTaskControl = FileTaskControl(), trash: @escaping TrashAction = systemTrash,
                            isSameVolume: @escaping (URL, URL) -> Bool = FileOps.sameVolume) -> FileTaskOutcome {
        var run = TransferRun(mode: mode, resolution: resolution, control: control, trash: trash, isSameVolume: isSameVolume)
        // 只有真要搬数据的条目（拷贝、跨卷移动）计字节；同卷移动是改名，按项数走
        let sizes = entries.map { e -> Int64 in
            guard !control.isCancelled else { return 0 }
            return (mode == .copy || !isSameVolume(e.source, e.destination.deletingLastPathComponent())) ? measure(e.source, control: control) : 0
        }
        control.update { $0.itemsTotal = entries.count; $0.bytesTotal = sizes.reduce(0, +) }
        var bytesBase: Int64 = 0
        for (i, entry) in entries.enumerated() {
            if control.isCancelled { run.out.cancelled = true; break }
            control.update { $0.currentName = entry.source.lastPathComponent; $0.bytesDone = bytesBase }
            run.transfer(entry)
            if run.aborted { run.out.cancelled = true; break }
            bytesBase += sizes[i]
            control.update { $0.bytesDone = bytesBase }
            control.finishItem()
        }
        return run.out
    }

    /// 一次转移的执行状态。拆成结构体是为了让替换 / 合并 / 落地几个步骤共享结果累加，不靠一长串 inout 参数。
    private struct TransferRun {
        let mode: TransferMode
        let resolution: ConflictResolution
        let control: FileTaskControl
        let trash: TrashAction
        let isSameVolume: (URL, URL) -> Bool
        var out = FileTaskOutcome()
        var aborted = false   // 进行中的条目被取消打断

        init(mode: TransferMode, resolution: ConflictResolution, control: FileTaskControl, trash: @escaping TrashAction,
             isSameVolume: @escaping (URL, URL) -> Bool) {
            self.mode = mode; self.resolution = resolution; self.control = control; self.trash = trash; self.isSameVolume = isSameVolume
        }

        /// 记一次失败。into = 这一项本来要放进的文件夹（重试按它，见 FileFailure.retryInto）
        mutating func fail(_ url: URL, _ reason: String, into dir: URL, retryable: Bool = true) {
            out.failures.append(FileFailure(url: url, reason: reason, retryInto: dir, retryable: retryable))
        }

        /// 记一次失败；若是取消引起的，标记中止而不是失败
        mutating func absorb(_ error: Error, for url: URL, into dir: URL) {
            if FileOps.isCancellation(error) { aborted = true } else { fail(url, FileOps.describe(error), into: dir) }
        }

        /// 跨卷移动之前的预检（B1）：源删不干净就整项不做，原位置一个字节都不动
        mutating func refuseUnremovableSource(_ src: URL, into dir: URL) -> Bool {
            guard let reason = FileOps.removalBlocker(src, control: control) else { return false }
            fail(src, L("无法移动「%@」：%@。原位置没有改动，可以改用拷贝", src.lastPathComponent, reason), into: dir)
            return true
        }

        mutating func transfer(_ e: TransferEntry) {
            let src = e.source
            var dst = e.destination
            let dir = dst.deletingLastPathComponent()
            guard FileOps.exists(src) else { fail(src, L("原文件已不在（可能已移动或删除）"), into: dir); return }
            if FileOps.exists(dst) {
                if FileOps.isSameFile(src, dst) { out.skipped.append(src); return }
                if e.isDuplicate {
                    var taken = Set<String>()
                    dst = dir.appendingPathComponent(FileOps.duplicateName(for: src, in: dir, reserving: &taken))
                } else {
                    let choice = resolution.decisions[src] ?? resolution.applyAll ?? .keepBoth
                    switch choice {
                    case .skip:
                        out.skipped.append(src); return
                    case .replace:
                        if replace(src, dst) { out.completed.append(dst); out.completedSources.append(src) }
                        return
                    case .merge where FileOps.isMergeableFolder(src) && FileOps.isMergeableFolder(dst):
                        if merge(src, into: dst) { out.completed.append(dst); out.completedSources.append(src) }
                        return
                    case .merge, .keepBoth:
                        dst = FileOps.collisionFree(dir, dst.lastPathComponent)
                    }
                }
            }
            if place(src, at: dst) { out.completed.append(dst); out.completedSources.append(src) }
        }

        /// 把 src 放到当前不存在的 dst。真正完成（拷贝落地 / 移动且源已移除）返回 true 并记动作。
        @discardableResult
        mutating func place(_ src: URL, at dst: URL) -> Bool {
            let dir = dst.deletingLastPathComponent()
            do {
                if mode == .move {
                    if isSameVolume(src, dir) {
                        do {
                            try FileOps.moveNoClobber(src, dst)
                            out.actions.append(FileAction(kind: .move, from: src, to: dst))
                            return true
                        } catch FileOpError.posix(EXDEV) {
                            // 同设备号却跨了挂载点（极少见）：落到下面的拷贝 + 移除源
                        }
                    }
                    if refuseUnremovableSource(src, into: dir) { return false }
                }
                try FileOps.copyItem(src, to: dst, control: control)
            } catch {
                absorb(error, for: src, into: dir)
                return false
            }
            if mode == .copy {
                out.actions.append(FileAction(kind: .copy, from: src, to: dst, identity: FileIdentity(of: dst)))
                return true
            }
            return finishCrossVolumeMove(src, dst)
        }

        /// 跨卷移动的后半段：拷贝已成功，移除源（移动语义本身）。返回这一项是否真的「移动」完成。
        /// 移除半路失败（预检查不出的 ACL「禁止删除」、预检之后才被上锁、网络卷上被别人占用）时如实记账：
        /// · 源一项都没删：目标是一份完整的拷贝，记成「拷贝」——撤销 = 把这份多出来的拷贝移进废纸篓，源完好；
        /// · 已经删了一部分：完整内容只在目标，记成「移动」——撤销时原位置被残缺的源占着，会被跳过，绝不会把
        ///   唯一完整的那份送进废纸篓（B1：旧版一律记成「拷贝」，撤销把它扔进废纸篓还报「已撤销」）。
        ///   用户清掉残缺的源以后，撤销能把完整的那份挪回原位。
        /// 两种情况都不算完成，也不提供重试（再来一次只会撞上目标里已有的那份）。
        mutating func finishCrossVolumeMove(_ src: URL, _ dst: URL) -> Bool {
            var removed = 0
            do {
                try FileOps.removeTree(src, removed: &removed)
                out.actions.append(FileAction(kind: .move, from: src, to: dst))
                return true
            } catch {
                let dir = dst.deletingLastPathComponent()
                if removed == 0 {
                    out.actions.append(FileAction(kind: .copy, from: src, to: dst, identity: FileIdentity(of: dst)))
                    fail(src, L("已拷贝到「%@」，但原文件无法移除，原位置保持不变：%@", dir.lastPathComponent, FileOps.describe(error)),
                         into: dir, retryable: false)
                } else {
                    out.actions.append(FileAction(kind: .move, from: src, to: dst))
                    fail(src, L("原位置已部分移除，完整的内容在「%@」：%@", dst.path, FileOps.describe(error)),
                         into: dir, retryable: false)
                }
                return false
            }
        }

        /// 替换：临时副本 + 换位。① 源写到目标目录的隐藏临时名（同卷移动用改名，其余拷贝）；
        /// ② 旧文件进废纸篓；③ 临时名改成正式名。任何一步失败都回滚，旧文件保持原样。
        mutating func replace(_ src: URL, _ dst: URL) -> Bool {
            let name = dst.lastPathComponent
            let dir = dst.deletingLastPathComponent()
            if FileOps.isSameOrInside(src, dst) {
                fail(src, L("「%@」在要被替换的文件夹里面，不能替换", src.lastPathComponent), into: dir); return false
            }
            let byRename = mode == .move && isSameVolume(src, dir)
            if mode == .move && !byRename && refuseUnremovableSource(src, into: dir) { return false }
            let tmp = FileOps.tempURL(in: dir, "replace")
            // 同卷移动时原件会先暂存到隐藏临时名：动手前登记进台账，崩溃 / 强退后下次启动能找回（TempLedger）。
            // 正常走完或回滚成功就销账；改不回原位（unstage 失败）的留着。
            let ledger = byRename ? TempLedger.begin(temp: tmp, original: src) : nil
            var leftStaged = false
            defer { if !leftStaged { TempLedger.end(ledger) } }
            do {
                if byRename { try FileOps.moveNoClobber(src, tmp) } else { try FileOps.copyRaw(src, to: tmp, control: control) }
            } catch {
                absorb(error, for: src, into: dir); return false
            }
            /// 撤掉暂存。同卷移动时暂存的就是用户的原件：改不回原位就把它现在的位置写进失败说明（m1：
            /// 隐藏文件，访达里 ⌘⇧. 可见），返回要追加的说明文字。
            func unstage() -> String {
                if byRename {
                    if (try? FileOps.moveNoClobber(tmp, src)) != nil { return "" }
                    leftStaged = true
                    return L("。原文件暂存在「%@」", tmp.path)
                }
                FileOps.removePartial(tmp)
                return ""
            }
            let trashed: URL
            do { trashed = try trash(dst) } catch {
                let note = unstage()
                fail(src, L("无法把原有的「%@」移到废纸篓：%@", name, FileOps.describe(error)) + note, into: dir); return false
            }
            do { try FileOps.installNoClobber(tmp, dst) } catch {
                let restored = (try? FileOps.moveNoClobber(trashed, dst)) != nil
                let note = unstage()
                fail(src, (restored ? L("替换失败：%@", FileOps.describe(error))
                                    : L("替换失败：%@。原有的「%@」在废纸篓里", FileOps.describe(error), name)) + note, into: dir)
                return false
            }
            out.actions.append(FileAction(kind: .trash, from: dst, to: trashed))
            if mode == .copy {
                out.actions.append(FileAction(kind: .copy, from: src, to: dst, identity: FileIdentity(of: dst)))
                return true
            }
            if byRename {
                out.actions.append(FileAction(kind: .move, from: src, to: dst))
                return true
            }
            return finishCrossVolumeMove(src, dst)
        }

        /// 合并同名文件夹：源里的每一项放进目标同名文件夹；子文件夹对子文件夹递归合并（包不递归，按文件处理）；
        /// 子文件冲突沿用「应用到全部」的策略，未指定时保留两者。移动时源文件夹清空后进废纸篓
        /// （撤销时先把它放回来，子项才有地方回）。返回这一项是否算完成：有东西落地，或者没有任何东西被
        /// 留下（m2：合并一个空文件夹不再报「已移动 0 项」）。
        mutating func merge(_ srcDir: URL, into dstDir: URL) -> Bool {
            let parent = dstDir.deletingLastPathComponent()
            if FileOps.isSameOrInside(srcDir, dstDir) || FileOps.isSameOrInside(dstDir, srcDir) {
                fail(srcDir, L("「%@」与目标文件夹互相包含，不能合并", srcDir.lastPathComponent), into: parent); return false
            }
            let children: [URL]
            do { children = try FileManager.default.contentsOfDirectory(at: srcDir, includingPropertiesForKeys: nil, options: []) }
            catch { fail(srcDir, FileOps.describe(error), into: parent); return false }
            var landed = false
            var leftBehind = false
            for child in children {
                if control.isCancelled { aborted = true; return landed }
                let target = dstDir.appendingPathComponent(child.lastPathComponent)
                if !FileOps.exists(target) {
                    if place(child, at: target) { landed = true } else { leftBehind = true }
                    if aborted { return landed }
                    continue
                }
                // 访达的视图缓存：两边都有时留目标那份，源那份随源文件夹一起进废纸篓
                if child.lastPathComponent == ".DS_Store" { continue }
                if FileOps.isMergeableFolder(child) && FileOps.isMergeableFolder(target) {
                    if merge(child, into: target) { landed = true }
                    if FileOps.exists(child) { leftBehind = true }
                    if aborted { return landed }
                    continue
                }
                switch resolution.applyAll ?? .keepBoth {
                case .skip:
                    out.skipped.append(child); leftBehind = true
                case .replace:
                    if replace(child, target) { landed = true } else { leftBehind = true }
                case .keepBoth, .merge:
                    if place(child, at: FileOps.collisionFree(dstDir, child.lastPathComponent)) { landed = true } else { leftBehind = true }
                }
                if aborted { return landed }
            }
            if mode == .move && !leftBehind {
                // 内容都移走了，空的源文件夹进废纸篓（与访达合并移动后源文件夹消失一致）。读不了目录或进不了
                // 废纸篓（如没有废纸篓的网络卷）就留着这个空文件夹——内容已经到位，不算失败。
                let rest = (try? FileManager.default.contentsOfDirectory(atPath: srcDir.path)) ?? ["?"]
                if rest.allSatisfy({ $0 == ".DS_Store" }), let t = try? trash(srcDir) {
                    out.actions.append(FileAction(kind: .trash, from: srcDir, to: t))
                }
            }
            return landed || !leftBehind
        }
    }

    // MARK: 移到废纸篓

    static func runTrash(_ urls: [URL], control: FileTaskControl = FileTaskControl(), trash: TrashAction = systemTrash) -> FileTaskOutcome {
        var out = FileTaskOutcome()
        control.update { $0.itemsTotal = urls.count }
        for u in urls {
            if control.isCancelled { out.cancelled = true; break }
            control.update { $0.currentName = u.lastPathComponent }
            if !exists(u) {
                out.failures.append(FileFailure(url: u, reason: L("原文件已不在（可能已移动或删除）")))
            } else {
                do {
                    let t = try trash(u)
                    out.actions.append(FileAction(kind: .trash, from: u, to: t))
                    out.completed.append(t); out.completedSources.append(u)
                } catch {
                    out.failures.append(FileFailure(url: u, reason: describe(error)))
                }
            }
            control.finishItem()
        }
        return out
    }

    // MARK: 重命名

    /// 改名，返回新 URL。只改大小写（readme.md → README.md）在大小写不敏感卷上新旧名是同一个文件，
    /// 旧版本拿 fileExists(新名) 判同名会误拒；这里按 inode 判断，同一个文件就走改名，必要时绕临时名两步改。
    static func renameItem(_ url: URL, to newName: String) throws -> URL {
        guard exists(url) else { throw RenameFailure.missing }
        let dir = url.deletingLastPathComponent()
        let dst = dir.appendingPathComponent(newName)
        if exists(dst) {
            guard isSameFile(url, dst) else { throw RenameFailure.exists }
            if (try? FileManager.default.moveItem(at: url, to: dst)) != nil,
               (try? FileManager.default.contentsOfDirectory(atPath: dir.path))?.contains(newName) == true {
                return dst
            }
            let tmp = tempURL(in: dir, "rename")
            // 原件先暂存到隐藏临时名：登记进台账（TempLedger），崩溃 / 强退后下次启动能找回
            let ledger = TempLedger.begin(temp: tmp, original: url)
            var leftStaged = false
            defer { if !leftStaged { TempLedger.end(ledger) } }
            do { try moveNoClobber(url, tmp) } catch { throw RenameFailure.failed(describe(error)) }
            do { try moveNoClobber(tmp, dst) } catch {
                if (try? moveNoClobber(tmp, url)) != nil { throw RenameFailure.failed(describe(error)) }
                // 改不回原名：文件此刻在隐藏临时名下，把位置告诉用户（m1），绝不让它悄悄「消失」
                leftStaged = true
                throw RenameFailure.failed(describe(error) + L("。文件暂存在「%@」", tmp.path))
            }
            return dst
        }
        do { try FileManager.default.moveItem(at: url, to: dst) } catch { throw RenameFailure.failed(describe(error)) }
        return dst
    }

    /// renameItem 的带类型结果版：调用方按三类失败分别给文案
    static func renameResult(_ url: URL, to newName: String) -> Result<URL, RenameFailure> {
        do { return .success(try renameItem(url, to: newName)) }
        catch let e as RenameFailure { return .failure(e) }
        catch { return .failure(.failed(describe(error))) }
    }

    /// 批量改名（AI 改名 / 演示应用）：沿用原来的规则——目标名在本批里去重、被占用就顺延编号、原文件不在就跳过并报告。
    static func batchRename(_ jobs: [(url: URL, newName: String)], control: FileTaskControl = FileTaskControl()) -> FileTaskOutcome {
        var out = FileTaskOutcome()
        var taken = Set<String>()
        control.update { $0.itemsTotal = jobs.count }
        for job in jobs {
            if control.isCancelled { out.cancelled = true; break }
            let dir = job.url.deletingLastPathComponent()
            let target = collisionFreeName(dir, job.newName, &taken)
            let dst = dir.appendingPathComponent(target)
            if !FileManager.default.fileExists(atPath: job.url.path) {
                out.failures.append(FileFailure(url: job.url, reason: L("原文件已不在（可能已移动或删除）")))
            } else if dst != job.url {
                do {
                    try FileManager.default.moveItem(at: job.url, to: dst)
                    out.actions.append(FileAction(kind: .rename, from: job.url, to: dst))
                    out.completed.append(dst); out.completedSources.append(job.url)
                    taken.insert(target)
                } catch {
                    out.failures.append(FileFailure(url: job.url, reason: describe(error)))
                }
            }
            control.finishItem()
        }
        return out
    }

    // MARK: 压缩 / 解压（外部工具，检查退出码，可取消）

    struct ToolResult { let status: Int32; let stderr: String; let cancelled: Bool }

    /// 跑一个系统工具：stderr 在另一条线程上读到 EOF（避免输出多时管道写满把子进程卡住），
    /// 每 50 ms 查一次取消，取消就 terminate；3 秒还没退出再补 SIGKILL（m5：不让一次取消永远等不到头）。
    static func runTool(_ path: String, _ args: [String], cwd: URL? = nil, stdout: FileHandle? = nil, control: FileTaskControl?) -> ToolResult {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        if let cwd { p.currentDirectoryURL = cwd }
        p.standardOutput = stdout ?? FileHandle.nullDevice
        let errPipe = Pipe()
        p.standardError = errPipe
        do { try p.run() } catch { return ToolResult(status: -1, stderr: describe(error), cancelled: false) }
        var errData = Data()
        let reader = DispatchGroup()
        reader.enter()
        DispatchQueue.global(qos: .utility).async {
            errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            reader.leave()
        }
        var cancelled = false
        var killAt: Date?
        while p.isRunning {
            if !cancelled, control?.isCancelled == true { cancelled = true; p.terminate(); killAt = Date().addingTimeInterval(3) }
            else if let k = killAt, Date() >= k { kill(p.processIdentifier, SIGKILL); killAt = nil }
            usleep(50_000)
        }
        p.waitUntilExit()
        reader.wait()
        let text = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let lastLine = text.split(separator: "\n").last.map(String.init) ?? ""
        return ToolResult(status: p.terminationStatus, stderr: String(lastLine.prefix(300)), cancelled: cancelled)
    }

    private static func toolFailure(_ r: ToolResult) -> FileOpError {
        if r.cancelled { return .cancelled }
        return .failed(r.stderr.isEmpty ? L("工具退出码 %lld", Int64(r.status)) : L("%@（退出码 %lld）", r.stderr, Int64(r.status)))
    }

    /// 压缩：单项用 ditto（与访达「压缩」同款，保留扩展属性）；多项用 zip -r 直接读原文件，
    /// 不再先把所有文件整份拷到临时目录（大文件翻倍占盘）。先写隐藏临时名，成功才改成正式名；
    /// 任何一项读不了，工具非零退出就整体失败并清理，不会把一个不存在 / 缺项的压缩包当成功。
    static func compress(_ urls: [URL], control: FileTaskControl? = nil) throws -> URL {
        guard let first = urls.first else { throw FileOpError.failed(L("没有要压缩的项目")) }
        let missing = urls.filter { !exists($0) }
        if !missing.isEmpty {
            throw FileOpError.failed(L("找不到：%@", missing.map(\.lastPathComponent).joined(separator: "、")))
        }
        let parent = first.deletingLastPathComponent()
        guard urls.allSatisfy({ $0.deletingLastPathComponent() == parent || isSameFile($0.deletingLastPathComponent(), parent) }) else {
            throw FileOpError.failed(L("所选项目不在同一个文件夹里"))
        }
        let zipName = urls.count == 1 ? first.deletingPathExtension().lastPathComponent + ".zip" : L("归档.zip")
        let tmp = parent.appendingPathComponent(".fw-zip-\(UUID().uuidString).zip")
        let r: ToolResult
        if urls.count == 1 {
            r = runTool("/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", "--keepParent", first.path, tmp.path], control: control)
        } else {
            // 「./」前缀：名字以「-」开头的文件不会被 zip 当成选项
            r = runTool("/usr/bin/zip", ["-r", "-y", "-q", tmp.path] + urls.map { "./" + $0.lastPathComponent }, cwd: parent, control: control)
        }
        guard r.status == 0, !r.cancelled, exists(tmp) else { removePartial(tmp); throw toolFailure(r) }
        let dest = collisionFree(parent, zipName)
        do { try moveNoClobber(tmp, dest) } catch { removePartial(tmp); throw error }
        return dest
    }

    enum ArchiveKind: Equatable { case zip, tar, gzipFile }

    /// 认压缩格式（扩展名大小写都认），并给出解压后的名字：x.tar.gz → x（不是 x.tar）；x.csv.gz → x.csv。
    static func archiveKind(of url: URL) -> (kind: ArchiveKind, base: String)? {
        let name = url.lastPathComponent
        let lower = name.lowercased()
        let table: [(String, ArchiveKind)] = [
            (".tar.gz", .tar), (".tar.bz2", .tar), (".tar.xz", .tar), (".tgz", .tar), (".tbz2", .tar), (".tbz", .tar),
            (".txz", .tar), (".tar", .tar), (".zip", .zip), (".gz", .gzipFile),
        ]
        for (suffix, kind) in table where lower.hasSuffix(suffix) && lower.count > suffix.count {
            return (kind, String(name.dropLast(suffix.count)))
        }
        return nil
    }

    /// 解压到同目录：先解到隐藏临时位置，检查退出码，成功才改成正式名；失败清掉临时目录，不留空文件夹。
    /// zip → ditto；tar 系列 → tar；单文件 .gz（不是 tar 包）→ gunzip 解出一个文件。
    static func extract(_ url: URL, control: FileTaskControl? = nil) throws -> URL {
        guard exists(url) else { throw FileOpError.failed(L("原文件已不在（可能已移动或删除）")) }
        guard let archive = archiveKind(of: url) else { throw FileOpError.failed(L("不支持的压缩格式")) }
        let kind = archive.kind
        let parent = url.deletingLastPathComponent()
        let tmp = tempURL(in: parent, "extract")
        let r: ToolResult
        switch kind {
        case .gzipFile:
            guard FileManager.default.createFile(atPath: tmp.path, contents: nil) else { throw FileOpError.failed(L("无法在这个文件夹里写入")) }
            let out: FileHandle
            do { out = try FileHandle(forWritingTo: tmp) } catch { removePartial(tmp); throw FileOpError.failed(describe(error)) }
            r = runTool("/usr/bin/gunzip", ["-c", url.path], stdout: out, control: control)
            try? out.close()   // 只是关句柄；写入结果以 gunzip 的退出码为准
        case .zip, .tar:
            do { try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: false) }
            catch { throw FileOpError.failed(describe(error)) }
            r = kind == .zip
                ? runTool("/usr/bin/ditto", ["-x", "-k", url.path, tmp.path], control: control)
                : runTool("/usr/bin/tar", ["-xf", url.path, "-C", tmp.path], control: control)
        }
        guard r.status == 0, !r.cancelled else { removePartial(tmp); throw toolFailure(r) }
        let dest = collisionFree(parent, archive.base)
        do { try moveNoClobber(tmp, dest) } catch { removePartial(tmp); throw error }
        return dest
    }

    // MARK: 撤销记录形状

    /// 动作列表 → 撤销日志的（主 kind、主路径对、复合步骤）。主 kind 优先取 preferred（拷贝 / 移动那一步），
    /// 一个都没有就取第一个动作的 kind；全部同 kind、又没有产物身份要带时 steps 为 nil（就是一条普通单步记录）。
    /// 产物身份只能经 steps 落盘（pairs 是不带身份的路径对），所以带身份的单一种动作也写成只有一步的 steps。
    static func undoPayload(_ actions: [FileAction], preferred: UndoKind) -> (kind: UndoKind, pairs: [(from: URL, to: URL)], steps: [UndoStep]?)? {
        guard let first = actions.first else { return nil }
        let kind = actions.contains { $0.kind == preferred } ? preferred : first.kind
        let pairs = actions.filter { $0.kind == kind }.map { (from: $0.from, to: $0.to) }
        if actions.allSatisfy({ $0.kind == kind && !$0.hasExtras }) { return (kind, pairs, nil) }
        var steps: [UndoStep] = []
        for a in actions {
            let pair = UndoPair(from: a.from.path, to: a.to.path, identity: a.identity, size: a.size, mtime: a.mtime,
                                tagsBefore: a.tagsBefore, tagsAfter: a.tagsAfter)
            if let last = steps.last, last.kind == a.kind {
                steps[steps.count - 1] = UndoStep(kind: a.kind, pairs: last.pairs + [pair])
            } else {
                steps.append(UndoStep(kind: a.kind, pairs: [pair]))
            }
        }
        return (kind, pairs, steps)
    }

    /// 移到废纸篓之后该选中谁：原列表里最后一个被删项之后的第一个没被删的；没有就往前找（QSpace「自动标记下一项」）。
    /// style（使用习惯设置）：previous = 先找第一个被删项之前的，没有再往后找；none = 不选。
    static func neighborAfterRemoving(_ removed: Set<URL>, from list: [URL], style: Habits.SelectAfterDelete = .next) -> URL? {
        switch style {
        case .none:
            return nil
        case .previous:
            guard let first = list.firstIndex(where: { removed.contains($0) }) else { return nil }
            if let prev = list[..<first].last(where: { !removed.contains($0) }) { return prev }
            return list[(first + 1)...].first(where: { !removed.contains($0) })
        case .next:
            guard let last = list.lastIndex(where: { removed.contains($0) }) else { return nil }
            if let next = list[(last + 1)...].first(where: { !removed.contains($0) }) { return next }
            return list[..<last].last(where: { !removed.contains($0) })
        }
    }
}
