import AppKit
import SwiftUI

// 离屏渲染：NSHostingView.cacheDisplay，不上屏、不抢前台、不出声。
// 为什么不用 ImageRenderer：它渲染不了 AppKit 包装的控件（ProgressView、按钮样式、NSTableView），
// 评审截图里会变成黄色「禁止符」占位；cacheDisplay 走真实的视图层，对照表、大脑状态都能原样出图。
@MainActor
enum OffscreenRender {
    /// height <= 0 时按内容的自然高度。scale 2 = 视网膜。
    static func pngData<V: View>(_ view: V, width: CGFloat, height: CGFloat = 0, dark: Bool = false, scale: CGFloat = 2) -> Data? {
        let root = Group {
            if height > 0 { view.frame(width: width, height: height) } else { view.frame(width: width) }
        }
        let host = NSHostingView(rootView: root)
        let size = CGSize(width: width, height: height > 0 ? height : ceil(host.fittingSize.height))
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        host.appearance = appearance
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = appearance
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))   // 让异步布局（NSTableView 行、SwiftUI 状态）落定
        host.layoutSubtreeIfNeeded()
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = size
        host.cacheDisplay(in: host.bounds, to: rep)
        return rep.representation(using: .png, properties: [:])
    }

    static func write<V: View>(_ view: V, to url: URL, width: CGFloat, height: CGFloat = 0, dark: Bool = false) {
        guard let png = pngData(view, width: width, height: height, dark: dark) else { return }
        try? png.write(to: url)
    }
}
