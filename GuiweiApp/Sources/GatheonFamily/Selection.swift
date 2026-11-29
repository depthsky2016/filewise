// 按原样拷自 40-内部工具/gatheon-growth-kit/Family/Sources/GatheonFamily/Selection.swift（真源在 monorepo 私有仓库，本产品开源，故不用路径依赖）。
// 同步日期 2026-11-29（growth-kit 提交 b268baf）。改动一律先改真源再重新拷，不在此处改。
import Foundation

/// 已装检测，由宿主注入。Mac 按 Bundle ID 查；iPhone 按 URL scheme（宿主打包时定的名单，查不到当作没装）。
public protocol FamilyInstallChecker: Sendable {
    func isInstalled(_ product: FamilyProduct) -> Bool
}

public struct NoneInstalled: FamilyInstallChecker {
    public init() {}
    public func isInstalled(_ product: FamilyProduct) -> Bool { false }
}

/// 用户本机状态：点过「不再显示」的、主卡连续展示未点次数。
public struct FamilyState: Codable, Equatable, Sendable {
    public var dismissed: Set<String> = []
    public var misses: [String: Int] = [:]
    public init(dismissed: Set<String> = [], misses: [String: Int] = [:]) { self.dismissed = dismissed; self.misses = misses }
}

public protocol FamilyStateStore: AnyObject {
    func load() -> FamilyState
    func save(_ state: FamilyState)
}

public final class MemoryFamilyStateStore: FamilyStateStore {
    private var state: FamilyState
    public init(_ s: FamilyState = FamilyState()) { state = s }
    public func load() -> FamilyState { state }
    public func save(_ s: FamilyState) { state = s }
}

public final class DefaultsFamilyStateStore: FamilyStateStore {
    private let defaults: UserDefaults
    private let key: String
    public init(defaults: UserDefaults = .standard, key: String = "gatheon.family.state.v1") { self.defaults = defaults; self.key = key }
    public func load() -> FamilyState {
        guard let d = defaults.data(forKey: key), let s = try? JSONDecoder().decode(FamilyState.self, from: d) else { return FamilyState() }
        return s
    }
    public func save(_ s: FamilyState) { if let d = try? JSONEncoder().encode(s) { defaults.set(d, forKey: key) } }
}

public struct FamilyEntry: Equatable, Sendable {
    public let key: String
    public let name: String
    /// 列表句（「全部作品」展开列表里始终用它）
    public let tagline: String
    /// 主卡专用句（这一对宿主 → 目标有、且有当前界面语言时才非 nil）
    public let pitch: String?
    public let iconURL: URL?
    public let link: URL
    public let isPrimary: Bool
    /// 卡片上那一行：主卡有专用句用专用句，否则（没有专用句 / 列表里）用列表句
    public var cardLine: String { isPrimary ? (pitch ?? tagline) : tagline }
}

public struct FamilyPick: Equatable, Sendable {
    public let host: String
    public let position: String
    public let primary: FamilyEntry
    public let others: [FamilyEntry]
    public var all: [FamilyEntry] { [primary] + others }
}

public struct FamilyContext: Sendable {
    public var host: String
    public var uiLanguage: String
    /// 区域代码（大写，如 "CN"）；未知传 nil，不做区域过滤
    public var region: String?
    public var now: Date
    /// 图标是否已下到本地；没下到的那一款不出现，不出破图
    public var iconReady: @Sendable (String) -> Bool

    public init(host: String, uiLanguage: String, region: String? = nil, now: Date = Date(), iconReady: @escaping @Sendable (String) -> Bool = { _ in true }) {
        self.host = host; self.uiLanguage = uiLanguage; self.region = region?.uppercased(); self.now = now; self.iconReady = iconReady
    }
}

/// 主卡连续展示这么多次设置页没被点，轮到下一名
public let familyRotationThreshold = 5

public enum FamilyPicker {
    /// 按设计第二节五条规则挑：
    /// 1 去掉自己 / 平台装不了 / 语言地区不该出现；2 去掉已装；3 去掉「不再显示」；4 按权重排（活动置顶），主卡未点满 5 次轮下一名；5 一款不剩返回 nil。
    /// 纯函数：不改状态，展示计数由 `FamilyPicker.recordImpression` 另记。
    public static func pick(registry: FamilyRegistry, context: FamilyContext, installed: FamilyInstallChecker, state: FamilyState) -> FamilyPick? {
        guard let host = registry.hosts[context.host], host.enabled else { return nil }
        let langClass = familyLanguageClass(context.uiLanguage)

        var ordered: [(key: String, weight: Int)] = host.candidates.map { ($0.key, $0.weight) }
        // 活动：生效期内置顶（即便不在宿主候选里也加入，仍要过下面的过滤）
        let activeCampaigns = registry.campaigns.filter { isActive($0, now: context.now) }.map(\.target)
        for t in activeCampaigns.reversed() {
            ordered.removeAll { $0.key == t }
            ordered.insert((t, Int.max), at: 0)
        }
        // 稳定排序：权重降序，同权重保持表内顺序
        let indexed = ordered.enumerated().sorted { a, b in
            a.element.weight != b.element.weight ? a.element.weight > b.element.weight : a.offset < b.offset
        }.map(\.element.key)

        var seen = Set<String>()
        let eligible: [String] = indexed.filter { key in
            guard seen.insert(key).inserted, let p = registry.products[key] else { return false }
            if key == context.host { return false }                                   // 规则 1：自己
            if !p.onSale { return false }
            if host.platform != .mac && (p.storeId ?? "").isEmpty { return false }    // 规则 1：ios / mas 宿主只指向商店里的产品
            if let langs = p.languages, !langs.contains(langClass) { return false }   // 规则 1：语言（只有英文的产品不进中文界面）
            if let r = context.region, p.regionsExclude.contains(r) { return false }  // 规则 1：商店不在该区上架
            if host.platform != .mac && familyIsSimplifiedChinese(context.uiLanguage) && p.regionsExclude.contains("CN") { return false }  // 简体中文界面链接走 /cn/，中国区查不到的产品不展示
            if installed.isInstalled(p) { return false }                              // 规则 2
            if state.dismissed.contains(key) { return false }                         // 规则 3
            if !context.iconReady(key) { return false }                               // 图标没下到不显示
            return true
        }
        if eligible.isEmpty { return nil }                                            // 规则 5

        // 规则 4：主卡 = 第一个「连续未点 < 5 次」的；全部轮满则从头再来
        let primaryKey = eligible.first { (state.misses[$0] ?? 0) < familyRotationThreshold } ?? eligible[0]
        let rest = eligible.filter { $0 != primaryKey }

        func entry(_ k: String, primary: Bool) -> FamilyEntry? {
            guard let p = registry.products[k], let link = FamilyLink.url(host: context.host, hostPlatform: host.platform, target: p, uiLanguage: context.uiLanguage) else { return nil }
            var pitch: String? = nil
            if primary, let t = host.candidates.first(where: { $0.key == k })?.pitch?[langClass], !t.isEmpty { pitch = t }
            return FamilyEntry(key: k, name: p.localizedName(context.uiLanguage), tagline: p.localizedTagline(context.uiLanguage), pitch: pitch,
                               iconURL: URL(string: p.icon), link: link, isPrimary: primary)
        }
        guard let main = entry(primaryKey, primary: true) else { return nil }
        return FamilyPick(host: context.host, position: host.position, primary: main, others: rest.compactMap { entry($0, primary: false) })
    }

    /// 设置页打开一次且展示了主卡：主卡未点次数 +1。若全员轮满，下一次先清零重新来。
    public static func recordImpression(of pick: FamilyPick, state: inout FamilyState, eligibleKeys: [String]? = nil) {
        let keys = eligibleKeys ?? pick.all.map(\.key)
        if keys.allSatisfy({ (state.misses[$0] ?? 0) >= familyRotationThreshold }) {
            for k in keys { state.misses[k] = 0 }
        }
        state.misses[pick.primary.key, default: 0] += 1
    }

    public static func recordClick(key: String, state: inout FamilyState) { state.misses[key] = 0 }
    public static func dismiss(key: String, state: inout FamilyState) { state.dismissed.insert(key) }

    static func isActive(_ c: FamilyCampaign, now: Date) -> Bool {
        let f = DateFormatter(); f.calendar = Calendar(identifier: .gregorian); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "yyyy-MM-dd"
        guard let until = f.date(from: c.until) else { return false }
        if now >= until.addingTimeInterval(86_400) { return false }
        if let from = c.from, let d = f.date(from: from), now < d { return false }
        return true
    }
}

public enum FamilyLink {
    /// 设计第三节 4：商店链接带 `pt=128474688&ct=<宿主>-app&mt=8`，官网链接带 `utm_source=<宿主>&utm_medium=app&utm_campaign=family`
    /// ios / mas 宿主一律商店链接；mac 宿主指向 iOS 产品时用商店链接，其余指向官网。
    public static func url(host: String, hostPlatform: FamilyPlatform, target: FamilyProduct, uiLanguage: String) -> URL? {
        let useStore = hostPlatform != .mac || target.platform == .ios
        if useStore {
            guard let id = target.storeId, !id.isEmpty else { return nil }
            // iPhone / MAS 宿主：简体中文界面走 /cn/app/（直进中国区商店页），其余走无区域前缀
            let region = hostPlatform != .mac && familyIsSimplifiedChinese(uiLanguage) ? "/cn" : ""
            return URL(string: "https://apps.apple.com\(region)/app/id\(id)?pt=128474688&ct=\(host)-app&mt=8")
        }
        let cls = familyLanguageClass(uiLanguage)
        guard let base = target.site[cls] ?? target.site["en"], var c = URLComponents(string: base) else { return nil }
        var q = c.queryItems ?? []
        q += [URLQueryItem(name: "utm_source", value: host), URLQueryItem(name: "utm_medium", value: "app"), URLQueryItem(name: "utm_campaign", value: "family")]
        c.queryItems = q
        return c.url
    }
}
