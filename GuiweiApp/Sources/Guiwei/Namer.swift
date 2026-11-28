import Foundation
import FilewiseCore

struct Named: Decodable {
    var name: String?
    var date: String?
    var lang: String?
    var confidence: String?
    var reason: String?
}

enum Namer {
    static var base: String { UserDefaults.standard.string(forKey: "ollamaEndpoint") ?? "http://localhost:11434" }
    static var endpoint: URL { URL(string: base + "/api/generate") ?? URL(string: "http://localhost:11434/api/generate")! }

    /// 界面语言在提示词里的自然语言名（给模型看，不是 locale code）；内容语言判断不了时用它兜底命名。
    private static var interfaceLanguageName: String { Loc.shared.language == "en" ? "English" : "中文" }  // loc:keep

    // loc:keep -- 以下多行块是发给模型的提示词，保持中文（Qwen 中文指令跟随更稳），不进翻译词表
    static func prompt(fname: String, ext: String, date: String, src: String, snippet: String) -> String {
        """
        你是文件命名专家。根据下面的文件信息，生成一个简洁、信息密度高、人能一眼看懂的文件名「主体」。

        规则：
        - 只返回主体，不含日期、不含扩展名（日期和扩展名我会自己加）。
        - 语言跟随内容：中文文档用中文名，英文文档用英文名。内容语言判断不了时，用\(interfaceLanguageName)命名。
        - 抓住「是什么 + 关于谁/什么主题」，去掉废话。例：发票→「XX公司_差旅发票_¥1200」；论文→「Attention机制_Transformer论文」。
        - date：若内容里有明确的文档日期（发票日期/会议日期/落款日期），返回 YYYY-MM-DD；没有就返回空字符串。
        - lang：文档主要语言，zh 或 en。
        - confidence：high、medium 或 low。
        - 内容若是乱码、无意义或读不懂，name 返回空字符串、confidence 返回 low。绝不凭空编造内容里没有的信息。
        - 严格只输出 JSON，不要任何解释。

        文件信息：
        - 原文件名：\(fname)
        - 扩展名：\(ext)
        - 文件日期：\(date)
        - 内容来源：\(src)
        - 内容片段：
        \(snippet)

        只输出这个 JSON 结构（值按上面规则填写，reason 是一句话理由）：
        {"name": "", "date": "", "lang": "", "confidence": "", "reason": ""}
        """
    }

    static func name(fname: String, ext: String, date: String, src: String, snippet: String, model: String) async -> Named? {
        if await ollamaReachableCached() {
            let body: [String: Any] = [
                "model": model,
                "prompt": prompt(fname: fname, ext: ext, date: date, src: src, snippet: snippet),
                "stream": false, "format": "json", "options": ["temperature": 0.2]
            ]
            guard let data = try? JSONSerialization.data(withJSONObject: body) else { return nil }
            var req = URLRequest(url: endpoint); req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = data; req.timeoutInterval = 180
            guard let (respData, _) = try? await URLSession.shared.data(for: req),
                  let obj = try? JSONSerialization.jsonObject(with: respData) as? [String: Any],
                  let respStr = obj["response"] as? String else { return nil }
            return parse(respStr)
        }
        // Ollama 不可达 → 内置/本地模型兜底（describe 内部已路由到 LocalLLM，纯文本输出）
        guard let base = await describe(
            "根据内容给这个文件起一个简洁、信息密度高的\(interfaceLanguageName)文件名主体；只输出名字本身，不要日期、不要扩展名、不要解释",  // loc:keep -- 发给模型的指令
            text: snippet, model: model),
              !base.isEmpty,
              // 内置模型质量有限，必须 grounding 确认名字里的信息确实出现在原文，否则宁可不改名
              ScenarioDetector.grounded(base, in: snippet) else { return nil }
        return Named(name: base, date: nil, lang: nil, confidence: "low", reason: L("内置模型命名（已核对内容）"))
    }

    static func parse(_ s: String) -> Named? {
        if let d = s.data(using: .utf8), let n = try? JSONDecoder().decode(Named.self, from: d) { return n }
        if let start = s.firstIndex(of: "{"), let end = s.lastIndex(of: "}") {
            let sub = String(s[start...end])
            if let d = sub.data(using: .utf8), let n = try? JSONDecoder().decode(Named.self, from: d) { return n }
        }
        return nil
    }

    // 本地模型是否可达（用于状态指示 + 「没装 Ollama 就用内置」分支）
    static func reachable() async -> Bool {
        guard let tagsURL = URL(string: base + "/api/tags") else { return false }
        var req = URLRequest(url: tagsURL)
        req.timeoutInterval = 2
        guard let (_, resp) = try? await URLSession.shared.data(for: req),
              let h = resp as? HTTPURLResponse, h.statusCode == 200 else { return false }
        return true
    }

    // 查 Ollama 实际装了哪些模型（GET /api/tags），返回模型名数组；不可达/失败返回 []
    static func availableModels() async -> [String] {
        guard let url = URL(string: base + "/api/tags") else { return [] }
        var req = URLRequest(url: url); req.timeoutInterval = 3
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let h = resp as? HTTPURLResponse, h.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = obj["models"] as? [[String: Any]] else { return [] }
        return models.compactMap { $0["name"] as? String }
    }
    // 缓存可达性，避免每个文件都做一次 2s 探测（@MainActor 防数据竞争）
    @MainActor static var cachedOllamaUp = false
    @MainActor static var lastProbe = Date.distantPast
    @MainActor @discardableResult static func probeOllama() async -> Bool {
        let up = await reachable(); recordProbe(up); return up
    }
    /// 记录一次探测结果。可达性翻转 = 推理后端换了代：场景缓存里旧后端算出的结果随之失效（InferenceBackend）。
    @MainActor static func recordProbe(_ up: Bool) {
        if up != cachedOllamaUp { InferenceBackend.bump() }
        cachedOllamaUp = up; lastProbe = Date()
    }
    @MainActor static func ollamaReachableCached() async -> Bool {
        if Date().timeIntervalSince(lastProbe) < 15 { return cachedOllamaUp }
        return await probeOllama()
    }

    static func rawJSON(_ prompt: String, model: String) async -> String? {
        let body: [String: Any] = ["model": model, "prompt": prompt, "stream": false, "format": "json", "options": ["temperature": 0.2]]
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        var req = URLRequest(url: endpoint); req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type"); req.httpBody = data; req.timeoutInterval = 180
        guard let (respData, _) = try? await URLSession.shared.data(for: req),
              let obj = try? JSONSerialization.jsonObject(with: respData) as? [String: Any],
              let respStr = obj["response"] as? String else { return nil }
        return respStr
    }

    // 聚焦填槽：场景结构由正则定，模型只补一个「描述」（销售方/论文题/截图主题），错也只错这一格。
    // 后端优先级：Ollama 可达（高级/质量更高）> 系统模型（eligible Mac 的免费 bonus）> 内置 llama.cpp 3B（兜底）> nil（上层回退纯正则）。
    // 内置 3B 直接输出纯文本名字（语法限定字符集），不经 JSON；只有 Ollama 路径还走 {"v":"…"}。
    static func describe(_ instruction: String, text: String, model: String) async -> String? {
        let value = await describeRaw(instruction, text: text, model: model)
        // 指令碎片闸：模型把问题里的话吐回名字里（Qwen3.5-4B 实测「绿茶餐厅(西溪店) / 这张发票的销售方/开票方」），
        // 当作读不懂 → nil，上层保留原名 / 回退正则。三条后端同一道闸。
        if let value, InstructionEcho.echoes(value, instruction: instruction, snippet: text) { return nil }
        return value
    }

    private static func describeRaw(_ instruction: String, text: String, model: String) async -> String? {
        if await ollamaReachableCached() {
            // loc:keep -- 发给模型的提示词
            let prompt = """
            \(instruction)
            内容若乱码/读不懂，返回空字符串。严格只输出 JSON：{"v":"..."}
            内容片段：
            \(text.prefix(1200))
            """
            guard let resp = await rawJSON(prompt, model: model) else { return nil }
            return describeValue(fromJSON: resp)
        }
        // 系统模型直接产出干净结果（@Generable 约束解码），无需再 pull JSON；nil 则继续回退
        if SystemModel.isAvailable, let v = await SystemModel.describe(instruction, snippet: text) { return v }
        return plainDescribeValue(await LocalLLM.shared.describe(instruction, snippet: text))
    }

    /// 模型照抄进输出的字段标签（「文档标题：」「主题：」「Title：」）。GBNF 排除了半角冒号，但全角「：」是允许的，
    /// 所以中文标签会原样出现在名字里（合并冒烟里 2 个真实样本就有 1 个是「文档标题：用户反馈及产品改进计划」）。
    /// 只认行首的明确标签词，名字中间的「：」（「数据保护影响评估更新：新法规生效」）一律不动。
    private static let fieldLabelPrefix = try! NSRegularExpression(   // swiftlint:disable:this force_try
        pattern: #"^\s*(?:(?:文档|文件|截图|图片|邮件)?(?:标题|主题|名称|名字|题目)|销售方|公司名称?|Title|Subject|Topic|Name)\s*[：:]\s*"#,   // loc:keep -- 匹配模型输出里的字段标签，不是界面文案
        options: [.caseInsensitive])

    /// 内置模型的纯文本输出 → 名字：去首尾空白、去掉照抄的字段标签；空 → nil（字符集已由 GBNF 限定，这里不再二次清洗）。
    static func plainDescribeValue(_ raw: String?) -> String? {
        guard let t = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        let range = NSRange(t.startIndex..., in: t)
        let stripped = fieldLabelPrefix.stringByReplacingMatches(in: t, options: [], range: range, withTemplate: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return stripped.isEmpty ? nil : stripped
    }

    /// Ollama 的 {"v":"…"} 输出 → 名字（容忍 JSON 前后有杂字：取第一个 { 到最后一个 }）。
    static func describeValue(fromJSON resp: String) -> String? {
        func pull(_ s: String) -> String? {
            guard let d = s.data(using: .utf8),
                  let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let v = o["v"] as? String else { return nil }
            let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }
        if let v = pull(resp) { return v }
        if let st = resp.firstIndex(of: "{"), let en = resp.lastIndex(of: "}"), st <= en { return pull(String(resp[st...en])) }
        return nil
    }

    // 内容感知分类：判断文件是什么 + 给出「对的下一步」（命名 + 归档）
    static func classify(fname: String, ext: String, date: String, src: String, snippet: String, model: String) async -> SmartAction? {
        // loc:keep -- 发给模型的提示词
        let prompt = """
        你是文件助手。判断这个文件是什么类型，并给出「下一步」建议。
        - docType：发票/收据/合同/会议纪要/报告/论文/截图/照片/代码/其他 之一
        - suggestedName：建议的文件名主体（不含日期、不含扩展名；跟随内容语言；判断不了时用\(interfaceLanguageName)）
        - suggestedFolder：建议归档到的子文件夹名（如 财务/2026-06、合同、会议纪要、截图）；没有合适的就空字符串
        - reason：一句话说明
        内容若乱码/读不懂，全部留空。严格只输出 JSON。

        文件名：\(fname)  扩展名：\(ext)  日期：\(date)  来源：\(src)
        内容片段：
        \(snippet)

        只输出：{"docType":"","suggestedName":"","suggestedFolder":"","reason":""}
        """
        guard let resp = await rawJSON(prompt, model: model) else { return nil }
        if let d = resp.data(using: .utf8), let a = try? JSONDecoder().decode(SmartAction.self, from: d) { return a }
        if let start = resp.firstIndex(of: "{"), let end = resp.lastIndex(of: "}"),
           let d = String(resp[start...end]).data(using: .utf8), let a = try? JSONDecoder().decode(SmartAction.self, from: d) { return a }
        return nil
    }
}

struct SmartAction: Decodable, Sendable {
    var docType: String?
    var suggestedName: String?
    var suggestedFolder: String?
    var reason: String?
}

/// 指令碎片检测：名字里有一段「问题里有、内容片段里没有」的连续文字，且其中至少 5 个汉字 → 是模型复述了指令，不是从内容里读出来的。
/// 只数汉字：英文 / 下划线串常是指令里给的例子（「例如 Vaswani_attention-is-all-you-need」），恰好就是那篇论文时照抄是对的。
/// 内容片段里也有的那段不算（「销售方名称」这类票面原文本来就可能出现在名字里）。
/// 阈值依据：2026-11-28 第二轮 131 条输出（docs/research/modelswap-20261128/round2/），现役 Qwen2.5-3B 命中 0 条，
/// Qwen3.5-4B 命中 3 条，全是坏名字（发票带指令尾巴、整句复述题干、「这份文档是……」句子）；单测按原始输出钉住。
enum InstructionEcho {
    static let minCJK = 5

    static func echoes(_ value: String, instruction: String, snippet: String) -> Bool {
        let out = Array(value.lowercased())
        let ins = instruction.lowercased()
        let text = snippet.lowercased()
        guard out.count >= minCJK else { return false }
        func cjkCount<S: Sequence>(_ chars: S) -> Int where S.Element == Character {
            chars.reduce(0) { n, c in
                n + (c.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) || (0x3400...0x4DBF).contains($0.value) } ? 1 : 0)
            }
        }
        for i in 0..<out.count {
            var j = i + 1
            // 从 i 起尽量延长、仍是指令子串的片段；记下其中「内容里没有」的最长一段
            while j <= out.count {
                let frag = String(out[i..<j])
                guard ins.contains(frag) else { break }
                let trimmed = frag.trimmingCharacters(in: .whitespaces)
                if cjkCount(trimmed) >= minCJK && !text.contains(trimmed) { return true }
                j += 1
            }
        }
        return false
    }
}
