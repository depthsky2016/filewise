import SwiftUI
import AppKit
import FilewiseCore

// 地址栏 / 面包屑 / 后退前进历史（审计 2.2、2.3、2.4）。
// 路径解析与补全的纯逻辑在 PathInput.swift；这里只管界面：
//   PathBar    面包屑 ⇄ 可编辑地址栏（点空白处或 ⌘L 切换）
//   CrumbBar   面包屑：每段可前往、可弹子文件夹菜单、是拖放目标、路径长时自动滚到末尾
//   PathEntryView  输入框 + 补全下拉 + 就地错误（地址栏与 ⇧⌘G 弹窗共用）

// MARK: - 路径栏（面包屑 / 编辑态）

struct PathBar: View {
    @Environment(BrowserState.self) private var s
    let pane: PaneState
    let index: Int

    var body: some View {
        if s.addressEditPane == pane.id {
            PathEntryView(
                model: PathEntryModel(text: pane.current.path, base: pane.current, showHidden: s.showHidden),
                onGo: { r in
                    s.addressEditPane = nil
                    s.setActivePane(index)
                    s.goTo(r, in: pane)
                },
                onCancel: { s.addressEditPane = nil },
                cancelOnBlur: true,
                onFinished: { focusTable() }
            )
            .id(pane.id)
        } else {
            CrumbBar(pane: pane, index: index)
        }
    }

    /// 前往（Return）或 Esc 退出地址栏后，键盘焦点回到本窗格的表格，方向键 / 键入跳转立刻可用，不用再点一下列表。
    /// 失焦退出（点了别处）不走这里：焦点已经在用户点的地方，不能抢。
    private func focusTable() {
        let id = pane.id
        Task { @MainActor in
            guard let t = PaneTableRegistry.table(for: id), let w = t.window else { return }
            w.makeFirstResponder(t)
        }
    }
}

// MARK: - 输入框 + 补全下拉

/// 文本框 + 补全下拉 + 就地错误。↑↓ 选候选、Tab 补全、Return 前往、Esc 退出；失焦也退出。
/// 补全下拉做成就地展开（把下面的内容推开），而不是浮层：浮层要压在 AppKit 表格之上，
/// 叠放顺序没法在不启动界面的前提下核实，就地展开不依赖这一点。
struct PathEntryView: View {
    @State var model: PathEntryModel
    var placeholder: String = ""
    var autoFocus = true
    /// 前往（.folder / .file）。.notFound 不会走到这里：就地提示、保持编辑。
    let onGo: (PathResolution) -> Void
    let onCancel: () -> Void
    /// 焦点被点走时是否退出。地址栏要（点别处就收起）；弹窗不要：点「前往」按钮会先让文本框结束编辑，
    /// 那样弹窗会在按钮动作执行之前就被关掉，等于点「前往」只会取消。
    var cancelOnBlur = false
    /// 用 Return 前往成功、或按 Esc 退出之后调用（失焦退出不调用）
    var onFinished: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            AddressTextField(
                text: Binding(get: { model.text }, set: { model.text = $0 }),
                placeholder: placeholder, isError: model.error != nil, autoFocus: autoFocus,
                onEdited: { model.textChanged() },
                onMove: { model.moveHighlight($0) },
                onTab: { model.tabComplete() },
                onSubmit: { commit() },
                onCancel: { onCancel() },
                cancelOnBlur: cancelOnBlur,
                onEscape: { onFinished() }
            )
            .frame(height: 22)
            if let e = model.error {
                Text(e).font(.caption).foregroundStyle(.red).lineLimit(2).padding(.horizontal, 4)
            }
            if !model.candidates.isEmpty { dropdown }
        }
    }

    private func commit(choosing c: PathCompletion? = nil) {
        switch model.commit(choosing: c) {
        case .empty: onCancel()
        case .notFound: break                    // model.error 已设置，留在编辑态
        case let r: onGo(r); onFinished()
        }
    }

    private var dropdown: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(model.candidates.enumerated()), id: \.offset) { i, c in
                HStack(spacing: 6) {
                    Image(systemName: "folder").font(.caption).foregroundStyle(.secondary)
                    Text(c.name).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 8)
                .frame(height: 22)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(i == model.highlight ? Color.accentColor.opacity(0.25) : Color.clear)
                .contentShape(Rectangle())
                // 按下就前往，且不抢输入框的焦点：用 onTapGesture 时，按下那一刻输入框先失焦，
                // 地址栏「失焦即退出」把整个下拉收掉，抬起时点击已经没有落点（第一批遗留 #19）
                .overlay(MouseDownCatcher { commit(choosing: c) })
            }
        }
        .background(Color(NSColor.controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.3), lineWidth: 0.5))
    }
}

/// 单行文本框。用 AppKit 的 NSTextField：↑↓ / Tab / Esc / Return 要在字段编辑器的 doCommandBy 里拦，
/// SwiftUI TextField 的 onKeyPress 对这几个键不可靠。
struct AddressTextField: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var isError: Bool
    var autoFocus: Bool
    let onEdited: () -> Void
    let onMove: (Int) -> Void
    let onTab: () -> Void
    let onSubmit: () -> Void
    let onCancel: () -> Void
    var cancelOnBlur = false
    var onEscape: () -> Void = {}   // 仅 Esc（失焦走 controlTextDidEndEditing，不走这里）

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> AddressNSTextField {
        let tf = AddressNSTextField()
        tf.delegate = context.coordinator
        tf.stringValue = text
        tf.placeholderString = placeholder
        tf.font = .systemFont(ofSize: 13)
        tf.isBezeled = true
        tf.bezelStyle = .roundedBezel
        tf.cell?.isScrollable = true
        tf.cell?.wraps = false
        tf.lineBreakMode = .byClipping
        tf.autoFocus = autoFocus
        return tf
    }

    func updateNSView(_ tf: AddressNSTextField, context: Context) {
        context.coordinator.parent = self
        tf.textColor = isError ? .systemRed : .labelColor
        if tf.stringValue != text {   // Tab 补全等程序性改写；用户自己输入时两边早就相等
            tf.stringValue = text
            tf.currentEditor()?.selectedRange = NSRange(location: (text as NSString).length, length: 0)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: AddressTextField
        init(_ p: AddressTextField) { parent = p }

        func controlTextDidChange(_ obj: Notification) {
            guard let tf = obj.object as? NSTextField else { return }
            parent.text = tf.stringValue
            parent.onEdited()
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
            switch sel {
            case #selector(NSResponder.moveUp(_:)): parent.onMove(-1)
            case #selector(NSResponder.moveDown(_:)): parent.onMove(1)
            case #selector(NSResponder.insertTab(_:)): parent.onTab()
            case #selector(NSResponder.insertNewline(_:)): parent.onSubmit()
            case #selector(NSResponder.cancelOperation(_:)): parent.onCancel(); parent.onEscape()
            default: return false
            }
            return true
        }

        // Return / Tab / Esc 都在上面拦掉了，走到这里只可能是焦点被点走（或视图被移除）
        func controlTextDidEndEditing(_ obj: Notification) { if parent.cancelOnBlur { parent.onCancel() } }
    }
}

final class AddressNSTextField: NSTextField {
    var autoFocus = true
    private var didFocus = false
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard autoFocus, !didFocus, window != nil else { return }
        didFocus = true
        // 进入编辑态：拿焦点并全选预填的路径（等本轮布局结束再做，此刻窗口还没把它排进响应链）
        DispatchQueue.main.async { [weak self] in
            guard let self, let w = self.window else { return }
            w.makeFirstResponder(self)
            self.currentEditor()?.selectAll(nil)
        }
    }
}

// MARK: - 面包屑

struct CrumbBar: View {
    @Environment(BrowserState.self) private var s
    let pane: PaneState
    let index: Int
    @State private var dropTarget: URL?

    private struct Crumb { let name: String; let url: URL }

    private var crumbs: [Crumb] {
        var result: [Crumb] = []
        var u = pane.current.standardizedFileURL
        while true {
            result.insert(Crumb(name: displayName(u), url: u), at: 0)
            if u.path == "/" { break }                       // 到根就停，否则 / → /.. 会无限加 ..
            let parent = u.deletingLastPathComponent().standardizedFileURL
            if parent.path == u.path { break }
            u = parent
            if result.count > 40 { break }
        }
        return result
    }

    var body: some View {
        let list = crumbs
        GeometryReader { geo in
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 0) {
                        ForEach(Array(list.enumerated()), id: \.element.url) { i, c in
                            crumbView(c, next: i + 1 < list.count ? list[i + 1].url : nil)
                        }
                    }
                    .frame(minWidth: geo.size.width, alignment: .leading)
                    .contentShape(Rectangle())
                    // 点面包屑以外的空白处 = 进入地址栏编辑（点各段的按钮不会走到这里）
                    .onTapGesture { s.setActivePane(index); s.addressEditPane = pane.id }
                }
                .onAppear { scrollToEnd(proxy, list) }
                .onChange(of: pane.current) { scrollToEnd(proxy, crumbs) }
                .onChange(of: geo.size.width) { scrollToEnd(proxy, crumbs) }
            }
        }
        .frame(height: 22)
    }

    // 路径深 / 窗格窄时，把最后一段（当前文件夹）滚进可视区；够宽时没有效果
    private func scrollToEnd(_ proxy: ScrollViewProxy, _ list: [Crumb]) {
        guard let last = list.last else { return }
        DispatchQueue.main.async { proxy.scrollTo(last.url, anchor: .trailing) }
    }

    @ViewBuilder private func crumbView(_ c: Crumb, next: URL?) -> some View {
        let hot = dropTarget == c.url
        HStack(spacing: 0) {
            Button { s.setActivePane(index); pane.navigate(to: c.url) } label: {
                Text(c.name).font(.callout).lineLimit(1)
                    .padding(.horizontal, 4).padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 4).fill(hot ? Color.accentColor.opacity(0.30) : Color.clear))
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.accentColor, lineWidth: hot ? 1.5 : 0))
            }
            .buttonStyle(.plain)
            // 段名右侧的小箭头：弹出这一层的子文件夹，选中直接前往
            Button { popChildren(of: c.url, current: next) } label: {
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(.tertiary)
                    .frame(width: 14, height: 20).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L("这一层的子文件夹"))
        }
        .id(c.url)
        .overlay(RightClickCatcher { popChildren(of: c.url, current: next) })   // 右键同样弹出
        .dropDestination(for: URL.self) { urls, _ in
            s.setActivePane(index)
            s.acceptDrop(into: c.url, urls: urls, pasteboard: NSPasteboard(name: .drag), operation: TransferOp.fromModifiers(NSEvent.modifierFlags))
            return true
        } isTargeted: { on in
            if on { dropTarget = c.url } else if dropTarget == c.url { dropTarget = nil }
        }
    }

    /// 子文件夹菜单。目录列举放后台（网络卷可能很慢），列完再在主线程弹出。
    private func popChildren(of folder: URL, current: URL?) {
        let hidden = s.showHidden
        Task {
            let kids = await Task.detached { PathInput.subfolders(of: folder, showHidden: hidden, includePackages: false, limit: 300) }.value
            PopMenu.show(entries: kids.map { u in
                .init(title: u.lastPathComponent, symbol: "folder", checked: u.standardizedFileURL.path == current?.standardizedFileURL.path) {
                    s.setActivePane(index); pane.navigate(to: u)
                }
            }, emptyTitle: L("（没有子文件夹）"))
        }
    }
}

// MARK: - 按下即触发、不抢焦点的点击层

/// 覆盖在补全候选上的透明层：鼠标按下就执行，并且拒绝成为第一响应者——窗口因此不会把焦点从输入框挪走，
/// 输入框不会先「失焦退出」。
struct MouseDownCatcher: NSViewRepresentable {
    let action: () -> Void
    func makeNSView(context: Context) -> MouseDownCatcherView { let v = MouseDownCatcherView(); v.action = action; return v }
    func updateNSView(_ v: MouseDownCatcherView, context: Context) { v.action = action }
}

final class MouseDownCatcherView: NSView {
    var action: (() -> Void)?
    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { action?() }
}

// MARK: - 后退 / 前进（点 = 一步；按住或右键 = 历史列表）

struct HistoryButton: View {
    let symbol: String
    let entries: [URL]          // 离当前最近的在前
    let enabled: Bool
    let step: () -> Void
    let jump: (Int) -> Void     // 第 n 项（从 1 起）

    var body: some View {
        Menu {
            items
        } label: {
            Image(systemName: symbol)
        } primaryAction: {
            step()
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(!enabled)
        .contextMenu { items }
    }

    @ViewBuilder private var items: some View {
        ForEach(Array(entries.enumerated()), id: \.offset) { i, u in
            Button(displayName(u)) { jump(i + 1) }
        }
    }
}

// MARK: - 弹出菜单（AppKit）

/// 点击时才构建并弹出的 NSMenu。SwiftUI 的 Menu / contextMenu 内容随 body 求值，
/// 子文件夹这种要读磁盘的内容不能放进去。
@MainActor
final class PopMenu: NSObject {
    struct Entry {
        let title: String
        var symbol: String? = nil
        var checked = false
        let action: () -> Void
    }

    private static var active: PopMenu?   // popUp 是同步的，但保险起见持有到菜单收起之后
    private var actions: [Int: () -> Void] = [:]

    static func show(entries: [Entry], emptyTitle: String) {
        let pm = PopMenu()
        active = pm
        let menu = NSMenu()
        menu.autoenablesItems = false
        if entries.isEmpty {
            let it = NSMenuItem(title: emptyTitle, action: nil, keyEquivalent: ""); it.isEnabled = false
            menu.addItem(it)
        }
        for (i, e) in entries.enumerated() {
            let it = NSMenuItem(title: e.title, action: #selector(fire(_:)), keyEquivalent: "")
            it.target = pm; it.tag = i
            it.state = e.checked ? .on : .off
            if let sym = e.symbol { it.image = NSImage(systemSymbolName: sym, accessibilityDescription: nil) }
            pm.actions[i] = e.action
            menu.addItem(it)
        }
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)   // view = nil：按屏幕坐标
        active = nil
    }

    @objc private func fire(_ sender: NSMenuItem) { actions[sender.tag]?() }
}

/// 只截右键（及 ⌃ 点击）的透明层：左键点击原样穿透给下面的 SwiftUI 按钮。
struct RightClickCatcher: NSViewRepresentable {
    let onRightClick: () -> Void
    func makeNSView(context: Context) -> RightClickNSView { let v = RightClickNSView(); v.onRightClick = onRightClick; return v }
    func updateNSView(_ v: RightClickNSView, context: Context) { v.onRightClick = onRightClick }
}

final class RightClickNSView: NSView {
    var onRightClick: (() -> Void)?
    private var isContextClick: Bool {
        guard let e = NSApp.currentEvent else { return false }
        return e.type == .rightMouseDown || (e.type == .leftMouseDown && e.modifierFlags.contains(.control))
    }
    override func hitTest(_ point: NSPoint) -> NSView? { isContextClick ? super.hitTest(point) : nil }
    override func rightMouseDown(with event: NSEvent) { onRightClick?() }
    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) { onRightClick?() } else { super.mouseDown(with: event) }
    }
}
