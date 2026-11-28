import Foundation

// 「使用习惯」设置（2026-10-06 G 线）：只开放少数高频分歧项，不照搬 QSpace 的 250 个开关。
// 每一项的默认值都等于 Filewise 一直以来的行为——没碰设置的人什么都不会变。
// 存 UserDefaults（设置页用 @AppStorage 绑同一批键）；测试里把 defaults 换成临时 suite。

extension Notification.Name {
    /// 会影响已经画出来的列表的习惯变了（文件大小单位、隐藏 .DS_Store、单击改名）：各窗格重新读 / 重画（userInfo["key"] = 哪一项）
    static let habitsChanged = Notification.Name("fyi.filewise.habitsChanged")
}

enum Habits {
    nonisolated(unsafe) static var defaults: UserDefaults = .standard

    enum Key {
        static let returnKey = "habitReturnKey"
        static let dropDefault = "habitDropDefault"
        static let selectAfterDelete = "habitSelectAfterDelete"
        static let sizeUnit = "habitSizeUnit"
        static let clickToRename = "habitClickToRename"
        static let hideDSStore = "habitHideDSStore"
        static let dockProgress = "habitDockProgress"
    }

    /// Return 键：重命名（默认，与访达一致）/ 打开。选「打开」时重命名改用 F2。
    enum ReturnKey: String { case rename, open }
    /// 不按修饰键拖放时：自动（同卷移动、跨卷拷贝，与访达一致）/ 总是移动 / 总是拷贝。⌥ 拷贝、⌘ 移动照旧优先。
    enum DropDefault: String { case auto, move, copy }
    /// 移到废纸篓之后选中谁
    enum SelectAfterDelete: String { case next, previous, none }
    /// 文件大小的进制：1000（默认，与访达一致）/ 1024
    enum SizeUnit: String { case decimal = "1000", binary = "1024" }

    private static func string(_ key: String) -> String? { defaults.string(forKey: key) }
    private static func bool(_ key: String, default value: Bool) -> Bool { defaults.object(forKey: key) as? Bool ?? value }

    static var returnKey: ReturnKey { string(Key.returnKey).flatMap(ReturnKey.init(rawValue:)) ?? .rename }
    static var dropDefault: DropDefault { string(Key.dropDefault).flatMap(DropDefault.init(rawValue:)) ?? .auto }
    static var selectAfterDelete: SelectAfterDelete { string(Key.selectAfterDelete).flatMap(SelectAfterDelete.init(rawValue:)) ?? .next }
    static var sizeUnit: SizeUnit { string(Key.sizeUnit).flatMap(SizeUnit.init(rawValue:)) ?? .decimal }
    /// 单击已选中项的名称进入重命名。关掉时名称格子平时不可编辑（见 FileTableView 的 syncNameEditability）。
    static var clickToRename: Bool { bool(Key.clickToRename, default: true) }
    /// 显示隐藏文件时仍把访达的 .DS_Store 藏起来
    static var hideDSStore: Bool { bool(Key.hideDSStore, default: true) }
    /// 有文件任务时在 Dock 图标上显示进度百分比
    static var dockProgress: Bool { bool(Key.dockProgress, default: true) }

    /// 设置页改了会影响列表显示的项之后调用。key = 改的是哪一项（各窗格只做这一项需要的刷新：
    /// 隐藏 .DS_Store 要重新列目录，大小单位只要重画，单击改名只要重设格子）；nil = 全部刷新。
    static func notifyChanged(_ key: String? = nil) {
        NotificationCenter.default.post(name: .habitsChanged, object: nil, userInfo: key.map { ["key": $0] })
    }
}
