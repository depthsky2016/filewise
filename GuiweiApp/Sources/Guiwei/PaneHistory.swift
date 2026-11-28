import Foundation

// 后退 / 前进历史（审计 2.2）。栈约定与 PaneState.goBack / goForward 一致：
// back、forward 的最后一个元素都是「离当前最近」的那一项。
// 一次跳多步（历史菜单里点了更早的一项）= 连按 N 次后退，所以被跳过的中间项要按顺序挪到另一侧的栈里，
// 之后再「前进」才能一步步走回去。写成值类型的纯逻辑，PaneState 只负责读写两个栈再 go()。
struct NavHistory: Equatable {
    var back: [URL]
    var forward: [URL]

    static let menuLimit = 15

    /// 后退菜单：最近的在前，最多 15 项。第 i 项（从 1 起）对应 jumpBack(i)。
    var backMenu: [URL] { Array(back.reversed().prefix(Self.menuLimit)) }
    var forwardMenu: [URL] { Array(forward.reversed().prefix(Self.menuLimit)) }

    /// 后退 steps 步（1 = 普通后退）。返回要前往的文件夹；步数越界返回 nil 且不改动。
    mutating func jumpBack(_ steps: Int, from current: URL) -> URL? {
        guard steps >= 1, steps <= back.count else { return nil }
        let target = back[back.count - steps]
        let skipped = Array(back.suffix(steps - 1))          // 旧→新：夹在目标与当前之间的项
        back.removeLast(steps)
        forward.append(current)                               // 当前离新位置最远，先入栈
        forward.append(contentsOf: skipped.reversed())        // 再按「远→近」入栈，最近的在栈顶
        return target
    }

    mutating func jumpForward(_ steps: Int, from current: URL) -> URL? {
        guard steps >= 1, steps <= forward.count else { return nil }
        let target = forward[forward.count - steps]
        let skipped = Array(forward.suffix(steps - 1).reversed())   // 近→远：夹在当前与目标之间的项
        forward.removeLast(steps)
        back.append(current)
        back.append(contentsOf: skipped)
        return target
    }
}

@MainActor
extension PaneState {
    var history: NavHistory { NavHistory(back: back, forward: forward) }

    func jumpBack(_ steps: Int) {
        var h = history
        guard let target = h.jumpBack(steps, from: current) else { return }
        back = h.back; forward = h.forward
        go(target, record: false, restoreView: true)
    }
    func jumpForward(_ steps: Int) {
        var h = history
        guard let target = h.jumpForward(steps, from: current) else { return }
        back = h.back; forward = h.forward
        go(target, record: false, restoreView: true)
    }

    // ⌘A / 反向选择：针对当前显示的（筛选后的）条目
    func selectAll() { selection = Set(displayed.map { $0.url }) }
    func invertSelection() { selection = Set(displayed.map { $0.url }).subtracting(selection) }
}
