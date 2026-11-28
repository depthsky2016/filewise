import Foundation
import AppKit

// 列表视图用到的纯逻辑：不碰界面，单元测试直接测。
// 表格本身（FileTableView）只负责把这些结果接到 NSTableView 上。

extension URL {
    /// 选中 / 查行 / 改名匹配用的比较键。
    /// 两个来源的 URL 指向同一个文件，写法却可能不同，URL 的 == 对不上：
    ///  · 结尾斜杠：contentsOfDirectory 给文件夹的 URL 带 `/`，文件操作引擎在文件夹还不存在时拼出来的不带，standardizedFileURL 也抹不平；
    ///  · /private 前缀：窗格的 current 经过标准化是 /var/…、/tmp/…，目录列出来的子项却是 /private/var/…、/private/tmp/…。
    /// 所以凡是「两个来源的 URL 要对上」的地方一律比这个键，别比 URL 本身。
    /// 不用 standardizedFileURL：它每个 URL 要 2.6 µs，5 万项的列表建一次索引就是 130 ms；这里只做一次前缀判断（0.4 µs）。
    var selectionKey: String {
        let p = path
        guard p.hasPrefix("/private/") else { return p }
        // /var、/tmp、/etc 在 macOS 上恒为指向 /private/… 的符号链接，两种写法是同一个位置
        for root in Self.privateAliasRoots where p == "/private/" + root || p.hasPrefix("/private/" + root + "/") {
            return String(p.dropFirst("/private".count))
        }
        return p
    }
    private static let privateAliasRoots = ["var", "tmp", "etc"]
}

// MARK: - 刷新差异

/// 新旧两份列表的差异。刷新时先判断「有没有变」「变了哪几行」，能按行更新就不整表 reload
/// （整表 reload 会中断行内编辑、抖动滚动位置）。
/// FileItem 的 Equatable 覆盖全部显示字段（大小、修改日期、标签、在线状态…），
/// 旧版签名只有「路径|名字|标签」，所以文件编辑后大小和日期永远不更新，手动刷新也刷不出来。
enum ListDiff: Equatable {
    case identical
    case rows(IndexSet)   // 成员和顺序都没变，只有这些行的内容变了
    case reload           // 成员或顺序变了

    static func compare(old: [FileItem], new: [FileItem]) -> ListDiff {
        guard old.count == new.count else { return .reload }
        var changed = IndexSet()
        for i in old.indices {
            if old[i].url != new[i].url { return .reload }
            if old[i] != new[i] { changed.insert(i) }
        }
        return changed.isEmpty ? .identical : .rows(changed)
    }
}

// MARK: - 重命名规则

enum RenameRules {
    /// 行内改名时默认选中的范围（UTF-16，给 NSText 用）：
    /// 文件只选主名、不含扩展名；文件夹、没有扩展名的、纯点文件（.gitignore）全选。
    static func mainNameRange(name: String, isDir: Bool) -> NSRange {
        let ns = name as NSString
        let all = NSRange(location: 0, length: ns.length)
        if isDir { return all }
        let ext = ns.pathExtension
        if ext.isEmpty { return all }
        let main = (name as NSString).deletingPathExtension as NSString
        return main.length == 0 ? all : NSRange(location: 0, length: main.length)
    }

    /// 改名是否改了扩展名（访达会在这时让用户确认）。大小写不同不算（.JPG → .jpg）。文件夹不问。
    static func extensionChange(old: String, new: String, isDir: Bool) -> (from: String, to: String)? {
        if isDir { return nil }
        let a = (old as NSString).pathExtension, b = (new as NSString).pathExtension
        if a.lowercased() == b.lowercased() { return nil }
        return (a, b)
    }
}

// MARK: - 键入跳转（含拼音）

/// 一个名字用于键入跳转的三把钥匙：小写原名、全拼（去空格去声调）、各字拼音首字母。
struct NameKeys: Equatable {
    let lower: String
    let pinyin: String
    let initials: String
}

enum PinyinMatcher {
    /// 纯 ASCII 名字走快路径，不碰 CFStringTransform；含汉字才转拼音。
    static func keys(for name: String) -> NameKeys {
        let lower = name.lowercased()
        if name.utf8.allSatisfy({ $0 < 0x80 }) {
            return NameKeys(lower: lower, pinyin: lower, initials: "")   // 纯英文名：只做普通前缀匹配，不做首字母
        }
        let m = NSMutableString(string: name)
        CFStringTransform(m, nil, kCFStringTransformToLatin, false)
        CFStringTransform(m, nil, kCFStringTransformStripDiacritics, false)
        let latin = (m as String).lowercased()          // "zhong guo bao gao.pdf"
        let pinyin = latin.replacingOccurrences(of: " ", with: "")
        let initials = String(latin.split(separator: " ").compactMap { $0.first })
        return NameKeys(lower: lower, pinyin: pinyin, initials: initials)
    }

    /// query 已小写。普通字母前缀、全拼前缀（zhong → 中…）、拼音首字母前缀（zg → 中国…）任一命中即可。
    static func matches(_ keys: NameKeys, query: String) -> Bool {
        guard !query.isEmpty else { return false }
        if keys.lower.hasPrefix(query) { return true }
        if keys.pinyin.hasPrefix(query) { return true }
        return !keys.initials.isEmpty && keys.initials.hasPrefix(query)
    }
}

/// 按 URL 缓存名字钥匙。1 万个中文名转一遍拼音约 1 秒（每个约 100 µs），所以主线程只查表（lookup），
/// 转换交给后台（warm）：列表落地后在后台预算好，没算完之前键入跳转退回普通前缀匹配。
/// 线程安全：后台写、主线程读。
final class NameKeyCache: @unchecked Sendable {
    private let lock = NSLock()
    private var table: [URL: NameKeys] = [:]
    private var warmGen = 0

    var count: Int { lock.lock(); defer { lock.unlock() }; return table.count }

    /// 只查表，不计算。名字改过（小写原名对不上）等同没缓存。
    func lookup(_ item: FileItem) -> NameKeys? {
        lock.lock(); defer { lock.unlock() }
        guard let k = table[item.url], k.lower == item.name.lowercased() else { return nil }
        return k
    }

    /// 查表，没有就当场算（同步，测试和小列表用；主线程的大列表不要走这条）。
    func keys(for item: FileItem) -> NameKeys {
        if let k = lookup(item) { return k }
        let k = PinyinMatcher.keys(for: item.name)
        store([(item.url, k)])
        return k
    }

    private func store(_ pairs: [(URL, NameKeys)]) {
        lock.lock(); defer { lock.unlock() }
        if table.count + pairs.count > 100_000 { table.removeAll(keepingCapacity: true) }
        for (u, k) in pairs { table[u] = k }
    }

    /// 缓存里没有、且含汉字（需要转拼音）的名字有几个；数到 limit 就停。主线程据此决定能不能当场转（只有几个的话当场转比等后台更准）。
    func missingCount(in items: [FileItem], stopAfter limit: Int) -> Int {
        lock.lock(); defer { lock.unlock() }
        var n = 0
        for it in items {
            if it.name.utf8.allSatisfy({ $0 < 0x80 }) { continue }
            if let k = table[it.url], k.lower == it.name.lowercased() { continue }
            n += 1
            if n > limit { break }
        }
        return n
    }

    /// 在调用线程上把这些文件的名字钥匙全部算好（含汉字且缓存里没有的才算；纯英文名本来就便宜，不进表），分批落表；
    /// 新的 warm 开始或 cancelWarm() 会让旧的提前收工。一般放在后台任务里调用。
    func warm(_ items: [FileItem]) {
        lock.lock(); warmGen += 1; let gen = warmGen; lock.unlock()
        var batch: [(URL, NameKeys)] = []
        for it in items {
            if it.name.utf8.allSatisfy({ $0 < 0x80 }) { continue }
            lock.lock()
            let stale = gen != warmGen
            let have = table[it.url].map { $0.lower == it.name.lowercased() } ?? false
            lock.unlock()
            if stale { return }
            if have { continue }
            batch.append((it.url, PinyinMatcher.keys(for: it.name)))
            if batch.count >= 512 { store(batch); batch.removeAll(keepingCapacity: true) }
        }
        if !batch.isEmpty { store(batch) }
    }

    func cancelWarm() { lock.lock(); warmGen += 1; lock.unlock() }
}

/// 键入缓冲：1 秒内连续敲的字符拼成一个查询，停顿超过 1 秒重新开始（系统类型跳转的手感）。
struct TypeSelectBuffer {
    static let timeout: TimeInterval = 1.0
    private(set) var text = ""
    private var last: TimeInterval = -.infinity

    func isActive(at t: TimeInterval) -> Bool { !text.isEmpty && t - last <= Self.timeout }
    @discardableResult
    mutating func append(_ s: String, at t: TimeInterval) -> String {
        if t - last > Self.timeout { text = "" }
        text += s.lowercased()
        last = t
        return text
    }
    mutating func reset() { text = ""; last = -.infinity }
}

enum TypeSelect {
    /// 在列表里找第一个命中的行。selected 非空且查询是同一个字符连敲（aaa）时，循环到当前行之后的下一个命中。
    /// computeMissing = false（主线程用）：缓存里没有的名字不当场转拼音，只做小写原名的普通前缀匹配，
    /// 拼音钥匙由后台 warm 补齐后下一次敲键就生效——大目录里第一次敲键不能卡主线程。
    static func firstMatch(in items: [FileItem], query: String, cache: NameKeyCache, after selected: Int? = nil,
                           computeMissing: Bool = true) -> Int? {
        guard !query.isEmpty else { return nil }
        func keys(_ i: Int) -> NameKeys {
            let it = items[i]
            if computeMissing { return cache.keys(for: it) }
            if let k = cache.lookup(it) { return k }
            if it.name.utf8.allSatisfy({ $0 < 0x80 }) { return PinyinMatcher.keys(for: it.name) }   // 纯英文名本来就便宜
            return NameKeys(lower: it.name.lowercased(), pinyin: "", initials: "")                  // 汉字名：只做普通前缀
        }
        if let r = items.indices.first(where: { PinyinMatcher.matches(keys($0), query: query) }) { return r }
        if query.count > 1, let c = query.first, query.allSatisfy({ $0 == c }) {
            let single = String(c)
            let hits = items.indices.filter { PinyinMatcher.matches(keys($0), query: single) }
            guard !hits.isEmpty else { return nil }
            if let sel = selected, let next = hits.first(where: { $0 > sel }) { return next }
            return hits.first
        }
        return nil
    }

    /// keyDown 里这个按键是不是该进键入跳转：带 ⌘ ⌃ ⌥ 的不吞（快捷键），功能键不吞，
    /// 可打印字符才算；空格只有在缓冲正在进行时才算查询的一部分（否则是 Quick Look）。
    static func queryCharacter(characters: String?, modifiers: NSEvent.ModifierFlags, bufferActive: Bool) -> String? {
        let m = modifiers.intersection(.deviceIndependentFlagsMask)
        if !m.intersection([.command, .control, .option, .function]).isEmpty { return nil }
        guard let c = characters, c.count == 1, let u = c.unicodeScalars.first else { return nil }
        if u == " " { return bufferActive ? " " : nil }
        if u.value < 0x20 || u.value == 0x7F || (0xF700...0xF8FF).contains(u.value) { return nil }   // 控制符、方向键等功能键
        return CharacterSet.alphanumerics.contains(u) || CharacterSet.punctuationCharacters.contains(u) || CharacterSet.symbols.contains(u) ? c : nil
    }
}

// MARK: - 拖放规则

enum DropRules {
    /// 光标上显示的拖放操作：⌥ 拷贝、⌘ 移动，都不按走自动（同一卷移动、跨卷拷贝，与访达一致）。
    /// 所有来源本来就在目标里（或来源就是目标）时返回空：放下去什么都不会发生，光标显示「不可放」。
    static func dragOperation(modifiers: NSEvent.ModifierFlags, sources: [URL], destination: URL) -> NSDragOperation {
        let incoming = sources.filter { $0.deletingLastPathComponent() != destination && $0 != destination }
        guard let first = incoming.first else { return [] }
        switch TransferOp.fromModifiers(modifiers).resolved(source: first, destination: destination) {
        case .copy: return .copy
        default: return .move
        }
    }
}
