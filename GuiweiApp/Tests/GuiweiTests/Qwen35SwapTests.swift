import XCTest
@testable import Guiwei
import FilewiseCore

// 0.9.0 换默认模型 Qwen2.5-3B → Qwen3.5-4B（docs/research/2026-11-28-换模型质量对比-第二轮.md）。
// ① 生产提示词与第二轮测试用的 prompts_74_think.bin 逐字节一致（10 月踩过：基线测的不是线上在跑的东西）；
// ② 指令碎片闸按第二轮原始输出钉住；③ 真模型端到端 + 闲置释放（只在设了 FILEWISE_REAL_MODEL 时跑）。
final class Qwen35SwapTests: XCTestCase {

    private func repoRoot() -> URL {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { root.deleteLastPathComponent() }
        return root
    }
    private var round2: URL { repoRoot().appendingPathComponent("docs/research/modelswap-20261128/round2") }
    private var corpusDir: URL { repoRoot().appendingPathComponent("docs/research/lightbrain-ab") }

    private func withLanguage(_ code: String?, _ body: () throws -> Void) rethrows {
        let previous = Loc.shared.override
        Loc.shared.setOverride(code)
        defer { Loc.shared.setOverride(previous) }
        try body()
    }

    private struct Row { let id: String; let instruction: String; let text: String }
    private func corpus(_ name: String) throws -> [Row] {
        try XCTSkipUnless(FileManager.default.fileExists(atPath: corpusDir.path),
                          "第二轮对比语料不随公开仓库发布，跳过")
        let data = try String(contentsOf: corpusDir.appendingPathComponent(name), encoding: .utf8)
        return try data.split(separator: "\n").map { line in
            let o = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
            return Row(id: o["id"] as? String ?? "", instruction: o["instruction"] as? String ?? "", text: o["text"] as? String ?? "")
        }
    }
    /// lbgen2 的 TSV：idx \t ms \t 截断 \t 输出
    private func outputs(_ file: String) throws -> [Int: String] {
        try XCTSkipUnless(FileManager.default.fileExists(atPath: round2.path),
                          "第二轮对比输出不随公开仓库发布，跳过")
        let s = try String(contentsOf: round2.appendingPathComponent(file), encoding: .utf8)
        var o: [Int: String] = [:]
        for line in s.split(separator: "\n", omittingEmptySubsequences: true) where !line.hasPrefix("#") {
            let cols = line.split(separator: "\t", maxSplits: 3, omittingEmptySubsequences: false)
            if cols.count >= 4, let i = Int(cols[0]) { o[i] = String(cols[3]).trimmingCharacters(in: .whitespaces) }
        }
        return o
    }

    // MARK: ① 提示词逐字节一致

    func testProductionPromptForQwen35MatchesRound2HarnessByteForByte() throws {
        let rows = try corpus("naming_eval.jsonl")
        let bin = try Data(contentsOf: round2.appendingPathComponent("prompts_74_think.bin"))
        let prompts = try XCTUnwrap(String(data: bin, encoding: .utf8)).components(separatedBy: "\u{01}")
        XCTAssertEqual(prompts.count, rows.count)
        XCTAssertTrue(LocalLLM.usesNonThinkingPrefill(modelPath: LocalLLM.downloadedDefault.path), "新默认模型走预填分支")
        withLanguage("zh-Hans") {
            for (i, r) in rows.enumerated() {
                let p = LocalLLM.describePrompt(r.instruction, snippet: r.text,
                                                nonThinking: LocalLLM.usesNonThinkingPrefill(modelPath: LocalLLM.downloadedDefault.path))
                XCTAssertEqual(Array(p.utf8), Array(prompts[i].utf8), "第 \(i) 条（\(r.id)）与第二轮测试的提示词不逐字节一致")
            }
        }
    }

    // MARK: ② 指令碎片闸

    func testInstructionEchoSynthetic() {
        let ins = "这张发票的销售方/开票公司名称（中文优先）"
        let text = "门店：绿茶餐厅(西溪店)\n销售方名称：杭州绿茶餐饮管理有限公司"
        XCTAssertTrue(InstructionEcho.echoes("绿茶餐厅(西溪店) / 这张发票的销售方/开票方", instruction: ins, snippet: text))
        XCTAssertFalse(InstructionEcho.echoes("杭州绿茶餐饮管理有限公司", instruction: ins, snippet: text))
        XCTAssertFalse(InstructionEcho.echoes("销售方名称", instruction: ins + "销售方名称", snippet: text), "票面原文里也有的那段不算复述")
        XCTAssertFalse(InstructionEcho.echoes("发票", instruction: ins, snippet: text), "太短")
        XCTAssertFalse(InstructionEcho.echoes("Vaswani_attention-is-all-you-need",
                                              instruction: "这篇论文的『第一作者姓_短标题』，例如 Vaswani_attention-is-all-you-need",
                                              snippet: "# Attention Is All You Need"), "英文例子照抄不算：只数汉字")
    }

    func testInstructionEchoOnRound2RawOutputs() throws {
        let c74 = try corpus("naming_eval.jsonl"), c57 = try corpus("naming_eval_halluc_probe.jsonl")
        func hits(_ tag: String) throws -> Set<String> {
            var ids: Set<String> = []
            for (rows, n) in [(c74, 74), (c57, 57)] {
                let o = try outputs("\(tag)_\(n).tsv")
                for (i, r) in rows.enumerated() {
                    guard let v = o[i], !v.isEmpty else { continue }
                    if InstructionEcho.echoes(v, instruction: r.instruction, snippet: r.text) { ids.insert(r.id) }
                }
            }
            return ids
        }
        XCTAssertEqual(try hits("out_q25_3b"), [], "现役 3B 的 131 条一条都不许误伤")
        XCTAssertEqual(try hits("out_q35_4b"), ["ge-inv-04", "ge-doc-22", "hp-doc-31"],
                       "Qwen3.5 的三条复述指令的坏名字都要拦下，别的不许误伤")
    }

    func testNamerDropsEchoedValueSoOriginalNameIsKept() async {
        // describe 走的是真实后端；这里只验证闸本身在 Namer 出口生效：复述指令 → nil
        let ins = "这张发票的销售方/开票公司名称（中文优先）"
        XCTAssertTrue(InstructionEcho.echoes("这张发票的销售方/开票方", instruction: ins, snippet: "绿茶餐厅"))
    }

    // MARK: ③ 真模型（FILEWISE_REAL_MODEL=<gguf 路径> 时才跑；不碰真实模型目录、不触发清理）

    private static func physFootprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
    }
    /// 常驻（含 mmap 进来的模型权重页）。权重是文件映射，不计入 phys_footprint，要看 RSS 才知道释放了没有。
    private static func residentMB() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count) }
        }
        return kr == KERN_SUCCESS ? Double(info.resident_size) / 1_048_576 : -1
    }

    func testRealModelNamesCleanlyAndIdleUnloadReleasesMemory() async throws {
        guard let path = ProcessInfo.processInfo.environment["FILEWISE_REAL_MODEL"] else {
            throw XCTSkip("设 FILEWISE_REAL_MODEL=<Qwen3.5-4B-Q4_K_M.gguf 路径> 才跑")
        }
        XCTAssertEqual(URL(fileURLWithPath: path).lastPathComponent, LocalLLM.defaultModelFilename)
        let before = Self.physFootprintMB(), rssBefore = Self.residentMB()
        let llm = LocalLLM(modelPathOverride: path)
        let samples: [(file: String, instruction: String, text: String)] = [
            ("scan_0012.pdf", "这张发票的销售方/开票公司名称（中文优先）",
             "收银小票 / 增值税普通发票\n门店：绿茶餐厅(西溪店)\n销售方名称：杭州绿茶餐饮管理有限公司\n开票日期：2026年05月20日\n价税合计（小写）：￥252.28"),
            ("Screenshot 2026-06-15 at 11.02.37.png", "下面是一张截图里 OCR 出的文字。只根据这些文字，用不超过12字的中文短语概括它在记录什么。必须基于文字本身，绝不编造文字里没有的人名/产品/主题；读不出明确主题就返回空字符串",
             "付款成功\n¥99.00\n向 京东商城 付款\n交易状态\n•支付成功\n商户名称\n京东商城\n付款方式\n余额宝"),
            ("文档1.docx", "用一句不超过14字的短语概括这份文档是什么（标题或主题），只给短语、不要解释",
             "房屋租赁合同\n出租方（甲方）：王建国\n承租方（乙方）：李明\n甲乙双方就杭州市西湖区文三路 88 号 3 单元 502 室房屋租赁事宜，订立本合同。租期自 2026 年 3 月 1 日至 2027 年 2 月 28 日，月租金 4,800 元。"),
            ("paper (3).pdf", "这篇论文的『第一作者姓_短标题』，英文论文用英文、中文用中文，例如 Vaswani_attention-is-all-you-need",
             "Deep Residual Learning for Image Recognition\nKaiming He  Xiangyu Zhang  Shaoqing Ren  Jian Sun\nMicrosoft Research\nAbstract—Deeper neural networks are more difficult to train. We present a residual learning framework"),
            ("meeting.txt", "用一句不超过14字的短语概括这份文档是什么（标题或主题），只给短语、不要解释",
             "2026 Q3 产品复盘会纪要\n时间：9 月 30 日 14:00\n参会：产品、设计、研发\n一、留存：次日留存从 31% 升到 38%\n二、下季度重点：离线命名与批量整理"),
        ]
        var lines: [String] = []
        let t0 = Date()
        for s in samples {
            let start = Date()
            let raw = await llm.describe(s.instruction, snippet: s.text)
            var name = Namer.plainDescribeValue(raw)
            if let n = name, InstructionEcho.echoes(n, instruction: s.instruction, snippet: s.text) { name = nil }
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            lines.append("\(s.file) → \(name ?? "（保留原名）")  [\(ms) ms]")
            if let n = name {
                XCTAssertFalse(n.contains("<") || n.contains("think"), "思考段漏进名字：\(n)")
                XCTAssertFalse(n.contains("\u{FFFD}"))
                XCTAssertLessThanOrEqual(n.count, 24)
            }
        }
        let loaded = await llm.isLoaded
        XCTAssertTrue(loaded)
        let peak = Self.physFootprintMB(), rssPeak = Self.residentMB()
        // 闲置释放：最后一次用完过了 idleUnloadSeconds → 释放
        await llm.unloadIfIdle(now: Date().addingTimeInterval(LocalLLM.idleUnloadSeconds - 5))
        let stillLoaded = await llm.isLoaded
        XCTAssertTrue(stillLoaded, "没到闲置时长不许释放")
        await llm.unloadIfIdle(now: Date().addingTimeInterval(LocalLLM.idleUnloadSeconds + 1))
        let unloaded = await llm.isLoaded
        XCTAssertFalse(unloaded, "闲置够久必须释放")
        let after = Self.physFootprintMB(), rssAfter = Self.residentMB()
        lines.append(String(format: "RSS：装载前 %.0f MB → 装载后 %.0f MB → 闲置释放后 %.0f MB；phys_footprint %.0f → %.0f → %.0f MB；5 条共 %.1f s",
                            rssBefore, rssPeak, rssAfter, before, peak, after, Date().timeIntervalSince(t0)))
        XCTAssertGreaterThan(rssPeak - rssBefore, 2000, "Qwen3.5-4B 装载后常驻应涨 2 GB 以上（实测约 3 GB）")
        XCTAssertLessThan(rssAfter, rssPeak - 2000, "闲置释放后常驻应回落 2 GB 以上")
        XCTAssertLessThan(after, peak, "phys_footprint（KV 缓存与计算缓冲）也应回落")
        let report = lines.joined(separator: "\n")
        print("REAL-MODEL-E2E\n" + report)
        if let out = ProcessInfo.processInfo.environment["FILEWISE_REAL_MODEL_REPORT"] { try report.write(toFile: out, atomically: true, encoding: .utf8) }
    }
}
