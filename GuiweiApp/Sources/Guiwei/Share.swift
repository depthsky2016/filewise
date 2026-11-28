import SwiftUI
import AppKit

// 系统分享面板：跟访达「共享…」同一套 NSSharingServicePicker（隔空投送 / 邮件 / 信息 / 备忘录 / 第三方分享扩展）。
// 交给面板的是文件 URL 本身，由各分享服务自己读文件：邮件作附件、隔空投送传文件本体、文件夹由服务自行打包。
// 面板必须锚在一个 NSView 上弹出：列表视图直接锚在被点的行上；SwiftUI 按钮和图标格子借 ShareAnchorView 拿到自己背后的 NSView。
enum SharePicker {
    @MainActor static func show(_ urls: [URL], relativeTo rect: NSRect, of view: NSView, edge: NSRectEdge) {
        guard !urls.isEmpty, view.window != nil else { return }
        NSSharingServicePicker(items: urls).show(relativeTo: rect, of: view, preferredEdge: edge)
    }
}

final class ShareAnchor {
    weak var view: NSView?
    @MainActor func show(_ urls: [URL]) {
        guard let v = view else { return }
        SharePicker.show(urls, relativeTo: v.bounds, of: v, edge: .minY)   // 非翻转坐标：minY = 下沿，面板出在锚点下方
    }
    /// 从右键菜单项里调用：等菜单彻底收起的下一轮 runloop 再弹，否则收菜单的尾随事件可能把面板当成「点在外面」立刻关掉
    @MainActor func showAfterMenu(_ urls: [URL]) {
        DispatchQueue.main.async { self.show(urls) }
    }
}

// 垫在按钮/格子背后的空 NSView，只当弹出锚点
struct ShareAnchorView: NSViewRepresentable {
    let anchor: ShareAnchor
    func makeNSView(context: Context) -> NSView { let v = ShareAnchorNSView(); anchor.view = v; return v }
    func updateNSView(_ v: NSView, context: Context) { anchor.view = v }
}

private final class ShareAnchorNSView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }   // 对鼠标完全透明，点击、右键、拖拽照常落到上层
}
