import XCTest
@testable import Guiwei

// v0.7.4 F02 实测：真实抽取 + 真实本地模型（只读加载），同批交替配对。默认跳过；FW_PERF_REAL=1 才跑。
//  ① 场景卡读过一个文件后，再点「AI 起个好名字」：旧 = 从头抽取 + 推理一遍；新 = 读缓存。
//  ② 采纳改名后选中跳到新 URL：旧 = 整条重算；新 = 迁移后命中。
// 注意：模型加载过的进程退出时会撞已知的 ggml-metal 析构断言（见 SelectionRealPipelinePerfTests 头部），结果以打印行为准。
final class ScenarioCacheRealPipelinePerfTests: XCTestCase {
    private var telemetryWasEnabled = true
    private var workDir: URL!
    private var previousEndpoint: Any?

    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FW_PERF_REAL"] == "1", "设 FW_PERF_REAL=1 才跑真实模型实测")
        try XCTSkipUnless(LocalLLM.hasBaseModel, "本机没有内置本地模型")
        // 遥测关掉：scenarioDetected / flow_result(model_load) 都会真发到生产遥测（TelemetryFrictionEventsTests 同款约定），测试绝不外发
        telemetryWasEnabled = Telemetry.isEnabled
        Telemetry.isEnabled = false
        workDir = FileManager.default.temporaryDirectory.appendingPathComponent("ScenarioCacheRealPerf-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        setenv("FILEWISE_HOME", workDir.appendingPathComponent("home").path, 1)
        previousEndpoint = UserDefaults.standard.object(forKey: "ollamaEndpoint")
        UserDefaults.standard.set("http://127.0.0.1:9", forKey: "ollamaEndpoint")   // 走用户的默认路径（内置模型），不被本机 Ollama 截走
    }

    override func tearDownWithError() throws {
        Telemetry.isEnabled = telemetryWasEnabled
        unsetenv("FILEWISE_HOME")
        if let workDir { try? FileManager.default.removeItem(at: workDir) }
        if let previousEndpoint { UserDefaults.standard.set(previousEndpoint, forKey: "ollamaEndpoint") }
        else { UserDefaults.standard.removeObject(forKey: "ollamaEndpoint") }
    }

    private static let texts = [
        "新版本的离线语音识别模块在嘈杂环境下的字错误率明显下降。测试组在地铁、咖啡厅和开放式办公室三种场景各采集了两百条样本。",
        "公司计划在明年第一季度完成办公网络的整体升级。方案包括更换核心交换机、部署新的无线接入点以及统一身份认证。",
        "运维团队总结了上个月的三次服务中断事件。根因分别是证书过期、磁盘写满和一次错误的配置发布，均已补充监控告警。",
    ]

    private func median(_ a: [Double]) -> Double { a.sorted()[a.count / 2] }

    @MainActor
    func testManualNameButtonAndAdoptedRenameBeforeAfter() async throws {
        Namer.lastProbe = .distantPast
        let reachable = await Namer.probeOllama()
        XCTAssertFalse(reachable, "测试里必须走内置模型路径")
        await LocalLLM.shared.warmup()

        let s = BrowserState()
        s.scenarioStore = ScenarioCache()
        let model = s.model
        var oldButton: [Double] = [], newButton: [Double] = []
        var oldAdopt: [Double] = [], newAdopt: [Double] = []
        for (i, text) in Self.texts.enumerated() {
            let url = workDir.appendingPathComponent("文档\(i).txt")
            try Data(text.utf8).write(to: url)
            // 场景卡先读过这个文件（不计时；同时预热）
            let card = await s.scenario(for: url)
            XCTAssertTrue(card.hit, "测试语料应当被识别出某个场景")

            // ① 点「AI 起个好名字」：旧 = 不带缓存的 propose；新 = 取缓存里的分析结果再 propose。交替配对。
            func timeOldButton() async -> Double {
                let t0 = Date(); _ = await Core.propose(url, model: model); return Date().timeIntervalSince(t0)
            }
            func timeNewButton() async -> Double {
                let t0 = Date()
                let analysis = await s.scenarioStore.analysis(for: url, model: model)
                _ = await Core.propose(url, model: model, analysis: analysis)
                return Date().timeIntervalSince(t0)
            }
            if i % 2 == 0 { oldButton.append(await timeOldButton()); newButton.append(await timeNewButton()) }
            else { newButton.append(await timeNewButton()); oldButton.append(await timeOldButton()) }

            // ② 采纳改名后选中跳到新 URL：旧 = 整条重算；新 = pushUndo 迁移后命中缓存。
            let renamed = workDir.appendingPathComponent("采纳后的名字\(i).txt")
            try FileManager.default.moveItem(at: url, to: renamed)
            XCTAssertTrue(s.pushUndo("重命名", kind: .rename, pairs: [(from: url, to: renamed)]))   // 内部完成迁移
            func timeNewAdopt() -> Double {
                let t0 = Date(); let hit = s.cachedScenario(for: renamed); let dt = Date().timeIntervalSince(t0)
                XCTAssertNotNil(hit, "采纳改名后新 URL 必须直接命中"); return dt
            }
            func timeOldAdopt() async -> Double {
                let t0 = Date(); _ = await ScenarioAnalysis.compute(url: renamed, model: model, allowDownload: false); return Date().timeIntervalSince(t0)
            }
            if i % 2 == 0 { oldAdopt.append(await timeOldAdopt()); newAdopt.append(timeNewAdopt()) }
            else { newAdopt.append(timeNewAdopt()); oldAdopt.append(await timeOldAdopt()) }
        }
        let f = { (a: [Double]) in a.map { String(format: "%.3f", $0) }.joined(separator: " / ") }
        print("[F02 perf] 场景卡读过后点「AI 起个好名字」：旧 \(f(oldButton)) s · 新 \(f(newButton)) s · 中位数 旧 \(String(format: "%.2f", median(oldButton))) s → 新 \(String(format: "%.4f", median(newButton))) s（3 个文件交替配对）")
        print("[F02 perf] 采纳改名后选中新 URL 出场景卡：旧（整条重算）\(f(oldAdopt)) s · 新（迁移命中）\(f(newAdopt)) s · 中位数 旧 \(String(format: "%.2f", median(oldAdopt))) s → 新 \(String(format: "%.5f", median(newAdopt))) s")
        XCTAssertLessThan(median(newButton) * 10, median(oldButton))
        XCTAssertLessThan(median(newAdopt) * 100, median(oldAdopt))
    }
}
