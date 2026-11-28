import AppKit
import Foundation

// Dock 图标上的文件任务进度（2026-10-06 G 线）：有文件任务在跑时图标角标显示百分比，跑完清掉。
// 「使用习惯」里可关（Habits.dockProgress）。FileTaskCenter 在任务进度变化 / 任务显示 / 任务结束时调用 refresh。

@MainActor
enum DockProgress {
    /// 写角标的动作。测试里换成记录用的替身，不碰真实 Dock 图标。
    static var apply: @MainActor (String?) -> Void = { label in NSApp?.dockTile.badgeLabel = label }
    private static var shown: String?

    static func refresh(visible progresses: [FileTaskProgress]) {
        let label = Habits.dockProgress ? Self.label(for: progresses) : nil
        guard label != shown else { return }
        shown = label
        apply(label)
    }

    /// 汇总百分比。有字节总量的任务（拷贝、跨卷移动）按字节合算；都没有就按各任务的完成比例取平均；
    /// 全是不定进度（压缩 / 解压）或没有任务时 nil = 不显示角标。
    nonisolated static func label(for progresses: [FileTaskProgress]) -> String? {
        guard !progresses.isEmpty else { return nil }
        let bytesTotal = progresses.reduce(Int64(0)) { $0 + $1.bytesTotal }
        let fraction: Double
        if bytesTotal > 0 {
            let done = progresses.reduce(Int64(0)) { $0 + min($1.bytesDone, $1.bytesTotal) }
            fraction = Double(done) / Double(bytesTotal)
        } else {
            let fractions = progresses.compactMap(\.fraction)
            guard !fractions.isEmpty else { return nil }
            fraction = fractions.reduce(0, +) / Double(fractions.count)
        }
        return "\(Int((min(1, max(0, fraction)) * 100).rounded(.down)))%"
    }
}
