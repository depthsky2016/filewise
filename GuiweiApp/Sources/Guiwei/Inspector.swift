import SwiftUI
import Foundation
import AppKit
import UniformTypeIdentifiers
import FilewiseCore

// 右栏「简介」模式：单选 = 完整简介（见 GetInfo），多选 = 按种类计数 + 总大小，未选 = 提示。
// 数据全在 FileInfo.swift 里读（后台线程、过期结果丢弃），这里只管画。
struct InspectorView: View {
    @Environment(BrowserState.self) private var s
    var body: some View {
        Group {
            if s.selection.count > 1 {
                MultiInfo()
            } else if let url = s.selection.first {
                GetInfo(url: url)
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "info.circle").font(.system(size: 30)).foregroundStyle(.tertiary)
                    Text(L("选中项目查看信息")).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

/// 多选：按种类计数，总大小含文件夹（文件夹异步量，量出一个加一个）
struct MultiInfo: View {
    @Environment(BrowserState.self) private var s
    @State private var total: Int64 = 0
    @State private var pendingFolders = 0

    var body: some View {
        let items = s.selectedItems
        let summary = MultiSelectionSummary.make(items)
        ScrollView {
            VStack(spacing: 12) {
                Image(systemName: "square.stack.3d.up").font(.system(size: 34)).foregroundStyle(.secondary).padding(.top, 20)
                Text(L("%lld 个项目", items.count)).font(.headline)
                HStack(spacing: 6) {
                    Text(L("共 %@", sizeStr(total))).foregroundStyle(.secondary)
                    if pendingFolders > 0 { ProgressView().controlSize(.mini); Text(L("计算中…")).font(.caption).foregroundStyle(.tertiary) }
                }
                Divider().padding(.vertical, 4)
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(summary.kinds.prefix(8).enumerated()), id: \.offset) { _, k in
                        HStack { Text(k.name).font(.caption); Spacer(); Text("\(k.count)").font(.caption).foregroundStyle(.secondary) }
                    }
                    if summary.kinds.count > 8 {
                        Text(L("另有 %lld 种", summary.kinds.count - 8)).font(.caption).foregroundStyle(.tertiary)
                    }
                }
                .padding(.horizontal, 16)
            }
            .frame(maxWidth: .infinity)
        }
        .task(id: s.selection) { await measureFolders() }
    }

    private func measureFolders() async {
        let summary = MultiSelectionSummary.make(s.selectedItems)
        total = summary.fileTotal
        let folders = summary.folders.filter { FolderSizePolicy.allowsMeasuring($0.url) }   // 网络卷默认不量，与列表一致（复审 4 #10）
        pendingFolders = folders.count
        guard !folders.isEmpty else { return }
        let svc = FolderSizeService.shared
        // 一个一个等：服务自己限并发；切换选中时本任务被取消，剩下的不再量
        for f in folders {
            let m = await svc.measure(f.url, modified: f.modified)
            guard !Task.isCancelled else { return }
            if let m { total += m.logical }
            pendingFolders -= 1
        }
    }
}

struct GetInfo: View {
    @Environment(BrowserState.self) private var s
    let url: URL
    @State private var model = FileInfoModel()
    @State private var openWith: URL?
    @State private var apps: [URL] = []
    @State private var note = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                header
                if let snap = model.snapshot {
                    general(snap)
                    more(snap)
                    if !snap.isDirectory { openWithSection(snap) }
                    tagsSection(snap)
                    permissions(snap)
                } else {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(.top, 20)
                }
                if !note.isEmpty { Text(note).font(.caption).foregroundStyle(.secondary) }
            }
            .padding()
        }
        .task(id: url) {
            note = ""
            let it = s.selectedItems.first { $0.url.selectionKey == url.selectionKey }
            await model.load(url, modified: it?.modified)
            openWith = nil; apps = []
            if let snap = model.snapshot, !snap.isDirectory {
                openWith = OpenWithBinding.current(for: url)
                apps = s.appsFor(url)
            }
        }
    }

    // MARK: 头部

    private var header: some View {
        VStack(spacing: 8) {
            HStack { Spacer(); Thumb(url: url, size: 96); Spacer() }
            Text(url.lastPathComponent).font(.headline).multilineTextAlignment(.center).frame(maxWidth: .infinity)
            if let snap = model.snapshot {
                Text([snap.kind, headlineSize(snap)].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                if snap.isOnline {
                    Text(L("文件在云端，还没有下载到这台 Mac")).font(.caption).foregroundStyle(.orange).multilineTextAlignment(.center)
                }
            }
        }
    }

    private func headlineSize(_ snap: FileInfoSnapshot) -> String {
        if let z = snap.size { return sizeStr(z) }
        if let f = model.folder { return sizeStr(f.logical) }
        return model.folderUnavailable ? "" : L("计算中…")
    }

    // MARK: 分区

    private func general(_ snap: FileInfoSnapshot) -> some View {
        section(L("常规")) {
            row(L("种类"), snap.kind)
            row(L("大小"), sizeValue(snap))
            if let f = model.folder { row(L("内容"), f.fileCount == 1 ? L("1 个文件") : L("%lld 个文件", Int64(f.fileCount))) }
            GridRow {
                label(L("位置"))
                Button { s.activePane.navigate(to: url.deletingLastPathComponent(), selecting: [url]) } label: {
                    Text((url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath)
                        .font(.caption).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                }
                .buttonStyle(.link).help(L("在窗格里显示所在位置"))
            }
            row(L("创建"), dateText(snap.created))
            row(L("修改"), dateText(snap.modified))
            row(L("添加"), dateText(snap.added))
            row(L("上次打开"), dateText(snap.lastOpened))
        }
    }

    private func sizeValue(_ snap: FileInfoSnapshot) -> String {
        if let z = snap.size {
            guard let a = snap.allocated, a > 0, abs(a - z) > 4096 else { return sizeStr(z) }
            return L("%@（磁盘上占用 %@）", sizeStr(z), sizeStr(a))
        }
        if let f = model.folder { return L("%@（磁盘上占用 %@）", sizeStr(f.logical), sizeStr(f.allocated)) }
        return model.folderUnavailable ? "" : L("计算中…")
    }

    @ViewBuilder private func more(_ snap: FileInfoSnapshot) -> some View {
        let rows = moreRows(snap)
        if !rows.isEmpty {
            section(L("更多信息")) { ForEach(rows, id: \.0) { r in row(r.0, r.1) } }
        }
    }

    private func moreRows(_ snap: FileInfoSnapshot) -> [(String, String)] {
        var out: [(String, String)] = []
        if let i = snap.image {
            out.append((L("尺寸"), L("%@ 像素", InfoFormat.pixels(i.pixelWidth, i.pixelHeight))))
            if let c = i.colorSpace { out.append((L("色彩空间"), c)) }
            if let d = i.dpi, d > 0 { out.append((L("分辨率"), L("%lld 点/英寸", Int64(d.rounded())))) }
        }
        if let n = snap.pdfPages { out.append((L("页数"), "\(n)")) }
        if let m = model.media {
            if let d = m.duration { out.append((L("时长"), InfoFormat.duration(d))) }
            if let sz = m.videoSize, sz.width > 0 { out.append((L("尺寸"), L("%@ 像素", InfoFormat.pixels(Int(sz.width), Int(sz.height))))) }
            if !m.codecs.isEmpty { out.append((L("编码"), m.codecs.joined(separator: "、"))) }
        }
        if let c = snap.comment { out.append((L("备注"), c)) }
        return out
    }

    private func openWithSection(_ snap: FileInfoSnapshot) -> some View {
        section(L("打开方式")) {
            GridRow {
                label(L("使用"))
                VStack(alignment: .leading, spacing: 6) {
                    Menu {
                        ForEach(apps.prefix(24), id: \.self) { app in
                            Button { bind(app) } label: {
                                Text(app.deletingPathExtension().lastPathComponent + (app == openWith ? " ✓" : ""))
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            if let a = openWith { Image(nsImage: NSWorkspace.shared.icon(forFile: a.path)).resizable().frame(width: 16, height: 16) }
                            Text(openWith.map { $0.deletingPathExtension().lastPathComponent } ?? L("无"))
                        }
                    }
                    .fixedSize()
                    .disabled(apps.isEmpty)
                    Button(L("全部更改…")) { changeAll(snap) }
                        .controlSize(.small).disabled(openWith == nil || snap.contentType == nil)
                        .help(L("以后这一类文件都用这个 App 打开"))
                }
            }
        }
    }

    private func tagsSection(_ snap: FileInfoSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L("标签")).font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                ForEach(TAG_NAMES, id: \.self) { t in
                    Button {
                        s.toggleTag(t, on: [url])
                        if var cur = model.snapshot { cur.tags = cur.tags.contains(t) ? cur.tags.filter { $0 != t } : cur.tags + [t]; model.snapshot = cur }
                    } label: {
                        Circle().fill(tagColor(t))
                            .frame(width: 18, height: 18)
                            .overlay(Circle().stroke(Color.primary.opacity(snap.tags.contains(t) ? 0.9 : 0), lineWidth: 2))
                    }.buttonStyle(.plain)
                }
            }
        }
    }

    private func permissions(_ snap: FileInfoSnapshot) -> some View {
        section(L("权限")) {
            row(L("所有者"), snap.owner)
            row(L("群组"), snap.group)
            if let p = snap.permission {
                row(L("权限"), "\(p.symbolic)（\(p.octal)）")
                row("", p.summary)
            }
            GridRow {
                Color.clear.frame(width: 0, height: 0)
                Button(L("在访达中显示简介")) { showFinderInfo() }.controlSize(.small)
                    .help(L("要修改权限、锁定文件，请在访达的简介窗口里操作"))
            }
        }
    }

    // MARK: 积木

    private func section<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Grid(alignment: .topLeading, horizontalSpacing: 8, verticalSpacing: 5) { content() }
        }
    }

    private func label(_ k: String) -> some View {
        // 固定宽度：各分区的值从同一条竖线开始（每个分区是各自的 Grid，不固定的话列宽各算各的）
        Text(k).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
            .frame(width: 64, alignment: .trailing).gridColumnAlignment(.trailing)
    }

    private func row(_ k: String, _ v: String) -> some View {
        GridRow {
            label(k)
            Text(v.isEmpty ? "—" : v).font(.caption).textSelection(.enabled)
                .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func dateText(_ d: Date?) -> String { d.map { dateStr($0) } ?? "" }

    // MARK: 动作

    /// 给这个文件换打开方式（只影响这一个文件）。
    /// 慢结果回来时用户可能已经换了选中项：同一个 GetInfo 的 @State 是共用的，`file == url` 两边都来自同一份旧的视图拷贝、
    /// 永远成立，所以比的是简介模型的代号——换了文件它就变了（复审 4 #11）
    private func bind(_ app: URL) {
        let gen = model.generation
        let file = url
        Task {
            do {
                try await OpenWithBinding.setForFile(app, file: file)
                guard gen == model.generation else { return }
                openWith = app; note = ""
            } catch {
                guard gen == model.generation else { return }
                note = L("没能修改打开方式：这个位置可能是只读的")
            }
        }
    }

    /// 全部更改：这一类文件的系统默认打开方式。会改系统设置，先确认。
    private func changeAll(_ snap: FileInfoSnapshot) {
        guard let app = openWith, let type = snap.contentType else { return }
        let alert = NSAlert()
        alert.messageText = L("要把所有「%@」文件都用「%@」打开吗？", snap.kind, app.deletingPathExtension().lastPathComponent)
        alert.informativeText = L("这会修改 macOS 里这一类文件的默认打开方式，对所有 App 生效。")
        alert.addButton(withTitle: L("全部更改"))
        alert.addButton(withTitle: L("取消"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let gen = model.generation   // 同 bind：慢结果不写到新选中的文件上
        Task {
            let ok = (try? await OpenWithBinding.setForAll(app, type: type)) != nil
            guard gen == model.generation else { return }
            note = ok ? L("已更改默认打开方式") : L("没能更改默认打开方式")
        }
    }

    /// 在访达里打开这个文件的简介窗口（权限、锁定等系统级属性在那边改）。
    /// 走「服务」入口，不需要自动化授权；服务不可用时退回在访达里显示这个文件。
    private func showFinderInfo() {
        let pb = NSPasteboard(name: NSPasteboard.Name("fyi.filewise.showinfo"))
        pb.clearContents()
        pb.writeObjects([url as NSURL])
        if !NSPerformService("Finder/Show Info", pb) { s.reveal([url]) }
    }
}
