import SwiftUI
import FilewiseCore

// 文件任务的界面：状态栏上的进度指示（「正在拷贝 3 / 120 · 45%」+ 细进度条）、点开的任务列表、失败汇总。
// 数据都来自 FileTaskCenter.shared（@Observable），这里只负责呈现。

/// 状态栏进度指示。只显示跑满 0.5 秒的任务（FileTask.visible），短任务不闪。
struct FileTaskIndicator: View {
    @State private var showList = false

    var body: some View {
        let visible = FileTaskCenter.shared.visibleTasks
        if let first = visible.first {
            Button { showList.toggle() } label: {
                HStack(spacing: 6) {
                    Text(visible.count > 1 ? L("%@（共 %lld 个任务）", first.summary, Int64(visible.count)) : first.summary)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    FileTaskBar(fraction: first.progress.fraction).frame(width: 90)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L("查看文件任务"))
            .popover(isPresented: $showList, arrowEdge: .top) { FileTaskListView() }
        }
    }
}

/// 细进度条：有比例显示比例，没有（压缩 / 解压）显示不定进度
struct FileTaskBar: View {
    let fraction: Double?
    var body: some View {
        Group {
            if let fraction { ProgressView(value: fraction) } else { ProgressView() }
        }
        .progressViewStyle(.linear)
        .controlSize(.small)
    }
}

/// 任务列表（状态栏点开的 popover）：每个任务的名称、进度、取消；底部「全部取消」。
struct FileTaskListView: View {
    var body: some View {
        let tasks = FileTaskCenter.shared.tasks
        VStack(alignment: .leading, spacing: 12) {
            Text(L("文件任务")).font(.headline)
            if tasks.isEmpty {
                Text(L("没有进行中的任务")).font(.callout).foregroundStyle(.secondary)
            }
            ForEach(tasks) { t in
                HStack(alignment: .top, spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(t.cancelling ? L("%@（正在取消…）", t.summary) : t.summary).font(.callout).lineLimit(1)
                        if !t.progress.currentName.isEmpty {
                            Text(t.progress.currentName).font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                        }
                        FileTaskBar(fraction: t.progress.fraction)
                        if t.progress.bytesTotal > 0 {
                            Text(L("%@ / %@", bytesText(t.progress.bytesDone), bytesText(t.progress.bytesTotal)))
                                .font(.caption2).foregroundStyle(.tertiary)
                        }
                    }
                    Button { t.cancel() } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                        .buttonStyle(.plain).disabled(t.cancelling).help(L("取消这个任务"))
                }
            }
            if !tasks.isEmpty {
                Divider()
                HStack {
                    Text(L("取消后，已完成的部分仍可撤销")).font(.caption).foregroundStyle(.tertiary)
                    Spacer()
                    Button(L("全部取消")) { FileTaskCenter.shared.cancelAll() }
                }
            }
        }
        .padding(14)
        .frame(width: 340)
    }

    private func bytesText(_ b: Int64) -> String { b > 0 ? sizeStr(b) : "0 B" }
}

/// 一个窗口的文件任务弹窗：同名冲突、失败汇总共用一个 sheet（M5：同一个视图上挂两个 .sheet，后来的那个
/// 大概率弹不出来——冲突请求于是永远等不到回答，这个窗口之后的粘贴 / 拖放全都排队卡住）。
/// 两个都在等时冲突优先：冲突窗口被换下去等于「停止」，失败汇总被换下去只是等冲突问完再弹回来。
enum FileTaskSheet: Identifiable, Equatable {
    case conflict(ConflictRequest)
    case report(FileTaskReport)

    var id: UUID {
        switch self {
        case .conflict(let r): return r.id
        case .report(let r): return r.id
        }
    }

    static func == (a: FileTaskSheet, b: FileTaskSheet) -> Bool { a.id == b.id }
}

/// 挂在状态栏上：驱动唯一的文件任务 sheet，并登记「这个窗口开着」（失败汇总的去处，见 FileTaskCenter.reportHost）。
struct FileTaskSheetHost: ViewModifier {
    @Environment(BrowserState.self) private var s
    @State private var presented: FileTaskSheet?

    private var wanted: FileTaskSheet? {
        if let c = s.conflictRequest { return .conflict(c) }
        if let r = s.taskReport { return .report(r) }
        return nil
    }

    func body(content: Content) -> some View {
        content
            .sheet(item: Binding(get: { presented }, set: { new in
                // 失败汇总被用户 / 系统关掉：同步清掉状态。冲突窗口自己在 onDisappear 里收尾（等于停止）。
                if new == nil, case .report(let r)? = presented, s.taskReport?.id == r.id { s.taskReport = nil }
                presented = new
            })) { sheet in
                switch sheet {
                case .conflict(let request): FileConflictSheet(request: request)
                case .report(let report): FileTaskReportSheet(report: report)
                }
            }
            .onChange(of: wanted, initial: true) { _, new in presented = new }
            .onAppear { FileTaskCenter.shared.attach(s) }
            .onDisappear { FileTaskCenter.shared.detach(s) }
    }
}

/// 失败汇总：列出失败的文件与原因，可「重试失败项」。
struct FileTaskReportSheet: View {
    @Environment(BrowserState.self) private var s
    let report: FileTaskReport

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill").font(.title2).foregroundStyle(.orange)
                Text(report.title).font(.headline).fixedSize(horizontal: false, vertical: true)
            }
            List(Array(report.failures.enumerated()), id: \.offset) { _, f in
                VStack(alignment: .leading, spacing: 2) {
                    Text(f.url.lastPathComponent).font(.callout).lineLimit(1).truncationMode(.middle)
                    Text(f.reason).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 2)
            }
            .frame(minHeight: 110, maxHeight: 280)
            HStack {
                Spacer()
                if let retry = report.retry {
                    Button(L("重试失败项")) {
                        s.taskReport = nil
                        // 等这张汇总收起再重试：重试可能马上要弹冲突窗口，两张 sheet 交接时别打架
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { MainActor.assumeIsolated { retry() } }
                    }
                }
                Button(L("好")) { s.taskReport = nil }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 500)
    }
}
