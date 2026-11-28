import XCTest
@testable import Guiwei

// grounded() ——「诚实闸门」：AI 命名低置信时保留原名不改。它过松等于闸门漏气，
// 会把编造的主题当成有据，直接改错用户的文件名。所以本文件的重心是负空间：
// 证明「不该判有据的」确实判不出有据，而不是只证明正例还在。
//
// 三块并重：
//   ① 104 例对抗语料全量回归（docs/research/grounded-eval/corpus.json，
//      长期挂在 STATUS 的「grounded 104 例 harness 接进 swift test」这一项）
//   ② 低信息量负空间探针——2026-09-19 轻量脑 A/B 的 7 条实测误判样本，原文逐字冻结在此
//   ③ 反误伤正例——收紧判据时最容易被顺手误杀的短中文名 / 编号 / 版本号
final class GroundedGateTests: XCTestCase {

    // MARK: - ① 104 例对抗语料全量回归

    private struct GroundedCase: Decodable {
        let topic: String
        let text: String
        let expected: Bool
        let confidence: String   // clear = 标签无争议；boundary = 已知政策分歧
        let bucket: String
        let why: String
    }

    private func loadCorpus() throws -> [GroundedCase] {
        // 语料是仓库里的长期资产（已入 git），不复制一份进测试目录，避免两份漂移。
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { root.deleteLastPathComponent() }   // GuiweiTests → Tests → GuiweiApp → 仓库根
        let url = root.appendingPathComponent("docs/research/grounded-eval/corpus.json")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: url.path),
                          "对抗语料不随公开仓库发布，跳过（语料里有疑似真实证件号的字符串）")
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode([GroundedCase].self, from: data)
    }

    // clear 桶 = 标签无争议，必须 74/74 全对。任何一条挂掉都是真回归。
    func testCorpusClearCasesAllPass() throws {
        let cases = try loadCorpus()
        XCTAssertEqual(cases.count, 104, "语料条数变了，先确认是有意扩充还是文件被改坏")

        let clear = cases.filter { $0.confidence == "clear" }
        XCTAssertEqual(clear.count, 74, "clear 例数变了")

        var failures: [String] = []
        for c in clear where ScenarioDetector.grounded(c.topic, in: c.text) != c.expected {
            failures.append("[\(c.bucket)] topic=\(c.topic) 期望 \(c.expected) 实得 \(!c.expected)｜\(c.why)")
        }
        XCTAssertTrue(failures.isEmpty, "clear 桶出现 \(failures.count) 条回归：\n" + failures.joined(separator: "\n"))
    }

    // boundary 桶 = 已知政策分歧（例：英文只命中一个词、全角半角、大小写驼峰），
    // 按 docs/research/2026-07-09-grounded对抗验证.md 的口径「不当 bug 修」。
    // 但它们也不能随手漂移，所以在这里锁一个数量快照：分歧条数变了就得有人解释为什么。
    func testCorpusBoundaryDisagreementCountIsStable() throws {
        let cases = try loadCorpus()
        let boundary = cases.filter { $0.confidence == "boundary" }
        XCTAssertEqual(boundary.count, 30, "boundary 例数变了")

        let disagreeing = boundary.filter { ScenarioDetector.grounded($0.topic, in: $0.text) != $0.expected }
        XCTAssertEqual(disagreeing.count, 10,
                       "boundary 分歧数从 10 变成 \(disagreeing.count)：\n"
                       + disagreeing.map { "  · \($0.topic)｜\($0.why)" }.joined(separator: "\n"))
    }

    // MARK: - ② 低信息量负空间探针（2026-09-19 轻量脑 A/B 实测误判）

    // Qwen3-1.7B V2 判定为 grounded 的 26 条输出里，有 7 条其实是纯标点「, 」撞对——
    // 逗号几乎在任何原文里都找得到。原文逐字冻结在这里（来自 A/B 的真实 OCR / 文档文本），
    // 不引用 docs/research/lightbrain-ab/ 下的中间产物，避免那些文件被清理后测试静默失效。
    // 缺陷与模型无关：现役 Qwen2.5-3B 同样成立，只是它极少产出这类短串。
    private static let lowInfoMisjudgedSamples: [(id: String, scenario: String, text: String)] = [
        ("ge-doc-19", "document",
         "3.2 Model Architecture\nWe propose a Sparse Attention Transformer that reduces quadratic complexity to O(n log n) by restricting each token to attend only to a local window and a small set of global anchors. Training was conducted on 64 A100 GPUs for 14 days, with a batch size of 2048 sequences per step.\n3.3 Ablation Studies\nRemoving the global anchors degrades BLEU score by 1.8 points on the WMT'14 En-De benchmark."),
        ("ge-doc-23", "document",
         "IPCC Working Group II — Regional Impact Summary, Section 4.3\nEvidence continues to accumulate that climate change is accelerating glacial retreat in the Hindu Kush Himalaya region, with an estimated 24% loss of ice mass since 1975. Downstream communities dependent on glacial meltwater for irrigation face increasing seasonal variability in water availability."),
        ("ge-doc-25", "document",
         "Course Notes: CS 231n, Lecture 8 — Convolutional Architectures\nA convolutional neural network differs from a standard fully-connected neural network in that it exploits spatial locality through shared filter weights. This reduces the parameter count of the first layer from roughly 150 million to under 10,000 for a 224x224 RGB input image."),
        ("ge-doc-31", "document",
         "We propose a novel architecture based entirely on attention mechanisms, eliminating recurrent and convolutional layers altogether. Experiments on the WMT 2014 English-to-German translation task show our model achieves state-of-the-art BLEU scores while requiring significantly less training time than prior recurrent approaches."),
        ("smoke-02", "invoice",
         "增值税电\n子\n普通发票\n销售\n方\n：北京星巴克咖啡有限公司\n购买\n方\n：变量资本管理有限公司\n项\n目\n：餐饮服务费\n金\n额：\n人\n民\n币 ¥1,280.00 元\n开票\n日\n期：2026年3\n月\n15\n日"),
        ("smoke-04", "document",
         "# Attention Is All You Need\nWe propose the Transformer, a model architecture relying entirely on\nself-attention mechanisms, dispensing with recurrence and convolutions.\nExperiments on machine translation show these models to be superior in quality."),
        ("smoke-06", "screenshot",
         "微信对话\n张总：报价确认了吗\n我：已发邮件，含税总价¥86,000\n张总：收到，下周签合同"),
    ]

    func testPurePunctuationIsNeverGrounded() {
        for sample in Self.lowInfoMisjudgedSamples {
            XCTAssertFalse(ScenarioDetector.grounded(", ", in: sample.text),
                           "\(sample.id)（\(sample.scenario)）：纯标点「, 」撞上原文里的逗号，被误判为有据")
        }
    }

    // 同一缺陷不能只在 ≤2 字分支被堵住。「...」长度为 3，走的是 verbatim 行，
    // 修复前同样判有据——所以这一组专门压长度 ≥3 的纯标点。
    func testPunctuationOnlyCandidatesAcrossLengths() {
        let text = "We propose the Transformer, a model architecture (relying entirely on self-attention)... see Sec. 3.2."
        for topic in [", ", "..", "...", "....", "(", "()", "、、、", "——", "…", "……", " ", "\t\n", "，。"] {
            XCTAssertFalse(ScenarioDetector.grounded(topic, in: text),
                           "纯标点 / 纯空白候选 \(topic.debugDescription) 不该被判有据")
        }
    }

    func testSingleCharRepetitionIsNeverGrounded() {
        XCTAssertFalse(ScenarioDetector.grounded("aaa", in: "aaa bbb ccc"), "单字符重复即便原样出现也不是证据")
        XCTAssertFalse(ScenarioDetector.grounded("000000", in: "账号 000000 已注销"))
        XCTAssertFalse(ScenarioDetector.grounded("哈哈", in: "哈哈哈哈哈，笑死"))
        XCTAssertFalse(ScenarioDetector.grounded("！！！", in: "重要！！！请查收"))
    }

    func testShortPureDigitsAreNeverGrounded() {
        XCTAssertFalse(ScenarioDetector.grounded("1.0", in: "版本 1.0 发布"), "1~2 位纯数字撞对不算证据")
        XCTAssertFalse(ScenarioDetector.grounded("1", in: "第 1 章"))
        XCTAssertFalse(ScenarioDetector.grounded("12", in: "共 12 页"))
        XCTAssertFalse(ScenarioDetector.grounded("99", in: "售价 99 元"))
    }

    // MARK: - ③ 反误伤：收紧判据时最容易被顺手误杀的正例

    // 中文 2 字词是合法文件名，语料 cn_boundary 整桶覆盖这类；单个汉字在发票场景里也可能真有据。
    func testShortChineseNamesStillGrounded() {
        XCTAssertTrue(ScenarioDetector.grounded("合同", in: "本合同自签署之日起生效"), "2 字中文词是合法文件名")
        XCTAssertTrue(ScenarioDetector.grounded("发票", in: "增值税电子普通发票"))
        XCTAssertTrue(ScenarioDetector.grounded("税", in: "应税项目 税率 6% 税额 76.80"), "语料 edge 桶判定单字「税」在发票里真有据")
    }

    // 2026-07-09 verbatim 一行修复保住的那批：单 token / 编号 / 版本号。
    // 它们都是纯数字或数字字母混排，是低信息量闸最容易误伤的一类，必须继续判有据。
    func testIdentifiersAndVersionsStillGrounded() {
        XCTAssertTrue(ScenarioDetector.grounded("12306", in: "购票渠道：铁路12306"), "5 位发票 / 服务号不是低信息量")
        XCTAssertTrue(ScenarioDetector.grounded("000001", in: "平安银行（000001.SZ）"), "股票代码有 2 个不同数字，非单字符重复")
        XCTAssertTrue(ScenarioDetector.grounded("V2.0", in: "版本：V2.0"), "含字母，不算纯数字短串")
        XCTAssertTrue(ScenarioDetector.grounded("INV-2026-0417", in: "发票编号 inv-2026-0417 已生成"))
        XCTAssertTrue(ScenarioDetector.grounded("2020", in: "2020 年度审计报告"), "4 位年份不是短数字串")
        XCTAssertTrue(ScenarioDetector.grounded("Q3", in: "Q3 revenue grew 12%"), "2 字拉丁携带真实信息，不在收紧范围")
    }

    // MARK: - 低信息量判据本身（单测，与 grounded 解耦）

    func testIsLowInformationClassification() {
        for t in [", ", "  ", "...", "、、", "aaa", "000000", "666", "1", "1.0", "12", "！！"] {
            XCTAssertTrue(ScenarioDetector.isLowInformation(t), "\(t.debugDescription) 应判为低信息量")
        }
        for t in ["税", "合同", "Q3", "V2.0", "12306", "000001", "2020", "iPhone15", "INV-2026-0417"] {
            XCTAssertFalse(ScenarioDetector.isLowInformation(t), "\(t.debugDescription) 不该被判为低信息量")
        }
    }
}
