import SwiftUI
import Foundation
import AppKit
import FilewiseCore

// 诊断日志：写 /tmp/filewise.log，文件不存在则创建
func flog(_ s: String) {
    let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"
    let line = f.string(from: Date()) + "  " + s + "\n"
    guard let data = line.data(using: .utf8) else { return }
    let path = "/tmp/filewise.log"
    if let h = FileHandle(forWritingAtPath: path) {
        h.seekToEndOfFile(); h.write(data); try? h.close()
    } else {
        try? data.write(to: URL(fileURLWithPath: path))
    }
}

// 「打开方式」app 列表（nonisolated，可在后台跑，避免阻塞选中）
func appsForURL(_ url: URL) -> [URL] {
    let apps = NSWorkspace.shared.urlsForApplications(toOpen: url)
    var seen = Set<String>(); var out: [URL] = []
    for a in apps { let id = a.lastPathComponent; if !seen.contains(id) { seen.insert(id); out.append(a) } }
    return out.sorted { $0.deletingPathExtension().lastPathComponent.localizedStandardCompare($1.deletingPathExtension().lastPathComponent) == .orderedAscending }
}

// 大小默认按 1000 进制显示，与访达一致（旧版 1024 进制，同一个文件两边数字对不上）；「使用习惯」里可改回 1024。
// 不足一千（1024）字节显示「N 字节」（0 字节也显示「0 字节」，不再是空白）；其余交给 ByteCountFormatter 的 .file 风格
// （1024 时是 .binary），它的位数规则（三位有效数字）也和访达一致。
// 每次新建一个：这个函数会在后台线程（剩余空间）和主线程同时调用。
func sizeStr(_ b: Int64) -> String {
    if b < 0 { return "" }
    let binary = Habits.sizeUnit == .binary
    if b < (binary ? 1024 : 1000) { return L("%lld 字节", b) }
    let f = ByteCountFormatter()
    f.countStyle = binary ? .binary : .file
    f.allowsNonnumericFormatting = false
    return f.string(fromByteCount: b)
}

private let dateStrFormatter: DateFormatter = {
    let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm"; return f
}()
func dateStr(_ d: Date) -> String {
    if d == .distantPast { return "" }
    return dateStrFormatter.string(from: d)
}

let TAG_NAMES = ["Red", "Orange", "Yellow", "Green", "Blue", "Purple", "Gray"]

var trashURL: URL { FileManager.default.urls(for: .trashDirectory, in: .userDomainMask).first ?? URL(fileURLWithPath: NSHomeDirectory() + "/.Trash") }

func displayName(_ url: URL) -> String {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    if url.path == home { return L("个人") }
    switch url.lastPathComponent {
    case "Desktop": return L("桌面")
    case "Documents": return L("文稿")
    case "Downloads": return L("下载")
    case "Applications": return L("应用程序")
    case "": return "Macintosh HD"
    default:
        if url.path == "/" { return "Macintosh HD" }
        return url.lastPathComponent
    }
}

// 侧栏卷名（v0.7.1 D）：本会话经「连接服务器…」挂载的卷，用挂载 URL 的主机名（如
// dav.jianguoyun.com）而不是系统给的 volumeName——WebDAV 一类客户端常把 volumeName 塞成
// 「dav」这种没有辨识度的字面量，用户名更是绝不能出现在这里。其它卷（本地磁盘/U盘/三方云盘）
// 沿用系统 volumeName。纯函数，可测。
func volumeDisplayName(path: String, connectedHosts: [String: String], systemVolumeName: String?, fallback: String) -> String {
    if let host = connectedHosts[path] { return host }
    return systemVolumeName ?? fallback
}

func locIcon(_ url: URL) -> String {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    if url.path == home { return "house" }
    switch url.lastPathComponent {
    case "Desktop": return "menubar.dock.rectangle"
    case "Documents": return "doc.text"
    case "Downloads": return "arrow.down.circle"
    case "Applications": return "square.grid.2x2"
    default: return "folder"
    }
}

func tagColor(_ name: String) -> Color {
    switch name {
    case "Red": return .red
    case "Orange": return .orange
    case "Yellow": return .yellow
    case "Green": return .green
    case "Blue": return .blue
    case "Purple": return .purple
    case "Gray": return .gray
    default: return .secondary
    }
}

func tagDisplay(_ name: String) -> String {
    ["Red": L("红"), "Orange": L("橙"), "Yellow": L("黄"), "Green": L("绿"), "Blue": L("蓝"), "Purple": L("紫"), "Gray": L("灰")][name] ?? name
}

struct ConfidenceBadge: View {
    let level: String
    var body: some View {
        let (txt, color): (String, Color) = {
            switch level {
            case "high": return (L("高"), .green)
            case "medium": return (L("中"), .orange)
            case "low": return (L("低"), .gray)
            default: return ("—", .secondary)
            }
        }()
        return Text(txt).font(.caption2).bold()
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(color.opacity(0.15)).foregroundStyle(color).clipShape(Capsule())
    }
}

let THUMB_EXT: Set<String> = ["png", "jpg", "jpeg", "heic", "heif", "webp", "gif", "tiff", "tif", "bmp",
    "pdf", "mov", "mp4", "m4v", "avi", "mkv", "key", "numbers", "pages", "ppt", "pptx", "psd", "ai", "svg", "raw", "dng"]

// 异步缩略图视图（仅对可预览的媒体类型生成 QL 缩略图，其余用缓存图标，避免卡顿）
struct Thumb: View {
    @Environment(BrowserState.self) private var s
    let url: URL
    let size: CGFloat
    var thumbnail: Bool = true
    var isDir: Bool = false
    var isPackage: Bool = false
    var isLink: Bool = false
    @State private var img: NSImage?
    var body: some View {
        Group {
            if let img {
                Image(nsImage: img).resizable().aspectRatio(contentMode: .fit)
            } else {
                Image(nsImage: s.icon(url, isDir: isDir, isPackage: isPackage, isLink: isLink)).resizable().aspectRatio(contentMode: .fit)
            }
        }
        .frame(width: size, height: size)
        .opacity(s.cutSet.contains(url) ? 0.4 : 1)   // 已剪切、等待粘贴的项变淡
        .task(id: ThumbRequest(url: url, size: size)) {
            guard thumbnail, THUMB_EXT.contains(url.pathExtension.lowercased()) else { return }
            img = await s.thumbs.thumbnail(url, size: size, scale: 2)
        }
    }
}

/// 缩略图任务的身份：换文件或换尺寸（拖图标大小滑块）都要重新取，否则放大后是小图拉伸、发糊。
struct ThumbRequest: Hashable { let url: URL; let size: CGFloat }

struct TagDots: View {
    let tags: [String]
    var body: some View {
        HStack(spacing: 2) {
            ForEach(tags.prefix(4), id: \.self) { t in
                Circle().fill(tagColor(t)).frame(width: 8, height: 8)
            }
        }
    }
}
