import Foundation
import FilewiseCore

// 撤销日志 v2 —— GUI 撤销的唯一事实源 + 唯一执行源（v0.7.1 A，方案见
// docs/2026-09-24-v0.7.1-方案.md 第二节）。
//
// 第一性原理：目标是「Filewise 做过的每一次文件改动，用户都能撤回，重启之后也能」。
// 内存闭包不可持久化，而 10 处调用点其实只有两种反向语义（挪回原位 / 挪进废纸篓），
// 可以完全由「操作类型 + 路径对」机械推导——闭包没有存在的必要。于是：一份持久日志 =
// 唯一事实源 = 唯一执行源，不留「闭包路径 + 日志路径」双轨（双轨就是补丁摞补丁）。
//
// 一份持久 JSONL：FilewisePaths.base/undo-journal.jsonl（尊重 FILEWISE_HOME，测试隔离用）。
// 状态 = 按 id 折叠，最后一条事件是 applied 即可撤销；不设步数上限，跨重启依然可用。
// 与旧 UndoLog（undo.log，Persistence.swift）并存但互不相干：旧文件原地保留、不读不删，
// 只是从 v0.7.1 起不再是唯一真源，新记录一律只进这份新日志。

/// GUI 撤销的操作类型。比协作层 `OpKind`（FilewiseCore）多三种 GUI-only 语义：
/// trash 的反向 = 移回原位（语义同 move/rename）；copy 的反向 = 移进废纸篓，绝不删除；
/// create（新建文件夹 / 压缩产物 / 解压产物）的反向同 copy：把产物移进废纸篓。
/// create 单列而不复用 copy：from 对它没有「源文件」含义（新建文件夹的 from = to），
/// 日志里写清楚是哪一种，排查时不用猜。
/// tags（2026-10-06）：标签变更。反向 = 把这次增删的标签反着做一遍，不是整组覆盖回去（见 TagChange）。
enum UndoKind: String, Codable {
    case move, rename, trash, copy, create, tags

    /// 只有 move/rename 会投影进协作事务日志——FilewiseCore.OpKind 没有 trash/copy 这两种语义，
    /// 也不该有：trash 的目标本就在工作区外、copy 不代表文件被移动，AI 协作层不该把这两类
    /// GUI 操作当成「事务」看待。
    var collabKind: OpKind? {
        switch self {
        case .move: return .move
        case .rename: return .rename
        case .trash, .copy, .create, .tags: return nil
        }
    }
}

struct UndoPair: Codable, Sendable {
    let from: String
    let to: String
    /// copy / create 记录：落盘时产物（to）的身份。撤销前核对，对不上就不碰（见 FileIdentity）。旧日志行没有这个键 = 不核对。
    /// trash 记录也带：「放回原处」要确认废纸篓里这个路径上的就是当时移进去的那个（清空废纸篓后访达可能放进同名文件）。
    var identity: FileIdentity? = nil
    /// create 记录里「新建的文件」：创建时的字节数。撤销前核对，变了 = 用户已经往里写了内容，不是这次操作的东西，不碰。
    var size: Int64? = nil
    /// 同上，创建时的修改时间（纳秒，lstat）。原地写回的编辑器改了内容但长度没变时字节数核对不出来，修改时间会变（2026-10-06 复审 G-3）。
    /// 旧日志行没有这个键 = 只核对字节数。
    var mtime: Int64? = nil
    /// tags 记录：这次变更前后的标签名。撤销只反向「增了哪些、删了哪些」，不整组覆盖——期间别处改过的标签保留。
    var tagsBefore: [String]? = nil
    var tagsAfter: [String]? = nil
}

/// 一个文件这次的标签变更（UndoableRecord 里按 to 路径索引）
struct TagChange: Sendable, Equatable {
    let before: [String]
    let after: [String]
}

/// 一个文件系统对象的身份（设备号 + inode）。copy / create 记录落盘时记下产物的身份，撤销前核对：
/// 对不上 = 那个路径上已经换成了别的东西（用户后来在同一位置存了个同名文件），撤销不去碰它（M1）。
struct FileIdentity: Codable, Sendable, Equatable {
    let dev: Int32
    let ino: UInt64

    init?(of url: URL) {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return nil }
        dev = st.st_dev
        ino = st.st_ino
    }
}

/// 复合记录里的一步（v3，2026-10-05 文件操作任务化）。「替换」一次要做两件事：旧文件进废纸篓、
/// 新文件就位；「以所选项新建文件夹」= 新建 + 移入；合并文件夹移动后清空的源文件夹进废纸篓。
/// 一条记录只有一个 kind 表达不了，于是记录可以带一串按执行顺序排列的步骤，撤销时整串倒序执行。
struct UndoStep: Codable, Sendable {
    let kind: UndoKind
    let pairs: [UndoPair]
}

struct UndoJournalEntry: Codable, Sendable {
    let v: Int              // 固定 2，为将来格式演进留门
    let id: String
    let event: String       // "applied" | "undone"
    let name: String        // 给用户看的操作名（「移动」「AI 改名」……）；会被翻译，不作判据
    let kind: UndoKind
    let pairs: [UndoPair]
    let ts: Date
    var collabTxID: String?
    var skipped: [String]?  // undone 事件专用：本次尽力而为时跳过的 to 路径
    // v3 复合记录：按执行顺序的全部步骤（含主步骤）。nil = 单步记录，语义就是 (kind, pairs)，
    // 与 v2 完全相同——旧日志行没有这个键，解码出来就是 nil，所以旧文件照读不误。
    // 带 steps 的记录里 kind / pairs 仍写主步骤（拷贝 / 移动那一步）：旧版本读到它最多只撤主步骤，
    // 协作层投影也只看主步骤。
    var steps: [UndoStep]? = nil
}

/// 一条可撤销记录的折叠视图（历史里最后一条事件是 applied 的那条）。
struct UndoableRecord {
    let id: String
    let name: String
    let kind: UndoKind
    let pairs: [(from: URL, to: URL)]
    let collabTxID: String?
    /// 复合记录的全部步骤（执行顺序）。nil = 单步记录，只看 kind / pairs。
    var steps: [(kind: UndoKind, pairs: [(from: URL, to: URL)])]? = nil
    /// copy / create 产物的身份，键 = to 的路径（见 FileIdentity）。空 = 不核对（旧记录）。
    var identities: [String: FileIdentity] = [:]
    /// 新建文件的创建时大小，键 = to 的路径。
    var sizes: [String: Int64] = [:]
    /// 新建文件的创建时修改时间（纳秒），键 = to 的路径。
    var mtimes: [String: Int64] = [:]
    /// 标签变更，键 = to 的路径。
    var tagChanges: [String: TagChange] = [:]
}

/// 一次撤销执行的完整结果（undoLatest 用；performReverse 只取前两项，保持原来的形状）。
struct ReverseResult {
    var done = 0
    var skippedPaths: [String] = []
    /// 每个跳过项的原因，与 skippedPaths 一一对应
    var skipReasons: [String] = []
    /// 被取消：还没来得及撤的步骤，按原操作的执行顺序排列——撤销记录要为它们续上，下次 ⌘Z 接着撤
    var cancelled = false
    var notAttempted: [FileAction] = []
}

/// 尽力而为撤销的结果：全成功 / 部分跳过 / 全部跳过（一个可执行的对都没找到）。
enum UndoOutcome {
    case full(count: Int)
    /// reason：第一条跳过项的原因（如「文件夹里已有其他内容」），没有就用通用说明
    case partial(done: Int, skipped: Int, reason: String?)
    case none(reason: String)
}

@MainActor
final class UndoJournal {
    static let shared = UndoJournal()

    private var fileURL: URL { FilewisePaths.base.appendingPathComponent("undo-journal.jsonl") }
    private let queue = DispatchQueue(label: "fyi.filewise.undojournal")

    /// 可注入的废纸篓动作：copy 类记录的反向操作是把 to 移进废纸篓，绝不真删除。
    /// 测试注入一个移到临时目录的替身，不碰真实废纸篓。
    var trashAction: (URL) throws -> Void = { url in
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }

    private let encoder: JSONEncoder = { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e }()
    private let decoder: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }()

    /// 是否有一次撤销正在执行——防止用户快速连按两次 ⌘Z（慢速网络卷上，一次撤销可能要几百毫秒，
    /// 这个窗口内点第二下）对同一条记录并发跑两次 performReverse、写出两条 undone 事件。
    /// 同步置位（undoLatest 开头）/ 清除（回到 MainActor 后），并且是 canUndo 的一部分——
    /// 不只是内部 guard：BrowserState.performUndo() 在置位的同时会触碰一个被 Observation
    /// 跟踪的属性（status），让撤销菜单/工具栏在撤销进行中真正跟着禁用，不是只挡住重复执行。
    private(set) var isUndoing = false

    /// 上一次「一项都没撤成」的记录 id（m6 / B2）。完全失败不消费记录——旧版照样写 undone，记录被吃掉，
    /// 再按 ⌘Z 撤的是更早的操作，用户未必意识到。但也不能让一条永远撤不了的记录把撤销栈堵死：同一条
    /// 连续第二次失败才放弃它（写 undone），而且那一下只放弃、不顺手撤更早的操作。记了新操作或撤成功就清掉。
    private var lastFailedUndoID: String?

    // MARK: 内存里的「可撤销栈」（v0.7.4 F05）
    //
    // canUndo / undoName 在渲染路径上被反复求值（菜单栏、工具栏每次重绘都读），原来每次都整文件读 +
    // 逐行 JSON 解码 + 折叠，日志越长越慢。现在内存里维护「折叠后仍是 applied 的记录」栈：
    // 按「最后一次 applied 事件在文件里的位置」升序，栈顶 = 最新可撤销项，与原来的
    // 「折叠后仍是 applied 的 id 里，写入位置最靠后的那条」逐条等价（测试里用旧算法做对照）。
    // 追加 applied → 压栈（同 id 先摘掉旧位置）；追加 undone → 摘掉该 id。
    //
    // 事实源仍然是磁盘上的 JSONL，内存只是缓存：每次读之前做一次 stat（大小 + 修改时间，微秒级），
    // 与上次对齐时的签名不同（别的实例 / 别的进程写过、被外部改过）就整文件重读重建，所以多个实例
    // 并存仍然安全。自己追加时只在「文件恰好比追加前大了这一行」时才认为仍然对齐，否则下次重读。
    private struct DiskSignature: Equatable {
        let size: Int64
        let mtimeSec: Int
        let mtimeNsec: Int
    }
    private var undoableStack: [UndoJournalEntry] = []
    private var undoableIDs = Set<String>()       // 栈里有哪些 id：新 id 压栈时免得整栈扫一遍找旧位置
    private var synced = false
    private var syncedSignature: DiskSignature?   // nil = 对齐时文件不存在
    /// 整文件重读的次数。只给测试看：渲染路径上它必须不增长。
    private(set) var fullReloadCount = 0

    private func diskSignature() -> DiskSignature? {
        var st = stat()
        guard stat(fileURL.path, &st) == 0 else { return nil }
        return DiskSignature(size: Int64(st.st_size), mtimeSec: Int(st.st_mtimespec.tv_sec), mtimeNsec: Int(st.st_mtimespec.tv_nsec))
    }

    /// 让内存栈与磁盘对齐：签名没变就什么都不做；变了（或还没加载过）整文件重读重建。
    private func syncWithDisk() {
        let signature = diskSignature()
        if synced && signature == syncedSignature { return }
        fullReloadCount += 1
        undoableStack = Self.undoableStack(from: readAll())
        undoableIDs = Set(undoableStack.map(\.id))
        syncedSignature = signature
        synced = true
    }

    /// 把一条事件应用到栈上（增量）：同 id 的旧位置先摘掉，applied 才重新压栈。
    private func applyToStack(_ entry: UndoJournalEntry) {
        if undoableIDs.remove(entry.id) != nil, let index = undoableStack.lastIndex(where: { $0.id == entry.id }) {
            undoableStack.remove(at: index)
        }
        if entry.event == "applied" { undoableStack.append(entry); undoableIDs.insert(entry.id) }
    }

    /// 整份历史 → 可撤销栈（重建用）：每个 id 取最后一条事件（连同它在文件里的位置），
    /// 最后一条是 applied 的留下，按位置升序。O(n log n)，不能写成「逐条在栈里找旧位置」的 O(n²)。
    /// nonisolated 纯函数，可测。
    nonisolated static func undoableStack(from entries: [UndoJournalEntry]) -> [UndoJournalEntry] {
        var latest: [String: (index: Int, entry: UndoJournalEntry)] = [:]
        for (index, entry) in entries.enumerated() { latest[entry.id] = (index, entry) }
        return latest.values.filter { $0.entry.event == "applied" }.sorted { $0.index < $1.index }.map(\.entry)
    }

    // 故意不是 private：测试需要在同一个 FILEWISE_HOME 下新建一份独立实例，模拟「进程重启后
    // 重新读文件」——journal 的事实源是磁盘上的 JSONL，不是这个类的内存状态，多个实例并存是
    // 安全的（旧 UndoLog 就是同样的非 private init 写法）。
    init() {}

    // MARK: 写

    /// 记一次已完成的操作。pairs 为空就没有意义，直接跳过（不写空事务，视为「无需记录」而非失败）。
    /// 落盘失败时返回 nil——调用方（BrowserState.pushUndo）要能分辨「没什么可记」和「想记但没记成」，
    /// 后者意味着一次已经完成的文件操作悄悄变得不可撤销，必须告诉用户，不能像旧版本那样 try? 吞掉。
    /// steps 非 nil 时写成 v3 复合记录（见 UndoStep）；kind / pairs 仍是主步骤。
    /// copy / create 产物的身份：文件任务在引擎里（后台）就取好了，经 steps 带进来；没带的（新建文件夹、压缩、
    /// 解压这类单项操作）在这里补取——调用方都是操作刚完成就落盘，此刻路径上的就是产物。
    /// trash 记录同理：to 是废纸篓里的位置，此刻就是刚移进去的那一个（供「放回原处」核对）。
    /// identities：另外已知的身份（续记被取消的撤销时沿用原记录的，不重新取）。
    @discardableResult
    func recordApplied(name: String, kind: UndoKind, pairs: [(from: URL, to: URL)], steps: [UndoStep]? = nil, collabTxID: String?,
                       identities: [String: FileIdentity] = [:]) -> String? {
        guard !pairs.isEmpty else { return nil }
        lastFailedUndoID = nil
        var known = identities
        for p in steps?.flatMap(\.pairs) ?? [] { if let i = p.identity { known[p.to] = i } }
        func stamped(_ k: UndoKind, _ p: UndoPair) -> UndoPair {
            guard k == .copy || k == .create || k == .trash, p.identity == nil else { return p }
            var q = p
            q.identity = known[p.to] ?? FileIdentity(of: URL(fileURLWithPath: p.to))
            return q
        }
        let id = UUID().uuidString
        let ok = append(UndoJournalEntry(v: steps == nil ? 2 : 3, id: id, event: "applied", name: name, kind: kind,
                                          pairs: pairs.map { stamped(kind, UndoPair(from: $0.from.path, to: $0.to.path)) },
                                          ts: Date(), collabTxID: collabTxID, skipped: nil,
                                          steps: steps?.map { s in UndoStep(kind: s.kind, pairs: s.pairs.map { stamped(s.kind, $0) }) }))
        return ok ? id : nil
    }

    @discardableResult
    private func recordUndone(_ record: UndoableRecord, skipped: [String]) -> Bool {
        append(UndoJournalEntry(v: record.steps == nil ? 2 : 3, id: record.id, event: "undone", name: record.name, kind: record.kind,
                                 pairs: record.pairs.map { UndoPair(from: $0.from.path, to: $0.to.path) },
                                 ts: Date(), collabTxID: nil, skipped: skipped.isEmpty ? nil : skipped,
                                 steps: record.steps.map(Self.encodeSteps)))
    }

    nonisolated static func encodeSteps(_ steps: [(kind: UndoKind, pairs: [(from: URL, to: URL)])]) -> [UndoStep] {
        steps.map { UndoStep(kind: $0.kind, pairs: $0.pairs.map { UndoPair(from: $0.from.path, to: $0.to.path) }) }
    }

    /// 测试专用别名：写入本就是同步的（见下），这里留空实现只是不用动六个测试文件里已有的调用点。
    func flushForTesting() { queue.sync {} }

    /// 落盘一条日志。同步执行（经内部串行队列避免并发写交错），返回是否成功。
    /// 用 FileHandle 的新式 throws API（forWritingTo: / seekToEnd() / write(contentsOf:)），
    /// 不用旧版 forWritingAtPath: + write(_:)——后者是 ObjC 桥接方法，写失败会抛未捕获的
    /// ObjC 异常直接崩进程，不是 Swift 的 throws，try? 完全挡不住它。写法与
    /// FilewiseCore.append(_:) 保持一致。
    @discardableResult
    private func append(_ entry: UndoJournalEntry) -> Bool {
        guard let data = try? encoder.encode(entry) else { return false }
        let url = fileURL
        let dir = url.deletingLastPathComponent()
        let line = data + Data([10])
        syncWithDisk()   // 写之前先与磁盘对齐，把别的实例 / 进程已经写进去的事件吃进来
        let sizeBefore = syncedSignature?.size ?? 0
        let ok = queue.sync {
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                if FileManager.default.fileExists(atPath: url.path) {
                    let h = try FileHandle(forWritingTo: url)
                    defer { try? h.close() }
                    try h.seekToEnd()
                    try h.write(contentsOf: line)
                } else {
                    try line.write(to: url, options: .atomic)
                }
                return true
            } catch {
                return false
            }
        }
        if ok {
            applyToStack(entry)
            let after = diskSignature()
            // 文件恰好只多了我们这一行 → 仍与磁盘对齐；否则（写入途中别人也写了）下次读时整文件重读。
            if let after, after.size == sizeBefore + Int64(line.count) { syncedSignature = after } else { synced = false }
        } else {
            synced = false   // 写失败时磁盘状态不确定（可能写了半行），下次读时重读
        }
        return ok
    }

    // MARK: 读 + 折叠

    /// 按 id 折叠为最新状态——日志按写入顺序追加，同一 id 后写的事件覆盖先写的。
    /// nonisolated 纯函数，可测，不用经过 MainActor。
    nonisolated static func fold(_ entries: [UndoJournalEntry]) -> [String: UndoJournalEntry] {
        var latest: [String: UndoJournalEntry] = [:]
        for e in entries { latest[e.id] = e }
        return latest
    }

    func readAll() -> [UndoJournalEntry] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        return data.split(separator: UInt8(ascii: "\n")).compactMap { try? decoder.decode(UndoJournalEntry.self, from: Data($0)) }
    }

    /// 最新一条可撤销记录：折叠后事件仍是 applied 的那些 id 里，在文件里写入位置最靠后的一条。
    /// 用「文件里的先后顺序」而不是 `ts` 时间戳判断「最近」——两次操作落在同一毫秒完全可能
    /// （批量操作、或用户连续快速点击），`Date()` 没有严格单调保证，拿它做排序键在高频操作下
    /// 会选错记录；追加日志本身的写入顺序才是唯一可靠的先后关系。
    /// v0.7.4 起读内存栈（见上文「可撤销栈」），不再每次整文件重读；栈顶就是答案。
    func latestUndoable() -> UndoableRecord? {
        syncWithDisk()
        guard let entry = undoableStack.last else { return nil }
        func urls(_ pairs: [UndoPair]) -> [(from: URL, to: URL)] { pairs.map { (URL(fileURLWithPath: $0.from), URL(fileURLWithPath: $0.to)) } }
        var identities: [String: FileIdentity] = [:]
        var sizes: [String: Int64] = [:]
        var mtimes: [String: Int64] = [:]
        var tagChanges: [String: TagChange] = [:]
        for p in entry.pairs + (entry.steps?.flatMap(\.pairs) ?? []) {
            if let i = p.identity { identities[p.to] = i }
            if let n = p.size { sizes[p.to] = n }
            if let m = p.mtime { mtimes[p.to] = m }
            if let b = p.tagsBefore, let a = p.tagsAfter { tagChanges[p.to] = TagChange(before: b, after: a) }
        }
        return UndoableRecord(id: entry.id, name: entry.name, kind: entry.kind,
                               pairs: urls(entry.pairs),
                               collabTxID: entry.collabTxID,
                               steps: entry.steps.map { $0.map { (kind: $0.kind, pairs: urls($0.pairs)) } },
                               identities: identities, sizes: sizes, mtimes: mtimes, tagChanges: tagChanges)
    }

    var canUndo: Bool { !isUndoing && latestUndoable() != nil }
    var undoName: String { latestUndoable()?.name ?? "" }

    // MARK: 放回原处（2026-10-06）

    /// 废纸篓里的这些项在 Filewise 的记录里原来在哪：[废纸篓里的 URL: 原路径]。查不到的不在结果里——
    /// 它们不是 Filewise 移进废纸篓的（访达、别的 App 删的，或者记录之后又被替换成了别的东西）。
    /// 只认最后状态仍是 applied 的 trash 记录：撤销过的记录，那个废纸篓路径上现在的东西已经是别的了。
    /// 记录里带了身份的必须对得上——清空废纸篓以后访达又放进同名文件，不能被当成我们记录里的那一个。
    /// 同一个废纸篓路径有多条记录时后写的赢（复合记录里「替换」换下来的旧文件、合并后清空的源文件夹也算）。
    /// 旧日志行没有身份（2026-10-06 之前的版本写的）：改核对「放进废纸篓的时间」——废纸篓里这一项的「添加日期」
    /// 不能晚于记录写下的时间（容差 trashedSlack），晚了说明是之后别处放进来的同名项（G-6）。读不到添加日期的卷（FAT 之类）
    /// 宁可当作不认识，交给访达处理，也不把别人的文件挪到我们记录里的位置。
    /// nonisolated 纯函数（identity / addedDate 可注入），可测。
    nonisolated static let trashedSlack: TimeInterval = 60
    nonisolated static func trashOrigins(in entries: [UndoJournalEntry], for urls: [URL],
                                         identity: (URL) -> FileIdentity? = { FileIdentity(of: $0) },
                                         addedDate: (URL) -> Date? = addedToDirectoryDate) -> [URL: URL] {
        var byTrashPath: [String: (from: String, identity: FileIdentity?, ts: Date)] = [:]
        for entry in undoableStack(from: entries) {
            let pairs: [UndoPair] = entry.steps.map { $0.filter { $0.kind == .trash }.flatMap(\.pairs) } ?? (entry.kind == .trash ? entry.pairs : [])
            for p in pairs { byTrashPath[URL(fileURLWithPath: p.to).selectionKey] = (p.from, p.identity, entry.ts) }
        }
        var out: [URL: URL] = [:]
        for u in urls {
            guard let hit = byTrashPath[u.selectionKey] else { continue }
            if let expected = hit.identity {
                if identity(u) != expected { continue }
            } else {
                guard let added = addedDate(u), added <= hit.ts.addingTimeInterval(trashedSlack) else { continue }
            }
            out[u] = URL(fileURLWithPath: hit.from)
        }
        return out
    }

    /// 这一项被放进它现在所在文件夹的时间（访达「添加日期」）。绕开 URL 的资源值缓存。
    nonisolated static func addedToDirectoryDate(_ url: URL) -> Date? {
        var fresh = url
        fresh.removeAllCachedResourceValues()
        return (try? fresh.resourceValues(forKeys: [.addedToDirectoryDateKey]))?.addedToDirectoryDate
    }

    func originsOfTrashed(_ urls: [URL]) -> [URL: URL] { Self.trashOrigins(in: readAll(), for: urls) }

    // MARK: 执行撤销（后台线程、逐对尽力而为）

    /// 反向操作（move/rename/trash）前的单对预检结果。纯函数，可测。
    enum PairCheck { case ok, missingSource, destinationOccupied, missingParent }

    /// to 仍在、from 未被占用、from 的父目录仍在——三条都满足才执行，绝不覆盖已存在的文件。
    /// 例外：只改了大小写 / 写法（readme.md → README.md），大小写不敏感卷上 from 和 to 是同一个文件，
    /// 「from 已被占用」是假象（B2：旧版因此每次必报「无法撤销」）。
    /// nonisolated：不碰任何实例状态，测试可以直接调用，不用经过 MainActor。
    nonisolated static func precheckReverse(from: URL, to: URL, fm: FileManager = .default) -> PairCheck {
        guard fm.fileExists(atPath: to.path) else { return .missingSource }
        guard !fm.fileExists(atPath: from.path) || isSpellingChange(from, to) else { return .destinationOccupied }
        guard fm.fileExists(atPath: from.deletingLastPathComponent().path) else { return .missingParent }
        return .ok
    }

    /// 两个路径只差大小写 / Unicode 写法，而且确实是同一个文件（同设备同 inode）。只靠 inode 不够：
    /// 硬链接也同 inode，但那是两个名字，不是改名。
    nonisolated static func isSpellingChange(_ a: URL, _ b: URL) -> Bool {
        a.path != b.path && a.path.compare(b.path, options: .caseInsensitive) == .orderedSame && FileOps.isSameFile(a, b)
    }

    /// 执行一条记录的撤销：逐对尽力而为。静态、注入 FileManager + trashAction，离线可测；
    /// nonisolated 原因同上。只返回（完成数，跳过的路径），完整结果见 reverse。
    nonisolated static func performReverse(_ record: UndoableRecord, fm: FileManager = .default, trashAction: (URL) throws -> Void) -> (done: Int, skippedPaths: [String]) {
        let r = reverse(record, fm: fm, trashAction: trashAction)
        return (r.done, r.skippedPaths)
    }

    /// 撤销的执行体。复合记录（steps 非 nil）整串倒序执行：步骤倒序、步骤内的路径对也倒序——正向是「旧文件进废纸篓 →
    /// 新文件就位」，反向必须先把新文件撤走、腾出原位，旧文件才放得回去；合并移动时「子项移入 → 清空的
    /// 源文件夹进废纸篓」，反向先把源文件夹放回来，子项才有地方回。单步记录保持原来的正序。
    /// control：撤销作为文件任务跑时传入（进度、取消）；被取消时停在两步之间（跨卷挪回在拷贝中途也能停，
    /// 临时名会清掉），没做的步骤放进 notAttempted。
    nonisolated static func reverse(_ record: UndoableRecord, fm: FileManager = .default, trashAction: (URL) throws -> Void,
                                    control: FileTaskControl? = nil) -> ReverseResult {
        // 新建文件的创建时大小、标签变更前后的标签名：按 to 路径从记录里取出，挂在动作上（撤销被取消、续记剩下的步骤时原样带走）
        func action(_ kind: UndoKind, _ from: URL, _ to: URL) -> FileAction {
            var a = FileAction(kind: kind, from: from, to: to)
            a.size = record.sizes[to.path]
            a.mtime = record.mtimes[to.path]
            if let t = record.tagChanges[to.path] { a.tagsBefore = t.before; a.tagsAfter = t.after }
            return a
        }
        let work: [FileAction]
        if let steps = record.steps {
            work = steps.reversed().flatMap { step in step.pairs.reversed().map { action(step.kind, $0.from, $0.to) } }
        } else {
            work = record.pairs.map { action(record.kind, $0.from, $0.to) }
        }
        var r = ReverseResult()
        control?.update { $0.itemsTotal = work.count }
        for (i, action) in work.enumerated() {
            var outcome: StepOutcome = .cancelled
            if control?.isCancelled != true {
                control?.update { $0.currentName = action.to.lastPathComponent }
                outcome = reverseOne(action, identities: record.identities, fm: fm, trashAction: trashAction, control: control)
            }
            switch outcome {
            case .done:
                r.done += 1
            case .skipped(let why):
                r.skippedPaths.append(action.to.path)
                r.skipReasons.append(why)
            case .cancelled:
                r.cancelled = true
                let rest = Array(work[i...])
                r.notAttempted = record.steps == nil ? rest : rest.reversed()   // 换回原操作的执行顺序
                return r
            }
            control?.finishItem()
        }
        return r
    }

    private enum StepOutcome { case done, skipped(String), cancelled }

    nonisolated private static func reverseOne(_ a: FileAction, identities: [String: FileIdentity], fm: FileManager,
                                               trashAction: (URL) throws -> Void, control: FileTaskControl?) -> StepOutcome {
        let name = a.to.lastPathComponent
        switch a.kind {
        case .move, .rename, .trash:
            switch precheckReverse(from: a.from, to: a.to, fm: fm) {
            case .missingSource: return .skipped(L("「%@」已不在记录的位置", name))
            case .destinationOccupied: return .skipped(L("原位置已经有「%@」", a.from.lastPathComponent))
            case .missingParent: return .skipped(L("原来所在的文件夹「%@」已不在", a.from.deletingLastPathComponent().lastPathComponent))
            case .ok: break
            }
            do {
                if isSpellingChange(a.from, a.to) {
                    _ = try FileOps.renameItem(a.to, to: a.from.lastPathComponent)   // 两步临时名改名（B2）
                } else {
                    try FileOps.moveBack(a.to, to: a.from, control: control)
                }
                return .done
            } catch let e as RenameFailure {
                if case .failed(let m) = e { return .skipped(m) }
                return .skipped(L("无法改回原来的名字"))
            } catch {
                return FileOps.isCancellation(error) ? .cancelled : .skipped(FileOps.describe(error))
            }
        case .copy, .create:
            // lstat 语义（G-8）：替身 / 符号链接的原件没了，链接本身还在——fileExists 会跟随到原件，误报「已不在」
            guard FileOps.exists(a.to) else { return .skipped(L("「%@」已不在记录的位置", name)) }
            // M1：产物已经被换成了别的东西（同名的新文件）→ 不是这次操作的东西，不碰
            if let expected = identities[a.to.path], FileIdentity(of: a.to) != expected {
                return .skipped(L("「%@」已经换成了别的项目，没有移到废纸篓", name))
            }
            // M1：「新建」（from = to）只撤本次建出来的空壳——用户后来放进文件夹的东西、复合撤销里没能移回原处的
            // 原件，都不能跟着文件夹一起进废纸篓。新建的文件同理：字节数和创建时不一样了 = 用户已经往里写了内容。
            if a.kind == .create && a.from.path == a.to.path {
                if FileOps.isDirectory(a.to) {
                    if !FileOps.isEmptyFolder(a.to) { return .skipped(L("「%@」里已有其他内容，没有移到废纸篓", name)) }
                } else if let expected = a.size {
                    if FileOps.fileSize(a.to) != expected { return .skipped(L("「%@」已被修改，没有移到废纸篓", name)) }
                    if let m = a.mtime, FileOps.modificationNanos(a.to) != m { return .skipped(L("「%@」已被修改，没有移到废纸篓", name)) }
                } else {
                    return .skipped(L("「%@」里已有其他内容，没有移到废纸篓", name))
                }
            }
            do { try trashAction(a.to); return .done } catch { return .skipped(FileOps.describe(error)) }
        case .tags:
            guard FileOps.exists(a.to) else { return .skipped(L("「%@」已不在记录的位置", name)) }
            let before = a.tagsBefore ?? [], after = a.tagsAfter ?? []
            let added = Set(after).subtracting(before)
            var tags = FileOps.tagNames(of: a.to).filter { !added.contains($0) }   // 这次加上的去掉
            for t in before where !after.contains(t) && !tags.contains(t) { tags.append(t) }   // 这次去掉的补回
            do { try FileOps.setTagNames(a.to, tags); return .done } catch { return .skipped(FileOps.describe(error)) }
        }
    }

    /// 撤销最新一条可撤销记录：作为文件任务在后台执行 → 主线程落盘并给出结果（见 finishUndo）。
    /// 撤销也走 FileTaskCenter（M4）：进任务列表、有进度、可取消，⌘Q 的退出保护也会等它——跨卷撤销是
    /// 「拷贝 + 移除」，半路被 _exit 砍断会在原位置留下截断的文件。
    func undoLatest(completion: @escaping @MainActor (UndoOutcome, UndoableRecord?) -> Void) {
        // 重入保护：这一检查必须在任何异步派发之前同步完成——undoLatest 本身不是
        // async，第一次调用在把工作丢给后台之后立刻返回，MainActor 转头就可能去处理第二次点击。
        // 只靠调用方（BrowserState.performUndo）先查 canUndo 不够：万一将来有别的入口直接调
        // undoLatest，这里仍是最后一道闸。
        guard !isUndoing else { completion(.none(reason: L("撤销正在进行中")), nil); return }
        guard let record = latestUndoable() else { completion(.none(reason: L("没有可撤销的操作")), nil); return }
        isUndoing = true
        let action = trashAction
        FileTaskCenter.shared.run(title: L("正在撤销"), work: { control in
            Self.reverse(record, trashAction: action, control: control)
        }) { result in
            self.isUndoing = false
            completion(self.finishUndo(record, result), record)
        }
    }

    /// 撤销跑完后的落盘与结果：
    /// · 一项都没撤成：不消费记录（m6 / B2）；同一条连续第二次失败才放弃它，那一下只放弃、不撤更早的操作；
    /// · 被取消：一项没做就当没发生；做了一部分就把这条记为已撤销，没来得及撤的步骤续成一条新记录；
    /// · 其余：写 undone（带跳过的路径），同步协作层。
    func finishUndo(_ record: UndoableRecord, _ r: ReverseResult) -> UndoOutcome {
        if r.cancelled {
            guard r.done > 0 else { return .none(reason: L("已取消撤销，没有改动任何文件")) }
            recordUndone(record, skipped: r.skippedPaths)
            syncCollabUndone(record)
            if let p = FileOps.undoPayload(r.notAttempted, preferred: record.kind) {
                recordApplied(name: record.name, kind: p.kind, pairs: p.pairs, steps: p.steps, collabTxID: nil, identities: record.identities)
            }
            return .none(reason: L("已取消撤销：撤回了 %lld 项，其余 %lld 项可以继续撤销", Int64(r.done), Int64(r.notAttempted.count)))
        }
        if r.done == 0 {
            if lastFailedUndoID == record.id {
                lastFailedUndoID = nil
                recordUndone(record, skipped: r.skippedPaths)
                return .none(reason: L("已放弃无法撤销的「%@」，再撤销会撤更早的操作", record.name))
            }
            lastFailedUndoID = record.id
            let why = r.skipReasons.first ?? L("文件已不在记录的位置")
            return .none(reason: L("无法撤销「%@」：%@（再按一次撤销会放弃这一条）", record.name, why))
        }
        lastFailedUndoID = nil
        recordUndone(record, skipped: r.skippedPaths)
        syncCollabUndone(record)
        return r.skippedPaths.isEmpty ? .full(count: r.done) : .partial(done: r.done, skipped: r.skippedPaths.count, reason: r.skipReasons.first)
    }

    /// GUI 撤销成功后，把 AI 协作层看到的那条事务也标记为 undone，两边历史保持一致。
    /// 只追加记录（FilewiseCore.record），不调用 FilewiseCore.undo()（那会再移一次文件）。
    private func syncCollabUndone(_ record: UndoableRecord) {
        guard let txID = record.collabTxID,
              let prior = try? FilewiseCore.latestTransaction(id: txID),   // 只从日志尾部向前扫，不整文件解码
              prior.status == "applied" else { return }
        let undone = Transaction(id: prior.id, planID: prior.planID, workspaceID: prior.workspaceID,
                                  status: "undone", operations: prior.operations)
        try? FilewiseCore.record(undone)
        CollaborationStore.shared.refresh()
    }
}
