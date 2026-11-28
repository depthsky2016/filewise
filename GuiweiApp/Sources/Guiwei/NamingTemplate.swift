import Foundation
import FilewiseCore

// 用户可自定义的命名结构：决定 日期 / 主体 的位置、日期格式、分隔符。
// 单一事实来源 —— 替代此前散落在 Engine / ActionPane / Browser 三处的硬编码组装。
// UserDefaults 持久化；首次自动迁移旧的「默认加日期前缀」开关 defaultIncludeDate。
struct NamingTemplate: Codable, Equatable {
    enum DatePosition: String, Codable, CaseIterable, Identifiable {
        case prefix, suffix, none
        var id: String { rawValue }
        var label: String { switch self { case .prefix: L("日期在前"); case .suffix: L("日期在后"); case .none: L("不加日期") } }
    }
    enum DateStyle: String, Codable, CaseIterable, Identifiable {
        case ymd, ymdCompact, ym
        var id: String { rawValue }
        // 以 2026-06-26 为例展示
        var sample: String { switch self { case .ymd: "2026-06-26"; case .ymdCompact: "20260626"; case .ym: "2026-06" } }
        var label: String { switch self { case .ymd: L("年-月-日"); case .ymdCompact: L("年月日（紧凑）"); case .ym: L("年-月") } }
    }
    enum Separator: String, Codable, CaseIterable, Identifiable {
        case underscore = "_", hyphen = "-", space = " ", dot = "."
        var id: String { rawValue }
        var label: String { switch self { case .underscore: L("下划线 _"); case .hyphen: L("连字符 -"); case .space: L("空格"); case .dot: L("圆点 .") } }
    }

    var datePosition: DatePosition = .prefix
    var dateStyle: DateStyle = .ymd
    var separator: Separator = .underscore

    // 组装最终文件名。rawDate 约定为 yyyy-MM-dd（管线里 datePrefix / fileDate 都是这个格式），可空。
    func render(base: String, date rawDate: String, ext: String) -> String {
        let dot = ext.isEmpty ? "" : "." + ext
        let b = base.trimmingCharacters(in: .whitespaces)
        guard !b.isEmpty else { return "\(b)\(dot)" }
        let dateStr = datePosition == .none ? "" : formattedDate(rawDate)
        guard !dateStr.isEmpty else { return "\(b)\(dot)" }
        let sep = separator.rawValue
        switch datePosition {
        case .prefix: return "\(dateStr)\(sep)\(b)\(dot)"
        case .suffix: return "\(b)\(sep)\(dateStr)\(dot)"
        case .none:   return "\(b)\(dot)"
        }
    }

    // 设置页实时预览用：拿样例日期+主体演示当前模板效果
    var preview: String { render(base: L("Acme公司发票"), date: "2026-06-26", ext: "pdf") }

    private func formattedDate(_ rawDate: String) -> String {
        let r = rawDate.trimmingCharacters(in: .whitespaces)
        let parts = r.split(separator: "-").map(String.init)
        guard parts.count >= 3, parts[0].count == 4 else { return r }   // 非 yyyy-MM-dd 原样返回（已是合法日期串）
        switch dateStyle {
        case .ymd:        return r
        case .ymdCompact: return parts.joined()
        case .ym:         return "\(parts[0])-\(parts[1])"
        }
    }

    // MARK: 持久化
    static let storeKey = "namingTemplate.v1"
    static func loadOrMigrate() -> NamingTemplate {
        if let data = UserDefaults.standard.data(forKey: storeKey),
           let t = try? JSONDecoder().decode(NamingTemplate.self, from: data) { return t }
        // 迁移：沿用旧的「默认加日期前缀」开关
        var t = NamingTemplate()
        let legacy = UserDefaults.standard.object(forKey: "defaultIncludeDate") as? Bool ?? true
        t.datePosition = legacy ? .prefix : .none
        return t
    }
    func persist() {
        if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: NamingTemplate.storeKey) }
        UserDefaults.standard.set(datePosition != .none, forKey: "defaultIncludeDate")   // 反向同步旧开关
    }
    // 命名管线（后台线程并发跑）只读这里 —— 走 UserDefaults，线程安全。
    // UI 改动经 NamingStore 即时写回 UserDefaults，这里随即可见。
    static var current: NamingTemplate {
        get { loadOrMigrate() }
        set { newValue.persist() }
    }
}

// UI 单一可观察事实源：设置页命名编辑器 + 工具栏「日期前缀」开关都绑这一个实例，互不踩踏、实时同步。
// （此前两处各自 @State 快照 + 整体回写，会互相覆盖，曾把用户在设置页选的「日期在后」静默改回「在前」。）
@MainActor @Observable final class NamingStore {
    static let shared = NamingStore()
    var template: NamingTemplate {
        didSet {
            if template.datePosition != .none { lastDatePosition = template.datePosition }  // 记住非空位置，供工具栏开关恢复
            template.persist()
        }
    }
    private(set) var lastDatePosition: NamingTemplate.DatePosition = .prefix
    private init() {
        template = NamingTemplate.loadOrMigrate()
        if template.datePosition != .none { lastDatePosition = template.datePosition }
    }
}
