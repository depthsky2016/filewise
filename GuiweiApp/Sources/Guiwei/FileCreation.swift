import Foundation
import AppKit
import Darwin
import FilewiseCore

// 文件操作补全（2026-10-06 G 线）的文件系统一侧：新建文件、替身与符号链接、放回原处的规划、
// 剪贴板内容变文件、拷贝路径的几种写法、标签读写。和 FileOperations.swift 一样只碰文件系统，
// 不碰界面状态，测试可以在临时目录里直接调用；界面接线（任务、撤销、选中、弹窗）在 FileCommands.swift。
//
// 沿用第一批的两条底线：绝不覆盖（新建一律不覆盖地落地，名字被占用就顺延编号）、每一步可撤销（调用方记 create / move / tags）。

// MARK: - 新建文件的种类

enum NewFileKind: CaseIterable, Sendable {
    case text, markdown, rtf, word, blank

    struct GenerationFailure: Error {}

    var title: String {
        switch self {
        case .text: return L("文本文档")
        case .markdown: return L("Markdown 文档")
        case .rtf: return L("RTF 文档")
        case .word: return L("Word 文档")
        case .blank: return L("空白文件")
        }
    }

    /// 默认文件名；被占用时 FileOps.createFile 顺延成「名称 2.ext」
    var defaultName: String {
        switch self {
        case .text: return L("未命名") + ".txt"
        case .markdown: return L("未命名") + ".md"
        case .rtf: return L("未命名") + ".rtf"
        case .word: return L("未命名") + ".docx"
        case .blank: return L("未命名文件")
        }
    }

    /// 文件的初始内容。txt / md / 空白就是 0 字节；RTF 与 docx 要有一份能被文字处理 App 打开的最小文档
    /// （NSAttributedString 写出，与 TextEdit 存盘同款）。
    func makeData() throws -> Data {
        let empty = NSAttributedString(string: "")
        let all = NSRange(location: 0, length: 0)
        switch self {
        case .text, .markdown, .blank:
            return Data()
        case .rtf:
            guard let d = try? empty.data(from: all, documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]), !d.isEmpty
            else { throw GenerationFailure() }
            return d
        case .word:
            guard let d = try? empty.data(from: all, documentAttributes: [.documentType: NSAttributedString.DocumentType.officeOpenXML]), !d.isEmpty
            else { throw GenerationFailure() }
            return d
        }
    }
}

// MARK: - 拷贝路径的写法

/// 「拷贝路径」子菜单的四种写法。多项一行一个。纯函数，可测。
enum PathCopyStyle: CaseIterable, Sendable {
    case full, tilde, quoted, name

    var title: String {
        switch self {
        case .full: return L("完整路径")
        case .tilde: return L("以 ~ 开头的路径")
        case .quoted: return L("带引号的路径")
        case .name: return L("文件名")
        }
    }

    func render(_ urls: [URL], home: String = NSHomeDirectory()) -> String {
        urls.map { render($0, home: home) }.joined(separator: "\n")
    }

    private func render(_ url: URL, home: String) -> String {
        switch self {
        case .full: return url.path
        case .name: return url.lastPathComponent
        case .tilde: return Self.abbreviate(url.path, home: home)
        case .quoted:
            // 双引号里 \ " $ ` 仍有特殊含义，转义之后可以直接贴进终端
            var out = ""
            for ch in url.path {
                if "\\\"$`".contains(ch) { out.append("\\") }
                out.append(ch)
            }
            return "\"" + out + "\""
        }
    }

    static func abbreviate(_ path: String, home: String) -> String {
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }
}

// MARK: - 剪贴板里没有文件时：图片 / 文本变成文件

enum ClipboardFile {
    case image(png: Data)
    case text(String)

    private static let imageTypes: [NSPasteboard.PasteboardType] = [.png, .tiff]

    /// 剪贴板里有没有能变成文件的内容（菜单「粘贴」是否可用）。便宜：只看有哪些类型，不读数据。
    static func canRead(from pasteboard: NSPasteboard) -> Bool {
        pasteboard.availableType(from: imageTypes + [.string]) != nil
    }

    /// 图片优先（截图、预览里拷的图），其次文本。同时有图片和文本（表格里拷一块单元格）按图片处理。
    static func read(from pasteboard: NSPasteboard) -> ClipboardFile? {
        if let png = pasteboard.data(forType: .png), !png.isEmpty { return .image(png: png) }
        if let tiff = pasteboard.data(forType: .tiff), let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) { return .image(png: png) }
        if let text = pasteboard.string(forType: .string), !text.isEmpty { return .text(text) }
        return nil
    }

    /// 「粘贴的图片 2026-10-06 23.50.12.png」「粘贴的文本 ….txt」（点而不是冒号：文件名里不放冒号）
    func fileName(at date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let stamp = f.string(from: date)
        switch self {
        case .image: return L("粘贴的图片 %@", stamp) + ".png"
        case .text: return L("粘贴的文本 %@", stamp) + ".txt"
        }
    }

    var data: Data {
        switch self {
        case .image(let png): return png
        case .text(let s): return Data(s.utf8)
        }
    }
}

// MARK: - 放回原处的规划

struct PutBackPlan {
    var entries: [TransferEntry] = []
    var failures: [FileFailure] = []
    /// 不是 Filewise 移进废纸篓的（记录里没有，或者对不上）：不知道原来在哪
    var unknown: [URL] = []
}

// MARK: - 引擎小件

extension FileOps {
    /// 测试用的替身废纸篓（临时目录里的 .Trash）：登记进来才被当成废纸篓。生产里永远是空的。
    nonisolated(unsafe) static var extraTrashRoots: [URL] = []

    /// 真正的废纸篓文件夹（2026-10-06 复审 G-10：只认这几处，用户自己建的叫 .Trash 的文件夹不算）：
    /// 个人文件夹下的 .Trash（本机用户 /Users/<名字>/.Trash 或当前用户的个人文件夹），
    /// 卷根上的 .Trashes/<uid>（启动盘 /.Trashes/<uid>、外置卷 /Volumes/<卷名>/.Trashes/<uid>），以及登记的替身。
    /// 返回废纸篓文件夹在 url 路径分量里占到第几个（含），不是废纸篓里的位置返回 nil。纯路径判断，不碰文件系统。
    private static func trashRootDepth(_ comps: [String]) -> Int? {
        if let i = comps.firstIndex(of: ".Trash") {
            let parent = comps[..<i]
            let home = components(URL(fileURLWithPath: NSHomeDirectory()))
            if Array(parent) == home || (parent.count == 3 && parent[1] == "Users") { return i }
        }
        if let i = comps.firstIndex(of: ".Trashes"), i + 1 < comps.count, comps[i + 1].allSatisfy(\.isNumber) {
            if i == 1 || (i == 3 && comps[1] == "Volumes") { return i + 1 }
        }
        for root in extraTrashRoots {
            let r = components(root)
            if comps.count >= r.count, Array(comps[..<r.count]) == r { return r.count - 1 }
        }
        return nil
    }

    /// 路径分量（/private/var 与 /var 这类同一位置的两种写法先归一，见 selectionKey）
    private static func components(_ url: URL) -> [String] {
        URL(fileURLWithPath: url.standardizedFileURL.selectionKey).pathComponents
    }

    /// 在废纸篓里吗（废纸篓文件夹本身不算，里面的项才算）
    static func isInTrash(_ url: URL) -> Bool {
        let comps = components(url)
        guard let d = trashRootDepth(comps) else { return false }
        return comps.count > d + 1
    }

    /// 是废纸篓文件夹本身，或者在它里面（「不能往废纸篓里新建 / 粘贴」要的是这个判断；isInTrash 只认里面的项）
    static func isTrashLocation(_ url: URL) -> Bool {
        trashRootDepth(components(url)) != nil
    }

    static func fileSize(_ url: URL) -> Int64? {
        var st = stat()
        return lstat(url.path, &st) == 0 ? Int64(st.st_size) : nil
    }

    /// 修改时间（纳秒，lstat）。新建 / 粘贴为文件的撤销据此核对「还是刚建出来的样子」（G-3）：原地改写同长度内容时字节数不变，它会变。
    static func modificationNanos(_ url: URL) -> Int64? {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return nil }
        return Int64(st.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(st.st_mtimespec.tv_nsec)
    }

    // MARK: 标签

    /// 当前的标签名。必须绕开 URL 自带的资源值缓存：列表里的 URL 是目录枚举时预取过标签的，拷贝出来的 URL 共用同一份缓存，
    /// 直接读会拿到列举那一刻的旧标签（撤销前后、连续两次翻转都会读错）。
    static func tagNames(of url: URL) -> [String] {
        var fresh = url
        fresh.removeAllCachedResourceValues()
        return (try? fresh.resourceValues(forKeys: [.tagNamesKey]))?.tagNames ?? []
    }

    static func setTagNames(_ url: URL, _ names: [String]) throws {
        var u = url
        if #available(macOS 26.0, *) {
            var rv = URLResourceValues(); rv.tagNames = names
            try u.setResourceValues(rv)
        } else {
            try (u as NSURL).setResourceValue(names, forKey: .tagNamesKey)
        }
    }

    // MARK: 新建文件

    /// 在 dir 里不覆盖地建一个文件，返回实际的 URL。名字被占用就顺延「名称 2.ext」。
    /// 空内容直接 O_EXCL 建；有内容先写隐藏临时名再 RENAME_EXCL 换成正式名——别的 App 看到的要么没有、要么是完整文件。
    /// 查完到建之间被别人占了名字就换下一个；写入失败清掉半成品。
    static func createFile(in dir: URL, name: String, data: Data) throws -> URL {
        for _ in 0..<50 {
            let url = collisionFree(dir, name)
            if data.isEmpty {
                let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
                if fd >= 0 { close(fd); return url }
                if errno == EEXIST { continue }
                throw FileOpError.posix(errno)
            }
            let tmp = tempURL(in: dir, "new")
            do { try data.write(to: tmp, options: .withoutOverwriting) } catch { removePartial(tmp); throw error }
            do { try moveNoClobber(tmp, url); return url }
            catch FileOpError.posix(EEXIST) { removePartial(tmp); continue }
            catch { removePartial(tmp); throw error }
        }
        throw FileOpError.failed(L("找不到可用的文件名"))
    }

    // MARK: 替身与符号链接

    static func linkName(for src: URL, symbolic: Bool) -> String {
        symbolic ? L("%@ 符号链接", src.lastPathComponent) : L("%@ 替身", src.lastPathComponent)
    }

    /// 替身 / 链接的第一个空闲名字：「a.txt 替身」「a.txt 替身 2」……（与访达一样把后缀接在完整文件名后面，
    /// 所以不能用 collisionFree——它会把「txt 替身」当成扩展名，编号插到中间变成「a 2.txt 替身」）
    static func freeLinkURL(in dir: URL, _ name: String) -> URL {
        var url = dir.appendingPathComponent(name)
        var n = 2
        while exists(url) { url = dir.appendingPathComponent("\(name) \(n)"); n += 1 }
        return url
    }

    /// 制作访达替身（书签文件），放在 dir（默认与原件同一个文件夹）。先写隐藏临时名再不覆盖地换成正式名。
    static func makeAlias(of src: URL, in dir: URL? = nil) throws -> URL {
        guard exists(src) else { throw FileOpError.failed(L("原文件已不在（可能已移动或删除）")) }
        let dir = dir ?? src.deletingLastPathComponent()
        let bookmark = try src.bookmarkData(options: .suitableForBookmarkFile, includingResourceValuesForKeys: nil, relativeTo: nil)
        for _ in 0..<50 {
            let url = freeLinkURL(in: dir, linkName(for: src, symbolic: false))
            let tmp = tempURL(in: dir, "alias")
            do { try URL.writeBookmarkData(bookmark, to: tmp) } catch { removePartial(tmp); throw error }
            do { try moveNoClobber(tmp, url); return url }
            catch FileOpError.posix(EEXIST) { removePartial(tmp); continue }
            catch { removePartial(tmp); throw error }
        }
        throw FileOpError.failed(L("找不到可用的文件名"))
    }

    /// 创建符号链接（指向原件的绝对路径）。symlink(2) 本身就是不覆盖的：目标名已存在返回 EEXIST。
    static func makeSymlink(to src: URL, in dir: URL? = nil) throws -> URL {
        guard exists(src) else { throw FileOpError.failed(L("原文件已不在（可能已移动或删除）")) }
        let dir = dir ?? src.deletingLastPathComponent()
        for _ in 0..<50 {
            let url = freeLinkURL(in: dir, linkName(for: src, symbolic: true))
            if symlink(src.path, url.path) == 0 { return url }
            if errno == EEXIST { continue }
            throw FileOpError.posix(errno)
        }
        throw FileOpError.failed(L("找不到可用的文件名"))
    }

    /// 替身 / 符号链接指向哪（「显示原身」）。不是替身也不是链接，或者原身已经没了 = nil。
    static func resolveOriginal(of url: URL) -> URL? {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return nil }
        let target: URL?
        if (st.st_mode & S_IFMT) == S_IFLNK {
            guard let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path) else { return nil }
            target = dest.hasPrefix("/") ? URL(fileURLWithPath: dest) : URL(fileURLWithPath: dest, relativeTo: url.deletingLastPathComponent())
        } else if (try? url.resourceValues(forKeys: [.isAliasFileKey]))?.isAliasFile == true {
            target = try? URL(resolvingAliasFileAt: url, options: [.withoutUI, .withoutMounting])
        } else {
            return nil
        }
        guard let t = target?.standardizedFileURL, exists(t) else { return nil }
        return t
    }

    // MARK: 放回原处

    /// 把废纸篓里的项按「原路径」规划成移动条目。origins = UndoJournal 查到的 [废纸篓 URL: 原路径]。
    /// 原来所在的文件夹已经不在的不建（访达也不替你重建），作为失败列出；查不到原路径的归 unknown（调用方说明并提供「在访达中显示」）。
    static func planPutBack(_ trashed: [URL], origins: [URL: URL]) -> PutBackPlan {
        var plan = PutBackPlan()
        for t in trashed {
            guard let original = origins[t] else { plan.unknown.append(t); continue }
            guard exists(t) else {
                plan.failures.append(FileFailure(url: t, reason: L("原文件已不在（可能已移动或删除）"), retryable: false)); continue
            }
            let parent = original.deletingLastPathComponent()
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: parent.path, isDirectory: &isDir), isDir.boolValue else {
                plan.failures.append(FileFailure(url: t, reason: L("原来所在的文件夹「%@」已不在", parent.lastPathComponent), retryable: false)); continue
            }
            plan.entries.append(TransferEntry(source: t, destination: original))
        }
        return plan
    }
}
