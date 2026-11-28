import Foundation
import CoreGraphics
import AppKit

// 图标视图的纯逻辑：格子几何、方向键移动、点选 / Shift 连选 / ⌘ 点选、框选命中。
// 格子大小固定（图标大小 + 固定的文字区），所以每个格子的位置都能直接算出来：
// 方向键、框选、滚动到可见都不依赖屏幕上有没有真的画出这个格子（LazyVGrid 只画可见的）。
// 全部按「索引」说话，视图层再把索引翻成 URL。

enum GridDirection { case left, right, up, down }

struct IconGridLayout: Equatable {
    var iconSize: Double
    /// 可用宽度（滚动区域的宽）
    var width: Double

    static let padding = 16.0
    static let columnSpacing = 8.0
    static let rowSpacing = 12.0

    /// 传统样式滚动条（系统设置「始终显示」或接了鼠标）占用的宽度；悬浮样式不占位，为 0
    static var legacyScrollerWidth: CGFloat {
        NSScroller.preferredScrollerStyle == .legacy ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0
    }

    /// 格子宽：图标 + 左右各 18（原来的 24 内边距 + 6 外边距，合起来给文字留够位置）
    var cellWidth: Double { iconSize + 36 }
    /// 格子高：图标 + 两行文字 + 标签点 + 内边距
    var cellHeight: Double { iconSize + 72 }

    var columns: Int {
        let usable = width - 2 * Self.padding
        return max(1, Int(((usable + Self.columnSpacing) / (cellWidth + Self.columnSpacing)).rounded(.down)))
    }
    func rows(count: Int) -> Int { count <= 0 ? 0 : (count + columns - 1) / columns }

    func contentHeight(count: Int) -> Double {
        let r = rows(count: count)
        return 2 * Self.padding + Double(r) * cellHeight + Double(max(r - 1, 0)) * Self.rowSpacing
    }

    /// 内容坐标系（原点在滚动内容左上角）里第 index 个格子的位置
    func frame(of index: Int) -> CGRect {
        let c = index % columns, r = index / columns
        return CGRect(x: Self.padding + Double(c) * (cellWidth + Self.columnSpacing),
                      y: Self.padding + Double(r) * (cellHeight + Self.rowSpacing),
                      width: cellWidth, height: cellHeight)
    }

    /// 点落在哪个格子里（落在间隙或空白处返回 nil）
    func index(at p: CGPoint, count: Int) -> Int? {
        guard count > 0, p.x >= Self.padding, p.y >= Self.padding else { return nil }
        let col = Int((p.x - Self.padding) / (cellWidth + Self.columnSpacing))
        let row = Int((p.y - Self.padding) / (cellHeight + Self.rowSpacing))
        guard col < columns else { return nil }
        let i = row * columns + col
        guard i < count, frame(of: i).contains(p) else { return nil }
        return i
    }

    /// 与矩形相交的所有格子（框选用）
    func indices(in rect: CGRect, count: Int) -> [Int] {
        guard count > 0 else { return [] }
        let stepX = cellWidth + Self.columnSpacing, stepY = cellHeight + Self.rowSpacing
        let c0 = max(0, Int(floor((rect.minX - Self.padding - cellWidth) / stepX)) + 1)
        let c1 = min(columns - 1, Int(floor((rect.maxX - Self.padding) / stepX)))
        let r0 = max(0, Int(floor((rect.minY - Self.padding - cellHeight) / stepY)) + 1)
        let r1 = Int(floor((rect.maxY - Self.padding) / stepY))
        guard c0 <= c1, r0 <= r1 else { return [] }
        var out: [Int] = []
        for r in r0...r1 {
            for c in c0...c1 {
                let i = r * columns + c
                if i < count, frame(of: i).intersects(rect) { out.append(i) }
            }
        }
        return out
    }

    /// 方向键后的落点。左 / 右按顺序走（左行首回到上一行末尾，与访达一致）；上 / 下按列走，
    /// 下面那一行比较短时落在最后一个。已经在边上就不动。
    func neighbor(of index: Int, _ d: GridDirection, count: Int) -> Int {
        guard count > 0 else { return index }
        let i = min(max(index, 0), count - 1)
        switch d {
        case .left: return max(i - 1, 0)
        case .right: return min(i + 1, count - 1)
        case .up: return i - columns >= 0 ? i - columns : i
        case .down:
            if i + columns < count { return i + columns }
            // 下面还有一行（不满），落在最后一个；已经在最后一行就不动
            return (i / columns) < ((count - 1) / columns) ? count - 1 : i
        }
    }
}

struct IconSelectionResult: Equatable {
    var selected: Set<Int>
    var anchor: Int?    // Shift 连选的起点
    var lead: Int?      // 方向键从哪里继续走（最近一次点选 / 移动到的格子）
}

enum IconSelection {
    /// 点一个格子。⌘ 切换，⇧ 从起点连选到这里（⌘⇧ 在现有选区上并进去），都不按就只选它。
    static func click(_ index: Int, command: Bool, shift: Bool, current: Set<Int>, anchor: Int?) -> IconSelectionResult {
        if shift {
            let a = anchor ?? current.min() ?? index
            let range = Set(min(a, index)...max(a, index))
            return IconSelectionResult(selected: command ? current.union(range) : range, anchor: a, lead: index)
        }
        if command {
            var next = current
            if next.contains(index) { next.remove(index) } else { next.insert(index) }
            return IconSelectionResult(selected: next, anchor: index, lead: index)
        }
        return IconSelectionResult(selected: [index], anchor: index, lead: index)
    }

    /// 方向键。没有任何选中时，任何方向键都先落到第一个；⇧ 把选区从起点扩到新落点。
    static func move(_ d: GridDirection, shift: Bool, current: Set<Int>, anchor: Int?, lead: Int?,
                     layout: IconGridLayout, count: Int) -> IconSelectionResult {
        guard count > 0 else { return IconSelectionResult(selected: [], anchor: nil, lead: nil) }
        guard let from = lead ?? (d == .left || d == .up ? current.min() : current.max()) else {
            return IconSelectionResult(selected: [0], anchor: 0, lead: 0)
        }
        let to = layout.neighbor(of: from, d, count: count)
        if shift {
            let a = anchor ?? from
            return IconSelectionResult(selected: Set(min(a, to)...max(a, to)), anchor: a, lead: to)
        }
        return IconSelectionResult(selected: [to], anchor: to, lead: to)
    }

    /// 框选：按住 ⌘ / ⇧ 开始 = 在原有选区上加，否则只留框里的
    static func rubber(base: Set<Int>, hits: [Int], additive: Bool) -> Set<Int> {
        additive ? base.union(hits) : Set(hits)
    }
}

/// 图标视图里不带修饰键的按键（复审 4 #5）：与列表视图（FileNSTableView.keyDown）同一套「使用习惯」——
/// Return 默认改名、设成「打开」时打开；F2 两种设置下都是改名；Esc 在搜索进行中（结果、筛选词、搜索栏）时退出搜索，否则交还系统。
enum IconKeyAction: Equatable { case rename, open, quickLook, exitSearch }

enum IconKeys {
    static let returnKey: Character = "\r"
    static let space: Character = " "
    static let escape: Character = "\u{1B}"
    static let f2: Character = "\u{F705}"   // NSF2FunctionKey

    /// key = 按键的字符（SwiftUI KeyPress.key.character）；nil = 不处理，交还系统
    static func action(_ key: Character, returnKey habit: Habits.ReturnKey, searchEngaged: Bool) -> IconKeyAction? {
        switch key {
        case returnKey: return habit == .open ? .open : .rename
        case f2: return .rename
        case space: return .quickLook
        case escape: return searchEngaged ? .exitSearch : nil
        default: return nil
        }
    }
}
