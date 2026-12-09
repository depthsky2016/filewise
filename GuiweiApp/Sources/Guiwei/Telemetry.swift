import Foundation

// MARK: - Filewise 匿名活跃监测（客户端）
//
// 后端：统计服务的地址默认为空，构建时由 Info.plist 的 FilewiseTelemetryEndpoint 注入。
//       官方发行版在构建时设置它；自行构建（build.sh）默认不设，端点为空时 track() 什么都不发。
//       事件以 product="filewise" 标记。
//
// 隐私铁律（客户端 + 服务端双重把关）：
// - **永不上报任何内容**：文件名、路径、文件夹名、实体名（销售方/对手方/人名）、金额、
//   内容里的日期、OCR 文本、IP、邮箱 —— 一概不发。
// - 只发 allowlist 事件 + 小写枚举 token + 数值/分桶。extra 客户端先做严格形状约束，
//   服务端再次剥非 ASCII-token 字符，任何意外内容都进不了库。
// - deviceID = 本地随机 UUID（非 Apple 设备标识），服务端再加盐 hash 入库。
// - opt 策略 A：**默认开、设置可一键关**（关了直接 no-op，根本不发）；隐私页明确告知。
// - fire-and-forget：后台发送、3s 超时、失败静默，绝不阻塞任何用户流程。

enum Telemetry {

    /// 端点默认为空：构建时写进 Info.plist 的 FilewiseTelemetryEndpoint（官方发行版设置，自行构建默认不设）。
    /// 为空（或不是 https 地址）时 track() 直接返回，不发任何请求。
    static let endpoint: URL? = configuredURL("FilewiseTelemetryEndpoint")
    static var isConfigured: Bool { endpoint != nil }

    /// 读 Info.plist 里的一个地址；缺失、空串、不是 https 一律返回 nil。
    static func configuredURL(_ key: String) -> URL? {
        guard let raw = Bundle.main.object(forInfoDictionaryKey: key) as? String else { return nil }
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, let url = URL(string: s), url.scheme == "https" else { return nil }
        return url
    }
    static let product = "filewise"

    // MARK: opt 开关（默认开，设置可关）
    private static let enabledKey = "telemetryEnabled"
    static var isEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: enabledKey) == nil { return true } // 默认开
            return UserDefaults.standard.bool(forKey: enabledKey)
        }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    // MARK: 匿名设备标识（本地随机，永不用 Apple 设备 ID）
    private static let deviceKey = "telemetryDeviceID"
    static var deviceID: String {
        if let v = UserDefaults.standard.string(forKey: deviceKey) { return v }
        let v = UUID().uuidString
        UserDefaults.standard.set(v, forKey: deviceKey)
        return v
    }

    private static var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
    }
    private static var osString: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "macOS \(v.majorVersion).\(v.minorVersion)"
    }

    /// 安装渠道：install.sh 装完后落一个纯文本标记文件；没有这个文件（如 DMG 手动拖拽安装）
    /// 或内容不是已知渠道 → 记 "dmg"。只接受 curl/brew 两个已知值，防止文件被意外写坏污染遥测。
    static func installChannel() -> String {
        parseInstallChannel(try? String(contentsOf: installChannelPath(), encoding: .utf8))
    }

    /// 标记文件路径，单独抽出来供测试核对：必须与 install.sh 里 `printf ... > "..."` 的
    /// 写入路径逐字一致（`$HOME/Library/Application Support/Filewise/install-channel`），
    /// 否则客户端读的和脚本写的根本不是同一个文件。
    static func installChannelPath() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Filewise", isDirectory: true)
            .appendingPathComponent("install-channel")
    }

    /// 可测试核心：把标记文件的原始内容（不存在则 nil）解析成渠道名。
    static func parseInstallChannel(_ raw: String?) -> String {
        guard let raw else { return "dmg" }
        let v = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return (v == "curl" || v == "brew") ? v : "dmg"
    }

    /// launch 遥测的语言维度（v0.7.1 B）：只接受 zh-Hans / en 两个 token，写成不带连字符的
    /// 驼峰形式——extra 用 `|` 分段，sanitize() 的形状正则不允许段内出现 "-"，"zh-Hans" 会让
    /// 整条 extra 校验失败、连同 mode/channel 一起被清空，所以不能直接透传 Loc 的语言码。
    /// Loc.supported 目前也只有这两个值，这里的 other 分支是给将来新增语言的显式兜底。
    static func langToken(_ code: String) -> String {
        switch code {
        case "zh-Hans": return "zhHans"
        case "en": return "en"
        default: return "other"
        }
    }

    // MARK: 事件（allowlist，与服务端 ALLOWED 一致；共 17 类，见 官方统计服务 PRODUCTS.filewise.allow）
    // launch / permission_state / onboarding_step / scenario_detected /
    // rename_offered / rename_accepted / rename_rejected / rename_edited /
    // file_filed / undo / low_confidence_kept / extract_latency /
    // model_used / ocr_run / daily_active / client_crash / model_download
    enum Event {
        case launch(mode: String, channel: String, lang: String)  // mode: cold/resume；channel: curl/brew/dmg；lang: zhHans/en/other
        case permissionState(fda: Bool)                 // FDA 是文件工具命门
        case onboardingStep(step: Int, done: Bool)
        case scenarioDetected(kind: String, conf: String, signals: Int) // kind 小写枚举；conf low/med/high
        case renameOffered(kind: String)
        case renameAccepted(kind: String)
        case renameRejected(kind: String)
        case renameEdited(kind: String, editBucket: Int)
        case fileFiled(kind: String, success: Bool)
        case undo(action: String)
        case lowConfidenceKept(kind: String)
        case extractLatency(typeBucket: String, msBucket: Int)
        case modelUsed(tier: String, msBucket: Int)     // apple_fm/builtin_qwen/ollama/regex
        case ocrRun(lang: String, charsBucket: Int)     // 只发语言+字数桶，绝不发文字
        case dailyActive(foldersBucket: Int, filesBucket: Int)
        case clientCrash(top: String)
        // phase: start/done/fail；source: modelscope/huggingface/github（从下载 URL host 推出）；
        // reason（仅 fail 附带）: network/sha256/disk/cancel；mb：仅 done 携带实际落地文件大小
        case modelDownload(phase: String, source: String, reason: String?, mb: Int)
        // P7-FW 摩擦事件（2026-09-18）：失败也是事件。flow/reason/kind/status 一律来自下面的
        // 常量枚举（.rawValue），调用方不接受自由字符串。契约：
        // 官方统计服务
        case flowResult(flow: String, ok: Bool, reason: String?, ms: Int)
        case permissionResult(kind: String, status: String)
        case emptyStateShown(screen: String)
        // 家族导流卡（2026-11-29）：宿主即 product=filewise；target 为登记表 key，slot 为 top/bottom，primary 主卡 / 展开后的其余。
        case familyImpression(target: String, slot: String, primary: Bool)
        case familyClick(target: String, slot: String, primary: Bool)
        // 首胜（2026-12-07）：新装设备第一次真的改成了名，每台只一次。path：demo（看示例后点了应用）/ real（自己的文件）；
        // tier：ai（本地大脑已就绪）/ basic（大脑没就绪，走文件名与内容规则的基础命名）。升级上来、早就改过名的老设备不发。
        case firstWin(path: String, tier: String)

        var type: String {
            switch self {
            case .launch: return "launch"
            case .permissionState: return "permission_state"
            case .onboardingStep: return "onboarding_step"
            case .scenarioDetected: return "scenario_detected"
            case .renameOffered: return "rename_offered"
            case .renameAccepted: return "rename_accepted"
            case .renameRejected: return "rename_rejected"
            case .renameEdited: return "rename_edited"
            case .fileFiled: return "file_filed"
            case .undo: return "undo"
            case .lowConfidenceKept: return "low_confidence_kept"
            case .extractLatency: return "extract_latency"
            case .modelUsed: return "model_used"
            case .ocrRun: return "ocr_run"
            case .dailyActive: return "daily_active"
            case .clientCrash: return "client_crash"
            case .modelDownload: return "model_download"
            case .flowResult: return "flow_result"
            case .permissionResult: return "permission_result"
            case .emptyStateShown: return "empty_state_shown"
            case .familyImpression: return "family_impression"
            case .familyClick: return "family_click"
            case .firstWin: return "first_win"
            }
        }

        /// `target.slot.primary`（或 more），与 Shotbox 同一形状（走 sanitize 的第二种形状：字母数字 . - _，≤32）
        static func familyExtra(target: String, slot: String, primary: Bool) -> String {
            "\(target).\(slot).\(primary ? "primary" : "more")"
        }

        // (extra, primary, secondary)
        var payload: (String, Double, Double) {
            switch self {
            case .launch(let m, let c, let l): return ("\(m)|\(c)|\(l)", 0, 0)
            case .permissionState(let fda): return ("fda:\(fda ? "granted" : "denied")", 0, 0)
            case .onboardingStep(let s, let done): return ("step\(s):\(done ? "done" : "skip")", 0, 0)
            case .scenarioDetected(let k, let c, let n): return ("\(k)|\(c)", Double(n), 0)
            case .renameOffered(let k): return (k, 0, 0)
            case .renameAccepted(let k): return (k, 0, 0)
            case .renameRejected(let k): return (k, 0, 0)
            case .renameEdited(let k, let b): return (k, Double(b), 0)
            case .fileFiled(let k, let ok): return (k, ok ? 1 : 0, 0)
            case .undo(let a): return (a, 0, 0)
            case .lowConfidenceKept(let k): return (k, 0, 0)
            case .extractLatency(let t, let b): return (t, Double(b), 0)
            case .modelUsed(let t, let b): return (t, Double(b), 0)
            case .ocrRun(let l, let b): return (l, Double(b), 0)
            case .dailyActive(let f, let g): return ("", Double(f), Double(g))
            case .clientCrash(let t): return (t, 0, 0)
            case .modelDownload(let p, let s, let r, let mb):
                let base = "\(p)|\(s)"
                return (r.map { "\(base)|\($0)" } ?? base, Double(mb), 0)
            case .flowResult(let f, let ok, let r, let ms):
                return ("\(f).\(ok ? "ok" : (r ?? "unknown"))", Double(ms), 0)
            case .permissionResult(let k, let s): return ("\(k).\(s)", 0, 0)
            case .emptyStateShown(let scr): return (scr, 0, 0)
            case .familyImpression(let t, let s, let p), .familyClick(let t, let s, let p):
                return (Self.familyExtra(target: t, slot: s, primary: p), 0, 0)
            case .firstWin(let path, let tier):
                return ("\(path == "demo" ? "demo" : "real")|\(tier == "ai" ? "ai" : "basic")", 0, 0)
            }
        }
    }

    /// 上报一个事件。默认关时 no-op；永远不阻塞调用方。
    static func track(_ event: Event) {
        guard isEnabled, let endpoint = endpoint else { return }   // 没配端点：什么都不发
        let (rawExtra, primary, secondary) = event.payload
        let extra = sanitize(rawExtra) // 客户端先把关（防止误传内容）
        let ev: [String: Any] = [
            "product": product,
            "type": event.type,
            "deviceId": deviceID,
            "extra": extra,
            "primary": primary,
            "secondary": secondary,
            "version": appVersion,
            "os": osString,
            "ts": Int(Date().timeIntervalSince1970),
        ]
        let body: [String: Any] = ["events": [ev]]
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return }
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 3
        req.httpBody = data
        // fire-and-forget，后台，失败静默
        let task = URLSession.shared.dataTask(with: req) { _, _, _ in }
        task.priority = URLSessionTask.lowPriority
        task.resume()
    }

    /// 客户端 extra 把关：只放字母/数字 token（≤24，允许驼峰枚举如 bankStatement/idDoc），
    /// 最多 4 段用 | 或 : 连接；任何含空格/斜杠/中文/@/其它符号的输入 → 整条变空。
    /// 仍是泄漏防线：文件名/路径/实体名必含空格/斜杠/中文，进不来；服务端再剥一次（双保险）。
    /// P7-FW 摩擦事件（flow_result/permission_result/empty_state_shown）走独立的第二种形状——
    /// 与服务端契约 `^[A-Za-z0-9._-]{0,32}$` 对齐、以 . 分段（如 "model_load.internal"）——
    /// 老格式的字符集不接受 .，两条正则并存互不放宽。
    static func sanitize(_ s: String) -> String {
        if s.isEmpty { return "" }
        let legacy = "^[A-Za-z0-9][A-Za-z0-9_]{0,23}([|:][A-Za-z0-9][A-Za-z0-9_]{0,23}){0,3}$"
        let friction = "^[A-Za-z0-9][A-Za-z0-9._-]{0,31}$"
        if s.range(of: legacy, options: .regularExpression) != nil { return s }
        if s.range(of: friction, options: .regularExpression) != nil { return s }
        return ""
    }

    // MARK: - 摩擦事件常量枚举 + 计时器（P7-FW，2026-09-18）
    // 契约：官方统计服务
    // flow/reason/kind/status/screen 一律由下面的枚举提供，调用方拼不出契约以外的 token。

    /// 核心流程名（^[a-z][a-z0-9_]{0,23}$，与服务端契约对齐）
    enum Flow: String {
        case modelDownload = "model_download"
        case modelLoad = "model_load"
        case extract
        case fileMove = "file_move"
        case indexBuild = "index_build"
    }

    /// flow_result 失败原因，契约固定 11 个取值
    enum Reason: String {
        case timeout, network, auth, quota, permission, empty
        case invalidInput = "invalid_input"
        case cancelled
        case unsupported
        case `internal`
        case unknown
    }

    /// file_move 失败时的 best-effort 归因：FDA 或目标目录不可写 → permission，其余 → internal。
    static func classifyFileMoveError(_ error: Error) -> Reason {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain,
           [NSFileWriteNoPermissionError, NSFileReadNoPermissionError, NSFileWriteVolumeReadOnlyError].contains(ns.code) {
            return .permission
        }
        return .internal
    }

    enum PermissionKind: String {
        case fda
        case screenRecording = "screen_recording"
        case accessibility, notifications, photos, automation, other
    }

    enum PermissionStatus: String {
        case granted, denied, limited
        case notDetermined = "not_determined"
    }

    /// empty_state_shown 的 screen token（目前两处：主界面空文件夹 / 未选中文件时的动作栏）
    enum Screen: String {
        case noFiles = "no_files"
        case noSuggestion = "no_suggestion"
    }

    /// 一次核心流程尝试的计时器：`finish` 只在第一次调用时真正发送事件（自动算耗时 ms），
    /// 之后再调用是 no-op——防止同一次尝试因重试/多次回调被重复计入。
    struct FlowTimer {
        fileprivate final class Box { var finished = false }
        private let box = Box()
        private let flow: Flow
        private let startedAt = DispatchTime.now()

        fileprivate init(_ flow: Flow) { self.flow = flow }

        /// 返回 true 表示这次调用真正发送了事件；false 表示已 finish 过，本次是 no-op。
        @discardableResult
        func finish(ok: Bool, reason: Reason? = nil) -> Bool {
            guard !box.finished else { return false }
            box.finished = true
            let ms = Int((DispatchTime.now().uptimeNanoseconds &- startedAt.uptimeNanoseconds) / 1_000_000)
            Telemetry.track(.flowResult(flow: flow.rawValue, ok: ok, reason: reason?.rawValue, ms: ms))
            return true
        }
    }

    /// 开始计时一次 flow 尝试；无论成功失败都要调用返回值的 finish(ok:reason:)。
    static func flow(_ name: Flow) -> FlowTimer { FlowTimer(name) }

    /// 上报一次系统权限状态确认。
    static func permission(_ kind: PermissionKind, _ status: PermissionStatus) {
        track(.permissionResult(kind: kind.rawValue, status: status.rawValue))
    }

    /// 上报一次空态展示；同一进程生命周期内每个 screen 只发一次，避免视图重复刷新刷屏。
    @MainActor private static var shownEmptyStates = Set<String>()
    @MainActor static func emptyState(_ screen: Screen) {
        guard shownEmptyStates.insert(screen.rawValue).inserted else { return }
        track(.emptyStateShown(screen: screen.rawValue))
    }

    // MARK: - 邮箱采集（完全可选，默认关，用户主动填写才发）
    //
    // 与 track() 走同一后端家族（官方统计服务），独立端点 /api/optin，不复用 allowlist 事件通道。
    // 用途：将来（不是现在）给主动留邮箱的用户不定期分享开发者的其他工具。
    static let optInEndpoint: URL? = configuredURL("FilewiseOptInEndpoint")

    /// 提交用户主动填写的邮箱。fire-and-forget，风格与 track() 一致：3s 超时、后台、失败静默。
    static func submitOptIn(email: String) {
        guard let optInEndpoint = optInEndpoint else { return }   // 没配端点：什么都不发
        let body: [String: Any] = ["email": email, "product": product]
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return }
        var req = URLRequest(url: optInEndpoint)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 3
        req.httpBody = data
        let task = URLSession.shared.dataTask(with: req) { _, _, _ in }
        task.priority = URLSessionTask.lowPriority
        task.resume()
    }
}
