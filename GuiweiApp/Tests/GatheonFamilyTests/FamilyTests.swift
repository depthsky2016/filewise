// 按原样拷自 40-内部工具/gatheon-growth-kit/Family/Tests/GatheonFamilyTests/FamilyTests.swift（真源在 monorepo 私有仓库，本产品开源，故不用路径依赖）。
// 同步日期 2026-11-29（growth-kit 提交 b268baf）。改动一律先改真源再重新拷，不在此处改。
import XCTest
@testable import GatheonFamily

private struct Installed: FamilyInstallChecker {
    var bundleIds: Set<String>
    func isInstalled(_ p: FamilyProduct) -> Bool { !bundleIds.isDisjoint(with: p.bundleIds) }
}

final class FamilyTests: XCTestCase {
    // MARK: 夹具
    func product(_ platform: FamilyPlatform, name: String, store: String? = nil, bundle: [String] = [], languages: [String]? = nil,
                 excl: [String] = [], onSale: Bool = true, site: String? = nil) -> FamilyProduct {
        FamilyProduct(platform: platform, onSale: onSale, name: ["zh": name, "en": name + "-en"], tagline: ["zh": "句", "en": "line"],
                      icon: "https://gatheon.com/family/icons/x.png", storeId: store,
                      site: site.map { ["zh": $0, "en": $0 + "en/"] } ?? [:], bundleIds: bundle, languages: languages, regionsExclude: excl)
    }

    var registry: FamilyRegistry {
        FamilyRegistry(products: [
            "zapthen": product(.mac, name: "Z", bundle: ["z"], site: "https://zapthen.com/"),
            "voice": product(.mac, name: "声", bundle: ["v"], site: "https://voiceinput.app/"),
            "voice-ios": product(.ios, name: "声键盘", store: "111"),
            "shotbox": product(.mac, name: "S", bundle: ["s"], site: "https://box.gatheon.com/"),
            "enonly": product(.mac, name: "EnOnly", bundle: ["l"], languages: ["en"], site: "https://example.com/"),
            "mind": product(.ios, name: "象", store: "222", excl: ["CN"]),
            "old": product(.mac, name: "旧", onSale: false, site: "https://old.example/"),
            "pot": product(.ios, name: "盆", store: "333"),
        ], hosts: [
            "zapthen": FamilyHost(platform: .mac, position: "top", candidates: [.init(key: "voice", weight: 50), .init(key: "shotbox", weight: 30), .init(key: "enonly", weight: 20)]),
            "pot": FamilyHost(platform: .ios, position: "top", candidates: [.init(key: "mind", weight: 50), .init(key: "voice-ios", weight: 30), .init(key: "shotbox", weight: 20)]),
            "off": FamilyHost(platform: .mac, enabled: false, candidates: [.init(key: "voice", weight: 1)]),
        ])
    }

    /// iPhone 宿主（pot）默认用英文界面：简体中文界面会隐藏排除 CN 的产品（mind），见 testRule1_simplifiedChineseUiHidesCnExcludedOnIosHost
    func ctx(_ host: String = "zapthen", lang: String? = nil, region: String? = nil, now: Date = Date()) -> FamilyContext {
        FamilyContext(host: host, uiLanguage: lang ?? (host == "pot" ? "en" : "zh-Hans"), region: region, now: now)
    }
    func pick(_ c: FamilyContext, installed: Set<String> = [], state: FamilyState = FamilyState(), reg: FamilyRegistry? = nil) -> FamilyPick? {
        FamilyPicker.pick(registry: reg ?? registry, context: c, installed: Installed(bundleIds: installed), state: state)
    }

    // MARK: 规则 1：去掉自己 / 平台装不了 / 语言地区不该出现
    func testRule1_excludesSelfAndOrdersByWeight() {
        var reg = registry
        reg.hosts["zapthen"]!.candidates.append(.init(key: "zapthen", weight: 99))
        let p = pick(ctx(), reg: reg)!
        XCTAssertEqual(p.primary.key, "voice")
        XCTAssertFalse(p.all.map(\.key).contains("zapthen"))
    }
    func testRule1_enOnlyNeverInChinese_butShownInEnglish() {
        let zh = pick(ctx(lang: "zh-Hans"))!.all.map(\.key)
        XCTAssertFalse(zh.contains("enonly"))
        XCTAssertFalse(pick(ctx(lang: "zh-Hant"))!.all.map(\.key).contains("enonly"))
        XCTAssertTrue(pick(ctx(lang: "en"))!.all.map(\.key).contains("enonly"))
        XCTAssertTrue(pick(ctx(lang: "ja"))!.all.map(\.key).contains("enonly"))
    }
    func testRule1_iosHostOnlyStoreProducts() {
        let p = pick(ctx("pot"))!
        XCTAssertEqual(p.all.map(\.key), ["mind", "voice-ios"])      // shotbox 无 store_id，被去掉
        XCTAssertTrue(p.all.allSatisfy { $0.link.host == "apps.apple.com" })
    }
    func testRule1_regionExcluded() {
        XCTAssertEqual(pick(ctx("pot", region: "CN"))!.primary.key, "voice-ios")
        XCTAssertEqual(pick(ctx("pot", region: "US"))!.primary.key, "mind")
        XCTAssertEqual(pick(ctx("pot", region: nil))!.primary.key, "mind")
    }
    func testRule1_simplifiedChineseUiHidesCnExcludedOnIosHost() {
        XCTAssertEqual(pick(ctx("pot", lang: "zh-Hans", region: nil))!.primary.key, "voice-ios")   // mind 排除 CN，简中界面不展示（即使区域未知）
        XCTAssertEqual(pick(ctx("pot", lang: "en", region: nil))!.primary.key, "mind")
        XCTAssertEqual(pick(ctx("pot", lang: "zh-Hant", region: nil))!.primary.key, "mind")
    }
    func testRule1_notOnSaleAndDisabledHostAndUnknownHost() {
        var reg = registry
        reg.hosts["zapthen"]!.candidates.insert(.init(key: "old", weight: 100), at: 0)
        XCTAssertFalse(pick(ctx(), reg: reg)!.all.map(\.key).contains("old"))
        XCTAssertNil(pick(ctx("off")))
        XCTAssertNil(pick(ctx("nobody")))
    }

    // MARK: 规则 2：已装
    func testRule2_installedRemoved() {
        let p = pick(ctx(), installed: ["v"])!
        XCTAssertEqual(p.primary.key, "shotbox")
        XCTAssertFalse(p.all.map(\.key).contains("voice"))
    }

    // MARK: 规则 3：不再显示
    func testRule3_dismissed() {
        var st = FamilyState(); FamilyPicker.dismiss(key: "voice", state: &st)
        XCTAssertEqual(pick(ctx(), state: st)!.primary.key, "shotbox")
    }

    // MARK: 规则 5：一款不剩 → nil
    func testRule5_nothingLeft() {
        XCTAssertNil(pick(ctx(), installed: ["v", "s", "l"]))
        var st = FamilyState(dismissed: ["voice", "shotbox"])
        st.dismissed.insert("enonly")
        XCTAssertNil(pick(ctx(), state: st))
    }

    // MARK: 规则 4：主卡 5 次未点轮换
    func testRule4_rotationAfterFiveMisses() {
        var st = FamilyState()
        for i in 1...5 {
            let p = pick(ctx(lang: "en"), state: st)!
            XCTAssertEqual(p.primary.key, "voice", "第 \(i) 次仍是第一名")
            FamilyPicker.recordImpression(of: p, state: &st)
        }
        XCTAssertEqual(st.misses["voice"], 5)
        let p6 = pick(ctx(lang: "en"), state: st)!
        XCTAssertEqual(p6.primary.key, "shotbox", "第 6 次轮到下一名")
        XCTAssertEqual(p6.others.map(\.key), ["voice", "enonly"].filter { $0 != "shotbox" })
    }
    func testRule4_clickResetsMisses() {
        var st = FamilyState(misses: ["voice": 4])
        FamilyPicker.recordClick(key: "voice", state: &st)
        XCTAssertEqual(st.misses["voice"], 0)
        XCTAssertEqual(pick(ctx(), state: st)!.primary.key, "voice")
    }
    func testRule4_allRotatedStartsOver() {
        var st = FamilyState(misses: ["voice": 5, "shotbox": 5])   // 中文界面只剩这两款
        let p = pick(ctx(), state: st)!
        XCTAssertEqual(p.primary.key, "voice")
        FamilyPicker.recordImpression(of: p, state: &st)
        XCTAssertEqual(st.misses["voice"], 1)
        XCTAssertEqual(st.misses["shotbox"], 0)
    }
    func testCampaignPinsTargetOnTopWithinWindow() {
        var reg = registry
        reg.campaigns = [FamilyCampaign(target: "mind", from: "2026-12-01", until: "2026-12-14")]
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm"; f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        let inside = f.date(from: "2026-12-14 20:00")!, outside = f.date(from: "2026-12-15 08:00")!, before = f.date(from: "2026-11-30 12:00")!
        XCTAssertEqual(pick(ctx("pot", now: inside), reg: reg)!.primary.key, "mind")
        XCTAssertEqual(pick(ctx("pot", now: outside), reg: reg)!.primary.key, "mind")    // 本来就是第一名
        reg.campaigns = [FamilyCampaign(target: "voice-ios", until: "2026-12-14")]
        XCTAssertEqual(pick(ctx("pot", now: inside), reg: reg)!.primary.key, "voice-ios")
        XCTAssertEqual(pick(ctx("pot", now: outside), reg: reg)!.primary.key, "mind")
        reg.campaigns = [FamilyCampaign(target: "voice-ios", from: "2026-12-01", until: "2026-12-14")]
        XCTAssertEqual(pick(ctx("pot", now: before), reg: reg)!.primary.key, "mind")
    }
    func testIconNotReadyDropsThatProduct() {
        let c = FamilyContext(host: "zapthen", uiLanguage: "zh-Hans", iconReady: { $0 != "voice" })
        XCTAssertEqual(pick(c)!.primary.key, "shotbox")
    }

    // MARK: 链接参数（设计第三节 4）
    func testLinks() {
        let reg = registry
        let site = FamilyLink.url(host: "zapthen", hostPlatform: .mac, target: reg.products["voice"]!, uiLanguage: "en")!.absoluteString
        XCTAssertEqual(site, "https://voiceinput.app/en/?utm_source=zapthen&utm_medium=app&utm_campaign=family")
        let zh = FamilyLink.url(host: "zapthen", hostPlatform: .mac, target: reg.products["voice"]!, uiLanguage: "zh-Hans")!.absoluteString
        XCTAssertEqual(zh, "https://voiceinput.app/?utm_source=zapthen&utm_medium=app&utm_campaign=family")
        let store = FamilyLink.url(host: "zapthen", hostPlatform: .mac, target: reg.products["voice-ios"]!, uiLanguage: "en")!.absoluteString
        XCTAssertEqual(store, "https://apps.apple.com/app/id111?pt=128474688&ct=zapthen-app&mt=8")
        let ios = FamilyLink.url(host: "pot", hostPlatform: .ios, target: reg.products["mind"]!, uiLanguage: "zh-Hans")!.absoluteString
        XCTAssertEqual(ios, "https://apps.apple.com/cn/app/id222?pt=128474688&ct=pot-app&mt=8")          // iPhone 宿主 + 简体中文 → /cn/
        let iosEn = FamilyLink.url(host: "pot", hostPlatform: .ios, target: reg.products["mind"]!, uiLanguage: "en")!.absoluteString
        XCTAssertEqual(iosEn, "https://apps.apple.com/app/id222?pt=128474688&ct=pot-app&mt=8")
        let iosHant = FamilyLink.url(host: "pot", hostPlatform: .ios, target: reg.products["mind"]!, uiLanguage: "zh-Hant")!.absoluteString
        XCTAssertEqual(iosHant, "https://apps.apple.com/app/id222?pt=128474688&ct=pot-app&mt=8")       // 繁体不走 /cn/
        XCTAssertNil(FamilyLink.url(host: "pot", hostPlatform: .ios, target: reg.products["shotbox"]!, uiLanguage: "en"))
    }
    func testLocalizedNameFallback() {
        let p = product(.mac, name: "声")
        XCTAssertEqual(p.localizedName("zh-Hant"), "声")
        XCTAssertEqual(p.localizedName("fr"), "声-en")
    }

    // MARK: 取表：每天至多一次 / 缓存 / 随包兜底 / 坏数据不覆盖
    func tmp() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("family-\(UUID().uuidString)") }
    var json: Data { try! JSONEncoder().encode(registry) }

    func testLoaderFallsBackToBundledThenCache() async throws {
        let dir = tmp(), t = LockedBox(Date(timeIntervalSince1970: 1_000_000))
        let calls = LockedBox(0)
        let l = FamilyRegistryLoader(directory: dir, bundled: json, now: { t.value }, fetch: { _ in calls.value += 1; throw URLError(.notConnectedToInternet) })
        XCTAssertNotNil(l.current())                                    // 随包
        let did = await l.refreshIfNeeded()
        XCTAssertTrue(did); XCTAssertEqual(calls.value, 1)
        XCTAssertNotNil(l.current())                                    // 取失败仍可用随包
        let again = await l.refreshIfNeeded()
        XCTAssertFalse(again); XCTAssertEqual(calls.value, 1)           // 失败也算一次，当天不重试
        t.value = t.value.addingTimeInterval(24 * 3600 + 1)
        let next = await l.refreshIfNeeded()
        XCTAssertTrue(next); XCTAssertEqual(calls.value, 2)             // 满一天再取
    }
    func testLoaderCachesFetchedAndPrefersItOverBundled() async throws {
        let dir = tmp()
        var newer = registry; newer.updated = "NEW"
        let data = try JSONEncoder().encode(newer)
        let l = FamilyRegistryLoader(directory: dir, bundled: json, fetch: { _ in data })
        XCTAssertEqual(l.current()?.updated, "")
        _ = await l.refreshIfNeeded()
        XCTAssertEqual(l.current()?.updated, "NEW")
        // 换一个 loader 实例（模拟下次启动）仍读缓存
        let l2 = FamilyRegistryLoader(directory: dir, bundled: json, fetch: { _ in throw URLError(.timedOut) })
        XCTAssertEqual(l2.current()?.updated, "NEW")
    }
    func testLoaderIgnoresGarbage() async {
        let dir = tmp()
        let l = FamilyRegistryLoader(directory: dir, bundled: json, fetch: { _ in Data("<html>".utf8) })
        _ = await l.refreshIfNeeded()
        XCTAssertEqual(l.current()?.products.count, registry.products.count)
    }
    func testNoBundledNoCacheIsNil() {
        XCTAssertNil(FamilyRegistryLoader(directory: tmp(), bundled: nil).current())
    }
    // MARK: 主卡专用句 pitch（文案 v2）
    func registryWithPitch() -> FamilyRegistry {
        var reg = registry
        reg.hosts["zapthen"]!.candidates[0].pitch = ["zh": "专用句", "en": "pitch-en"]   // voice
        return reg
    }
    func testPitch_primaryUsesPitchWhenPairHasIt() {
        let zh = pick(ctx(lang: "zh-Hans"), reg: registryWithPitch())!
        XCTAssertEqual(zh.primary.key, "voice")
        XCTAssertEqual(zh.primary.cardLine, "专用句")
        XCTAssertEqual(pick(ctx(lang: "zh-Hant"), reg: registryWithPitch())!.primary.cardLine, "专用句")   // 繁体取 zh
        XCTAssertEqual(pick(ctx(lang: "ja"), reg: registryWithPitch())!.primary.cardLine, "pitch-en")     // 其余取 en
    }
    func testPitch_fallsBackToTaglineWhenNoPitch() {
        // 没有 pitch 字段
        XCTAssertEqual(pick(ctx(lang: "zh-Hans"))!.primary.cardLine, "句")
        // 只有 en、当前是中文界面：不拿英文顶替，退回列表句
        var reg = registry
        reg.hosts["zapthen"]!.candidates[0].pitch = ["en": "only-en"]
        XCTAssertEqual(pick(ctx(lang: "zh-Hans"), reg: reg)!.primary.cardLine, "句")
        // 主卡轮换到没有 pitch 的候选（voice 连续未点 5 次 → shotbox 做主卡）
        var st = FamilyState(); st.misses["voice"] = familyRotationThreshold
        let rotated = pick(ctx(lang: "zh-Hans"), state: st, reg: registryWithPitch())!
        XCTAssertEqual(rotated.primary.key, "shotbox")
        XCTAssertEqual(rotated.primary.cardLine, "句")
    }
    func testPitch_listAlwaysUsesTagline() {
        var reg = registryWithPitch()
        reg.hosts["zapthen"]!.candidates[1].pitch = ["zh": "别的专用句", "en": "other-pitch"]   // shotbox 也有 pitch，但它在列表里
        let p = pick(ctx(lang: "zh-Hans"), reg: reg)!
        XCTAssertEqual(p.primary.cardLine, "专用句")
        XCTAssertFalse(p.others.isEmpty)
        for e in p.others { XCTAssertNil(e.pitch); XCTAssertEqual(e.cardLine, "句"); XCTAssertEqual(e.cardLine, e.tagline) }
        XCTAssertEqual(p.primary.tagline, "句")   // 主卡的列表句字段本身也不被替换
    }
    func testPitchDecodesFromSiteShapeAndOldClientsIgnoreIt() throws {
        let raw = """
        {"version":1,"updated":"x","products":{"a":{"platform":"mac","name":{"en":"A"},"tagline":{"en":"t"},"icon":"https://x/a.png","site":{"en":"https://a/"}}},"hosts":{"h":{"platform":"mac","position":"top","enabled":true,"candidates":[{"key":"a","weight":1,"pitch":{"zh":"中","en":"en"}}]}},"campaigns":[]}
        """
        let r = try FamilyRegistry.decode(Data(raw.utf8))
        XCTAssertEqual(r.hosts["h"]?.candidates[0].pitch?["zh"], "中")
    }
    func testDecodesRealSiteShape() throws {
        let raw = """
        {"version":1,"updated":"x","products":{"a":{"platform":"mac","on_sale":true,"paid":false,"name":{"en":"A"},"tagline":{"en":"t"},"icon":"https://x/a.png","store_id":null,"site":{"en":"https://a/"},"bundle_ids":["b"],"url_scheme":null,"languages":["en"],"regions_exclude":["CN"]}},"hosts":{"a":{"platform":"mac","position":"top","enabled":true,"candidates":[{"key":"a","weight":1}]}},"campaigns":[]}
        """
        let r = try FamilyRegistry.decode(Data(raw.utf8))
        XCTAssertEqual(r.products["a"]?.languages, ["en"]); XCTAssertEqual(r.products["a"]?.regionsExclude, ["CN"])
    }
}

final class LockedBox<T>: @unchecked Sendable {
    private let l = NSLock(); private var v: T
    init(_ v: T) { self.v = v }
    var value: T { get { l.lock(); defer { l.unlock() }; return v } set { l.lock(); v = newValue; l.unlock() } }
}
