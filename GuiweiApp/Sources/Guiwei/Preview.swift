import SwiftUI
import Quartz   // QLPreviewView：macOS 原生 Quick Look，几乎所有文件类型都能内联预览
import UniformTypeIdentifiers
import FilewiseCore

struct QuickLookPreview: NSViewRepresentable {
    let url: URL?
    /// 视频 / 音频是否一出现就播。右栏预览里恒为 false：选中一个视频不该突然出声。
    var autostart = false

    func makeNSView(context: Context) -> QLPreviewView {
        let v = QLPreviewView(frame: .zero, style: .normal) ?? QLPreviewView()
        v.autostarts = autostart
        apply(v)
        return v
    }

    func updateNSView(_ nsView: QLPreviewView, context: Context) {
        apply(nsView)
    }

    static func dismantleNSView(_ nsView: QLPreviewView, coordinator: ()) {
        // 不调 close()：视图还没被激活（刚创建就被移走，窗口不可见）时 close() 会触发 Quick Look 的内部断言直接 abort
        // （实测 -[QLPreviewView deactivate] 断言失败）。清掉预览项即可，视图释放时 Quick Look 自己收尾。
        nsView.previewItem = nil
    }

    private func apply(_ v: QLPreviewView) {
        if let url {
            // 同一个文件不重复 refresh（选中没变、只是 SwiftUI 又更新了一轮）
            if let cur = v.previewItem as? NSURL, (cur as URL) == url { return }
            v.previewItem = url as NSURL
            v.refreshPreviewItem()
        } else if v.previewItem != nil {
            v.previewItem = nil
        }
    }
}

// MARK: - 右栏「预览」模式

/// 预览区该显示什么（纯数据，可测）。
enum PreviewTarget: Equatable {
    case none                                   // 没选东西
    case multiple(count: Int, urls: [URL])      // 多选：数量 + 叠放缩略图（至多前 4 个）
    case folder(URL, modified: Date)            // 文件夹：图标 + 内容概况，不交给 Quick Look
    case online(URL)                            // 云盘文件还没下载：不触发下载，给占位和按钮
    case tooLarge(URL, size: Int64)             // 太大的非音视频文件：先不读，等用户要
    case file(URL)                              // 交给 QLPreviewView
}

enum PreviewPolicy {
    /// 超过这个大小的文档 / 图片类文件不自动预览（音视频由 Quick Look 流式处理，不受限）
    static let largeFileLimit: Int64 = 300_000_000

    static func isStreamingMedia(_ url: URL) -> Bool {
        guard let t = UTType(filenameExtension: url.pathExtension.lowercased()) else { return false }
        return t.conforms(to: .audiovisualContent)
    }

    /// forced：用户点了「下载并预览」/「仍然预览」的文件（路径键）。
    static func target(for items: [FileItem], forced: Set<String> = []) -> PreviewTarget {
        guard let first = items.first else { return .none }
        if items.count > 1 { return .multiple(count: items.count, urls: Array(items.prefix(4).map(\.url))) }
        let key = first.url.selectionKey
        if first.isDir { return .folder(first.url, modified: first.modified) }
        if first.isOnline, !forced.contains(key) { return .online(first.url) }
        if !first.isPackage, first.size > largeFileLimit, !isStreamingMedia(first.url), !forced.contains(key) {
            return .tooLarge(first.url, size: first.size)
        }
        return .file(first.url)
    }
}

struct PreviewPane: View {
    @Environment(BrowserState.self) private var s
    @State private var target: PreviewTarget = .none
    @State private var forced: Set<String> = []

    /// 选中、强制预览集合、列表版本任一变化都重新决定（列表版本：云盘文件下载完 isOnline 会翻转）
    private struct Trigger: Equatable { var selection: Set<URL>; var forced: Set<String>; var revision: Int }

    var body: some View {
        let _ = s.activePane.items   // 订阅列表变化
        let trigger = Trigger(selection: s.selection, forced: forced, revision: s.activePane.itemsRevision)
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .task(id: trigger) {
                // 去抖：方向键连按时不要每一行都起一次预览
                try? await Task.sleep(for: .milliseconds(140))
                guard !Task.isCancelled else { return }
                let next = PreviewPolicy.target(for: s.selectedItems, forced: forced)
                if next != target { target = next }
            }
    }

    @ViewBuilder private var content: some View {
        switch target {
        case .none:
            PreviewPlaceholder(icon: nil, symbol: "eye", title: L("选中文件以预览"), lines: [])
        case .multiple(let count, let urls):
            VStack(spacing: 14) {
                ZStack {
                    ForEach(Array(urls.enumerated().reversed()), id: \.offset) { i, u in
                        Thumb(url: u, size: 96)
                            .shadow(color: .black.opacity(0.25), radius: 3, y: 1)
                            .rotationEffect(.degrees([0, -7, 6, -3][min(i, 3)]))
                            .offset(x: CGFloat(i) * 6, y: CGFloat(i) * -4)
                    }
                }
                .frame(height: 120)
                Text(L("%lld 个项目", count)).font(.headline)
                let total = s.selectionSize
                if !total.text.isEmpty { Text(L("共 %@", total.text)).foregroundStyle(.secondary) }
            }
            .padding()
        case .folder(let url, let modified):
            FolderPreview(url: url, modified: modified)
        case .online(let url):
            PreviewPlaceholder(icon: s.icon(url), symbol: nil, title: url.lastPathComponent,
                               lines: [L("文件在云端，还没有下载到这台 Mac")],
                               actionTitle: L("下载并预览")) {
                try? FileManager.default.startDownloadingUbiquitousItem(at: url)   // 非 iCloud 的云盘会失败，读取时系统自己拉取
                forced.insert(url.selectionKey)
            }
        case .tooLarge(let url, let size):
            PreviewPlaceholder(icon: s.icon(url), symbol: nil, title: url.lastPathComponent,
                               lines: [sizeStr(size), L("文件较大，没有自动预览")],
                               actionTitle: L("仍然预览")) { forced.insert(url.selectionKey) }
        case .file(let url):
            VStack(spacing: 0) {
                QuickLookPreview(url: url)
                Divider()
                HStack {
                    Text(url.lastPathComponent).font(.caption).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button { QuickLook.toggle([url]) } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }
                        .buttonStyle(.borderless).help(L("用快速查看打开（空格）"))
                }
                .padding(.horizontal, 10).padding(.vertical, 5)
            }
        }
    }
}

struct PreviewPlaceholder: View {
    let icon: NSImage?
    let symbol: String?
    let title: String
    let lines: [String]
    var actionTitle: String?
    var action: (() -> Void)?

    var body: some View {
        VStack(spacing: 10) {
            if let icon { Image(nsImage: icon).resizable().aspectRatio(contentMode: .fit).frame(width: 84, height: 84) }
            else if let symbol { Image(systemName: symbol).font(.system(size: 34)).foregroundStyle(.tertiary) }
            Text(title).font(.headline).multilineTextAlignment(.center).lineLimit(3)
            ForEach(lines, id: \.self) { Text($0).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center) }
            if let actionTitle, let action { Button(actionTitle, action: action).padding(.top, 4) }
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// 文件夹的预览：图标 + 名称 + 里面有多少东西（异步量，量不出来就只显示图标）
struct FolderPreview: View {
    @Environment(BrowserState.self) private var s
    let url: URL
    let modified: Date
    @State private var measure: FolderMeasure?
    @State private var measuring = true

    var body: some View {
        PreviewPlaceholder(icon: s.icon(url, isDir: true), symbol: nil, title: url.lastPathComponent, lines: lines)
            .task(id: url) {
                measuring = true; measure = nil
                guard FolderSizePolicy.allowsMeasuring(url) else { measuring = false; return }   // 网络卷默认不量：只显示图标（复审 4 #10）
                let m = await FolderSizeService.shared.measure(url, modified: modified)
                guard !Task.isCancelled else { return }
                measure = m; measuring = false
            }
    }

    private var lines: [String] {
        if let m = measure { return [m.fileCount == 1 ? L("1 个文件，共 %@", sizeStr(m.logical)) : L("%lld 个文件，共 %@", Int64(m.fileCount), sizeStr(m.logical))] }
        return measuring ? [L("计算中…")] : []
    }
}
