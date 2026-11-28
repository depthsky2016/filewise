import AppKit
import SwiftUI

// 导航记忆（D 线）：
//  · 后退 / 前进回到某个文件夹时，恢复离开它时的选中与滚动位置（访达同款）；切标签回来同样恢复滚动。
//  · 每文件夹记住列表 / 图标视图（Store.FView.viewMode）。
//  · 鼠标第 4 / 5 键、触控板左右轻扫 = 后退 / 前进（跟随系统「在页面之间轻扫」的设置）。
//
// 滚动恢复的时序：离开文件夹时表格还显示着旧列表，此刻读顶部可见行（ScrollAnchor）；回来时列表要异步重列，
// 所以恢复请求挂在 PaneState.scrollRestore 上，由表格在「目标行出现」的那次整表刷新里兑现（见 FileTableView 的 reload）。

/// 滚动位置：顶部可见的那一行 + 它离可视区顶端的距离。按行记而不是按像素记：回来时列表多了 / 少了几项也不跳。
struct ScrollAnchor: Equatable {
    var url: URL
    var delta: CGFloat
}

/// 离开某文件夹时它的样子
struct FolderViewMemory: Equatable {
    var selection: Set<URL>
    var scroll: ScrollAnchor?
}

/// 交给表格的一次性滚动恢复请求
struct PendingScrollRestore: Equatable {
    let folderKey: String
    let anchor: ScrollAnchor
}

@MainActor
extension PaneState {
    static let folderMemoryLimit = 64

    /// 记下当前文件夹此刻的选中与滚动位置。列表还没落地（正在列 / 列不出来）就不记，保留上一次的记忆。
    func rememberView() {
        guard phase == .loaded else { return }
        let key = current.selectionKey
        folderMemory[key] = FolderViewMemory(selection: selection, scroll: captureScrollAnchor())
        folderMemoryOrder.removeAll { $0 == key }
        folderMemoryOrder.append(key)
        while folderMemoryOrder.count > Self.folderMemoryLimit {
            folderMemory[folderMemoryOrder.removeFirst()] = nil
        }
    }

    /// 导航落到 target 之前调用：后退 / 前进时按记忆排好「列完后选中谁、滚到哪」；其余导航清掉旧的滚动请求。
    func prepareViewRestore(for target: URL, restoring: Bool) {
        scrollRestore = nil
        guard restoring, let m = folderMemory[target.selectionKey] else { return }
        if pendingSelection.isEmpty { pendingSelection = m.selection }
        if let a = m.scroll { scrollRestore = PendingScrollRestore(folderKey: target.selectionKey, anchor: a) }
    }

    /// 本窗格的表格此刻顶部可见行。表格不存在（图标视图）、显示的不是本窗格当前文件夹、或在最顶上 = nil。
    func captureScrollAnchor() -> ScrollAnchor? {
        guard let t = PaneTableRegistry.table(for: id), let c = t.coordinator, c.pane === self,
              let first = c.items.first, first.url.deletingLastPathComponent().selectionKey == current.selectionKey else { return nil }
        return t.navScrollAnchor()
    }

    /// 切走标签前：把当前滚动位置挂成恢复请求，切回来时新建的表格据此滚回原处（选中本来就留在 PaneState 里）。
    func rememberScrollForSwitch() {
        guard let a = captureScrollAnchor() else { scrollRestore = nil; return }
        scrollRestore = PendingScrollRestore(folderKey: current.selectionKey, anchor: a)
    }

    /// 表格整表刷新后调用：有本文件夹的滚动恢复请求、且目标行已经在表里，就滚过去并返回真。
    /// 列表已落地却找不到那一行（文件被删 / 被筛掉）就放弃这次请求，免得之后某次无关的刷新突然跳动。
    @discardableResult
    func consumeScrollRestore(on table: FileNSTableView, folder: URL) -> Bool {
        guard let r = scrollRestore else { return false }
        guard r.folderKey == folder.selectionKey else { scrollRestore = nil; return false }
        if table.restoreNavScroll(r.anchor) { scrollRestore = nil; return true }
        if phase == .loaded, !(table.coordinator?.items.isEmpty ?? true) { scrollRestore = nil }
        return false
    }
}

@MainActor
extension FileNSTableView {
    /// 顶部可见行 + 偏移；没滚动过（在最顶上）返回 nil——回来时本来就从顶上开始。
    func navScrollAnchor() -> ScrollAnchor? {
        guard let c = coordinator, !c.items.isEmpty else { return nil }
        let vis = visibleRect
        guard vis.minY > 1 else { return nil }
        let r = rows(in: vis)
        guard r.length > 0, c.items.indices.contains(r.location) else { return nil }
        return ScrollAnchor(url: c.items[r.location].url, delta: rect(ofRow: r.location).minY - vis.minY)
    }

    /// 把 anchor 那一行摆回原来离顶端的位置。行不在表里返回假。
    func restoreNavScroll(_ a: ScrollAnchor) -> Bool {
        guard let c = coordinator, let row = c.row(for: a.url), let scroll = enclosingScrollView else { return false }
        let y = max(0, rect(ofRow: row).minY - a.delta)
        scroll.contentView.scroll(to: NSPoint(x: scroll.contentView.bounds.origin.x, y: y))
        scroll.reflectScrolledClipView(scroll.contentView)
        return true
    }
}

@MainActor
extension BrowserState {
    /// 每文件夹视图记忆：pane 是激活窗格、且这个文件夹记过列表 / 图标视图，就切过去（不当成用户的新选择再记一遍）。
    /// 没记过的文件夹保持当前视图。
    func applyFolderViewMode(for pane: PaneState) {
        guard !slots.isEmpty, slots[min(activeIndex, slots.count - 1)].tab === pane,
              let raw = Store.shared.viewModeFor(pane.current), let m = ViewMode(rawValue: raw), m != viewMode else { return }
        applyingFolderView = true
        viewMode = m
        applyingFolderView = false
    }
}

// MARK: - 鼠标侧键与触控板轻扫

/// 一次导航手势的含义（纯函数，可测）
enum NavGesture: Equatable {
    case back, forward

    /// 鼠标「其他键」：第 4 键（buttonNumber 3）= 后退，第 5 键（buttonNumber 4）= 前进；其余不管
    static func forMouseButton(_ number: Int) -> NavGesture? {
        switch number {
        case 3: return .back
        case 4: return .forward
        default: return nil
        }
    }
    /// 三指轻扫（系统设置为「用三指轻扫」时系统直接发 swipe 事件）：deltaX 为正 = 向右扫 = 后退（与 Safari / WebKit 一致）
    static func forSwipe(deltaX: CGFloat) -> NavGesture? {
        deltaX > 0 ? .back : (deltaX < 0 ? .forward : nil)
    }
    /// 两指左右滚动起手（系统设置为「用两指左右滚动」）：手指向右 = 后退。scrollingDeltaX 的正负随「自然滚动」翻转，
    /// 所以先换算成手指的物理方向。竖向为主的滚动不算。
    static func forScrollStart(deltaX: CGFloat, deltaY: CGFloat, invertedFromDevice: Bool) -> NavGesture? {
        guard deltaX != 0, abs(deltaX) > abs(deltaY) * 1.5 else { return nil }
        let fingersRight = invertedFromDevice ? deltaX > 0 : deltaX < 0
        return fingersRight ? .back : .forward
    }
}

/// 鼠标侧键 / 轻扫的分发：一个进程级的本地事件监听，按事件所在窗口找到那个窗口的 BrowserState，
/// 作用在鼠标下面的那个窗格（找不到就是激活窗格）。设置窗口、弹窗等没登记的窗口一律不管。
@MainActor
enum NavEvents {
    private final class Entry { weak var window: NSWindow?; weak var state: BrowserState?
        init(_ w: NSWindow, _ s: BrowserState) { window = w; state = s } }
    private static var entries: [Entry] = []
    private static var monitor: Any?
    private static var scrollDecided = false

    static func register(_ state: BrowserState, window: NSWindow) {
        entries.removeAll { $0.window == nil || $0.state == nil || $0.window === window }
        entries.append(Entry(window, state))
        guard monitor == nil else { return }
        // 本地监听的回调就在主线程；NSEvent 不是 Sendable，装进盒子过 assumeIsolated
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.otherMouseDown, .swipe, .scrollWheel]) { e in
            let box = EventBox(e)
            return MainActor.assumeIsolated { EventBox(handle(box.event!)) }.event
        }
    }
    private final class EventBox: @unchecked Sendable { let event: NSEvent?; init(_ e: NSEvent?) { event = e } }
    static func state(for window: NSWindow?) -> BrowserState? {
        guard let window else { return nil }
        return entries.first { $0.window === window }?.state
    }

    /// 返回 nil = 事件已被消化
    static func handle(_ e: NSEvent) -> NSEvent? {
        switch e.type {
        case .otherMouseDown:
            guard let g = NavGesture.forMouseButton(e.buttonNumber), let s = state(for: e.window) else { return e }
            perform(g, on: s, pane: pane(at: e, in: s))
            return nil
        case .swipe:
            guard let g = NavGesture.forSwipe(deltaX: e.deltaX), let s = state(for: e.window) else { return e }
            perform(g, on: s, pane: pane(at: e, in: s))
            return nil
        case .scrollWheel:
            return trackScrollSwipe(e)
        default:
            return e
        }
    }

    /// 后退 / 前进作用在指定窗格，并把它设为激活窗格
    static func perform(_ g: NavGesture, on s: BrowserState, pane p: PaneState) {
        s.setActivePane(s.indexOf(p))
        switch g {
        case .back: p.goBack()
        case .forward: p.goForward()
        }
    }

    private static func trackScrollSwipe(_ e: NSEvent) -> NSEvent? {
        if e.phase == .mayBegin || e.phase == .began { scrollDecided = false }
        guard NSEvent.isSwipeTrackingFromScrollEventsEnabled, e.momentumPhase == [],
              e.phase == .began || e.phase == .changed, !scrollDecided else { return e }
        if e.scrollingDeltaX == 0 && e.scrollingDeltaY == 0 { return e }
        scrollDecided = true   // 一次手势只在起手时判断一次：竖着滚起手的，中途变横也不算轻扫
        guard let g = NavGesture.forScrollStart(deltaX: e.scrollingDeltaX, deltaY: e.scrollingDeltaY,
                                                invertedFromDevice: e.isDirectionInvertedFromDevice),
              let s = state(for: e.window) else { return e }
        // 鼠标下面的滚动视图还能朝这个方向滚（表格列很宽、面包屑很长）：让它滚，不当成翻页
        if let sv = scrollView(at: e), canScrollHorizontally(sv, towardLeft: g == .back) { return e }
        let p = pane(at: e, in: s)
        guard g == .back ? p.canBack : p.canForward else { return e }
        let done = DoneFlag()
        e.trackSwipeEvent(options: [.lockDirection, .clampGestureAmount], dampenAmountThresholdMin: -1, max: 1) { _, phase, _, _ in
            guard phase == .ended, !done.value else { return }
            done.value = true
            MainActor.assumeIsolated { perform(g, on: s, pane: p) }
        }
        return nil
    }
    private final class DoneFlag: @unchecked Sendable { var value = false }

    private static func hitView(_ e: NSEvent) -> NSView? {
        guard let content = e.window?.contentView else { return nil }
        let pt = content.superview?.convert(e.locationInWindow, from: nil) ?? e.locationInWindow
        return content.hitTest(pt)
    }
    /// 鼠标下面的窗格（在某个窗格的列表上）；不在列表上 = 激活窗格
    private static func pane(at e: NSEvent, in s: BrowserState) -> PaneState {
        var v = hitView(e)
        while let cur = v {
            if let t = cur as? FileNSTableView, let p = t.coordinator?.pane, s.panes.contains(where: { $0 === p }) { return p }
            v = cur.superview
        }
        return s.activePane
    }
    private static func scrollView(at e: NSEvent) -> NSScrollView? {
        var v = hitView(e)
        while let cur = v { if let sv = cur as? NSScrollView { return sv }; v = cur.superview }
        return nil
    }
    static func canScrollHorizontally(_ sv: NSScrollView, towardLeft: Bool) -> Bool {
        guard let doc = sv.documentView else { return false }
        let clip = sv.contentView.bounds
        guard doc.frame.width > clip.width + 0.5 else { return false }
        return towardLeft ? clip.minX > doc.frame.minX + 0.5 : clip.maxX < doc.frame.maxX - 0.5
    }
}

/// 放在窗口内容背后：视图进窗口时把「窗口 → 这个窗口的 BrowserState」登记给 NavEvents
struct NavEventBridge: NSViewRepresentable {
    let state: BrowserState
    func makeNSView(context: Context) -> NavEventBridgeView { let v = NavEventBridgeView(); v.state = state; return v }
    func updateNSView(_ v: NavEventBridgeView, context: Context) { v.state = state }
}

final class NavEventBridgeView: NSView {
    weak var state: BrowserState?
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let w = window, let s = state else { return }
        NavEvents.register(s, window: w)
    }
}
