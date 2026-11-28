import SwiftUI
import Quartz

// 原生 Quick Look 面板（空格预览，跟访达一样：视频/图片/PDF/文档，方向键翻页）。
//
// 面板的数据源和代理是同一个全局协调者（QuickLook.coordinator）。控制者按 Quick Look 的正规机制在响应链上找：
//  1) 列表视图（FileNSTableView）在响应链上，自己接管面板（accepts/begin/endPreviewPanelControl），
//     面板里的方向键由代理转回表格——列表选中跟着走，面板内容随选中刷新（Finder 的行为）；
//  2) 右栏按钮、图标视图、右栏预览里的按钮没有表格在响应链上：每个窗口的 QLResponderView 带一个 QLController，
//     装在窗口自己的响应链上（window.nextResponder），面板 makeKeyAndOrderFront 时沿链找到它，由它设数据源。
//     旧版直接 panel.dataSource = …，面板没有控制者，系统会在控制台告警「没有控制者」，窗口切换时数据源也可能被收回。
// 旧版 toggle 里 `window.makeFirstResponder(隐形视图)`：关面板后第一响应者留在隐形视图上，
// 方向键 / Return / Space 全部失效，要再点一下行才恢复。现在任何路径都不动第一响应者。

@MainActor
final class QLCoordinator: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    var urls: [URL] = []
    weak var table: FileNSTableView?   // 非空 = 面板由列表视图驱动，方向键转给它

    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated { urls.count }
    }
    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        MainActor.assumeIsolated { urls.indices.contains(index) ? (urls[index] as NSURL) : nil }
    }

    /// 面板拿到键盘事件：方向键转给列表，让列表选中移动（选中变化再回调刷新面板内容）。
    nonisolated func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        MainActor.assumeIsolated {
            guard event.type == .keyDown, let table else { return false }
            switch event.keyCode {
            case 123, 124, 125, 126:   // ← → ↓ ↑
                table.keyDown(with: event)
                return true
            default: return false
            }
        }
    }
}

/// 窗口响应链上的 Quick Look 控制者：没有表格接管时由它给面板设数据源 / 代理。
@MainActor
final class QLController: NSResponder {
    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = QuickLook.coordinator
        panel.delegate = QuickLook.coordinator
    }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        if panel.dataSource === QuickLook.coordinator { panel.dataSource = nil }
        if panel.delegate === QuickLook.coordinator { panel.delegate = nil }
    }

    /// 把控制者插到窗口的响应链上（窗口 → 控制者 → 原来的下一个）。已经在链上就不重复装。
    static func install(_ c: QLController, in window: NSWindow) {
        var r: NSResponder? = window
        while let cur = r { if cur === c { return }; r = cur.nextResponder }
        c.nextResponder = window.nextResponder
        window.nextResponder = c
    }
    /// 摘掉：NSResponder 不持有 nextResponder，控制者先于窗口释放会留下悬空指针，所以宿主视图离开窗口时要摘。
    static func uninstall(_ c: QLController, from window: NSWindow) {
        var prev: NSResponder = window
        while let cur = prev.nextResponder {
            if cur === c { prev.nextResponder = c.nextResponder; c.nextResponder = nil; return }
            prev = cur
        }
    }
}

final class QLResponderView: NSView {
    let controller = QLController()
    private weak var installedIn: NSWindow?
    override var acceptsFirstResponder: Bool { false }   // 不再当第一响应者，只是宿主
    override func hitTest(_ point: NSPoint) -> NSView? { nil }   // 对鼠标完全透明，绝不拦截点击

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let old = installedIn, old !== window { QLController.uninstall(controller, from: old); installedIn = nil }
        if let w = window { QLController.install(controller, in: w); installedIn = w }
    }
    deinit {
        // 视图随窗口一起走时窗口也在释放，摘不摘无所谓；视图单独先走（SwiftUI 重建）才必须摘
        if let w = installedIn { MainActor.assumeIsolated { QLController.uninstall(controller, from: w) } }
    }
}

@MainActor
enum QuickLook {
    static weak var view: QLResponderView?
    static let coordinator = QLCoordinator()

    static var isVisible: Bool { QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible }

    /// 开 / 关面板。table 非空表示来自列表视图（方向键跟随列表选中）。
    /// 数据源由响应链上的控制者设置（表格或窗口上的 QLController）；整条链上都没人接（宿主视图还没进窗口）才退回直接设置。
    static func toggle(_ urls: [URL], table: FileNSTableView? = nil) {
        guard let panel = QLPreviewPanel.shared() else { return }
        if panel.isVisible { panel.orderOut(nil); return }
        guard !urls.isEmpty else { return }
        coordinator.urls = urls
        coordinator.table = table
        panel.makeKeyAndOrderFront(nil)
        if panel.dataSource == nil || !(panel.dataSource === coordinator) {
            panel.dataSource = coordinator
            panel.delegate = coordinator
        }
        panel.reloadData()
    }

    /// 列表选中变了：面板开着且由这张表驱动时，内容跟随。
    static func selectionChanged(in table: FileNSTableView, urls: [URL]) {
        guard QLPreviewPanel.sharedPreviewPanelExists(), QLPreviewPanel.shared().isVisible, coordinator.table === table else { return }
        guard !urls.isEmpty else { return }
        coordinator.urls = urls
        QLPreviewPanel.shared().reloadData()
    }
}

struct QuickLookHost: NSViewRepresentable {
    func makeNSView(context: Context) -> QLResponderView {
        let v = QLResponderView()
        QuickLook.view = v
        return v
    }
    func updateNSView(_ nsView: QLResponderView, context: Context) {}
}
