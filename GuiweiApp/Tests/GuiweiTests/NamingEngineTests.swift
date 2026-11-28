import XCTest
@testable import Guiwei
import FilewiseCore

// v0.7.4 命名引擎接口（docs/2026-10-03-v0.7.4-方案.md「包 1」）：
// 提示词形状、纯文本 GBNF、内置模型纯文本输出的解析。
// 这三样一旦漂移，线上模型就会回到「垃圾输出 15/74」的接口（assistant 后少换行 + {"v"} 语法包装），
// 而且单测之外没有任何地方会报错——逐字一致驱动（docs/research/prodcheck-20261003/parity/）只在发版前跑。
// 所以这里把形状钉死，并且和驱动用的真实文件（g_plain.gbnf、make_prompts.py）逐字对齐。
final class NamingEngineTests: XCTestCase {

    private func repoRoot() -> URL {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { root.deleteLastPathComponent() }   // GuiweiTests → Tests → GuiweiApp → 仓库根（Filewise/）
        return root
    }

    private func withLanguage(_ code: String?, _ body: () throws -> Void) rethrows {
        let previous = Loc.shared.override
        Loc.shared.setOverride(code)
        defer { Loc.shared.setOverride(previous) }
        try body()
    }

    // MARK: - GBNF

    func testDescribeGBNFIsPlainTextNotJSONWrapper() {
        withLanguage("zh-Hans") {
            let g = LocalLLM.describeGBNF
            XCTAssertEqual(g, #"""
            root ::= name
            name ::= char{2,24}
            char ::= [^"\\{}:<>\n\r\t]
            """#)
            XCTAssertFalse(g.contains("\"v\""), "语法里不许再有 {\"v\":\"…\"} 包装")
        }
    }

    func testDescribeGBNFLengthFollowsLanguage() {
        withLanguage("en") { XCTAssertTrue(LocalLLM.describeGBNF.contains("char{2,48}")) }
        withLanguage("zh-Hans") { XCTAssertTrue(LocalLLM.describeGBNF.contains("char{2,24}")) }
    }

    // 生产语法必须和逐字一致驱动用的 g_plain.gbnf 是同一份（中文上限 24）。
    func testDescribeGBNFMatchesParityDriverGrammar() throws {
        let url = repoRoot().appendingPathComponent("GuiweiApp/Tests/Fixtures/prodcheck/g_plain.gbnf")
        let file = try String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        withLanguage("zh-Hans") { XCTAssertEqual(LocalLLM.describeGBNF, file) }
    }

    // MARK: - 提示词形状

    /// 从 make_prompts.py 取 system 文本，与驱动用的提示词同源。
    private func parityDriverSystemText() throws -> String {
        let url = repoRoot().appendingPathComponent("GuiweiApp/Tests/Fixtures/prodcheck/make_prompts.py")
        let py = try String(contentsOf: url, encoding: .utf8)
        let line = try XCTUnwrap(py.split(separator: "\n").first { $0.hasPrefix("SYS = \"") }, "make_prompts.py 里找不到 SYS")
        return String(line.dropFirst("SYS = \"".count).dropLast())
    }

    func testDescribePromptMatchesParityDriverShape() throws {
        let sys = try parityDriverSystemText()
        let instruction = "这张发票的销售方/开票公司名称（中文优先）"
        let snippet = "京东商城\n发票号码 88472019\n价税合计 99.00"
        withLanguage("zh-Hans") {
            // make_prompts.py --nl 的形状：assistant 后带换行
            let expected = "<|im_start|>system\n\(sys)<|im_end|>\n<|im_start|>user\n\(instruction)\n内容片段：\n\(snippet)<|im_end|>\n<|im_start|>assistant\n"
            XCTAssertEqual(LocalLLM.describePrompt(instruction, snippet: snippet), expected)
        }
    }

    func testDescribePromptEndsWithAssistantNewlineAndNoJSONTemplate() {
        withLanguage("zh-Hans") {
            let p = LocalLLM.describePrompt("概括一下", snippet: "正文")
            XCTAssertTrue(p.hasSuffix("<|im_start|>assistant\n"), "assistant 后必须有换行")
            XCTAssertFalse(p.hasSuffix("<|im_start|>assistant\n\n"), "只许一个换行")
            XCTAssertFalse(p.contains("{\"v\""), "提示词里不能展示 JSON 模板，否则弱模型会照抄占位符")
        }
    }

    func testDescribePromptTruncatesSnippetTo500AndKeepsMarkerOnce() {
        withLanguage("zh-Hans") {
            let long = String(repeating: "甲", count: 800)
            let p = LocalLLM.describePrompt("概括一下", snippet: long)
            XCTAssertTrue(p.contains(String(repeating: "甲", count: 500) + "<|im_end|>"))
            XCTAssertFalse(p.contains(String(repeating: "甲", count: 501)))
            // 桥靠这个分界把「不变前缀」存进槽，它必须在提示词里恰好出现一次
            XCTAssertEqual(p.components(separatedBy: "内容片段：\n").count - 1, 1)
        }
    }

    // 审查 F4：存量 Qwen3-1.7B 是混合思考模型，assistant 后要预填空思考段（官方模板 enable_thinking=false 的形状）；
    // 3B / 0.5B 的提示词必须保持逐字不变（逐字一致驱动钉的就是这个形状）。
    func testNonThinkingPrefillOnlyForTheLegacyQwen3FileAndLeavesOtherPromptsUntouched() {
        withLanguage("zh-Hans") {
            let plain = LocalLLM.describePrompt("概括一下", snippet: "正文")
            let thinking = LocalLLM.describePrompt("概括一下", snippet: "正文", nonThinking: true)
            XCTAssertEqual(thinking, plain + "<think>\n\n</think>\n\n")
            XCTAssertTrue(thinking.hasPrefix(plain), "不变前缀不动：前缀槽照常复用")
            XCTAssertEqual(LocalLLM.describePrompt("概括一下", snippet: "正文", nonThinking: false), plain)
        }
        let dir = "/Users/x/Library/Application Support/Filewise/models/"
        XCTAssertTrue(LocalLLM.usesNonThinkingPrefill(modelPath: dir + "Qwen3-1.7B-Q4_K_M.gguf"))
        XCTAssertTrue(LocalLLM.usesNonThinkingPrefill(modelPath: dir + "qwen3-1.7b-q4_k_m.gguf"), "文件名比较不分大小写")
        XCTAssertFalse(LocalLLM.usesNonThinkingPrefill(modelPath: dir + "qwen2.5-3b-instruct-q4_k_m.gguf"), "3B 不是思考模型")
        XCTAssertTrue(LocalLLM.usesNonThinkingPrefill(modelPath: dir + "Qwen3.5-4B-Q4_K_M.gguf"), "0.9.0 默认模型 Qwen3.5-4B 是混合思考模型，必须预填")
        XCTAssertTrue(LocalLLM.usesNonThinkingPrefill(modelPath: LocalLLM.downloadedDefault.path))
        XCTAssertFalse(LocalLLM.usesNonThinkingPrefill(modelPath: dir + "qwen2.5-0.5b-instruct-q4_k_m.gguf"))
        XCTAssertFalse(LocalLLM.usesNonThinkingPrefill(modelPath: dir + "Qwen3-4B-Instruct-2507-Q4_K_M.gguf"), "只认那两个精确文件名")
        XCTAssertFalse(LocalLLM.usesNonThinkingPrefill(modelPath: nil))
    }

    func testDescribePromptFallbackLanguageFollowsInterface() {
        withLanguage("en") { XCTAssertTrue(LocalLLM.describePrompt("x", snippet: "y").contains("判断不了时用English。")) }
        withLanguage("zh-Hans") { XCTAssertTrue(LocalLLM.describePrompt("x", snippet: "y").contains("判断不了时用中文。")) }
    }

    // MARK: - 内置模型纯文本输出

    func testPlainDescribeValueTrimsAndRejectsEmpty() {
        XCTAssertEqual(Namer.plainDescribeValue("京东商城支付成功"), "京东商城支付成功")
        XCTAssertEqual(Namer.plainDescribeValue("  Anker氮化镓充电器订单详情 \n"), "Anker氮化镓充电器订单详情")
        XCTAssertEqual(Namer.plainDescribeValue("Attention Is All You Need"), "Attention Is All You Need", "名字里的空格要保留")
        XCTAssertNil(Namer.plainDescribeValue(nil))
        XCTAssertNil(Namer.plainDescribeValue(""))
        XCTAssertNil(Namer.plainDescribeValue("   \n\t "))
    }

    // 纯文本路径不再做 JSON 解析：模型吐出什么（语法已限定字符集）就是什么，不能被「{…}」逻辑误吞。
    func testPlainDescribeValueDoesNotParseJSON() {
        XCTAssertEqual(Namer.plainDescribeValue("版本1.0"), "版本1.0")
        // 审查 F5：模型照抄的字段标签要剥掉（全角冒号不在 GBNF 排除集里，会原样进文件名）
        XCTAssertEqual(Namer.plainDescribeValue("文档标题：用户反馈及产品改进计划"), "用户反馈及产品改进计划")
        XCTAssertEqual(Namer.plainDescribeValue("主题：Q3 路线图"), "Q3 路线图")
        XCTAssertEqual(Namer.plainDescribeValue("  截图主题： 微信读书笔记 "), "微信读书笔记")
        XCTAssertEqual(Namer.plainDescribeValue("销售方：北京某某科技有限公司"), "北京某某科技有限公司")
        XCTAssertEqual(Namer.plainDescribeValue("Title：Attention Is All You Need"), "Attention Is All You Need")
        XCTAssertEqual(Namer.plainDescribeValue("subject: Weekly report"), "Weekly report")
        XCTAssertNil(Namer.plainDescribeValue("文档标题："), "只剩标签 = 没有名字")
        // 名字中间的冒号、以及不是标签的开头，一律不动
        XCTAssertEqual(Namer.plainDescribeValue("数据保护影响评估更新：新法规生效"), "数据保护影响评估更新：新法规生效")
        XCTAssertEqual(Namer.plainDescribeValue("V2.0更新日志：新增暗色模式"), "V2.0更新日志：新增暗色模式")
        XCTAssertEqual(Namer.plainDescribeValue("标题党研究"), "标题党研究", "标签词后面没有冒号不是标签")
        XCTAssertEqual(Namer.plainDescribeValue("主题乐园攻略：门票与交通"), "主题乐园攻略：门票与交通")
        XCTAssertEqual(Namer.plainDescribeValue("a{b}c"), "a{b}c")
    }

    // MARK: - Ollama 的 JSON 路径保持原样

    func testDescribeValueFromJSON() {
        XCTAssertEqual(Namer.describeValue(fromJSON: #"{"v":"上海宜家"}"#), "上海宜家")
        XCTAssertEqual(Namer.describeValue(fromJSON: #"{"v":"  上海宜家 "}"#), "上海宜家")
        XCTAssertEqual(Namer.describeValue(fromJSON: "好的：\n" + #"{"v":"微信对话_项目报价"}"# + "\n以上"), "微信对话_项目报价")
        XCTAssertNil(Namer.describeValue(fromJSON: #"{"v":""}"#))
        XCTAssertNil(Namer.describeValue(fromJSON: #"{"x":"y"}"#))
        XCTAssertNil(Namer.describeValue(fromJSON: "没有 JSON"))
    }

    // 右花括号在左花括号之前：以前会取出反向区间直接崩溃
    func testDescribeValueFromJSONReversedBracesDoesNotCrash() {
        XCTAssertNil(Namer.describeValue(fromJSON: "} 乱序 {"))
        XCTAssertNil(Namer.describeValue(fromJSON: "}{"))
    }
}
