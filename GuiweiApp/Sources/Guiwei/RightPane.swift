import SwiftUI
import AppKit
import Observation
import FilewiseCore

// 右栏：动作 / 简介 / 预览三种模式，可整体隐藏、可拖宽。
// 状态（模式、显隐、宽度、图标大小、计算所有大小）写入即落盘，每个窗口启动时读回；
// 旧代码里的 showInspector / iconSize 保留为转发属性，调用点（⌘I、右键「显示简介」、图标视图）不用改。

enum RightPaneMode: String, CaseIterable {
    case actions, info, preview

    var title: String {
        switch self {
        case .actions: return L("动作")
        case .info: return L("简介")
        case .preview: return L("预览")
        }
    }
    var symbol: String {
        switch self {
        case .actions: return "wand.and.stars"
        case .info: return "info.circle"
        case .preview: return "eye"
        }
    }
}

/// 偏好的存取。defaults 可换成临时 suite（测试用）。
enum ViewPrefs {
    nonisolated(unsafe) static var defaults: UserDefaults = .standard
    static let iconSizeRange: ClosedRange<Double> = 48...192
    static let defaultIconSize = 84.0
    static let iconSizeStep = 16.0

    static func clampIconSize(_ v: Double) -> Double { min(max(v, iconSizeRange.lowerBound), iconSizeRange.upperBound) }

    static var iconSize: Double {
        get { let v = defaults.double(forKey: "iconSize"); return v > 0 ? clampIconSize(v) : defaultIconSize }
        set { defaults.set(clampIconSize(newValue), forKey: "iconSize") }
    }
    static var rightPaneMode: RightPaneMode {
        get { RightPaneMode(rawValue: defaults.string(forKey: "rightPaneMode") ?? "") ?? .actions }
        set { defaults.set(newValue.rawValue, forKey: "rightPaneMode") }
    }
    /// 默认显示：右栏「动作」是选中文件后的下一步（按内容改名建议、打开方式、移走、分享），是 Filewise 的核心入口，
    /// 不能藏起来（2026-11-16 一度改成默认收起，作者 指出功能「没了」，当晚改回）。
    static var rightPaneVisible: Bool {
        get { !defaults.bool(forKey: "rightPaneHidden") }
        set { defaults.set(!newValue, forKey: "rightPaneHidden") }
    }
    static var rightPaneWidth: Double {
        get { let v = defaults.double(forKey: "rightPaneWidth"); return v > 0 ? v : RightPaneLayout.defaultWidth }
        set { defaults.set(newValue, forKey: "rightPaneWidth") }
    }
    static var showAllSizes: Bool {
        get { defaults.bool(forKey: "showAllFolderSizes") }
        set { defaults.set(newValue, forKey: "showAllFolderSizes") }
    }
}

/// 一个窗口的视图偏好。didSet 里落盘；上界下界在转发属性里处理（别在自己的 didSet 里再改自己）。
@MainActor
@Observable
final class ViewPrefsModel {
    var iconSize: Double = ViewPrefs.iconSize { didSet { ViewPrefs.iconSize = iconSize } }
    var rightPaneMode: RightPaneMode = ViewPrefs.rightPaneMode { didSet { ViewPrefs.rightPaneMode = rightPaneMode } }
    var rightPaneVisible: Bool = ViewPrefs.rightPaneVisible { didSet { ViewPrefs.rightPaneVisible = rightPaneVisible } }
    var rightPaneWidth: Double = ViewPrefs.rightPaneWidth { didSet { ViewPrefs.rightPaneWidth = rightPaneWidth } }
    var showAllSizes: Bool = ViewPrefs.showAllSizes { didSet { ViewPrefs.showAllSizes = showAllSizes } }
}

@MainActor
extension BrowserState {
    var iconSize: Double {
        get { viewPrefs.iconSize }
        set { viewPrefs.iconSize = ViewPrefs.clampIconSize(newValue) }
    }
    var rightPaneMode: RightPaneMode {
        get { viewPrefs.rightPaneMode }
        set { viewPrefs.rightPaneMode = newValue }
    }
    var rightPaneVisible: Bool {
        get { viewPrefs.rightPaneVisible }
        set { viewPrefs.rightPaneVisible = newValue }
    }
    var rightPaneWidth: Double {
        get { viewPrefs.rightPaneWidth }
        set { viewPrefs.rightPaneWidth = newValue }
    }
    var showAllSizes: Bool {
        get { viewPrefs.showAllSizes }
        set { viewPrefs.showAllSizes = newValue }
    }

    /// 旧接口：「右栏正显示简介」。设为真 = 切到简介模式并确保右栏可见；设为假 = 回到动作模式。
    var showInspector: Bool {
        get { rightPaneVisible && rightPaneMode == .info }
        set {
            if newValue { rightPaneMode = .info; rightPaneVisible = true }
            else if rightPaneMode == .info { rightPaneMode = .actions }
        }
    }

    /// 切到某个模式并确保右栏可见（菜单 / 快捷键用）
    func showRightPane(_ mode: RightPaneMode) { rightPaneMode = mode; rightPaneVisible = true }
    func toggleRightPane() { rightPaneVisible.toggle() }
    func zoomIcons(by delta: Double) { iconSize = iconSize + delta }
}

/// 右栏与窗口尺寸的纯计算（可测）。
enum RightPaneLayout {
    static let minWidth = 270.0
    static let maxWidth = 560.0
    static let defaultWidth = 340.0
    /// 主区（窗格 + 工具条）的最小宽度：沿用原来中栏的最小宽度 560（双栏时两个窗格各 240 也放得下）。
    /// 工具条完全舒展要 630，窄于此「搜索内容」会折行，这是原来就有的，不在这里再压小
    static let mainMinWidth = 560.0
    /// 侧栏最小宽度（Sidebar.swift 的 minWidth 168）+ 余量
    static let sidebarWidth = 208.0

    /// 窗口最小宽度：右栏显示时要容得下 侧栏 + 主区 + 右栏最窄；隐藏时只要 侧栏 + 主区。
    static func windowMinWidth(rightPaneVisible: Bool) -> Double {
        sidebarWidth + mainMinWidth + (rightPaneVisible ? minWidth + 1 : 0)
    }
    static let windowMinHeight = 560.0

    /// 实际使用的右栏宽度：偏好值夹在 [最窄, 最宽] 里，并且给主区留出它的最小宽度
    static func effectiveWidth(stored: Double, available: Double) -> Double {
        let room = max(available - mainMinWidth - 1, minWidth)
        return min(max(stored, minWidth), min(maxWidth, room))
    }
}

// MARK: - 容器

/// 套在主区上：右侧挂右栏（可隐藏、可拖宽）。放在 NavigationSplitView 的 detail 里，主区自己的代码不用动。
struct RightPaneHost: ViewModifier {
    @Environment(BrowserState.self) private var s

    func body(content: Content) -> some View {
        GeometryReader { geo in
            let width = RightPaneLayout.effectiveWidth(stored: s.rightPaneWidth, available: geo.size.width)
            HStack(spacing: 0) {
                content.frame(minWidth: RightPaneLayout.mainMinWidth, maxWidth: .infinity, maxHeight: .infinity)
                if s.rightPaneVisible {
                    RightPaneResizer(width: width, available: geo.size.width)
                    RightPane().frame(width: width).frame(maxHeight: .infinity)
                }
            }
        }
    }
}

extension View { func withRightPane() -> some View { modifier(RightPaneHost()) } }

/// 主区与右栏之间的分隔线：1 像素线 + 9 像素宽的拖动热区
struct RightPaneResizer: View {
    @Environment(BrowserState.self) private var s
    let width: Double
    let available: Double
    @State private var startWidth: Double?

    var body: some View {
        Rectangle().fill(Color(NSColor.separatorColor)).frame(width: 1)
            .overlay {
                Color.clear.frame(width: 9).contentShape(Rectangle())
                    .onHover { inside in if inside { NSCursor.resizeLeftRight.set() } else { NSCursor.arrow.set() } }
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .onChanged { g in
                            let base = startWidth ?? width
                            startWidth = base
                            s.rightPaneWidth = RightPaneLayout.effectiveWidth(stored: base - g.translation.width, available: available)
                        }
                        .onEnded { _ in startWidth = nil })
            }
    }
}

/// 右栏本体：顶部分段控件切模式 + 隐藏按钮，下面是当前模式的内容
struct RightPane: View {
    @Environment(BrowserState.self) private var s

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Picker("", selection: Binding(get: { s.rightPaneMode }, set: { s.rightPaneMode = $0 })) {
                    ForEach(RightPaneMode.allCases, id: \.self) { m in Text(m.title).tag(m) }
                }
                .pickerStyle(.segmented).labelsHidden()
                // 收起按钮只在窗口工具条上留一个（原来这里还有一个，两处同一个图标）
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            Divider()
            switch s.rightPaneMode {
            case .actions: ActionPane()
            case .info: InspectorView()
            case .preview: PreviewPane()
            }
        }
        .background(Color(NSColor.windowBackgroundColor))
    }
}
