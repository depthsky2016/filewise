import XCTest
@testable import Guiwei

// v0.7.4 F01 实测：真实抽取 + 真实本地模型（只读加载 ~/Library/Application Support/Filewise/models），
// 「键盘快速扫过 10 个文件，停在最后一个」——旧行为（每次选中立刻开跑、切走不取消）对新行为（250 ms 防抖 + 取消传播）。
// 默认跳过（要加载 2.1 GB 模型、跑一分钟左右）；FW_PERF_REAL=1 才跑。同批交替配对，只认相对差异。
// 注意：模型加载过的进程退出时会撞上已知的 ggml-metal 析构断言（GGML_ASSERT rsets->data count，v0.7.4 包 1 第 4 项在修），
// 所以 swift test 的退出码可能非 0；测试结论以前面打印的 `Executed … 0 failures` 和 `[F01 perf]` 行为准。
final class SelectionRealPipelinePerfTests: XCTestCase {
    private var telemetryWasEnabled = true
    private var workDir: URL!

    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FW_PERF_REAL"] == "1", "设 FW_PERF_REAL=1 才跑真实模型实测")
        try XCTSkipUnless(LocalLLM.hasBaseModel, "本机没有内置本地模型")
        // 遥测关掉：scenarioDetected / flow_result(model_load) 都会真发到生产遥测（TelemetryFrictionEventsTests 同款约定），测试绝不外发
        telemetryWasEnabled = Telemetry.isEnabled
        Telemetry.isEnabled = false
        workDir = FileManager.default.temporaryDirectory.appendingPathComponent("SelectionRealPerf-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        // 绝大多数用户没装 Ollama，走的是内置 llama.cpp。本机恰好跑着 Ollama，会把请求截走——
        // 把 Ollama 端点指到一个不可达地址，让这条测试走用户的真实默认路径（只作用于测试进程自己的 defaults 域）。
        previousEndpoint = UserDefaults.standard.object(forKey: "ollamaEndpoint")
        UserDefaults.standard.set("http://127.0.0.1:9", forKey: "ollamaEndpoint")
    }

    private var previousEndpoint: Any?

    override func tearDownWithError() throws {
        Telemetry.isEnabled = telemetryWasEnabled
        if let workDir { try? FileManager.default.removeItem(at: workDir) }
        if let previousEndpoint { UserDefaults.standard.set(previousEndpoint, forKey: "ollamaEndpoint") }
        else { UserDefaults.standard.removeObject(forKey: "ollamaEndpoint") }
    }

    // 每个文件的句子都以「。」结尾，没有可直接当标题的首行 → 通用文档分支必走本地模型
    private static let topics = [
        "本季度华东区域的销售回款进度整体偏慢，主要原因是两家大客户的付款审批周期延长。财务部建议下月起把对账节奏提前一周。",
        "新版本的离线语音识别模块在嘈杂环境下的字错误率明显下降。测试组在地铁、咖啡厅和开放式办公室三种场景各采集了两百条样本。",
        "公司计划在明年第一季度完成办公网络的整体升级。方案包括更换核心交换机、部署新的无线接入点以及统一身份认证。",
        "用户调研显示，超过六成的受访者希望文件整理工具能够自动识别发票和合同。其余受访者更关心隐私和本地处理能力。",
        "本周的产品评审会确定了下一个版本的范围。团队决定优先优化浏览响应速度，再考虑增加新的整理场景。",
        "实验室最新的材料测试报告指出，新型复合板材在高温高湿环境下仍保持了良好的结构强度。后续还需要进行长期老化试验。",
        "市场部提交了秋季推广活动的预算申请，重点投放在短视频平台和行业垂直社区。预计转化成本较去年下降百分之十五。",
        "运维团队总结了上个月的三次服务中断事件。根因分别是证书过期、磁盘写满和一次错误的配置发布，均已补充监控告警。",
        "法务部对新的数据处理协议做了逐条审阅，建议在跨境传输和保存期限两处补充明确条款，并增加用户撤回同意的流程说明。",
        "课程大纲覆盖了统计学基础、线性回归、分类模型和模型评估四个单元。每个单元配有实操练习和一次小测验。",
    ]

    private func makeFiles() throws -> [URL] {
        try Self.topics.enumerated().map { i, text in
            let url = workDir.appendingPathComponent("文档\(i).txt")
            try Data(text.utf8).write(to: url)
            return url
        }
    }

    /// 旧行为：每次选中立刻开跑，切走不取消（与 v0.7.3 的 ActionPane.load 等价）。返回最后一个文件「选中 → 出结果」的秒数。
    @MainActor
    private func runOld(_ urls: [URL], intervalMs: UInt64) async throws -> Double {
        let s = BrowserState()
        s.scenarioStore = ScenarioCache()    // 全新缓存
        var pending: [Task<ScenarioMatch, Never>] = []
        var lastStart = Date()
        for url in urls {
            lastStart = Date()
            pending.append(Task { await s.scenario(for: url) })     // 旧：每个都真跑，没人取消
            try await Task.sleep(nanoseconds: intervalMs * 1_000_000)
        }
        _ = await pending.last!.value
        let latency = Date().timeIntervalSince(lastStart)
        for t in pending { _ = await t.value }                       // 收尾：等前面遗留的都跑完，别污染下一轮
        return latency
    }

    /// 新行为：250 ms 防抖 + 切走取消。
    @MainActor
    private func runNew(_ urls: [URL], intervalMs: UInt64) async throws -> Double {
        let s = BrowserState()
        s.scenarioStore = ScenarioCache()
        var previous: Task<ScenarioMatch?, Never>?
        var lastStart = Date()
        var lastTask: Task<ScenarioMatch?, Never>!
        for url in urls {
            previous?.cancel()                                       // 选中切走：旧任务被取消
            lastStart = Date()
            lastTask = Task { await s.scenarioForSelection(url) }    // 默认 250 ms 防抖
            previous = lastTask
            try await Task.sleep(nanoseconds: intervalMs * 1_000_000)
        }
        let result = await lastTask.value
        XCTAssertNotNil(result, "停下来的最后一个文件必须有结果")
        return Date().timeIntervalSince(lastStart)
    }

    @MainActor
    func testTenFileScanLastFileWaitBeforeAfter() async throws {
        let urls = try makeFiles()
        Namer.lastProbe = .distantPast                              // 作废「Ollama 可达」的缓存，下一次调用重新探测
        let reachable = await Namer.probeOllama()
        XCTAssertFalse(reachable, "测试里必须走内置模型路径")
        await LocalLLM.shared.warmup()                              // 模型加载 + Metal 现编不计入对比
        // 先单文件跑一次：既预热，也给出「一个文件本身要多久」的参照
        let solo = Date()
        let one = await ScenarioAnalysis.compute(url: urls[0], model: "qwen2.5:7b", allowDownload: false)
        let soloSec = Date().timeIntervalSince(solo)
        XCTAssertNotNil(one)
        print(String(format: "[F01 perf] 单个文件完整识别（抽取 + 本地模型）参照：%.2f s；场景 kind = %@", soloSec, one?.match.kind.rawValue ?? "nil"))

        var oldSec: [Double] = [], newSec: [Double] = []
        let interval: UInt64 = 120    // 方向键按住扫过：每 120 ms 换一个文件
        for round in 0..<3 {
            if round % 2 == 0 {
                oldSec.append(try await runOld(urls, intervalMs: interval))
                newSec.append(try await runNew(urls, intervalMs: interval))
            } else {
                newSec.append(try await runNew(urls, intervalMs: interval))
                oldSec.append(try await runOld(urls, intervalMs: interval))
            }
        }
        let fmt = { (a: [Double]) in a.map { String(format: "%.2f", $0) }.joined(separator: " / ") }
        let om = oldSec.sorted()[1], nm = newSec.sorted()[1]
        print("[F01 perf] 扫过 10 个文件、停在最后一个：最后一个的等待（选中 → 出结果）· 旧 \(fmt(oldSec)) s · 新 \(fmt(newSec)) s · 中位数 旧 \(String(format: "%.2f", om)) s → 新 \(String(format: "%.2f", nm)) s（3 轮交替配对）")
        XCTAssertLessThan(nm, om, "新行为不该比旧行为慢")
    }
}
