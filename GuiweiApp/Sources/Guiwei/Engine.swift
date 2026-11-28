import Foundation
import FilewiseCore

// 纯函数核心（nonisolated，可在后台并发跑）
enum Core {
    static func fileDate(_ url: URL) -> String {
        let vals = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        let d = vals?.creationDate ?? vals?.contentModificationDate ?? Date()
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
        return f.string(from: d)
    }

    static func sanitize(_ name: String) -> String {
        var s = name.trimmingCharacters(in: .whitespacesAndNewlines)
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let illegal = CharacterSet(charactersIn: "\\/:*?\"<>|\n\r\t")
        s = s.components(separatedBy: illegal).joined(separator: " ")
        while s.contains("  ") { s = s.replacingOccurrences(of: "  ", with: " ") }
        s = s.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: " ", with: "_")
        if s.count > 80 { s = String(s.prefix(80)) }
        return s.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
    }

    static func isDate(_ s: String) -> Bool {
        s.range(of: "^\\d{4}-\\d{2}-\\d{2}$", options: .regularExpression) != nil
    }

    static func garbled(_ s: String) -> Bool {
        guard !s.isEmpty else { return false }
        let bad = s.filter { $0 == "\u{FFFD}" }.count
        return Double(bad) / Double(s.count) > 0.02
    }

    // analysis：调用方已经算好（或从场景缓存取到）的抽取 + 识别结果，传了就不再重抽取、重推理；
    // 不传则现算（行为与 v0.7.3 一致）。云盘在线文件等早退判断在两种情况下完全相同。
    static func propose(_ url: URL, model: String, allowDownload: Bool = false, analysis: ScenarioAnalysis? = nil) async -> Proposal {   // 命名结构由 NamingTemplate.current 决定
        let text: String, src: String
        if let analysis { (text, src) = (analysis.text, analysis.src) }
        else { (text, src) = await Extractor.extract(url, allowDownload: allowDownload) }
        let old = url.lastPathComponent
        func keep(_ reason: String, _ conf: String = "—") -> Proposal {
            Proposal(url: url, oldName: old, newName: old, confidence: conf, reason: reason, changed: false)
        }
        // 云盘在线文件：没下载正文，诚实保留原名（默认不为起名偷偷下载；用户可显式「下载并读内容起名」）
        if src == "online" { return keep(L("☁︎ 在线文件 · 未下载正文（需要时右键「下载并读内容起名」）")) }
        if text.count < 4 { return keep(L("内容为空/无法读取，保留原名")) }
        if garbled(text) { return keep(L("抽取疑似乱码，保留原名（不让模型瞎编）")) }
        let ext = url.pathExtension

        // 场景优先：确定性结构 + 模型只填小槽（与 inspector 卡片同一条管线，弱模型也稳、零垃圾）
        let m: ScenarioMatch
        if let analysis { m = analysis.match } else { m = await ScenarioDetector.detect(url: url, text: text, src: src, model: model) }
        if m.hit, m.renameReady, !m.base.isEmpty {
            // 统一走命名模板，日期位置/格式/分隔符由模板决定
            let final = NamingTemplate.current.render(base: m.base, date: m.datePrefix, ext: ext)
            if final == old { return keep(m.recognized.isEmpty ? L("已是合适的名字") : m.recognized, m.conf.rawValue) }
            return Proposal(url: url, oldName: old, newName: final, confidence: m.conf.rawValue, reason: m.recognized, changed: true)
        }

        // 场景命中但闸门拦下（识别出类型、却读不准）→ 诚实保留原名，不 fallback 到通用模型瞎猜
        if m.hit && (!m.renameReady || m.base.isEmpty) {
            return keep(m.recognized.isEmpty ? L("读不准，已保留原名") : L("%@（读不准，已保留原名）", m.recognized), m.conf.rawValue)
        }

        // 完全未命中已知场景 → 通用模型命名兜底
        let fdate = fileDate(url)
        guard let nd = await Namer.name(fname: old, ext: ext, date: fdate, src: src, snippet: text, model: model) else {
            return keep(L("没读出可命名的内容，保留原名"))
        }
        let base = sanitize(nd.name ?? "")
        if base.isEmpty { return keep(nd.reason ?? L("模型判断无法命名，保留原名")) }
        var conf = ["high", "medium", "low"].contains(nd.confidence ?? "") ? nd.confidence! : "low"
        if src == "metadata" || src == "skip" || text.count < 30 { conf = "low" }
        let cdate = (nd.date ?? "").trimmingCharacters(in: .whitespaces)
        let date = isDate(cdate) ? cdate : fdate
        // 统一走命名模板，日期位置/格式/分隔符由模板决定
        let final = NamingTemplate.current.render(base: base, date: date, ext: ext)
        if final == old { return keep(nd.reason ?? L("已是合适的名字"), conf) }
        return Proposal(url: url, oldName: old, newName: final, confidence: conf, reason: nd.reason ?? "", changed: true)
    }

    static func uniqueName(dir: URL, name: String, taken: inout Set<String>) -> String {
        let fm = FileManager.default
        func free(_ n: String) -> Bool { !taken.contains(n) && !fm.fileExists(atPath: dir.appendingPathComponent(n).path) }
        if free(name) { return name }
        let u = URL(fileURLWithPath: name)
        let stem = u.deletingPathExtension().lastPathComponent
        let ext = u.pathExtension.isEmpty ? "" : "." + u.pathExtension
        var n = 2
        while true {
            let cand = "\(stem) \(n)\(ext)"
            if free(cand) { return cand }
            n += 1
        }
    }

    static func timestamp() -> String {
        let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"; return f.string(from: Date())
    }
}
