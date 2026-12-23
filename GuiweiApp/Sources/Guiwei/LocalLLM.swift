import Foundation
import FilewiseCore
import CLlamaBridge

// 内置本地模型（llama.cpp）：没装 Ollama 也能用 AI 命名。
// 桥经 spike 实测：加载 ~1s；v0.7.4 起生成走「语法快路径 + 场景前缀复用」，命名中位 ~0.5s。
// 输出是 GBNF 限定字符集的纯文本短名（不再包 {"v":…}）。失败一律返回 nil → 上层回退正则。
actor LocalLLM {
    static let shared = LocalLLM()
    private let handle = Handle()
    private var triedLoad = false
    private var nonThinking = false   // 当前装载的模型是否要在 assistant 后预填空思考段（见 usesNonThinkingPrefill）
    private var loadedPath: String?   // 当前装载的是哪个文件（判断「新默认模型已在本机跑通」用）
    /// 测试用：指定模型文件、不走真实 Application Support 的优先级链，也不触发任何旧模型清理。生产路径永远是 nil。
    private let pathOverride: String?

    init(modelPathOverride: String? = nil) { pathOverride = modelPathOverride }

    /// 是否已装载（测试钉住闲置释放用）。
    var isLoaded: Bool { handle.isLoaded }

    /// 闲置释放：模型权重常驻物理内存（旧 3B 约 1.9 GB；0.9.0 起的 Qwen3.5-4B 实测 RSS 约 3.2 GB）（加上 KV 缓存与计算缓冲再多约 150 MB），
    /// 而它只在「整理」时用几秒到几分钟。原来启动即预热、到退出才释放，App 平时就挂着 2 GB+。
    /// 现在最后一次用完后闲置这么久就释放，下次要用再装（Metal 编译结果有系统缓存，二次装载约 1～3 秒）。
    static let idleUnloadSeconds: TimeInterval = 180
    private var lastUse = Date.distantPast
    private var idleTask: Task<Void, Never>?

    /// C 上下文句柄 + 一把锁。放在 actor 外面是因为退出路径（AppDelegate.applicationWillTerminate）是主线程同步调用，
    /// 够不着 actor 隔离的状态；锁让「退出释放」与「正在跑的装载 / 生成」互斥，不会释放到一半的上下文。
    /// internal 而非 private：锁的语义要在测试里直接钉住（不加载真实模型）。
    final class Handle: @unchecked Sendable {
        enum LoadOutcome { case loaded, failed, closed }
        private let lock = NSLock()
        private var ctx: OpaquePointer?
        private var closed = false
        /// 这个句柄上至少有一次生成真的出了字（解码走通）。用于「新模型在本机跑通过一次」的判定。
        private(set) var producedOutput = false
        var isLoaded: Bool { lock.lock(); defer { lock.unlock() }; return ctx != nil }
        /// 装载在持锁状态下进行（首次启动 Metal 现编 + 加载约 7～13 秒）：退出路径的 closeForExit 必须等它结束才能释放，
        /// 否则主线程已经开始正常析构、后台线程还在初始化 Metal，仍可能触发 ggml-metal 的析构断言。
        func loadIfNeeded(_ load: () -> OpaquePointer?) -> LoadOutcome {
            lock.lock(); defer { lock.unlock() }
            if closed { return .closed }
            if ctx != nil { return .loaded }
            guard let new = load() else { return .failed }
            ctx = new
            producedOutput = false   // 换了上下文（可能是另一个模型文件）：跑通与否重新算
            return .loaded
        }
        func drop() { lock.lock(); defer { lock.unlock() }; if let c = ctx { lb_free(c) }; ctx = nil; producedOutput = false }
        func generate(_ prompt: String, gbnf: String, maxTokens: Int32) -> String? {
            lock.lock(); defer { lock.unlock() }
            guard let ctx else { return nil }
            var buf = [CChar](repeating: 0, count: 2048)
            let n = lb_generate(ctx, prompt, gbnf, maxTokens, &buf, Int32(buf.count))
            guard n > 0 else { return nil }
            producedOutput = true
            // 没以 EOG 正常结束（撞 max_tokens 等）= 名字可能停在半个词 / 半个 UTF-8 字符上：当作没有结果，上层回退正则，
            // 不把半截名字交出去（此前旧的 JSON 包装下，截断的输出解析不成 JSON、天然落到 nil）。
            if lb_last_truncated(ctx) != 0 { return nil }
            let text = String(cString: buf)
            return text.contains("\u{FFFD}") ? nil : text
        }
        /// 退出前同步释放，之后永不再装载。等在飞的装载 / 生成跑完（有上限），等不到就放弃（退回旧行为，不比以前差）。
        func closeForExit(timeout: TimeInterval) {
            guard lock.lock(before: Date(timeIntervalSinceNow: timeout)) else { return }
            defer { lock.unlock() }
            closed = true
            if let c = ctx { lb_free(c) }
            ctx = nil
        }
    }

    static var modelDir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Filewise/models", isDirectory: true)
    }

    // ── 默认「本地大脑」= Qwen3.5-4B（0.9.0 起；Apache-2.0，可随开源仓库分发）。完整版打包、精简版首启下载。
    // 选型：2026-11-28 两轮对比，74 条命名 grounded 71.6%（旧 3B 55.4%），代价每条约慢 1 秒、常驻内存多约 1 GB
    // （docs/research/2026-11-28-换模型质量对比-第二轮.md）。它是混合思考模型，提示词要预填空思考段，见 usesNonThinkingPrefill。
    static let defaultModelFilename = "Qwen3.5-4B-Q4_K_M.gguf"
    static var bundledDefaultURL: URL? { Bundle.main.url(forResource: "Qwen3.5-4B-Q4_K_M", withExtension: "gguf") }   // 完整版打包
    static var downloadedDefault: URL { modelDir.appendingPathComponent(defaultModelFilename) }                        // 精简版下载落点
    static var hasDefaultModel: Bool { bundledDefaultURL != nil || FileManager.default.fileExists(atPath: downloadedDefault.path) }

    // ── 存量 Qwen2.5-3B（0.9.0 前的默认，Qwen Research License）：新模型下好并在本机跑通一次之前继续用，
    //    跑通后由 LegacyModelCleanup 删掉（先有新再删旧，下载失败 / 中断时旧的照常可用）。
    static let legacy3BFilename = "qwen2.5-3b-instruct-q4_k_m.gguf"
    static var downloaded3B: URL { modelDir.appendingPathComponent(legacy3BFilename) }
    static var hasLegacy3B: Bool { FileManager.default.fileExists(atPath: downloaded3B.path) }
    /// 存量 3B 用户升到 0.9.0：旧 3B 在、新模型不在 → 启动时按默认下载流程在后台下新模型。
    static var needsDefaultModelUpgrade: Bool { !hasDefaultModel && hasLegacy3B }

    // ── 更早的存量旧档（升级到 3B 前的用户继续可用，不强制重下）
    static let modelFilename = "Qwen3-1.7B-Q4_K_M.gguf"
    static var modelPath: URL { modelDir.appendingPathComponent(modelFilename) }
    static var isModelPresent: Bool { FileManager.default.fileExists(atPath: modelPath.path) }   // 旧 1.7B 在否（兼容用）
    static var bundled05BURL: URL? { Bundle.main.url(forResource: "qwen2.5-0.5b-instruct-q4_k_m", withExtension: "gguf") } // 旧完整版 0.5B（已不打包）
    static var downloaded05B: URL { modelDir.appendingPathComponent("qwen2.5-0.5b-instruct-q4_k_m.gguf") }

    // 优先级：Qwen3.5-4B（打包/已下）> 存量 Qwen2.5-3B > 存量 1.7B > 存量 0.5B（打包/已下）
    // 新模型文件只在 sha256 校验通过后原子落地，所以「文件在」就等于「完整可用」，不会选中半成品。
    static var activeModelPath: String? {
        if let b = bundledDefaultURL?.path { return b }
        if FileManager.default.fileExists(atPath: downloadedDefault.path) { return downloadedDefault.path }
        if hasLegacy3B { return downloaded3B.path }
        if isModelPresent { return modelPath.path }
        if let b = bundled05BURL?.path { return b }
        let d = downloaded05B.path
        if FileManager.default.fileExists(atPath: d) { return d }
        return nil
    }
    static var hasBaseModel: Bool { activeModelPath != nil }

    // describe 槽的 GBNF：直接输出名字本身，不再包 {"v":"…"}。
    // 为什么去掉包装：提示词从没要求过 JSON，语法却从第一个 token 起强制 {"v":"，模型被拖进它没打算进入的格式，
    // 同一个模型换个文件版本或多一个换行，垃圾输出（use 前缀、纯数字版本号）就在 0～37/74 之间摆动
    // （docs/research/2026-10-03-新离线模型扫描与生产接口复核.md）。纯文本语法 + assistant 后补换行，两份文件都是 0 垃圾。
    // 关键：name 里仍然禁掉 引号/反斜杠/花括号/冒号/尖括号/控制符 + 限长 —— 否则弱模型贪心解码会
    // 钻空子生成退化的伪 JSON 垃圾（实测发票名变成 {"e":1,"o":1,...}）。收紧后逼出干净短名。
    // 上限跟语言走，见 NameBudget：24 是按中文调的，套到英文上会把名字硬截在词中间。
    static var describeGBNF: String {
        #"""
        root ::= name
        name ::= char{2,\#(NameBudget.maxChars)}
        char ::= [^"\\{}:<>\n\r\t]
        """#
    }

    var available: Bool { LocalLLM.activeModelPath != nil }

    /// 存量 Qwen3-1.7B 是混合思考模型，默认先输出 <think>……</think>。describe 的语法把 `<` 排除在外，思考段出不来，
    /// 模型被逼着吐乱码：实测 74 条语料 grounded 0/74、59 条泰文 / 符号垃圾（旧的 {"v":"…"} 强制前缀下同样是 0/74、63 条垃圾，
    /// 所以不是本版新增的退化）。官方模板 enable_thinking=false 的形状 = assistant 后预填一个空思考段，
    /// 同一份文件实测 grounded 60/74（81%）、探针 51/57、垃圾 0（docs/research/prodcheck-20261003/f4-qwen3-1.7b/）。
    /// 默认模型 Qwen3.5-4B 同属混合思考：预填 71.6%、不预填只有 58.1%（2026-11-28 第二轮，prompts_*_think.bin 与本形状逐字节一致）。
    /// 只认这两个精确文件名；存量 3B（Qwen2.5）和 0.5B 不是思考模型，提示词保持逐字不变。
    static let nonThinkingFilenames = [modelFilename, defaultModelFilename]
    static func usesNonThinkingPrefill(modelPath: String?) -> Bool {
        guard let modelPath else { return false }
        let name = URL(fileURLWithPath: modelPath).lastPathComponent.lowercased()
        return nonThinkingFilenames.contains { $0.lowercased() == name }
    }

    deinit { handle.drop() }
    // 模型被替换（重新下载新版）后调用，丢弃旧 ctx，避免对已删除文件的句柄崩溃
    func reset() {
        handle.drop()
        triedLoad = false
        nonThinking = false
        loadedPath = nil
        InferenceBackend.bump()   // 后端换代（新模型落地）：场景缓存里没用上模型算出的结果随之失效
    }

    /// 退出前同步释放模型（主线程直接调，不经 actor）。
    /// 模型已加载时走正常进程析构，ggml-metal 的静态析构会断言「还有资源集没释放」→ SIGABRT 崩溃弹框，
    /// 所以 Sparkle 安装更新这条不能 _exit 的退出路径，必须先 lb_free（见 AppDelegate.applicationWillTerminate）。
    /// 超时给 20 秒：要覆盖首次启动时可能还在跑的 Metal 现编 + 加载（实测 7～13 秒）。
    static func releaseForExit() { shared.handle.closeForExit(timeout: 20) }

    private func ensureLoaded() -> Bool {
        if handle.isLoaded { return true }
        if triedLoad { return false }
        triedLoad = true
        guard let path = pathOverride ?? LocalLLM.activeModelPath,
              FileManager.default.fileExists(atPath: path) else {
            Telemetry.flow(.modelLoad).finish(ok: false, reason: .unsupported)   // 没有可用的本地模型文件
            return false
        }
        nonThinking = LocalLLM.usesNonThinkingPrefill(modelPath: path)
        loadedPath = path
        let loadFlow = Telemetry.flow(.modelLoad)
        // 2k ctx 足够（~600 prompt + 64 生成），KV 缓存更小更快
        switch handle.loadIfNeeded({ lb_load(path, 2048, -1) }) {
        case .loaded: loadFlow.finish(ok: true)
        case .failed: loadFlow.finish(ok: false, reason: .internal)
        case .closed: loadFlow.finish(ok: false, reason: .cancelled)   // 退出路径已释放，不再装载
        }
        return handle.isLoaded
    }

    // 后台预热：把首次启动的 Metal 现编（~8.7s）+ 模型加载（~3.1s）提前在后台跑掉，
    // 之后真实 describe 调用就不再卡。重复调用因 ctx 已存在会极快返回。
    // 用真实形状的提示词预热：system 前缀顺便进了桥的前缀槽，首个真实 describe 的 system 段也不用重算。
    // 预热完同样计入闲置计时：没人用就按 idleUnloadSeconds 释放。
    func warmup() {
        guard ensureLoaded() else { return }
        _ = handle.generate(LocalLLM.describePrompt("hi", snippet: "hi", nonThinking: nonThinking), gbnf: LocalLLM.describeGBNF, maxTokens: 1)
        markUsed()
        noteDefaultModelProvenIfNeeded()
    }

    /// 新默认模型（Qwen3.5-4B）在本机装载并真的出过字 → 记下「已跑通」，再清旧 3B。
    /// 这是「先有新再删旧」的第二道闸：文件校验落地只说明下载对了，跑通才说明这台 Mac 上能用（Metal 内核、内存）。
    /// 跑不通（装载失败 / 解码出错）就永远不记，旧 3B 留着照常可用。测试实例（pathOverride）不碰真实目录。
    private func noteDefaultModelProvenIfNeeded() {
        guard pathOverride == nil, handle.producedOutput, let loadedPath,
              URL(fileURLWithPath: loadedPath).lastPathComponent == LocalLLM.defaultModelFilename,
              !LegacyModelCleanup.defaultProven else { return }
        LegacyModelCleanup.markDefaultProven()
        Task.detached(priority: .utility) { LegacyModelCleanup.removeIfReady() }
    }

    /// 启动时要不要预热：只在这个版本第一次启动时预热一次（把 Metal 现编跑掉，结果有系统缓存），
    /// 之后的启动不预热，等第一次整理再装，省下平时常驻的 2 GB。纯函数，单测钉住。
    static func shouldWarmupAtLaunch(currentBuild: String, lastWarmedBuild: String?) -> Bool {
        lastWarmedBuild != currentBuild
    }
    static let lastWarmedBuildKey = "llmLastWarmedBuild"

    private func markUsed() {
        lastUse = Date()
        idleTask?.cancel()
        let delay = LocalLLM.idleUnloadSeconds
        idleTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.unloadIfIdle()
        }
    }

    /// 闲置够久就释放；释放后 triedLoad 归零，下次 describe 会重新装载。
    func unloadIfIdle(now: Date = Date()) {
        guard handle.isLoaded, now.timeIntervalSince(lastUse) >= LocalLLM.idleUnloadSeconds else { return }
        handle.drop()
        triedLoad = false
        loadedPath = nil
    }

    /// 系统内存吃紧时提前释放：不等满 idleUnloadSeconds。刚用过（10 秒内，多半是批量整理的两个文件之间）不放，
    /// 否则每个文件都要重装一次模型。返回是否真的释放了。
    static let pressureGraceSeconds: TimeInterval = 10
    @discardableResult
    func unloadForMemoryPressure(now: Date = Date()) -> Bool {
        guard handle.isLoaded, now.timeIntervalSince(lastUse) >= LocalLLM.pressureGraceSeconds else { return false }
        idleTask?.cancel()
        handle.drop()
        triedLoad = false
        loadedPath = nil
        return true
    }

    /// describe 槽的完整提示词（ChatML）。纯函数，单测钉住形状：与 docs/research/prodcheck-20261003/make_prompts.py --nl 逐字一致。
    /// 注意：提示词里绝不能展示输出模板（如 {"v":"..."}），否则弱模型会把占位符「...」照抄进去。只问内容，让语法管字符集。
    /// assistant 后必须有换行：ChatML 的 assistant 轮是「角色行 + \n + 内容」，缺了它模型被拖进不自然的续写。
    /// nonThinking：思考模型（存量 Qwen3-1.7B）在 assistant 后预填空思考段，见 usesNonThinkingPrefill。默认 false = 与 3B 的提示词逐字一致。
    static func describePrompt(_ instruction: String, snippet: String, nonThinking: Bool = false) -> String {
        // loc:keep -- 发给模型的提示词（含 ChatML 控制标记，不可翻译）
        let base = """
        <|im_start|>system
        你是文件信息提取助手。只输出答案本身（公司名/标题/主题等真实内容），绝不解释、绝不复述或改写问题里的话。答案语言跟随内容语言：内容是中文就用中文（除英文专有名外不要翻成英文），内容是英文就用英文、不要翻成中文；判断不了时用\(NameBudget.languageName)。<|im_end|>
        <|im_start|>user
        \(instruction)
        内容片段：
        \(snippet.prefix(500))<|im_end|>
        <|im_start|>assistant\n
        """
        return nonThinking ? base + "<think>\n\n</think>\n\n" : base   // loc:keep -- 发给模型的提示词（空思考段）
    }

    // 与 Namer.describe 同义：只填一个描述槽，返回模型输出的纯文本名字（未 trim，由 Namer 收口）
    func describe(_ instruction: String, snippet: String) -> String? {
        guard ensureLoaded() else { return nil }
        defer { markUsed(); noteDefaultModelProvenIfNeeded() }
        return handle.generate(LocalLLM.describePrompt(instruction, snippet: snippet, nonThinking: nonThinking), gbnf: LocalLLM.describeGBNF, maxTokens: 64)
    }
}

// 文件名长度预算。原来两条引擎路径都写死 24，那是按中文调的——CJK 一个字承载的信息量
// 远大于一个英文字符，同一个上限对中文「够用」，对英文是「四五个词就被砍断」：
// "Attention Is All You Need" 正好 25 字符，会被 GBNF 语法层硬截在词中间。
// 长度约束必须跟语言走，否则英文用户拿到的每个名字都是残的。
enum NameBudget {
    static var maxChars: Int { Loc.shared.language == "en" ? 48 : 24 }
    /// 给模型看的长度说法（中文论「字」，英文论 characters）
    static var promptHint: String { Loc.shared.language == "en" ? "2 to 48 characters" : "2 到 24 个字" }  // loc:keep -- 拼进提示词，不是界面文案
    /// 界面语言的自然语言名，用于「内容语言判断不了时」的兜底指令
    static var languageName: String { Loc.shared.language == "en" ? "English" : "中文" }  // loc:keep -- 拼进提示词，不是界面文案
}
