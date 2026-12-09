import SwiftUI
import AppKit
import CoreText
import FilewiseCore

struct DemoItem: Identifiable, Sendable {
    let id = UUID()
    let url: URL
    let oldName: String
    let newName: String
    let recognized: String
    var accept: Bool = true
}

// 空文件夹的 AI 冷启动教学：拖文件进来 → 读内容 → before→after → 一键应用（可撤销）
struct EmptyStateView: View {
    @Environment(BrowserState.self) private var s
    let pane: PaneState
    @State private var items: [DemoItem] = []
    @State private var working = false
    @State private var hover = false
    @State private var generatedWhileBasic = false   // 这批建议生成时大脑还没就绪 → 就绪后提示重新扫描
    private var forceBasic = false                    // 评审截图用：标题按「大脑没就绪」画

    init(pane: PaneState) { self.pane = pane }
    /// 评审截图用（OnboardingRenderer）：直接画出一批建议，标题按基础命名画
    init(pane: PaneState, preview: [DemoItem], basic: Bool) {
        self.pane = pane
        _items = State(initialValue: preview)
        _generatedWhileBasic = State(initialValue: basic)
        forceBasic = basic
    }

    // AI 冷启动教学只在两种情况下出现：示例目录（「看示例」），或还没赢过一次的新用户。
    // 其余的空文件夹就是普通空文件夹，拖进来的文件真的移入 / 拷入（旧版一律当成 AI 示例，文件根本没进这个文件夹）。
    private var aiDemoMode: Bool { SampleGen.isSampleDir(pane.current) || !OnboardingFlags.hadFirstWin }

    var body: some View {
        if aiDemoMode { aiDemoBody } else { PlainEmptyFolderView(pane: pane) }
    }

    private var aiDemoBody: some View {
        ScrollView {
            VStack(spacing: 16) {
                if items.isEmpty { teaser } else { diff }
            }
            .frame(maxWidth: 540)
            .padding(28)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { Telemetry.emptyState(.noFiles) }   // 空文件夹摩擦事件：同一进程只发一次
        // 引导第 3 步 / 首胜横幅点「看示例」→ startSampleDemo() 已把本栏导航到空的示例目录，
        // 这里补上示例文件并走既有流程。用 task(id:) 而非 onChange：先导航后置位、先置位后导航都能接住。
        .task(id: s.sampleDemoDir) {
            guard let dir = s.sampleDemoDir, dir == pane.current else { return }
            s.sampleDemoDir = nil
            load(SampleGen.fill(dir))
        }
    }

    private var teaser: some View {
        VStack(spacing: 14) {
            Image(systemName: "wand.and.stars").font(.system(size: 38)).foregroundStyle(.purple)
            Text(L("把杂乱的文件拖进来")).font(.title3).bold()
            Text(L("Filewise 读文件内容，起个一眼看懂的名字"))
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            trustStrip
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [7]))
                .foregroundStyle(hover ? Color.purple : Color.secondary.opacity(0.45))
                .frame(height: 120)
                .overlay {
                    VStack(spacing: 6) {
                        Image(systemName: "arrow.down.doc").font(.title2).foregroundStyle(hover ? .purple : .secondary)
                        Text(L("拖文件到这里")).foregroundStyle(.secondary)
                    }
                }
                .background(hover ? Color.purple.opacity(0.05) : .clear)
                .dropDestination(for: URL.self) { urls, _ in load(urls); return true } isTargeted: { hover = $0 }
            Button { load(SampleGen.make()) } label: { Label(L("没有顺手的文件？试试示例"), systemImage: "sparkles") }
                .buttonStyle(.borderless)
            if working { HStack(spacing: 6) { ProgressView().controlSize(.small); Text(L("AI 正在读…")).font(.caption).foregroundStyle(.secondary) } }
        }
    }

    // 信任三件套：放在拖拽区上方，先打消「AI 动我的文件会不会删/泄露/搞乱」的顾虑，再让用户放心拖进来。
    private var trustStrip: some View {
        HStack(spacing: 8) {
            trustPill("lock.fill", L("纯本地不上云"))
            trustPill("trash.slash.fill", L("永不删除"))
            trustPill("arrow.uturn.backward", L("每步可撤销"))
        }
        .padding(.vertical, 2)
    }
    private func trustPill(_ icon: String, _ text: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon).font(.caption2)
            Text(text).font(.caption).fontWeight(.medium)
        }
        .foregroundStyle(.green)
        .padding(.horizontal, 9).padding(.vertical, 4)
        .background(Color.green.opacity(0.1), in: Capsule())
    }

    private var diff: some View {
        VStack(alignment: .leading, spacing: 12) {
            NamingTierHeader(ready: forceBasic ? false : s.aiAvailable, staleHint: forceBasic ? false : generatedWhileBasic)
            ForEach($items) { $it in
                HStack(spacing: 10) {
                    Toggle("", isOn: $it.accept).labelsHidden()
                    VStack(alignment: .leading, spacing: 3) {
                        Text(it.recognized).font(.caption).foregroundStyle(.purple).lineLimit(1)
                        HStack(spacing: 6) {
                            Text(it.oldName).strikethrough().foregroundStyle(.secondary)
                            Image(systemName: "arrow.right").font(.caption2).foregroundStyle(.tertiary)
                            Text(it.newName).bold()
                        }.font(.callout).lineLimit(1).truncationMode(.middle)
                    }
                    Spacer(minLength: 0)
                }
                .padding(10)
                .background(Color.secondary.opacity(0.06)).clipShape(RoundedRectangle(cornerRadius: 9))
            }
            HStack {
                Button(L("重来")) { items = [] }
                Spacer()
                Button { apply() } label: { Label(L("应用（可撤销）"), systemImage: "checkmark.circle.fill") }
                    .buttonStyle(.borderedProminent)
                    .disabled(!items.contains { $0.accept })
            }
            Text(L("Filewise 只改名、永不删除；改完按 ⌘Z 可一键撤销。")).font(.caption2).foregroundStyle(.tertiary)
        }
    }

    private func load(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        working = true
        generatedWhileBasic = !s.aiAvailable
        Task {
            let r = await s.demoProposals(urls)
            working = false
            items = r
            if r.isEmpty { s.status = L("这些文件没读出可命名的内容（可能是乱码/无文本）") }
        }
    }
    private func apply() {
        let dir = items.first { $0.accept }?.url.deletingLastPathComponent()
        if items.contains(where: \.accept) { OnboardingFlags.noteFirstWin(demo: SampleGen.isSampleDir(pane.current), ai: !generatedWhileBasic) }
        s.applyDemo(items)
        items = []
        if let d = dir { s.navigate(to: d) }   // 跳到结果，让用户看到改名后的文件
    }
}

// 示例文件：故意起烂名 + 内嵌可识别内容，演示「读内容 → 好名字」
enum SampleGen {
    static func make() -> [URL] { fill(makeDir()) }

    /// 这个目录是不是 startSampleDemo 建的示例目录（临时目录下、名字带示例前缀）
    static func isSampleDir(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        guard name.hasPrefix("Filewise 示例-") || name.hasPrefix("Filewise Sample-") else { return false }   // loc:keep
        let tmp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        return url.deletingLastPathComponent().resolvingSymlinksInPath().path == tmp
    }

    /// 先建空目录：引导/首胜横幅先把窗格导航过去（空目录 → EmptyStateView 出现），再往里补文件。
    static func makeDir() -> URL {
        let fm = FileManager.default
        let prefix = Loc.shared.language == "en" ? "Filewise Sample-" : "Filewise 示例-"   // loc:keep
        let dir = fm.temporaryDirectory.appendingPathComponent("\(prefix)\(UUID().uuidString.prefix(8))", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // 中英各一套等价样例，覆盖同样的四类场景（发票/论文/付款凭证/行程单）；互不翻译，都不进词表。
    static func samples(language: String) -> [(name: String, pdf: Bool, body: String)] {
        if language == "en" {
            return [
                ("Scan_001.pdf", true,
                 "IKEA US LLC\nInvoice\nInvoice No. 24317000000123456\nInvoice Date: 2026-06-18\nItem: BILLY Bookcase\nTotal USD $1,280.00\nTax ID 91-3100000XXXXXXXX1A"),
                ("download.pdf", true,
                 "Attention Is All You Need\nAshish Vaswani, Noam Shazeer, Niki Parmar, Jakob Uszkoreit\narXiv:1706.03762\nAbstract\nThe dominant sequence transduction models are based on complex recurrent or convolutional neural networks...\nReferences\n[1] ..."),
                ("untitled.txt", false,
                 "Payment Confirmation\nTransfer Successful\nPayee: John Carter\nAmount $3,500.00\nPaid at 2026-06-20 14:32"),
                ("download (3).pdf", true,
                 "E-Ticket Itinerary\nUnited Airlines UA1501\nSan Francisco (SFO) — New York (JFK)\nDeparture 2026-07-03 08:25\nSeat 12A"),
            ]
        }
        return [
            ("扫描件_001.pdf", true,   // loc:keep
             "上海宜家家居有限公司\n电子发票\n发票号码 24317000000123456\n开票日期：2026-06-18\n货物或应税劳务名称：BILLY 书柜\n价税合计（小写）¥1280.00\n纳税人识别号 91310000XXXXXXXX1A"),   // loc:keep
            ("下载 (3).pdf", true,   // loc:keep
             "Attention Is All You Need\nAshish Vaswani, Noam Shazeer, Niki Parmar, Jakob Uszkoreit\narXiv:1706.03762\nAbstract\nThe dominant sequence transduction models are based on complex recurrent or convolutional neural networks...\nReferences\n[1] ..."),   // loc:keep
            ("新建文本文档.txt", false,   // loc:keep
             "微信支付\n转账成功\n收款方：王律师\n金额 ¥3500.00\n支付时间 2026-06-20 14:32"),   // loc:keep
            ("未命名.txt", false,   // loc:keep
             "电子客票行程单\n中国国航 CA1501\n北京首都 — 上海虹桥\n出发日期 2026-07-03 08:25\n座位 12A"),   // loc:keep
        ]
    }
    static func texts(language: String) -> [String] { samples(language: language).map(\.body) }

    static func fill(_ dir: URL) -> [URL] {
        samples(language: Loc.shared.language).map { s in s.pdf ? pdf(dir, s.name, s.body) : txt(dir, s.name, s.body) }
    }
    @discardableResult static func txt(_ dir: URL, _ name: String, _ body: String) -> URL {
        let u = dir.appendingPathComponent(name)
        try? body.data(using: .utf8)?.write(to: u)
        return u
    }
    static func pdf(_ dir: URL, _ name: String, _ body: String) -> URL {
        let u = dir.appendingPathComponent(name)
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let ctx = CGContext(u as CFURL, mediaBox: &box, nil) else {
            return txt(dir, (name as NSString).deletingPathExtension + ".txt", body)   // 回退别留 .pdf 假壳
        }
        ctx.beginPDFPage(nil)
        let attr = NSAttributedString(string: body, attributes: [.font: NSFont.systemFont(ofSize: 13)])
        let fs = CTFramesetterCreateWithAttributedString(attr)
        let path = CGPath(rect: box.insetBy(dx: 48, dy: 48), transform: nil)
        let frame = CTFramesetterCreateFrame(fs, CFRange(location: 0, length: 0), path, nil)
        CTFrameDraw(frame, ctx)
        ctx.endPDFPage()
        ctx.closePDF()
        return u
    }
}


// 真的空的文件夹：拖进来的文件就是移入 / 拷入这个文件夹（⌥ 拷贝、⌘ 移动、不按则同卷移动跨卷拷贝，与访达一致）
struct PlainEmptyFolderView: View {
    @Environment(BrowserState.self) private var s
    let pane: PaneState
    @State private var hover = false

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "folder").font(.system(size: 38)).foregroundStyle(.secondary)
            Text(L("这个文件夹是空的")).font(.title3).bold()
            Text(L("把文件拖到这里，就会放进这个文件夹")).font(.callout).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(hover ? Color.accentColor.opacity(0.06) : .clear)
        .overlay {
            if hover { RoundedRectangle(cornerRadius: 10).strokeBorder(Color.accentColor, lineWidth: 2).padding(8) }
        }
        .contentShape(Rectangle())
        .dropDestination(for: URL.self) { urls, _ in
            s.activeIndex = s.indexOf(pane)
            s.acceptDrop(into: pane.current, urls: urls, pasteboard: NSPasteboard(name: .drag), operation: TransferOp.fromModifiers(NSEvent.modifierFlags))
            return true
        } isTargeted: { hover = $0 }
        .contextMenu {   // 空文件夹里也能新建文件夹、粘贴
            let ctx = FileMenuContext(state: s, pane: pane, items: [])
            FileMenuView(entries: FileMenuModel.blankEntries(), ctx: ctx)
        }
    }
}

// 目录列不出来：无权限、路径没了又回退不了、读取出错——和「空文件夹」分开，并给出下一步动作
struct DirectoryIssueView: View {
    @Environment(BrowserState.self) private var s
    let pane: PaneState
    let error: DirectoryListError

    private var name: String { displayName(pane.current) }

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: error == .permissionDenied ? "lock.shield" : "exclamationmark.triangle")
                .font(.system(size: 36)).foregroundStyle(.secondary)
            Text(title).font(.title3).bold()
            Text(detail).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            HStack(spacing: 10) {
                if error == .permissionDenied {
                    Button(L("打开系统设置授权")) {
                        // PermissionGuide 引导窗；授权到手 → 重新进入这个目录（refresh 即重列当前目录）
                        s.requestFDA(reason: L("查看这个文件夹")) { s.activeIndex = s.indexOf(pane); pane.refresh() }
                    }.buttonStyle(.borderedProminent)
                }
                Button(L("重试")) { s.activeIndex = s.indexOf(pane); pane.refresh() }
                if pane.canUp { Button(L("回到上一级")) { s.activeIndex = s.indexOf(pane); pane.goUp() } }
            }
        }
        .frame(maxWidth: 460)
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var title: String {
        switch error {
        case .permissionDenied: return L("没有权限查看「%@」", name)
        case .notFound, .volumeUnavailable: return L("「%@」已不存在", name)
        case .temporarilyUnavailable: return L("暂时无法读取「%@」", name)
        case .other: return L("无法读取「%@」", name)
        }
    }
    private var detail: String {
        switch error {
        case .permissionDenied: return L("这个文件夹受系统隐私保护。到「系统设置 → 隐私与安全性 → 完全磁盘访问」给 Filewise 打开开关，再点重试。")
        case .notFound, .volumeUnavailable: return L("它可能已被删除、改名，或所在的磁盘已被推出。")
        case .temporarilyUnavailable: return L("磁盘或网络卷暂时没有响应。Filewise 没有离开这个文件夹，等一会儿再点重试。")
        case .other(let msg): return msg
        }
    }
}
