import Foundation
import ImageIO
import FilewiseCore

// 场景识别：文件是某个瞬间的残留。识别瞬间，不分类。
// 命门——置信度挂「可验证硬信号」(正则/扩展名/元数据命中)，不挂模型自评。
// 每个场景拆「改名(稳赢)」与「归位(谨慎)」两个独立判定。

enum ScenarioKind: String, Sendable {
    case invoice, payment, bankStatement, travel, paper, screenshot, idDoc, installer, contract, document, unknown
    var label: String {
        switch self {
        case .invoice: L("报销发票"); case .payment: L("付款凭证"); case .bankStatement: L("银行对账单")
        case .travel: L("行程单"); case .paper: L("学术论文"); case .screenshot: L("截图")
        case .idDoc: L("证件"); case .installer: L("安装包"); case .contract: L("合同协议"); case .document: L("文档"); case .unknown: L("文件")
        }
    }
    var icon: String {
        switch self {
        case .invoice: "doc.text.below.ecg"; case .payment: "creditcard"; case .bankStatement: "building.columns"
        case .travel: "airplane"; case .paper: "doc.richtext"; case .screenshot: "camera.viewfinder"
        case .idDoc: "person.text.rectangle"; case .installer: "shippingbox"; case .contract: "signature"; case .document: "doc.text"; case .unknown: "doc"
        }
    }
}

struct ScenarioMatch: Sendable {
    enum Conf: String, Sendable { case high, medium, low }
    var kind: ScenarioKind = .unknown
    var conf: Conf = .low
    var recognized: String = ""      // 「它认出了什么」——给用户看的人话
    var base: String = ""            // 文件名主体（不含日期/扩展名）
    var datePrefix: String = ""      // YYYY-MM-DD / YYYY-MM / 空
    var folderHint: String? = nil    // 建议归宿（相对当前目录，可嵌套）
    var bucketKeywords: [String] = []// 用于优先复用用户既有目录轴
    var sensitive: Bool = false      // 证件/敏感：打「仅本地」徽标、命名不写敏感号
    var renameReady: Bool = false    // 改名可给（稳赢场景 true）
    var filingReady: Bool = false    // 归位可给（高置信才 true）
    var note: String = ""
    var hit: Bool { kind != .unknown }
    // 确定性硬信号命中数（正则/关键词/扩展名/元数据/文件名特征），不含模型输出
    var signalStrength: Int = 0
    // 模型填的槽是否过了 grounding；没用模型槽则恒 true
    var groundedSlot: Bool = true
}

// 正则小工具
enum Rx {
    static func groups(_ pattern: String, _ text: String, opts: NSRegularExpression.Options = [.caseInsensitive]) -> [String]? {
        guard let re = try? NSRegularExpression(pattern: pattern, options: opts) else { return nil }
        let r = NSRange(text.startIndex..., in: text)
        guard let m = re.firstMatch(in: text, options: [], range: r) else { return nil }
        var out: [String] = []
        for i in 0..<m.numberOfRanges {
            if let rg = Range(m.range(at: i), in: text) { out.append(String(text[rg])) } else { out.append("") }
        }
        return out
    }
    static func wholeMatch(_ pattern: String, _ text: String) -> String? { groups(pattern, text)?.first }  // group 0（整段）
    static func has(_ pattern: String, _ text: String) -> Bool { wholeMatch(pattern, text) != nil }
    static func any(_ words: [String], _ text: String) -> Bool { words.contains { text.range(of: $0, options: .caseInsensitive) != nil } }
    // 全部匹配的第 group 个捕获组（按出现顺序）——用于抽多个同类字段（如发票的购/销两个公司名）
    static func allGroups(_ pattern: String, _ text: String, group: Int = 1, opts: NSRegularExpression.Options = [.caseInsensitive]) -> [String] {
        guard let re = try? NSRegularExpression(pattern: pattern, options: opts) else { return [] }
        let r = NSRange(text.startIndex..., in: text)
        return re.matches(in: text, options: [], range: r).compactMap { m in
            m.numberOfRanges > group ? Range(m.range(at: group), in: text).map { String(text[$0]) } : nil
        }
    }
    // 全部匹配的全部捕获组——第一个候选不合法（2 月 30 日 / 月份 32）时还能看下一个，用于日期候选扫描
    static func allMatches(_ pattern: String, _ text: String, opts: NSRegularExpression.Options = [.caseInsensitive]) -> [[String]] {
        guard let re = try? NSRegularExpression(pattern: pattern, options: opts) else { return [] }
        let r = NSRange(text.startIndex..., in: text)
        return re.matches(in: text, options: [], range: r).map { m in
            (0..<m.numberOfRanges).map { i in Range(m.range(at: i), in: text).map { String(text[$0]) } ?? "" }
        }
    }
    // 英文关键词一律走词边界。any() 是裸子串匹配：Paid 会被 Unpaid 命中、Total 会被 Subtotal 命中、
    // NDA 会被 Nada 命中——英文票面词必须 \b 包裹才不吃掉不该吃的。
    // 约定：传进来的每个 pattern 必须以词字符结尾（收尾的 \b 挂在它后面），别把可选标点写进 pattern。
    static func anyWord(_ patterns: [String], _ text: String) -> Bool {
        has("\\b(?:" + patterns.joined(separator: "|") + ")\\b", text)
    }
}

enum ScenarioDetector {
    // 日期抽取结果。guessed = 「06/03 到底是 6 月 3 日还是 3 月 6 日」两读都成立、只能按界面语言猜的那一格。
    // 调用方不该把猜来的日期当硬信号计分（文件名里一个错日期比没日期危害大得多）。
    struct DateHit: Sendable, Equatable {
        var iso: String = ""
        var guessed: Bool = false
        var isEmpty: Bool { iso.isEmpty }
    }

    /// 纯数字日期的默认读法：en → 美式 M/D/Y，其余 → D/M/Y。只在两个数都 ≤12（真歧义）时才用得上。
    static var prefersMonthFirst: Bool { Loc.shared.language == "en" }

    // 抽业务日期 → YYYY-MM-DD。优先「关键词就近」的日期（开票日期/出发等），否则退回第一个合理日期。
    static func contentDate(_ text: String, near keywords: [String] = []) -> String {
        contentDateHit(text, near: keywords).iso
    }
    /// 带歧义标记的版本。monthFirst 传 nil = 跟界面语言（测试可显式指定，免依赖运行环境）。
    static func contentDateHit(_ text: String, near keywords: [String] = [], monthFirst: Bool? = nil) -> DateHit {
        let mf = monthFirst ?? prefersMonthFirst
        for kw in keywords {
            if let h = matchDateHit("\(kw)[^0-9]{0,10}", text, monthFirst: mf) { return h }
        }
        return matchDateHit("", text, monthFirst: mf) ?? DateHit()
    }
    // 顺序即优先级，也是「中文零回归」的保证：原有 ISO 式（年在最前）命中就原样返回，
    // 新补的英文写法只在原式一无所获时才试 —— 旧版能抽到日期的文本，结果逐字不变。
    private static func matchDateHit(_ prefix: String, _ text: String, monthFirst: Bool) -> DateHit? {
        if let g = Rx.groups("\(prefix)(20\\d{2})[-/.年](\\d{1,2})[-/.月](\\d{1,2})", text), g.count >= 4,   // loc:keep
           let iso = validISO(g[1], g[2], g[3]) { return DateHit(iso: iso) }
        if let h = matchMonthNameDate(prefix, text) { return h }
        return matchNumericDate(prefix, text, monthFirst: monthFirst)
    }

    // 月份名（含缩写与 Sept），大小写不敏感。\b 是命门：没有它 "Mar" 会从 "Marketing" 里咬出三月。
    private static let monthNameRx =
        "(?:Jan(?:uary)?|Feb(?:ruary)?|Mar(?:ch)?|Apr(?:il)?|May|Jun(?:e)?|Jul(?:y)?|Aug(?:ust)?|Sept?(?:ember)?|Oct(?:ober)?|Nov(?:ember)?|Dec(?:ember)?)"
    private static let monthIndexTable: [String: Int] = [
        "jan": 1, "feb": 2, "mar": 3, "apr": 4, "may": 5, "jun": 6,
        "jul": 7, "aug": 8, "sep": 9, "oct": 10, "nov": 11, "dec": 12,
    ]
    private static func monthIndex(_ raw: String) -> Int? { monthIndexTable[String(raw.lowercased().prefix(3))] }

    // June 18, 2026 / Jun 18 2026 / 18 June 2026 / 18 Jun 26。
    // 日与年之间必须有分隔符，否则「May 2026」会被读成「5 月 20 日 26 年」。
    private static func matchMonthNameDate(_ prefix: String, _ text: String) -> DateHit? {
        // 两种写法合成一条正则（而不是先后各扫一遍），命中的才是「文中最靠前」的那个日期——
        // 与改动前「退回第一个合理日期」的语义一致，不会因为我先扫了哪种写法而改变答案。
        let pat = "\(prefix)(?:\\b(\(monthNameRx))\\.?\\s+(\\d{1,2})(?:st|nd|rd|th)?\\s*(?:,\\s*|\\s+)(\\d{4}|\\d{2})"
            + "|\\b(\\d{1,2})(?:st|nd|rd|th)?\\s+(\(monthNameRx))\\.?,?\\s+(\\d{4}|\\d{2}))(?![0-9])"
        for g in Rx.allMatches(pat, text) where g.count >= 7 {
            let monthLeads = !g[1].isEmpty
            guard let mi = monthIndex(monthLeads ? g[1] : g[5]) else { continue }
            if let iso = validISO(year4(monthLeads ? g[3] : g[6]), "\(mi)", monthLeads ? g[2] : g[4]) { return DateHit(iso: iso) }
        }
        return nil
    }

    // 06/18/2026 · 6/18/26 · 18-06-2026 · 06.18.2026。分隔符用反向引用锁死，"06/18.2026" 这种混写不认。
    // 两数中有一个 >12 → 唯一解直接定；两个都 ≤12 → 按界面语言猜，并把 guessed 标出来让调用方降权。
    private static func matchNumericDate(_ prefix: String, _ text: String, monthFirst: Bool) -> DateHit? {
        let pat = "\(prefix)(?<![0-9])(\\d{1,2})([-/.])(\\d{1,2})\\2(\\d{4}|\\d{2})(?![0-9])"
        for g in Rx.allMatches(pat, text) where g.count >= 5 {
            // 点分隔 + 两位年 = 版本号的形状（semver 10.4.26 / 1.2.26），不是日期。
            // 需求里的两位年例子是 6/18/26（斜杠），点分写法一律要求四位年——精度优先于召回。
            if g[2] == ".", g[4].count == 2 { continue }
            guard let a = Int(g[1]), let b = Int(g[3]) else { continue }
            var month = 0, day = 0, guessed = false
            if a > 12 && b > 12 { continue }                                  // 两边都不可能是月份 → 不是日期
            else if a > 12 { day = a; month = b; guessed = g[4].count == 2 }  // 两位年时 26-06-18 也可能是 YY-MM-DD
            else if b > 12 { month = a; day = b }
            else { month = monthFirst ? a : b; day = monthFirst ? b : a; guessed = true }
            if let iso = validISO(year4(g[4]), "\(month)", "\(day)") { return DateHit(iso: iso, guessed: guessed) }
        }
        return nil
    }
    private static func year4(_ y: String) -> String { y.count == 2 ? "20" + y : y }

    private static func validISO(_ y: String, _ m: String, _ d: String) -> String? {
        guard let yi = Int(y), let mi = Int(m), let di = Int(d) else { return nil }
        let ceiling = Calendar.current.component(.year, from: Date()) + 1
        guard yi >= 2000, yi <= ceiling, (1...12).contains(mi) else { return nil }
        var c = DateComponents(); c.year = yi; c.month = mi; c.day = di
        let cal = Calendar(identifier: .gregorian)
        guard let date = cal.date(from: c) else { return nil }
        let back = cal.dateComponents([.year, .month, .day], from: date)   // 往返校验，剔除 2 月 30 日等
        guard back.year == yi, back.month == mi, back.day == di else { return nil }
        return "\(yi)-\(pad(mi))-\(pad(di))"
    }
    // 期粒度 YYYY-MM（对账单/季报）——要求月份分隔符存在，避免把"2025-3 million"当日期
    static func contentMonth(_ text: String, near keywords: [String] = []) -> String {
        for kw in keywords + [""] {
            if let g = Rx.groups("\(kw)[^0-9]{0,10}(20\\d{2})[-/.年](\\d{1,2})[-/.月]", text), g.count >= 3,   // loc:keep
               let yi = Int(g[1]), let mi = Int(g[2]), (1...12).contains(mi),
               yi >= 2000, yi <= Calendar.current.component(.year, from: Date()) + 1 {
                return "\(yi)-\(pad(mi))"
            }
        }
        // 英文对账单写「Statement Period: June 1, 2026 - June 30, 2026」，上面那套（年在最前）一条都抓不到。
        // 只在上面全空时兜底，且只认无歧义的日期——猜来的 M/D 会把 3 月写成 4 月，期粒度上更看不出错。
        let hit = contentDateHit(text, near: keywords)
        if !hit.guessed, hit.iso.count >= 7 { return String(hit.iso.prefix(7)) }
        return ""
    }
    static func pad(_ n: Int) -> String { n < 10 ? "0\(n)" : "\(n)" }

    // 票面一个币种标记都没有时的兜底。英文收据常常只写数字（"Total Due 42.00"），一律标 ¥ 是明确的错。
    static var fallbackCurrency: String { Loc.shared.language == "en" ? "$" : "¥" }
    // 推断币种：人民币标记优先（与改动前一致：有 ¥/元 就一定是 ¥），其次 $ / € / £，全无标记才看界面语言
    static func inferCurrency(_ text: String) -> String {
        if Rx.has("(¥|￥|CNY|RMB|人民币|元)", text) { return "¥" }   // loc:keep
        if Rx.has("(\\$|\\bUSD\\b|美元)", text) { return "$" }   // loc:keep
        if Rx.has("(€|\\bEUR\\b|欧元)", text) { return "€" }   // loc:keep
        if Rx.has("(£|\\bGBP\\b|英镑)", text) { return "£" }   // loc:keep
        // 票面本身是中文的（支付宝/微信截图常常只写数字）→ 仍按 ¥，不跟界面语言走：
        // 文件的语言比界面语言更能说明它的币种，中文用户切英文界面也不该让中文票据变成 $。
        if Rx.has("[\\u4e00-\\u9fa5]", text) { return "¥" }
        return fallbackCurrency
    }
    static func sym(_ raw: String, _ text: String) -> String {
        switch raw.uppercased() {
        case "$", "USD", "美元": return "$"   // loc:keep
        case "€", "EUR", "欧元": return "€"   // loc:keep
        case "£", "GBP", "英镑": return "£"   // loc:keep
        case "¥", "￥", "CNY", "RMB", "元": return "¥"   // loc:keep
        default: return inferCurrency(text)
        }
    }
    // 英文票面的「总额」锚词——全是多词短语，中文票面不可能出现，所以放在中文锚词之前也不会改中文的判定。
    // 排在前面是必须的：老锚词里那个裸 Total 会被 Subtotal 命中（小计冒充总额），有 Total Due 时必须它说了算。
    // 锚词到数字之间允许 40 个非数字字符：英文票面是表格排版，"Total Due" 与金额之间常有二三十个空格
    // （中文锚词那条仍是 {0,8}，因为中文票面是紧挨着的）。中间不许出现数字，才是真正的护栏。
    private static let enTotalAnchor =
        "\\b(?:Total\\s+Due|Amount\\s+Due|Balance\\s+Due|Grand\\s+Total|Order\\s+Total|Total\\s+Amount|Amount\\s+Paid|Total\\s+Paid)\\b[^0-9]{0,40}"
    // 抽金额 → 「¥1280.00 / $144」式（优先合计/总计附近，去千分位，保真币种）
    static func amount(_ text: String) -> String {
        let near = "(?:价税合计|合计|总计|应付|实付|实收|金额|Total|Amount|Grand Total)[^0-9¥￥$]{0,8}"   // loc:keep
        let pats: [(String, Int, Int)] = [
            // 英文总额锚词：带符号的优先；不带符号则必须是两位小数，否则「Total items: 3」会被当成金额
            ("\(enTotalAnchor)([¥￥$€£])\\s?([0-9][0-9,]*\\.?[0-9]{0,2})", 1, 2),
            ("\(enTotalAnchor)([¥￥$€£]?)\\s?([0-9][0-9,]*\\.[0-9]{2})", 1, 2),
            ("\(near)([¥￥$]?)\\s?([0-9][0-9,]*\\.?[0-9]{0,2})", 1, 2),
            ("([¥￥$€£])\\s?([0-9][0-9,]*\\.?[0-9]{0,2})", 1, 2),
            ("([0-9][0-9,]*\\.[0-9]{2})\\s?(元|CNY|RMB|USD|美元|EUR|GBP|\\$|€|£)", 2, 1),   // loc:keep
        ]
        for (pat, symG, numG) in pats {
            guard let g = Rx.groups(pat, text), g.count > max(symG, numG) else { continue }
            // 欧式千分位 1.280,00 会被上面的正则读成 1.28（差 100 倍）。不支持就别猜——返回空。
            // 判据：抓到的数字后面还跟着「若干数字 + 逗号 + 正好两位小数」，那就是欧式写法（美式千分位后面是三位）。
            if Rx.has(NSRegularExpression.escapedPattern(for: g[numG]) + "[0-9]*,[0-9]{2}(?![0-9])", text) { return "" }
            var n = g[numG].replacingOccurrences(of: ",", with: "")
            if n.hasSuffix(".00") { n = String(n.dropLast(3)) }
            guard let v = Double(n), v > 0 else { continue }
            return "\(sym(g[symG], text))\(n)"
        }
        return ""
    }

    // ── 中国电子发票专用抽取（票面高度标准化，用确定性结构而非小模型）──
    // 公司名整体识别：名字以「有限公司/中心/酒店/…」收尾，且尾字后必须是非汉字（换行/纳税人号等），
    // 保证抓到完整名而非在「酒店」处截断。票面按「购买方在前、销售方在后」线性化，故第 2 个= 销售方。
    static let orgSuffixRx =
        "(?:有限公司|股份有限公司|有限责任公司|个体工商户|集团|中心|事务所|研究院|酒店|宾馆|饭店|超市|药房|门市部|经营部|服务部|商行|商店|公司|厂|店|社|行|部)"   // loc:keep
    static func invoiceOrgs(_ t: String) -> [String] {
        Rx.allGroups("([\\u4e00-\\u9fa5（）()A-Za-z]{2,30}?\(orgSuffixRx))(?![\\u4e00-\\u9fa5])", t)
    }
    // 全角数字/句点/冒号 → 半角。铁路电子客票整票用全角（票价：￥６５４．００、开票日期：２０２６年…），
    // 不归一化则金额/日期正则（含字面「20」、[0-9]）全部抓不到。CJK 不受影响。
    static func normDigits(_ s: String) -> String {
        var r = String.UnicodeScalarView()
        for ch in s.unicodeScalars {
            switch ch.value {
            case 0xFF10...0xFF19: r.append(Unicode.Scalar(ch.value - 0xFF10 + 0x30)!)   // ０-９→0-9
            case 0xFF0E: r.append(".")            // ．→.
            case 0xFF1A: r.append(":")            // ：→:
            case 0xFFE5: r.append("¥")            // ￥→¥
            default: r.append(ch)
            }
        }
        return String(r)
    }
    static func isTrain(_ t: String) -> Bool { t.contains("铁路电子客票") || t.contains("中国铁路") || t.contains("电子客票号") }   // loc:keep

    // 发票两方：(报销单位=购买方, 开票方=销售方)。第一性原理——不按公司后缀猜（餐厅/诊所/个体户/铁路无标准后缀会漏），
    // 也不锚「名称：」（PDFKit 常把 名称: 与值拆到不同行/顺序）。锚定最稳的不变量：商号 = 紧邻
    // 「统一社会信用代码/纳税人识别号」标签之前的一段以 CJK 开头的名字（购/销两方都有此结构，PDFKit 竖排下名字与
    // 该标签仍位置相邻；首字限 CJK 排除把 18 位税号值当名字）。文档序=购买方块在前、销售方块在后。
    // 实测 86 张真实发票(PDFKit 抽取)开票方 86/86。
    static func invoiceParties(_ t: String) -> (buyer: String, seller: String) {
        var names = Rx.allGroups("([\\u4e00-\\u9fa5][\\u4e00-\\u9fa5A-Za-z0-9（）()·&]{3,39})\\s*(?:统一社会信用代码|纳税人识别号)", t)   // loc:keep
        if names.count < 2 {   // 某方名字与税号被 PDFKit 拆散 → 退回「名称：」后跟
            let byLabel = Rx.allGroups("名称[：:]\\s*([\\u4e00-\\u9fa5][\\u4e00-\\u9fa5A-Za-z0-9（）()·&]{3,39})", t)   // loc:keep
            if byLabel.count > names.count { names = byLabel }
        }
        if names.count >= 2 { return (names[0], names[1]) }
        // 仍不足两方 → 退回后缀猜的 orgs 按文档序，保留双方、购前销后（修 PDFKit 把某方税号拆散致误判）
        let orgs = invoiceOrgs(t)
        if orgs.count >= 2 { return (orgs[0], orgs[1]) }
        // 中文两条路径「零命中」才试英文票面。只要抓到过一个中文名字就一律走下面的老逻辑，
        // 中文票的行为与改动前完全一致；英文票在这之前是 100% 抽不到卖方名的（文件名严重退化）。
        if names.isEmpty, orgs.isEmpty {
            let en = enParties(t)
            if !(en.buyer.isEmpty && en.seller.isEmpty) { return en }
        }
        if isTrain(t) { return (names.first ?? orgs.first ?? "", L("中国铁路")) }
        return ("", names.first ?? orgs.first ?? "")
    }

    // ── 英文票面的交易方 ──────────────────────────────────────────────
    // 中文那套（税号标签/公司后缀）在英文票上一无所获。英文票的不变量是版式锚点：
    // 卖方在 Sold By/From/Vendor 之后，买方在 Bill To/Sold To 之后；锚点都没有才退回法人后缀。
    static let enOrgSuffixRx =
        "(?:Inc\\.?|LLC|L\\.L\\.C\\.?|Ltd\\.?|Limited|Corp\\.?|Corporation|Co\\.|GmbH|PLC|LLP|Pty\\s+Ltd|AG|N\\.V\\.|B\\.V\\.)"
    static func enOrgs(_ t: String) -> [String] {
        // 大小写敏感：公司名首字母大写是这条规则的全部依据，caseInsensitive 会把整句话吞进来
        Rx.allGroups("\\b([A-Z][A-Za-z0-9&'’.-]*(?:\\s+[A-Z][A-Za-z0-9&'’.-]*){0,4}[,\\s]\\s*\(enOrgSuffixRx))", t, opts: [])
            .map { cleanOrgName($0) }.filter { !$0.isEmpty }
    }
    static func enParties(_ t: String) -> (buyer: String, seller: String) {
        let buyer = lineAfterAnchor(["Bill\\s+To", "Billed\\s+To", "Sold\\s+To", "Invoice\\s+To", "Customer", "Client", "Buyer", "Ship\\s+To"], t)
        var seller = lineAfterAnchor(["Sold\\s+By", "Bill\\s+From", "Remit\\s+To", "Vendor", "Merchant", "Seller", "Supplier", "From"], t)
        if seller.isEmpty {
            seller = enOrgs(t).first { $0.caseInsensitiveCompare(buyer) != .orderedSame } ?? ""
        }
        return (buyer, seller)
    }
    // 锚点之后那一行（值可能跟在冒号后，也可能换行到下一行）
    private static func lineAfterAnchor(_ anchors: [String], _ t: String) -> String {
        for a in anchors {
            guard let g = Rx.groups("\\b\(a)\\b\\s*[:：]?[ \\t]*\\r?\\n?[ \\t]*([^\\n\\r]{2,80})", t), g.count >= 2 else { continue }
            let v = cleanOrgName(g[1])
            if !v.isEmpty { return v }
        }
        return ""
    }
    // 噪声过滤：剥掉票面标签词与尾部标点，拒掉地址行（数字开头）、邮箱/网址、过短过长的碎片
    static func cleanOrgName(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        s = s.replacingOccurrences(
            of: "^(?:invoice|receipt|bill|billed|sold|ship|remit|from|to|by|vendor|merchant|seller|supplier|customer|client|buyer|name|company)\\b[\\s:：,-]*",
            with: "", options: [.regularExpression, .caseInsensitive])
        if let r = s.range(of: ",\\s*\\d", options: .regularExpression) { s = String(s[s.startIndex..<r.lowerBound]) }   // "Acme Corp, 123 Main St" → 切掉门牌号
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: " \t,:;·|-—"))
        guard s.count >= 2, s.count <= 48 else { return "" }
        if s.contains("@") || Rx.has("^(?:https?://|www\\.)", s) { return "" }
        if Rx.has("^[0-9]", s) { return "" }
        guard Rx.has("[A-Za-z\\u4e00-\\u9fa5]{2}", s) else { return "" }
        return s
    }

    // ── 英文机构名（银行 / 航司 / 酒店）──────────────────────────────
    // 中文路径有机构名（招行 / 国航），英文路径没有的话，英文用户拿到的就是降级版文件名
    // （Bank_Statement.pdf 和 Chase_Statement_2026-06.pdf 是有用与没用的区别）。
    // 不建品牌白名单（维护不起、覆盖不全），走「行业词尾 + 版式位置 + 噪声过滤」。
    // 行业词尾一律 \b 包裹：Inn 不包裹会从 Inner / Beginning 里咬出一家酒店，
    // Airway 不包裹会从 Airway Road 里咬出一家航司。
    static let enBankTailRx = "(?:Bank|Bancorp|N\\.A|National[ \\t]+Association|Credit[ \\t]+Union|F\\.S\\.B|Building[ \\t]+Society|Trust[ \\t]+Company)"
    static let enTravelTailRx = "(?:Airlines?|Airways?|Air[ \\t]+Lines?|Hotels?|Inn|Suites?|Resorts?|Lodge|Hostel|Railways?|Cruises?)"

    // 机构名的形状：首字母大写的词串 + 行业词尾 + 至多两个尾缀
    //（容 "Wells Fargo Bank, N.A." 与 "Hilton Garden Inn Seattle"；词尾前必须有词，"Financial Summary" 这种标题不算）
    // 词间一律用 [ \t] 而不是 \s：\s 吃换行，"FIRST HORIZON BANK\nBilling Statement" 会被整段当成行名。
    private static func enOrgShape(_ tail: String) -> String {
        "([A-Z][A-Za-z0-9&'’.-]*(?:[ \\t]+(?:of|the|and|[A-Z][A-Za-z0-9&'’.-]*)){0,4}(?:[ \\t]*,)?[ \\t]+(?i:\(tail))\\b(?:[ \\t]*,?[ \\t]*[A-Z][A-Za-z0-9&'’.-]*){0,2}\\.?)"
    }
    /// 先看抬头前三行（真实票面的机构名几乎总在信头），再全文找「名字 + 行业词尾」。
    /// 抽不到就返回空 —— 文件名里一个错机构名，比没有机构名更坏。
    static func enInstitution(_ t: String, tail: String) -> String {
        let shape = enOrgShape(tail)
        let head = t.split(separator: "\n", omittingEmptySubsequences: false).prefix(3).joined(separator: "\n")
        if let g = Rx.groups("^[ \\t]*\(shape)[ \\t]*$", head, opts: [.anchorsMatchLines]), g.count >= 2 {
            let v = cleanInstitution(g[1])
            if !v.isEmpty { return v }
        }
        for raw in Rx.allGroups("\\b\(shape)", t, opts: []) {
            let v = cleanInstitution(raw)
            if !v.isEmpty { return v }
        }
        return ""
    }
    private static func cleanInstitution(_ raw: String) -> String {
        let s = cleanOrgName(raw)
        guard s.count >= 4, s.count <= 40 else { return "" }                                   // 太短是碎片，太长会被 slug 截断在半个词上
        if Rx.has("^(?:the|your|our|this|that|new|total|please|thank|dear|all)\\b", s) { return "" }   // 「The Bank will…」是行文不是机构名
        if Rx.has("\\b(?:Road|Street|Avenue|Boulevard|Drive|Lane|Suite|Floor|Highway|Rd|Blvd|Ave|Hwy|P\\.?O\\.?\\s*Box)\\b", s) { return "" }   // 地址行
        return s
    }

    // ── 无意义文件名 ─────────────────────────────────────────────────
    // 「保留原名」只有在原名有信息时才是诚实的；原名是 Untitled / IMG_1234 / 新建文本文档 时，
    // 保留等于什么都没给用户。做法：剥掉尾部的序号/日期，剩下的若只是个通用词就算无意义。
    private static let genericNameWords: Set<String> = [
        "untitled", "untitled document", "unnamed", "no title", "new document", "new text document",
        "new file", "new", "document", "documents", "doc", "docs", "file", "files", "download",
        "downloads", "scan", "scanned", "scanned document", "image", "images", "picture", "photo",
        "photos", "img", "dsc", "dscn", "pxl", "temp", "tmp", "copy", "attachment", "output",
        "新建文本文档", "新建文档", "新建文件", "未命名", "未命名文档", "无标题", "扫描件", "扫描文档", "文档", "图片", "照片", "下载", "微信图片",   // loc:keep（默认文件名样本，用于匹配，不翻译）
    ]
    /// 首行能不能当标题（12-09）：页眉页码、网址、纯数字 / 日期、表格分隔线之类不算。
    /// 这类行此前直接当标题、跳过模型、还拿中把握，是「文档」建议被拒最多的一类来源。
    static func looksLikeTitle(_ line: String) -> Bool {
        let l = line.trimmingCharacters(in: .whitespaces)
        let lower = l.lowercased()
        if lower.contains("://") || lower.hasPrefix("www.") || lower.contains("@") { return false }
        if Rx.has("^(?i)(page|p\\.)\\s*\\d+", l) || Rx.has("^第\\s*\\d+\\s*页", l) || Rx.has("^\\d+\\s*/\\s*\\d+$", l) { return false }   // loc:keep
        let letters = l.unicodeScalars.filter { CharacterSet.letters.contains($0) }.count
        let visible = l.unicodeScalars.filter { !CharacterSet.whitespaces.contains($0) }.count
        return letters >= 2 && Double(letters) / Double(max(visible, 1)) >= 0.34
    }

    static func isGenericName(_ filename: String) -> Bool {
        var s = (filename as NSString).deletingPathExtension.trimmingCharacters(in: .whitespacesAndNewlines)
        s = s.replacingOccurrences(of: "\\s*\\(\\d{1,3}\\)$", with: "", options: .regularExpression)          // download (3)
        s = s.replacingOccurrences(of: "[ _-]*(?:\\d{1,4}[-_.]\\d{1,2}[-_.]\\d{1,4}|\\d{1,14})$", with: "", options: .regularExpression)   // IMG_1234 / 扫描件_001 / 微信图片20260618
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: " _-."))
        if s.isEmpty { return true }                                   // 名字整个就是一串序号/日期
        let k = s.lowercased()
            .replacingOccurrences(of: "[ _-]+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        return genericNameWords.contains(k) || k.hasPrefix("copy of ")
    }

    // 截图主题的提示词。指令正文一律保持中文（Qwen 对中文指令跟随更稳），只有「用什么语言、多长」
    // 这一格跟界面语言走——写死「中文短语」的话，英文用户的英文截图也会被起中文名。
    // 字数单位跟着语言走（中文论字、英文论词）；英文那格额外要求「尽量用原文里的词」，
    // 因为输出还要过 grounded()，英文路径要求至少两个相邻的词原样出现在 OCR 文本里。
    // 抽成函数是为了让「英文界面下提示词真的换了语言」可被测试断言，而不是只能靠人眼看代码。
    static func screenshotTopicInstruction(_ lang: String = Loc.shared.language) -> String {
        let brief = lang == "en"
            ? "用不超过 6 个英文单词的短语（尽量直接使用文字里出现的词）"   // loc:keep（模型提示词，非界面文案）
            : "用不超过12字的中文短语"   // loc:keep（模型提示词，非界面文案）
        return "下面是一张截图里 OCR 出的文字。只根据这些文字，\(brief)概括它在记录什么。必须基于文字本身，绝不编造文字里没有的人名/产品/主题；读不出明确主题就返回空字符串"   // loc:keep（模型提示词，非界面文案）
    }

    // 付款通知类词（场景 4 用）。场景 3 也要读它：发票场景排在付款之前，裸 Receipt 不能把付款成功通知抢走。
    static let paymentWordsCN = ["支付成功", "付款成功", "转账成功", "已支付", "交易成功", "收款成功", "Payment Successful", "Paid", "支付凭证", "转账凭证"]   // loc:keep（票面关键词，不翻译）
    static let paymentWordsEN = ["Payment\\s+(?:Confirmation|Received|Successful|Sent|Complete)", "Transaction\\s+(?:Complete|Completed|Successful)", "Charged", "Refunded?", "Receipt\\s+of\\s+Payment", "Successfully\\s+paid"]
    static func trimOrgSuffix(_ s: String) -> String {
        for suf in ["股份有限公司", "有限责任公司", "有限公司", "（公司）", "(公司)"] where s.hasSuffix(suf) {   // loc:keep
            let r = String(s.dropLast(suf.count)); return r.count >= 2 ? r : s
        }
        return s
    }
    // 报销单位精简：去组织形式后缀 + 去地域前缀（保税港区/开发区/省/市…），只留字号+行业。
    // 保守：只裁明确的行政/园区标记，字号里的「区块链」等不会被误裁；无明确标记则保留全名。
    static func slimOrg(_ s: String) -> String {
        var r = trimOrgSuffix(s)
        if let g = Rx.groups("^([\\u4e00-\\u9fa5]{2,10}?(?:综合保税区|保税港区|保税区|经济技术开发区|经济开发区|高新技术产业开发区|高新区|开发区|工业园区|产业园区|新区|自治州|自治区|省|市))", r), g.count >= 2 {   // loc:keep
            let stripped = String(r.dropFirst(g[1].count))
            if stripped.count >= 2 { r = stripped }
        }
        return r
    }
    // 费用类型：项目名称形如 *税收分类*具体项目 → 取 * 之后的中文项目（住宿费/餐饮服务/客运服务…）
    static func invoiceFeeType(_ t: String) -> String {
        Rx.groups("\\*[^*\\n]{0,20}\\*\\s*([\\u4e00-\\u9fa5]{2,10})", t).flatMap { $0.count >= 2 ? $0[1] : nil } ?? ""
    }
    // 报销要的是「价税合计」含税总额，不是税额/不含税金额。第一性原理：锚定票面不变量，绝不用「取最大数」兜底
    // （网约车含负数调整/多行项目，最大数 ≠ 总额，实测抓错 30/86）。宁可留空也不给错金额。
    static func invoiceTotal(_ raw: String) -> String {
        let t = normDigits(raw)
        // 1)（小写）后的数字——增值税发票总额的铁打锚点；容「小 写」内部空格、跨 layout 空白到 ¥XXX
        if let g = Rx.groups("小\\s*写\\s*[)）]\\s*[¥￥]?\\s*([0-9][0-9,]*\\.[0-9]{2})", t), g.count >= 2 { return fmtAmount(g[1], t) }   // loc:keep
        // 2) 铁路电子客票：票价
        if let g = Rx.groups("票价[：:]\\s*[¥￥]?\\s*([0-9][0-9,]*\\.[0-9]{2})", t), g.count >= 2 { return fmtAmount(g[1], t) }   // loc:keep
        // 3) 价税合计 就近，且数字必须紧跟 ¥（避开中间行项目金额）
        if let g = Rx.groups("价税合计[^¥￥]{0,60}?[¥￥]\\s*([0-9][0-9,]*\\.[0-9]{2})", t), g.count >= 2 { return fmtAmount(g[1], t) }   // loc:keep
        // 4) 整票不含任何中文 → 这是张英文票，上面三个中文锚点本就不可能命中，改走通用 amount()（Total Due/Amount Due…）。
        //    只要出现一个汉字就一律停在这里返回空——中文票「绝不取最大数兜底」的老规矩原样保留。
        if !Rx.has("[\\u4e00-\\u9fa5]", t) { return amount(t) }
        return ""
    }
    static func fmtAmount(_ raw: String, _ t: String) -> String {
        var n = raw.replacingOccurrences(of: ",", with: "")
        if n.hasSuffix(".00") { n = String(n.dropLast(3)) }
        return "\(inferCurrency(t))\(n)"
    }

    // 相机实拍照片（有 EXIF/TIFF 设备信息）→ 不是截图，避免把照片当截图
    static func isCameraPhoto(_ url: URL) -> Bool {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else { return false }
        if let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any],
           tiff[kCGImagePropertyTIFFMake] != nil || tiff[kCGImagePropertyTIFFModel] != nil { return true }
        if let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any],
           exif[kCGImagePropertyExifLensModel] != nil || exif[kCGImagePropertyExifDateTimeOriginal] != nil { return true }
        return false
    }

    // 统一置信度：抽取质量 × 确定性信号强度 × grounding。各场景不再各自拍脑袋。
    static func finalConfidence(quality: Extractor.ExtractionQuality, signalStrength: Int, groundedSlot: Bool) -> ScenarioMatch.Conf {
        if !groundedSlot { return .low }                                  // 模型槽没过 grounding → 不可信
        switch quality {
        case .native:   return signalStrength >= 2 ? .high : (signalStrength >= 1 ? .medium : .low)
        case .ocr:      return signalStrength >= 1 ? .medium : .low       // OCR 有确定信号给 medium，纯模型给 low
        case .metaOnly: return signalStrength >= 1 ? .medium : .low
        case .empty:    return .low
        }
    }

    // 诚实闸门：低置信且零确定性信号（纯模型瞎猜）→ 不出改名建议，上层保留原名。
    // 确定性强信号（发票号、arXiv、合同《标题》、文件名截图特征）即使 OCR 质量低也照出。
    private static func gate(_ m: inout ScenarioMatch) {
        m.renameReady = m.renameReady && !(m.conf == .low && m.signalStrength == 0)
    }

    /// 取消检查点：识别被取消（选中已切走）后不再去排队占用本地模型。
    /// 取消之后返回 nil 只会让这次识别得到一个残缺结果，调用方（ScenarioAnalysis.compute）会发现已取消而整个丢弃，不进缓存。
    private static func describeUnlessCancelled(_ instruction: String, text: String, model: String) async -> String? {
        if Task.isCancelled { return nil }
        let value = await Namer.describe(instruction, text: text, model: model)
        if value?.isEmpty != false { ModelSlotProbe.current?.recordMiss() }   // 没拿到值：场景缓存据此让显式入口在模型可用时重算
        return value
    }

    static func detect(url: URL, text: String, src: String, model: String) async -> ScenarioMatch {
        let name = url.lastPathComponent
        let ext = url.pathExtension.lowercased()
        let fdate = Core.fileDate(url)

        // 抽取质量——整个 detect 只算一次，供各场景共用
        let quality = Extractor.quality(of: src)

        // 1) 安装包/临时文件：纯扩展名硬判，不读内容、不改名、只分流
        // 已是 .high、不依赖模型、不接 finalConfidence（扩展名硬判本身就是确定信号）
        if ["dmg", "pkg", "exe", "msi", "iso"].contains(ext) || Rx.has("(?i)(setup|installer|安装包|安装程序)", name) {   // loc:keep
            var m = ScenarioMatch(kind: .installer, conf: .high)
            m.recognized = L("这是个安装包/安装器——装完通常就不用留了")
            m.renameReady = false; m.filingReady = true
            m.bucketKeywords = ["安装", "installer", "待清理"]; m.folderHint = L("_安装包")   // loc:keep（bucketKeywords 保持中英并集，用于复用用户既有目录）
            m.note = L("永不删除，只移到 _安装包 集中，方便你装完自己清")
            m.signalStrength = 1   // 扩展名/文件名是确定性硬信号
            m.groundedSlot = true
            return m
        }

        // 云盘在线文件（dataless）：正文没下载，不臆测场景。卡片诚实提示并引导「下载并读内容起名」。
        if src == "online" {
            var m = ScenarioMatch(kind: .unknown)
            m.recognized = L("☁︎ 在线文件（未下载正文）")
            m.note = L("为省流量默认不下载云端文件；要按内容起名/归类，右键选「下载并读内容起名」")
            m.renameReady = false; m.filingReady = false
            m.signalStrength = 0; m.groundedSlot = true
            return m
        }

        let t = text
        let hasContent = t.count >= 8 && !Core.garbled(t)

        // 2) 证件（敏感）：关键词 ∧（证件号正则 或 证件结构字段）才判定，避免合同里提到"身份证"被误判
        // signalStrength：idHit → 2（证件号正则是强确定性），structHit 但无号 → 1
        // 英文证件词走词边界（"Social Security" 不能被 "social" 误伤；"Passport" 已在上面的中文列表里）
        let enIDWords = Rx.anyWord(["Driver'?s\\s+Licen[sc]e", "Driving\\s+Licen[sc]e", "Social\\s+Security", "Identity\\s+Card", "Residence\\s+Permit", "Green\\s+Card"], t)
        if hasContent, Rx.any(["身份证", "公民身份号码", "护照", "Passport", "驾驶证", "驾照", "港澳通行证", "居住证"], t) || enIDWords {   // loc:keep
            let idHit = Rx.has("\\b\\d{17}[\\dXx]\\b", t) || Rx.has("(?i)passport\\s*(no|number|号)", t)   // loc:keep
                || Rx.has("\\b\\d{3}-\\d{2}-\\d{4}\\b", t)   // 美国社安号
            let structHit = Rx.any(["签发机关", "有效期限", "公民身份号码", "出生", "性别", "民族", "Nationality", "Date of Birth", "Date of Expiry"], t)   // loc:keep
                || Rx.anyWord(["Date\\s+of\\s+Issue", "Place\\s+of\\s+Birth", "Given\\s+Names?", "Surname", "Issuing\\s+Authority", "Expiration\\s+Date", "Licen[sc]e\\s+(?:No|Number)", "Class\\s+(?:No|Number)"], t)
            if idHit || structHit {
                var kindWord = L("证件")
                for (w, k) in [("身份证", L("身份证")), ("护照", L("护照")), ("Passport", L("护照")), ("驾驶证", L("驾照")), ("驾照", L("驾照")), ("港澳通行证", L("通行证")), ("居住证", L("居住证"))] {   // loc:keep（元组首项是匹配用关键词，次项是显示/命名用词）
                    if t.localizedCaseInsensitiveContains(w) { kindWord = k; break }
                }
                var m = ScenarioMatch(kind: .idDoc)
                m.signalStrength = idHit ? 2 : 1      // 证件号正则 = 2，结构字段 = 1
                m.groundedSlot = true                  // 未调用模型
                m.conf = finalConfidence(quality: quality, signalStrength: m.signalStrength, groundedSlot: m.groundedSlot)
                m.recognized = L("这看起来是%@——内容只在本地识别，没有上传", kindWord)
                m.base = L("%@_本人", kindWord)            // 绝不写证件号
                m.datePrefix = fdate
                m.sensitive = true
                m.renameReady = true; m.filingReady = false
                m.bucketKeywords = ["证件", "身份", "重要"]; m.folderHint = L("证件")   // loc:keep（bucketKeywords 保持中英并集，用于复用用户既有目录）
                m.note = L("命名不含证件号；建议放进受保护文件夹（手动）")
                gate(&m)
                return m
            }
        }

        // 3) 报销发票：发票关键词 ∧ 金额 ∧ 日期（硬信号计数定置信）
        // signalStrength：关键词 1 + 金额 + 日期；销售方来自正则再 +1，来自 LLM 不加
        // 英文票面关键词。裸 Receipt 太泛（付款成功通知里也有），只有票面不带任何付款通知词时才让它算发票。
        let enInvoiceWords = Rx.anyWord(["Bill\\s+To", "Billed\\s+To", "Sold\\s+By", "Invoice\\s+(?:No|Number|ID|Date|Total)",
                                         "Tax\\s+Invoice", "Sales\\s+Receipt", "Purchase\\s+Receipt", "Order\\s+Confirmation",
                                         "Receipt\\s+(?:No|Number)", "Remit\\s+To", "Amount\\s+Due"], t)
            || (Rx.anyWord(["Receipt"], t) && !Rx.anyWord(paymentWordsEN, t) && !Rx.any(paymentWordsCN, t))
        if hasContent, Rx.any(["发票", "增值税", "价税合计", "纳税人识别号", "购买方", "销售方", "开票日期", "发票号码", "发票代码", "电子客票", "行程单", "Invoice", "Tax Invoice"], t) || enInvoiceWords {   // loc:keep
            let amt = invoiceTotal(t)   // 价税合计含税总额（不是税额）——报销要的是它
            let idateHit = contentDateHit(normDigits(t), near: ["开票日期", "开票", "日期", "Invoice Date", "Date", "Issued"])   // 归一化全角，铁路客票日期才抓得到 · loc:keep（就近匹配关键词）
            let idate = idateHit.iso
            // 日期算硬信号，但「M/D 还是 D/M 猜出来的」那种不算——猜来的日期不配给置信度加分
            var hits = 1; if !amt.isEmpty { hits += 1 }; if !idate.isEmpty, !idateHit.guessed { hits += 1 }
            // 两方主体确定性优先：开票方(销售方) + 报销单位(购买方)，按票面「购前销后」顺序取；开票方正则拿不到才退回 LLM
            let (buyerRaw, sellerRx) = invoiceParties(t)
            var feeType = invoiceFeeType(t)       // 费用类型：住宿费/餐饮服务/客运服务…
            if feeType.isEmpty, isTrain(t) { feeType = L("火车票") }   // 铁路客票无 *项目* 结构，兜底类型
            let buyer = slimOrg(buyerRaw)         // 报销单位尽量精简（去地域前缀+组织形式）
            let seller: String                    // 开票方尽量全名（不裁）
            let sellerFromLLM: Bool
            if !sellerRx.isEmpty {
                seller = sellerRx
                sellerFromLLM = false
            } else {
                let g = await describeUnlessCancelled("这张发票的销售方/开票公司名称（中文优先）", text: t, model: model) ?? ""   // loc:keep（模型提示词，非界面文案）
                seller = grounded(g, in: t) ? g : ""
                sellerFromLLM = true
            }
            var m = ScenarioMatch(kind: .invoice)
            // 正则拿到开票方是确定性信号（+1），LLM 给的不算硬信号
            m.signalStrength = hits + (!sellerRx.isEmpty ? 1 : 0)
            // 若开票方来自 LLM，需检查 grounding；来自正则则恒 true
            m.groundedSlot = sellerFromLLM ? (seller.isEmpty ? true : grounded(seller, in: t)) : true
            m.conf = finalConfidence(quality: quality, signalStrength: m.signalStrength, groundedSlot: m.groundedSlot)
            // 标题：开票方(全名)_费用类型_报销单位(精简)_金额；费用类型缺失时用「发票」占类型位
            m.base = [slug(seller), slug(feeType.isEmpty ? L("发票") : feeType), slug(buyer), slug(amt)].filter { !$0.isEmpty }.joined(separator: "_")
            if m.base.isEmpty { m.base = L("发票") }
            m.datePrefix = idate.isEmpty ? fdate : idate
            let who = seller.isEmpty ? "" : seller + (buyer.isEmpty ? "" : L(" 开给 %@", buyer))
            m.recognized = L("这看起来是%@%@", who.isEmpty ? "" : who + L(" 的"), feeType.isEmpty ? L("报销发票") : L("%@发票", feeType)) + (amt.isEmpty ? "" : L("，%@", amt)) + (idate.isEmpty ? "" : L("，开票日 %@", short(idate)))
            m.renameReady = true; m.filingReady = (m.conf == .high) || (m.conf == .medium && m.signalStrength >= 2)   // OCR 财务件封顶 medium，硬信号够强仍给归档入口
            m.bucketKeywords = ["财务", "报销", "发票", "invoice"]   // loc:keep（bucketKeywords 保持中英并集，用于复用用户既有目录）
            m.folderHint = L("财务/%@", monthOf(idate.isEmpty ? fdate : idate))
            gate(&m)
            return m
        }

        // 4) 付款/转账凭证：成功关键词 ∧ 金额（多为截图 OCR）
        // signalStrength：关键词 1 + 金额 + 渠道命中
        if hasContent, Rx.any(paymentWordsCN, t) || Rx.anyWord(paymentWordsEN, t) {
            let amt = amount(t)
            var channel = ""
            // 元组首项是匹配用关键词，次项是显示/命名用渠道名；英文品牌名两种语言同形，不进词表
            for (w, c) in [("微信支付", L("微信支付")), ("微信", L("微信支付")), ("支付宝", L("支付宝")), ("Alipay", L("支付宝")), ("云闪付", L("云闪付")),   // loc:keep
                           ("PayPal", "PayPal"), ("Stripe", "Stripe"), ("Apple Pay", "Apple Pay"), ("Venmo", "Venmo"), ("Zelle", "Zelle"),
                           ("银行", L("银行"))] {   // loc:keep
                if t.localizedCaseInsensitiveContains(w) { channel = c; break }
            }
            let pdate = contentDate(t, near: ["支付时间", "交易时间", "时间", "日期", "Payment Date", "Date", "Paid on"])   // loc:keep
            var m = ScenarioMatch(kind: .payment)
            // 关键词 1 + 金额 + 渠道命中
            m.signalStrength = 1 + (!amt.isEmpty ? 1 : 0) + (!channel.isEmpty ? 1 : 0)
            m.groundedSlot = true    // 未调用模型
            m.conf = finalConfidence(quality: quality, signalStrength: m.signalStrength, groundedSlot: m.groundedSlot)
            m.base = [slug(channel), L("付款"), slug(amt), L("凭证")].filter { !$0.isEmpty }.joined(separator: "_")
            m.datePrefix = pdate.isEmpty ? fdate : pdate
            m.recognized = L("这看起来是%@付款/转账凭证", channel.isEmpty ? "" : L("%@的", channel)) + (amt.isEmpty ? "" : L("，%@", amt))
            m.renameReady = true; m.filingReady = (m.conf == .high) || (m.conf == .medium && m.signalStrength >= 2)   // OCR 财务件封顶 medium，硬信号够强仍给归档入口
            m.bucketKeywords = ["凭证", "付款", "财务"]   // loc:keep（bucketKeywords 保持中英并集，用于复用用户既有目录）
            m.folderHint = L("财务/凭证/%@", monthOf(m.datePrefix))
            gate(&m)
            return m
        }

        // 5) 银行/信用卡对账单：期粒度 YYYY-MM（加密 PDF 读不到正文则降级看文件名）
        // signalStrength：关键词/文件名 1 + 银行命中 + 期 ym
        let encryptedPDF = ext == "pdf" && !hasContent
        let enStatementWords = Rx.anyWord(["Billing\\s+Statement", "Account\\s+Summary", "Statement\\s+Period", "Statement\\s+of\\s+Account",
                                           "Closing\\s+Balance", "Opening\\s+Balance", "Beginning\\s+Balance", "Ending\\s+Balance",
                                           "Available\\s+Credit", "Minimum\\s+Payment\\s+Due", "Previous\\s+Balance"], t)
        if (hasContent && (Rx.any(["对账单", "账户对账单", "信用卡账单", "月结单", "Statement", "Account Statement"], t) || enStatementWords)) ||   // loc:keep
           (encryptedPDF && Rx.any(["对账单", "账单", "statement"], name)) {   // loc:keep
            var bank = ""
            for w in ["招商银行", "工商银行", "建设银行", "中国银行", "农业银行", "交通银行", "中信银行", "浦发", "民生银行", "平安银行", "兴业银行", "广发", "邮储"] {   // loc:keep（银行名用于匹配，命中词同时作为中文票面来源写进文件名）
                if (hasContent ? t : name).localizedCaseInsensitiveContains(w) { bank = w; break }
            }
            // 中文行名一个都没命中 → 按抬头/行业词尾抽英文机构名（JPMORGAN CHASE BANK, N.A. / Navy Federal Credit Union）
            if bank.isEmpty, hasContent { bank = enInstitution(t, tail: enBankTailRx) }
            let ym = hasContent ? contentMonth(t, near: ["账单周期", "账单月份", "周期", "Statement Period", "Billing Period", "Statement Date", "Closing Date"]) : ""   // loc:keep
            var m = ScenarioMatch(kind: .bankStatement)
            // 关键词/文件名 1 + 银行命中 + 期 ym
            m.signalStrength = 1 + (!bank.isEmpty ? 1 : 0) + (!ym.isEmpty ? 1 : 0)
            m.groundedSlot = true    // 未调用模型
            m.conf = finalConfidence(quality: quality, signalStrength: m.signalStrength, groundedSlot: m.groundedSlot)
            m.base = [slug(bank.isEmpty ? L("银行") : bank), L("对账单")].joined(separator: "_")
            m.datePrefix = ym.isEmpty ? monthOf(fdate) : ym
            m.recognized = L("这看起来是%@对账单", bank.isEmpty ? "" : L("%@的", bank)) + (encryptedPDF ? L("（加密 PDF，只读了文件名）") : "")
            m.renameReady = true; m.filingReady = (m.conf == .high) || (m.conf == .medium && m.signalStrength >= 2)   // OCR 财务件封顶 medium，硬信号够强仍给归档入口
            m.bucketKeywords = ["对账单", "账单", "银行", "财务"]; m.folderHint = L("财务/对账单")   // loc:keep（bucketKeywords 保持中英并集，用于复用用户既有目录）
            gate(&m)
            return m
        }

        // 5.5) 合同/协议：关键词 ∧ 结构字段 → 标题确定性抽取优先（避免弱模型抓成某个 party），LLM 兜底过 grounding
        // signalStrength：关键词 1 + 结构字段 1 + (firstLine/《》正则命中 +1，LLM 不加)
        let enContractKind = Rx.anyWord(["Non-?Disclosure(?:\\s+Agreement)?", "NDA", "Terms\\s+and\\s+Conditions", "Terms\\s+of\\s+Service",
                                         "Master\\s+Services?\\s+Agreement", "Services?\\s+Agreement", "Letter\\s+of\\s+Intent",
                                         "Memorandum\\s+of\\s+Understanding", "Statement\\s+of\\s+Work"], t)
        let enContractStruct = Rx.anyWord(["Effective\\s+Date", "Whereas", "IN\\s+WITNESS\\s+WHEREOF", "by\\s+and\\s+between",
                                           "hereby\\s+agrees?", "Governing\\s+Law", "Confidential\\s+Information",
                                           "Signature", "Signed\\s+by", "Disclosing\\s+Party", "Receiving\\s+Party"], t)
        if hasContent, Rx.any(["合同", "协议", "备忘录", "Agreement", "Contract", "MOU"], t) || enContractKind,   // loc:keep
           Rx.any(["甲方", "乙方", "丙方", "各方", "签署", "签订", "盖章", "Party", "本协议", "本合同"], t) || enContractStruct {   // loc:keep
            let firstLine = t.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.first(where: { !$0.isEmpty }) ?? ""
            var title = ""
            var titleFromDeterministic = false    // 标题是否来自确定性来源（首行/《》正则）
            // 长度闸按语言分档：30 字的中文标题已经很长，30 个字符的英文标题才 3 个词
            //（"MUTUAL NON-DISCLOSURE AGREEMENT" 就是 31）。含汉字的行照旧 30，纯西文放到 60。
            let titleLimit = Rx.has("[\\u4e00-\\u9fa5]", firstLine) ? 30 : 60
            if firstLine.count <= titleLimit,
               Rx.any(["合同", "协议", "备忘录", "Agreement", "Contract"], firstLine)   // loc:keep
                || Rx.anyWord(["NDA", "Terms\\s+and\\s+Conditions", "Memorandum\\s+of\\s+Understanding", "Letter\\s+of\\s+Intent", "Statement\\s+of\\s+Work"], firstLine) {
                title = firstLine
                titleFromDeterministic = true
            }
            if title.isEmpty {
                if let g = Rx.groups("《([^》]{2,30})》", t), g.count >= 2 {
                    title = g[1]
                    titleFromDeterministic = true
                }
            }
            let titleGroundedSlot: Bool
            if title.isEmpty {
                let g = await describeUnlessCancelled("这份文件的标题或合同类型（如『股权转让协议』『劳动合同』『保密协议』），只给名称，不要写人名或公司名", text: t, model: model) ?? ""   // loc:keep（模型提示词，非界面文案）
                if grounded(g, in: t) { title = g }
                titleGroundedSlot = grounded(g, in: t)    // LLM 槽过没过 grounding
            } else {
                titleGroundedSlot = true    // 正则/首行来的，无需模型 grounding
            }
            let sdate = contentDate(t, near: ["签署日期", "签订日期", "签署于", "落款", "日期", "Effective Date", "Dated", "Date"])   // loc:keep
            var m = ScenarioMatch(kind: .contract)
            // 关键词 1 + 结构字段 1 + 确定性标题（首行/《》正则）+1，LLM 不加
            m.signalStrength = 2 + (titleFromDeterministic ? 1 : 0)
            m.groundedSlot = titleGroundedSlot
            m.conf = finalConfidence(quality: quality, signalStrength: m.signalStrength, groundedSlot: m.groundedSlot)
            m.base = slug(title.isEmpty ? L("合同协议") : title)
            m.datePrefix = sdate.isEmpty ? fdate : sdate
            m.recognized = L("这看起来是%@", title.isEmpty ? L("合同/协议") : title)
            m.renameReady = true; m.filingReady = false
            m.bucketKeywords = ["合同", "协议", "法务", "contract"]; m.folderHint = L("合同协议")   // loc:keep（bucketKeywords 保持中英并集，用于复用用户既有目录）
            gate(&m)
            return m
        }

        // 6) 行程单：航班/火车/酒店，用出发日做业务日期
        // signalStrength：关键词 1 + 承运命中 + 航段 route
        let enTravelWords = Rx.anyWord(["Flights?", "E-?ticket", "Boarding\\s+Pass", "Departure", "Arrival", "Booking\\s+(?:Confirmation|Reference)",
                                        "Hotel\\s+Confirmation", "Confirmation\\s+(?:No|Number|Code)", "PNR", "Passenger", "Check-?out"], t)
        if hasContent, Rx.any(["行程单", "电子客票", "航班", "登机牌", "Boarding", "Itinerary", "车次", "检票口", "酒店确认", "入住", "Check-in", "Reservation"], t) || enTravelWords {   // loc:keep
            var carrier = ""
            for w in ["国航", "东航", "南航", "海航", "深航", "厦航", "川航", "吉祥", "春秋", "12306", "携程", "飞猪"] {   // loc:keep（承运方名用于匹配，命中词同时作为中文票面来源写进文件名）
                if t.localizedCaseInsensitiveContains(w) { carrier = w; break }
            }
            // 中文承运方没命中 → 抽英文航司/酒店名（United Airlines / Hilton Garden Inn）。
            // 名字里没有行业词的（Air Canada / Emirates / Marriott）抽不到就留空，航段仍在文件名里。
            if carrier.isEmpty { carrier = enInstitution(t, tail: enTravelTailRx) }
            var route = Rx.groups("([\\u4e00-\\u9fa5]{2,6})\\s?[-—→]\\s?([\\u4e00-\\u9fa5]{2,6})", t).flatMap { $0.count >= 3 ? "\($0[1])-\($0[2])" : nil } ?? ""
            // 英文票面的航段是三字码（SFO — JFK / LHR to CDG）。大小写敏感，免得把普通小写词当机场码。
            if route.isEmpty, let g = Rx.groups("\\b([A-Z]{3})\\s*(?:[-—→]|to)\\s*([A-Z]{3})\\b", t, opts: []), g.count >= 3 { route = "\(g[1])-\(g[2])" }
            let ddate = contentDate(t, near: ["出发", "起飞", "乘机", "入住", "Departure", "Departs", "Check-in", "Travel Date"])   // loc:keep
            var m = ScenarioMatch(kind: .travel)
            // 关键词 1 + 承运命中 + 航段 route
            m.signalStrength = 1 + (!carrier.isEmpty ? 1 : 0) + (!route.isEmpty ? 1 : 0)
            m.groundedSlot = true    // 未调用模型
            m.conf = finalConfidence(quality: quality, signalStrength: m.signalStrength, groundedSlot: m.groundedSlot)
            m.base = [slug(carrier.isEmpty ? L("行程") : carrier), L("行程单"), slug(route)].filter { !$0.isEmpty }.joined(separator: "_")
            m.datePrefix = ddate.isEmpty ? fdate : ddate
            m.recognized = L("这看起来是行程单") + (carrier.isEmpty ? "" : L("（%@）", carrier)) + (route.isEmpty ? "" : L("，%@", route))
            m.renameReady = true; m.filingReady = false
            m.bucketKeywords = ["行程", "出行", "差旅", "travel"]; m.folderHint = L("出行")   // loc:keep（bucketKeywords 保持中英并集，用于复用用户既有目录）
            gate(&m)
            return m
        }

        // 7) 学术论文：arXiv id / DOI / Abstract+References 强信号
        // signalStrength：arXiv 或 DOI = 2（最强确定性），Abstract∧References = 1
        if hasContent {
            // 必须带 arXiv 字样锚定，否则裸的「4 位.5 位」数字串（版本号/金额/构建号）会被误判成论文 id（假强信号）
            let arxiv = Rx.groups("(?i)arxiv[:\\s]*(\\d{4}\\.\\d{4,5})", t).flatMap { $0.count >= 2 ? $0[1] : nil } ?? ""
            let doi = Rx.wholeMatch("10\\.\\d{4,9}/[-._;()/:A-Za-z0-9]+", t) ?? ""
            // Abstract + 参考文献 是老判据；再补 Keywords / Index Terms（IEEE 体例）。
            // 刻意不收「Conclusion」：真论文必有 References/Keywords，而 Abstract+Conclusion 的组合
            // 会把英文白皮书、研报一起吃进来——精度优先于召回。
            let hasAbstractRef = Rx.any(["Abstract", "摘要"], t) &&   // loc:keep
                (Rx.any(["References", "参考文献", "Bibliography"], t) || Rx.anyWord(["Keywords", "Key\\s+words", "Index\\s+Terms"], t))   // loc:keep
            let looksPaper = !arxiv.isEmpty || !doi.isEmpty || hasAbstractRef
            if looksPaper {
                let infoRaw = await describeUnlessCancelled("这篇论文的『第一作者姓_短标题』，英文论文用英文、中文用中文，例如 Vaswani_attention-is-all-you-need", text: t, model: model) ?? ""   // loc:keep（模型提示词，非界面文案）
                let info = grounded(infoRaw, in: t) ? infoRaw : ""
                var m = ScenarioMatch(kind: .paper)
                // arXiv/DOI = 2（确定性最强），Abstract∧References = 1
                m.signalStrength = (!arxiv.isEmpty || !doi.isEmpty) ? 2 : (hasAbstractRef ? 1 : 0)
                // info 来自 LLM，检查 grounding；infoRaw 为空（未调到有效结果）时 groundedSlot 视为 true（无槽）
                m.groundedSlot = infoRaw.isEmpty ? true : grounded(infoRaw, in: t)
                m.conf = finalConfidence(quality: quality, signalStrength: m.signalStrength, groundedSlot: m.groundedSlot)
                let key = !arxiv.isEmpty ? "_arXiv-\(arxiv)" : ""
                m.base = (info.isEmpty ? "paper" : "\(slug(info))_paper") + key
                m.datePrefix = contentDate(t, near: ["Submitted", "Published", "发表"]).isEmpty ? fdate : contentDate(t, near: ["Submitted", "Published", "发表"])   // loc:keep
                m.recognized = L("这看起来是学术论文") + (info.isEmpty ? "" : L("：%@", info)) + (arxiv.isEmpty ? "" : L("（arXiv %@）", arxiv))
                m.renameReady = true; m.filingReady = false
                m.bucketKeywords = ["论文", "文献", "paper", "阅读", "资料"]; m.folderHint = L("资料/论文")   // loc:keep（bucketKeywords 保持中英并集，用于复用用户既有目录）
                gate(&m)
                return m
            }
        }

        // 8) 截图：文件名是截图特征，或「能 OCR 出文字的图片 且 不是相机实拍」→ OCR 出主题改名（稳赢）
        // signalStrength：只要确定是截图（nameShot 或 src==image-ocr）就 ≥1
        let nameShot = Rx.has("(?i)(截屏|截图|screenshot|screen shot|cleanshot|shottr|snip|微信图片)", name)   // loc:keep
        let isShot = nameShot || (src == "image-ocr" && hasContent && !isCameraPhoto(url))
        if isShot {
            var topic = await describeUnlessCancelled(screenshotTopicInstruction(), text: t, model: model) ?? ""
            if !topic.isEmpty && !grounded(topic, in: t) { topic = "" }   // 反幻觉：主题在原文查无实据 → 丢弃，退回通用名
            var m = ScenarioMatch(kind: .screenshot)
            // 文件名截图特征是确定性信号；src==image-ocr 是 OCR 管线确定的，也算
            m.signalStrength = 1   // nameShot 或 isShot 均已确定是截图
            // topic 来自 LLM，检查 grounding；topic 为空时 groundedSlot 视为 true（无槽需验）
            m.groundedSlot = topic.isEmpty ? true : grounded(topic, in: t)
            m.conf = finalConfidence(quality: quality, signalStrength: m.signalStrength, groundedSlot: m.groundedSlot)
            m.base = topic.isEmpty ? L("截图") : L("截图_%@", slug(topic))
            m.datePrefix = fdate
            m.recognized = topic.isEmpty ? (nameShot ? L("这是张截图（没读出明确主题，原名已带时间，保留原名）") : L("这是张截图（没读出明确主题，先把时间戳名换成可读名）")) : L("截到一段：%@", topic)
            // 12-09：系统截图名（Screenshot 2026-06-18 at 14.32.01）本身就带日期和时刻，没读出主题时
            // 改成「2026-06-18_截图」只会丢掉时刻、同一天还撞名——28 天里截图建议 17 台设备全被拒。没主题就不提改名。
            m.renameReady = !(topic.isEmpty && nameShot); m.filingReady = false     // 截图归位天然低置信，只改名 + 可选按月桶
            m.bucketKeywords = ["截图", "截屏", "screenshot"]; m.folderHint = L("截图/%@", monthOf(fdate))   // loc:keep（bucketKeywords 保持中英并集，用于复用用户既有目录）
            gate(&m)
            return m
        }

        // 9) 通用文档：有可读内容但不匹配以上任何场景。
        // 首行确定性标题命中 → 用它，signalStrength=1，不调模型。
        // 首行没有 → 调模型，signalStrength=0；经诚实闸门：low+0 → renameReady=false（保留原名）。
        // 「读不出确定标题的文档」诚实保留原名，不再 fallback 到「文档」泛名。
        if hasContent, t.count >= 40, src != "image-ocr" {
            let firstLine = t.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
                .first(where: { $0.count >= 4 && $0.count <= 34 && !$0.hasSuffix("。") && !$0.hasSuffix(".") && !$0.hasSuffix("，") && Self.looksLikeTitle($0) }) ?? ""

            if !firstLine.isEmpty {
                // 首行确定性标题：signalStrength=1，不调模型
                var m = ScenarioMatch(kind: .document)
                m.signalStrength = 1
                m.groundedSlot = true    // 首行来自文档本身，无需模型 grounding
                m.conf = finalConfidence(quality: quality, signalStrength: m.signalStrength, groundedSlot: m.groundedSlot)
                m.base = slug(firstLine)
                let d = contentDate(t, near: ["日期", "Date", "发布", "报告日期"])   // loc:keep
                m.datePrefix = d.isEmpty ? fdate : d
                m.recognized = L("这看起来是：%@", firstLine)
                m.renameReady = true; m.filingReady = false
                gate(&m)
                return m
            } else {
                // 首行无确定标题 → 调模型兜底，signalStrength=0
                let g = await describeUnlessCancelled("用一句不超过14字的短语概括这份文档是什么（标题或主题），只给短语、不要解释", text: t, model: model) ?? ""   // loc:keep（模型提示词，非界面文案）
                let titleGroundedSlot = grounded(g, in: t)
                // 经诚实闸门：low + signalStrength==0 → renameReady=false（保留原名，不再用「文档」泛名）
                var m = ScenarioMatch(kind: .document)
                // 例外：原名本身零信息（Untitled / IMG_1234 / download (3) / 新建文本文档）时，「保留原名」
                // 等于什么也没给用户。此时「原名无意义」本身是个确定性信号（纯文件名判定，不靠模型），
                // 让过了 grounding 的标题能落地；原名有信息时一切照旧（闸门照样关掉改名）。
                m.signalStrength = isGenericName(name) ? 1 : 0
                m.groundedSlot = titleGroundedSlot
                m.conf = finalConfidence(quality: quality, signalStrength: m.signalStrength, groundedSlot: m.groundedSlot)
                if titleGroundedSlot, !g.isEmpty {
                    m.base = slug(g)
                    let d = contentDate(t, near: ["日期", "Date", "发布", "报告日期"])   // loc:keep
                    m.datePrefix = d.isEmpty ? fdate : d
                    m.recognized = L("这看起来是：%@", g)
                } else {
                    m.base = ""
                    m.datePrefix = fdate
                    m.recognized = L("文档（无法确定标题）")
                }
                m.renameReady = true; m.filingReady = false
                gate(&m)    // low + signalStrength==0 → renameReady 会被 gate 关掉
                return m
            }
        }

        return ScenarioMatch()  // unknown
    }

    // 反幻觉：模型给的主题，必须在 OCR 原文里有「连续子串」依据才可信，否则视为编造丢弃。
    //
    // 旧实现用孤立字符集合交集：中文每个汉字都是独立 isLetter，「微信对话」只要原文有任意 2 个汉字
    // 反幻觉校验：要求模型输出的主题在原文中有据可查。
    //
    // 新实现按「最长连续子串」校验：
    //   中文（含 CJK 字符）：主题与原文的最长连续公共子串长度必须 ≥ ceil(主题长度 × 50%)；
    //     短主题（≤4 字）额外要求 ≥ 3 字；≤2 字要求完整匹配。
    //   英文/拉丁：至少 2 个连续词作为子串出现在原文小写里。
    //   低信息量底线（2026-09-19 加）：候选先得有信息量，见下面 isLowInformation。

    static func grounded(_ topic: String, in text: String) -> Bool {
        let t = topic.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return false }
        // 低信息量候选直接判无据。必须挡在下面所有 contains / LCS 之前，否则同一缺陷会从
        // verbatim 行原样漏过去（见 isLowInformation 注释）。
        guard !isLowInformation(t) else { return false }

        let haystack = text.lowercased()
        let topicLower = t.lowercased()
        let topicLen = topicLower.count

        // ≤2 字：要求完整匹配（防 2 字幻觉）
        if topicLen <= 2 {
            return haystack.contains(topicLower)
        }
        // 整串原样出现 → 铁定有据（发票号/股票代码/版本号 V2.0/带连字符编号 INV-2026-0417 等单 token 或精确短语，
        // 不该被下面「英文需连续双词」误杀）。verbatim 命中即 grounding，不可能造成假阳。
        if haystack.contains(topicLower) { return true }

        // CJK 字符判断
        func isCJK(_ c: Character) -> Bool {
            c.unicodeScalars.contains {
                ($0.value >= 0x4E00 && $0.value <= 0x9FFF) ||
                ($0.value >= 0x3400 && $0.value <= 0x4DBF) ||
                ($0.value >= 0x20000 && $0.value <= 0x2A6DF) ||
                ($0.value >= 0xF900 && $0.value <= 0xFAFF)
            }
        }

        let cjkCount = t.filter { isCJK($0) }.count

        if cjkCount >= 1 {
            // ── 中文路径：找最长连续公共子串 ────────────────────────────
            let topicChars = Array(topicLower)
            let textChars = Array(haystack)
            let tLen = topicChars.count
            let hLen = textChars.count
            var maxLCS = 0

            for i in 0..<tLen {
                for j in 0..<hLen {
                    var l = 0
                    while i + l < tLen && j + l < hLen && topicChars[i + l] == textChars[j + l] {
                        l += 1
                    }
                    maxLCS = max(maxLCS, l)
                }
            }

            let required: Int
            if topicLen <= 4 {
                required = max(3, Int((Double(topicLen) * 0.5).rounded(.up)))
            } else {
                required = Int((Double(topicLen) * 0.5).rounded(.up))
            }

            return maxLCS >= required
        } else {
            // ── 英文/拉丁路径：至少 2 个连续词出现在原文中 ─────────────────
            let words = topicLower
                .components(separatedBy: .init(charactersIn: " \t\n\r_-.,，。（）()"))
                .filter { $0.count >= 2 }
            guard words.count >= 2 else { return false }

            for i in 0..<(words.count - 1) {
                let bigram = words[i] + " " + words[i + 1]
                if haystack.contains(bigram) {
                    return true
                }
            }
            return false
        }
    }

    // 低信息量候选闸：候选自身不携带信息时，「在原文里找得到」不构成证据——
    // 纯标点「, 」几乎能在任何带逗号的原文里碰巧命中，1~2 位纯数字同理。
    //
    // 实测来源：轻量脑 A/B 中 Qwen3-1.7B V2 判定为 grounded 的 26 条输出里，有 7 条正是「, 」撞对
    //（docs/research/2026-09-19-轻量脑AB-候选评估.md §3.3b / §5.2）。缺陷与模型无关，
    // 对现役 Qwen2.5-3B 同样成立，只是它极少产出这类短串所以一直没暴露。
    //
    // 闸门位置是关键：必须挡在「≤2 字分支」和「verbatim 行」之前。只收紧 ≤2 字分支无效——
    // 「...」长度为 3，走的是 verbatim 行，照样被判有据（已实测）。根因不是某个分支的阈值，
    // 而是整个函数缺一条「候选得先有信息量」的底线；只补分支就是补丁摞补丁，缺陷会平移一格。
    //
    // 只认三类「结构上不可能承载证据」的候选，不做命名质量评价：
    //   ① 纯标点 / 纯空白——剔除标点空白后，一个字母 / 数字 / 汉字都不剩
    //   ② 单字符重复——「aaa」「000000」
    //   ③ 1~2 位纯阿拉伯数字——「1」「1.0」；3 位及以上放行，
    //      发票号 12306、股票代码 000001、版本号 V2.0 这类必须继续判有据
    //
    // 刻意不收紧（收紧即误伤，均有语料背书）：
    //   · 单个汉字——「税」在发票原文里是真有据（corpus edge 桶，expected=true）
    //   · 2 字中文词——「合同」「发票」是合法文件名，cn_boundary 整桶覆盖
    //   · 2 字拉丁——「Q3」携带真实信息，且不在本次实测缺陷范围内
    //
    // 判据与 A/B 分析脚本的「低信息量」口径同源（analyze.py 的 `_meaningful_chars`），两边可直接对照。
    static func isLowInformation(_ topic: String) -> Bool {
        let core = topic.filter { $0.isLetter || $0.isNumber }
        if core.isEmpty { return true }                                                      // ①
        if core.count >= 2 && Set(core).count == 1 { return true }                           // ②
        if core.count <= 2 && core.allSatisfy({ $0.isASCII && $0.isNumber }) { return true }  // ③
        return false
    }

    static func slug(_ s: String) -> String {
        let c = Core.sanitize(s)
        let cut = c.count > 40 ? String(c.prefix(40)) : c
        return cut.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
    }
    static func monthOf(_ iso: String) -> String { iso.count >= 7 ? String(iso.prefix(7)) : iso }
    static func short(_ iso: String) -> String {
        let p = iso.split(separator: "-")
        return p.count == 3 ? "\(p[1])/\(p[2])" : iso
    }
}
