import Foundation
import Observation
import FilewiseCore

// 地址栏与「前往文件夹」共用的路径解析 / 补全。
// 解析与候选生成都是不碰 UI 的纯函数（只读文件系统），可单测；PathEntryModel 把它们串成输入框的交互状态。

/// 一次输入解析的结果。
enum PathResolution: Equatable {
    case empty                                // 什么都没输入
    case folder(URL)                          // 文件夹 → 进入
    case file(parent: URL, file: URL)         // 文件 → 进入父文件夹并选中它
    case notFound(URL)                        // 解析出的绝对路径不存在（用于就地提示）
}

/// 补全下拉里的一条：子文件夹。
struct PathCompletion: Equatable {
    let name: String      // 下拉里显示的文件夹名
    let input: String     // 选中后输入框应变成的整串文本：保留用户原来的写法（~/Doc → ~/Documents/）
    let url: URL
}

enum PathInput {
    private static var realHome: URL { FileManager.default.homeDirectoryForCurrentUser }

    /// 整理输入：去首尾空白 / 换行、去成对引号（从终端或「拷贝为路径名」粘贴常带）、file:// 转成普通路径。
    static func normalize(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.count >= 2, let f = s.first, let l = s.last, f == l, f == "\"" || f == "'" {
            s = String(s.dropFirst().dropLast())
        }
        if s.hasPrefix("file://"), let u = URL(string: s), u.isFileURL { s = u.path }
        return s
    }

    private static func asFolder(_ u: URL) -> URL { URL(fileURLWithPath: u.standardizedFileURL.path, isDirectory: true) }

    /// 展开 ~ / ~/x / ~user，相对路径按 base 解析（含 ./ 与 ../），结果标准化。
    static func expand(_ s: String, relativeTo base: URL, home: URL? = nil) -> URL {
        let home = home ?? realHome
        var path = s
        if path == "~" { path = home.path }
        else if path.hasPrefix("~/") { path = home.path + String(path.dropFirst(1)) }
        else if path.hasPrefix("~") { path = (path as NSString).expandingTildeInPath }
        if path.hasPrefix("/") { return canonical(URL(fileURLWithPath: path, isDirectory: false)) }
        return canonical(base.appendingPathComponent(path))   // 相对路径（含 ./ 与 ../）
    }

    /// 标准化并去掉结尾斜杠（内部中间形态，不触碰文件系统）；resolve 在知道是文件夹之后再按约定补回斜杠。
    private static func canonical(_ u: URL) -> URL { URL(fileURLWithPath: u.standardizedFileURL.path, isDirectory: false) }

    /// 解析输入：文件夹 → .folder；文件 → .file(父目录 + 文件)；不存在 → .notFound。
    static func resolve(_ raw: String, relativeTo base: URL, home: URL? = nil) -> PathResolution {
        let s = normalize(raw)
        guard !s.isEmpty else { return .empty }
        // 终端里复制的路径常把空格写成 "\ "：原样不存在时再试一次去转义的写法
        var candidates = [s]
        if s.contains("\\ ") { candidates.append(s.replacingOccurrences(of: "\\ ", with: " ")) }
        var first: URL?
        for c in candidates {
            let url = expand(c, relativeTo: base, home: home)
            if first == nil { first = url }
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) {
                // 文件夹 URL 带结尾斜杠，与 FileLister / contentsOfDirectory / deletingLastPathComponent 产出的约定一致：
                // dropInto 的「同夹过滤」用 URL == 比较，约定不一致会让「拖到自己所在文件夹」漏过滤、被改名成 name 2
                return isDir.boolValue ? .folder(asFolder(url)) : .file(parent: asFolder(url.deletingLastPathComponent()), file: url)
            }
        }
        return .notFound(first ?? base)
    }

    /// 某文件夹下的子文件夹（名称自然排序；默认不含隐藏项；符号链接指向的文件夹算文件夹）。
    static func subfolders(of dir: URL, showHidden: Bool, includePackages: Bool = true, limit: Int = .max) -> [URL] {
        let fm = FileManager.default
        let opts: FileManager.DirectoryEnumerationOptions = showHidden ? [] : [.skipsHiddenFiles]
        guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: opts) else { return [] }
        let kids = items.filter { isDirectory($0, includePackages: includePackages) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        return Array(kids.prefix(limit))
    }

    static func isDirectory(_ u: URL, includePackages: Bool) -> Bool {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir), isDir.boolValue else { return false }
        if !includePackages, (try? u.resourceValues(forKeys: [.isPackageKey]))?.isPackage == true { return false }
        return true
    }

    /// 补全候选：输入里最后一个 / 之前是「父目录」，之后是「名称前缀」；列出父目录里前缀匹配的子文件夹。
    /// 前缀匹配不分大小写、不分音调；隐藏文件夹默认不出现（前缀以 . 开头或 showHidden 时才出现）。
    /// 先按名字前缀过滤、再对命中的逐个判断是不是文件夹，凑够 limit 个就停：大目录里不会为了 8 条候选把每一项都 stat 一遍。
    /// cache：同一个父目录的列举结果缓存一小会儿，连着敲几个键只列一次目录。
    static func completions(for raw: String, relativeTo base: URL, home: URL? = nil,
                            showHidden: Bool = false, limit: Int = 8,
                            cache: DirectoryNameCache = DirectoryNameCache(),
                            isCancelled: () -> Bool = { false }) -> [PathCompletion] {
        var text = String(raw.drop(while: { $0.isWhitespace }))
        guard !text.isEmpty else { return [] }
        if text == "~" || text == "." || text == ".." { text += "/" }   // 没写斜杠的目录引用按目录算
        let head: String, prefix: String
        if let r = text.range(of: "/", options: .backwards) {
            head = String(text[..<r.upperBound]); prefix = String(text[r.upperBound...])
        } else {
            head = ""; prefix = text
        }
        let dir = head.isEmpty ? base : expand(head, relativeTo: base, home: home)
        let hidden = showHidden || prefix.hasPrefix(".")
        let named = cache.children(of: dir, showHidden: hidden).filter { u in
            prefix.isEmpty || u.lastPathComponent.range(of: prefix, options: [.caseInsensitive, .diacriticInsensitive, .anchored]) != nil
        }.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        var out: [PathCompletion] = []
        for u in named {
            if isCancelled() { break }
            guard cache.isFolder(u) else { continue }
            out.append(PathCompletion(name: u.lastPathComponent, input: head + u.lastPathComponent + "/", url: u))
            if out.count >= limit { break }
        }
        return out
    }
}

/// 补全用的目录列举缓存：只缓存「某个目录里有哪些名字」（不 stat），按目录 + 是否含隐藏项为键，只留最近一个，过期（ttl）重列。
/// 线程安全（补全在后台任务里跑）。lister / isFolder 可注入，测试里用来数「列了几次目录、stat 了几项」。
final class DirectoryNameCache: @unchecked Sendable {
    typealias Lister = @Sendable (URL, Bool) -> [URL]
    typealias FolderTest = @Sendable (URL) -> Bool

    private let lock = NSLock()
    private var entry: (dir: String, hidden: Bool, at: Date, urls: [URL])?
    private let ttl: TimeInterval
    private let lister: Lister
    let isFolder: FolderTest

    init(ttl: TimeInterval = 2,
         lister: @escaping Lister = { dir, hidden in
             (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil,
                                                           options: hidden ? [] : [.skipsHiddenFiles])) ?? []
         },
         isFolder: @escaping FolderTest = { PathInput.isDirectory($0, includePackages: true) }) {
        self.ttl = ttl; self.lister = lister; self.isFolder = isFolder
    }

    func children(of dir: URL, showHidden: Bool) -> [URL] {
        let key = dir.standardizedFileURL.path
        lock.lock()
        if let e = entry, e.dir == key, e.hidden == showHidden, Date().timeIntervalSince(e.at) < ttl {
            lock.unlock(); return e.urls
        }
        lock.unlock()
        let urls = lister(dir, showHidden)   // 列目录不持锁：网络卷上可能很慢
        lock.lock(); entry = (key, showHidden, Date(), urls); lock.unlock()
        return urls
    }
}

// 输入框的交互状态：文本、补全候选、↑↓ 高亮、就地错误。地址栏和「前往文件夹」弹窗各持一份。
@MainActor
@Observable
final class PathEntryModel {
    var text: String
    private(set) var candidates: [PathCompletion] = []
    /// ↑↓ 选中的候选下标；nil = 没选（Return 前往输入框里写的路径）
    var highlight: Int?
    /// 就地错误（路径不存在）；输入一变就清掉
    private(set) var error: String?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var completionTask: Task<Void, Never>?
    @ObservationIgnored private let nameCache: DirectoryNameCache
    let base: URL
    let showHidden: Bool
    @ObservationIgnored let home: URL?

    init(text: String, base: URL, showHidden: Bool, home: URL? = nil, nameCache: DirectoryNameCache = DirectoryNameCache()) {
        self.text = text; self.base = base; self.showHidden = showHidden; self.home = home; self.nameCache = nameCache
    }

    /// 用户改了文本：清错误、重算候选。（预填的当前路径在用户动手前不出候选，免得一打开就一排无关下拉）
    /// 候选在后台线程列目录——每敲一个键就在主线程读一次磁盘，碰上大目录或挂死的网络卷会卡住输入。
    /// 代号对不上（用户又敲了一个键）的旧结果直接丢弃，上一轮还没跑完的任务直接取消（快速连敲不叠加全目录扫描）；
    /// 同一个父目录的列举结果在 nameCache 里复用，每个键只做前缀过滤。
    func textChanged() {
        error = nil
        highlight = nil
        generation += 1
        let gen = generation
        completionTask?.cancel()
        let (text, base, home, hidden, cache) = (self.text, self.base, self.home, self.showHidden, self.nameCache)
        completionTask = Task.detached {
            let found = PathInput.completions(for: text, relativeTo: base, home: home, showHidden: hidden,
                                              cache: cache, isCancelled: { Task.isCancelled })
            if Task.isCancelled { return }
            await MainActor.run {
                guard self.generation == gen else { return }
                self.apply(found)
            }
        }
    }
    /// 新候选落地。候选回来之前用户可能已经在旧列表上按了几次 ↓：旧下标在新列表里可能越界、也可能指向另一个文件夹。
    /// 高亮的那一项还在新列表里就跟着它走，不在了就取消高亮（Tab 会补全第一项）。
    private func apply(_ found: [PathCompletion]) {
        let kept = highlight.flatMap { candidates.indices.contains($0) ? candidates[$0] : nil }
        candidates = found
        highlight = kept.flatMap { k in found.firstIndex(of: k) }
    }
    /// 等当前这一轮候选算完（测试用；界面不需要等）
    func settle() async { await completionTask?.value }

    /// 当前高亮的候选；下标越界（候选刚变短）当作没高亮
    var highlighted: PathCompletion? { highlight.flatMap { candidates.indices.contains($0) ? candidates[$0] : nil } }

    func moveHighlight(_ delta: Int) {
        guard !candidates.isEmpty else { return }
        guard let h = highlight, candidates.indices.contains(h) else { highlight = delta > 0 ? 0 : candidates.count - 1; return }
        highlight = max(0, min(candidates.count - 1, h + delta))
    }

    /// Tab：用高亮项（没有就用第一项）补全输入框，并继续列出下一层。
    func tabComplete() {
        guard let c = highlighted ?? candidates.first else { return }
        text = c.input
        textChanged()
    }

    /// Return / 点候选：返回要前往的解析结果。路径不存在时在就地给出提示、返回 .notFound，调用方保持编辑状态。
    func commit(choosing choice: PathCompletion? = nil) -> PathResolution {
        let picked = choice ?? highlighted
        let r: PathResolution = picked.map { .folder($0.url) } ?? PathInput.resolve(text, relativeTo: base, home: home)
        if case .notFound(let u) = r { error = L("路径不存在：%@", u.path) }
        return r
    }
}
