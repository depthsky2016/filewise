import Foundation
#if canImport(Combine)
import Combine
#endif

// 多语言运行时。键 = 中文原文（含 %@ / %lld 占位符），值 = 目标语言文案。
// 方案与取舍见 docs/2026-09-16-多语言方案.md。
//
// 为什么不直接靠 SwiftUI 的 LocalizedStringKey 隐式查表：隐式查表只覆盖字面量，
// String 变量、计算属性、通知与错误文案会静默漏掉，漏掉的表现正是这次用户报障的
// 「英文系统里整个界面是中文」。走显式 L()，源码里的键集能被脚本精确提取，
// 「有没有漏翻」就从人眼审查变成可机检的闸（Localization/check.sh）。
public final class Loc: ObservableObject {
    public static let shared = Loc()

    /// 界面语言，nil / 不在 supported 里 = 跟随系统
    public static let overrideKey = "appLanguageOverride"
    /// 键即简体中文原文，所以 zh-Hans 不需要查表
    public static let sourceLanguage = "zh-Hans"
    public static let supported = ["zh-Hans", "en"]

    // 状态由锁保护：语言切换发生在主线程，但 L() 会被后台读 —— LocalLLM 是 actor、
    // Extractor 的 OCR 走 Task.detached、ScenarioDetector 在 TaskGroup 子任务里跑。
    // 用户在批量 AI 命名跑着时切语言，就是一次「主线程重赋值字典」对「后台并发读」的竞争。
    // Swift 5.9 无严格并发检查，编译器不会报，但行为是未定义的。
    private let lock = NSLock()
    private var _language: String
    private var _table: [String: String]

    /// 仅用于触发 SwiftUI 重算（值本身无意义）。@Published 只在主线程写。
    @Published private var revision: Int = 0

    /// 当前生效语言码。切换时根视图 .id(loc.language) 整树重建，免重启即时生效。
    public var language: String { lock.lock(); defer { lock.unlock() }; return _language }

    private init() {
        let lang = Self.resolve()
        _language = lang
        _table = Self.loadTable(lang)
    }

    // MARK: 查表

    public func string(_ key: String) -> String {
        lock.lock(); defer { lock.unlock() }
        return _table[key] ?? key
    }

    public func string(_ key: String, args: [CVarArg]) -> String {
        let fmt = string(key)
        guard !args.isEmpty else { return fmt }
        return String(format: fmt, arguments: args)
    }

    // MARK: 切换

    /// code 传 nil 或不支持的值 = 跟随系统。必须在主线程调用。
    public func setOverride(_ code: String?) {
        let d = UserDefaults.standard
        if let code, Self.supported.contains(code) {
            d.set(code, forKey: Self.overrideKey)
            // 同步写 AppleLanguages，让 AppKit 自带的主菜单 / 系统面板下次启动也跟随
            d.set([code], forKey: "AppleLanguages")
        } else {
            d.removeObject(forKey: Self.overrideKey)
            d.removeObject(forKey: "AppleLanguages")
        }
        refresh()
    }

    public func refresh() {
        let lang = Self.resolve()
        let tbl = Self.loadTable(lang)          // 加载在锁外做，别把 I/O 关进临界区
        lock.lock(); _language = lang; _table = tbl; lock.unlock()
        // @Published 只能在主线程写，否则 SwiftUI 的订阅回调会在错误线程上跑
        if Thread.isMainThread { revision &+= 1 }
        else { DispatchQueue.main.async { self.revision &+= 1 } }
    }

    /// 离屏渲染 / 测试用：直接装入某语言的词表（单元测试进程里 Bundle.main 没有 .lproj，查表永远落空）。
    /// 不碰 UserDefaults；传 nil 词表 = 回到源语言（简体中文）。
    public func installForRendering(language: String, table: [String: String]?) {
        lock.lock(); _language = language; _table = table ?? [:]; lock.unlock()
        if Thread.isMainThread { revision &+= 1 } else { DispatchQueue.main.async { self.revision &+= 1 } }
    }

    /// 当前是否被用户显式指定（用于设置页回显「跟随系统」）
    public var override: String? {
        let v = UserDefaults.standard.string(forKey: Self.overrideKey)
        return Self.supported.contains(v ?? "") ? v : nil
    }

    // MARK: 解析与加载

    static func resolve() -> String {
        if let v = UserDefaults.standard.string(forKey: overrideKey), supported.contains(v) { return v }
        return resolveSystem()
    }

    /// 按系统偏好语言顺序取第一个能对上的；都对不上回落英文
    /// （英文而非中文：对未覆盖语言的用户，英文是更可读的默认值）
    static func resolveSystem() -> String {
        for pref in Locale.preferredLanguages {
            let code = pref.lowercased()
            if code.hasPrefix("zh") { return "zh-Hans" }   // zh-Hant 暂并入简体，待单独出繁体包
            if code.hasPrefix("en") { return "en" }
        }
        return "en"
    }

    static func loadTable(_ lang: String) -> [String: String] {
        guard lang != sourceLanguage else { return [:] }
        guard let url = resourceURL(lang: lang),
              let dict = NSDictionary(contentsOf: url) as? [String: String] else { return [:] }
        return dict
    }

    static func resourceURL(lang: String) -> URL? {
        if let u = Bundle.main.url(forResource: "Localizable", withExtension: "strings",
                                   subdirectory: nil, localization: lang) { return u }
        // fw / filewise-mcp 这两个 CLI 的 Bundle.main 是它们自己，不是外层 .app；
        // 它们被装在 .app/Contents/Resources/ 下，语言包就在同级目录。
        // ⚠️ 必须 resolvingSymlinksInPath()：这两个 CLI 是以 /usr/local/bin/fw 符号链接对外暴露的，
        // argv[0] 保留的是**调用路径**而不是链接目标，不解析就永远落在 /usr/local/bin（那儿没有 .lproj），
        // 查表静默返回空 → 全部回落中文。正是这次发版要修的那个 bug 在 CLI 路径上的复刻。
        let exe = URL(fileURLWithPath: CommandLine.arguments.first ?? "")
            .resolvingSymlinksInPath()
            .deletingLastPathComponent()
        let candidate = exe.appendingPathComponent("\(lang).lproj/Localizable.strings")
        return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
    }
}

/// 全局取词。key 一律写中文原文；带变量的写 %@ / %lld 占位符，字面百分号写 %%。
///   L("重来")
///   L("整理选中(%lld)", count)
public func L(_ key: String, _ args: CVarArg...) -> String { Loc.shared.string(key, args: args) }
