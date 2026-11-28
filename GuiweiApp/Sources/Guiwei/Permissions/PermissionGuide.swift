// loc:keep-file —— 产品内拷贝自 _playbook/templates/PermissionGuide（唯一改动是这一行）；模板自带的 zh-Hans / en 文案不走 L()，实际文案由 PermissionGuideSetup.swift 用 L() 覆盖
// PermissionGuide.swift —— macOS 权限引导共用件（AppKit，macOS 13+，单文件、零依赖）
//
// 规则：_playbook/新产品执行规则与验收标准.md §1.4a、_playbook/指令集.md P13。
// 模式：拉起正确的系统设置面板并前置 → 旁边一扇引导窗（App 图标可拖进列表 / 点 +）→ 开开关
//       → 每秒轮询到手自动继续；关键动作前用活探针（子进程）绕开进程内 TCC 缓存；
//       辅助功能 / 屏幕录制 / 输入监控授权后要重启进程才生效，用 pending 文件 + relaunch 续上。
// 样板：Shotbox/shotbox/permission_guide.py、permissions.py（Python / PyObjC）。
//
// 接入见同目录 README.md。整文件拷进产品即可；类型默认 internal，无需 public。
// 文件结构：
//   ① PermissionGuide 命名空间 + PermissionKind + PermissionGuideStrings
//   ② PermissionCheck（进程内 / 活探针 / 请求）+ PermissionPaneOpener（深链三级兜底）
//   ③ 纯函数（guideOrigin / shouldFollow / rectsOverlap / bundlePathForDrag / parseProbeArgument …）
//   ④ PermissionGuideWindow（引导窗）+ 拖源
//   ⑤ PermissionGuideController（唯一入口 ensure）
//   ⑥ RelaunchContinuation（pending + relaunch）

import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import Foundation

// MARK: - ① 命名空间与配置

enum PermissionGuide {
    /// 产品显示名：引导窗标题、日志前缀、pending 目录、拖源兜底路径都用它。宿主启动时可覆盖。
    nonisolated(unsafe) static var productName: String = defaultProductName()
    /// 遥测钩子：事件名约定 `permission_result{kind, granted}`。
    /// 引导窗弹出时记一次 (kind, false)，授权到手再记一次 (kind, true)。
    nonisolated(unsafe) static var track: ((PermissionKind, Bool) -> Void)?
    /// 所有可见文案。默认 zh-Hans；整体替换成 `.en` 或按宿主 l10n 逐字段覆盖。
    nonisolated(unsafe) static var strings: PermissionGuideStrings = .zhHans
    /// 拖源兜底 `/Applications/<name>.app` 用的文件名；产品显示名和 .app 文件名不同时（声忆 vs VoiceInput.app）设置。
    nonisolated(unsafe) static var bundleFallbackName: String?
    /// 日志前缀；产品显示名（可能是中文）和既有日志前缀不同时设置。nil → productName。
    nonisolated(unsafe) static var logPrefix: String?

    static func defaultProductName() -> String {
        let info = Bundle.main.infoDictionary
        return (info?["CFBundleDisplayName"] as? String)
            ?? (info?["CFBundleName"] as? String)
            ?? ProcessInfo.processInfo.processName
    }

    /// 统一日志：`[<产品>] <msg>`。每个状态变化一行，用户说「打不开」时靠它回读。
    static func log(_ message: String) {
        NSLog("[%@] %@", logPrefix ?? productName, message)
    }

    /// 状态变化日志行正文（纯函数，可单测）：`permission guide <event>: <kind>`。
    static func logLine(kind: PermissionKind, event: String) -> String {
        "permission guide \(event): \(kind.rawValue)"
    }

    /// 放在宿主 `main.swift` 第一行。进程若是被 `PermissionCheck.live` 自执行出来的探针
    /// （参数 `--permission-probe <kind>`），打印 `1` / `0` 后直接 exit，不起 NSApplication。
    static func handleProbeIfNeeded() {
        guard let kind = parseProbeArgument(CommandLine.arguments) else { return }
        print(PermissionCheck.inProcess(kind) ? "1" : "0")
        fflush(stdout)
        exit(0)
    }
}

// MARK: - PermissionKind

enum PermissionKind: String, CaseIterable {
    case accessibility
    case screenRecording
    case inputMonitoring
    case microphone
    case fullDiskAccess
    case systemAudioCapture

    /// 系统设置深链。macOS 13+ 两种写法有机器只认其一，逐个试。
    var paneURLs: [String] {
        switch self {
        case .accessibility:
            return ["x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility",
                    "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility"]
        case .screenRecording:
            return ["x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture",
                    "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_ScreenCapture"]
        case .inputMonitoring:
            return ["x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent",
                    "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_ListenEvent"]
        case .microphone:
            return ["x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone",
                    "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Microphone"]
        case .fullDiskAccess:
            return ["x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles",
                    "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles"]
        case .systemAudioCapture:
            return ["x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture",
                    "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AudioCapture"]
        }
    }

    /// 面板有「+」，App 图标可拖进列表。麦克风 / 系统录音只有开关。
    var supportsDragIntoList: Bool {
        switch self {
        case .accessibility, .screenRecording, .inputMonitoring, .fullDiskAccess: return true
        case .microphone, .systemAudioCapture: return false
        }
    }

    /// 授权后要重启进程才对本进程生效。
    var needsRelaunchAfterGrant: Bool {
        switch self {
        case .accessibility, .screenRecording, .inputMonitoring: return true
        default: return false
        }
    }

    /// 进程内 Preflight 带 TCC 缓存（撤销后仍 True），关键动作前需要子进程活探针。
    var hasLiveProbe: Bool {
        switch self {
        case .accessibility, .screenRecording, .inputMonitoring: return true
        default: return false
        }
    }
}

// MARK: - 文案

struct PermissionGuideStrings {
    /// 占位符：`{product}` 产品名，`{permission}` 权限名，`{reason}` 宿主传入的用途。
    var title: String
    var reasonFormat: String
    var step1Drag: String
    var step1Find: String
    var step2: String
    var step3: String
    var noteStale: String
    var noteRestart: String
    var statusWaiting: String
    var statusGranted: String
    var statusDropped: String
    var statusDropMissed: String
    var buttonReveal: String
    var buttonSkip: String
    var buttonReopen: String
    var dragTooltip: String
    var permissionNames: [PermissionKind: String]

    static let zhHans = PermissionGuideStrings(
        title: "把 {product} 加进「{permission}」",
        reasonFormat: "用于：{reason}",
        step1Drag: "把左边的图标拖进右边的列表，或点列表下方的 +，选择 {product}",
        step1Find: "在列表里找到 {product}",
        step2: "打开 {product} 右边的开关",
        step3: "回到这里，授权后自动继续",
        noteStale: "列表里已有 {product} 但开关没反应：先按 − 删掉再重新加",
        noteRestart: "开了开关仍没反应：退出 {product} 再打开",
        statusWaiting: "等待授权中…",
        statusGranted: "✓ 已授权",
        statusDropped: "已拖进列表 · 现在打开右边的开关",
        statusDropMissed: "列表没接住 · 点列表下方的 +，或用「在访达中显示」从访达拖",
        buttonReveal: "在访达中显示",
        buttonSkip: "这次先不用",
        buttonReopen: "重新打开设置",
        dragTooltip: "拖到系统设置的列表里",
        permissionNames: [
            .accessibility: "辅助功能",
            .screenRecording: "屏幕录制",
            .inputMonitoring: "输入监控",
            .microphone: "麦克风",
            .fullDiskAccess: "完全磁盘访问权限",
            .systemAudioCapture: "仅系统音频录制",
        ])

    static let en = PermissionGuideStrings(
        title: "Add {product} to “{permission}”",
        reasonFormat: "Needed for: {reason}",
        step1Drag: "Drag the icon into the list on the right, or click + below it and choose {product}",
        step1Find: "Find {product} in the list",
        step2: "Turn on the switch next to {product}",
        step3: "Come back here — it continues automatically",
        noteStale: "Already listed but not working: press − then add it again",
        noteRestart: "Still not working: quit {product} and reopen it",
        statusWaiting: "Waiting for permission…",
        statusGranted: "✓ Granted",
        statusDropped: "Added to the list · now turn on the switch",
        statusDropMissed: "The list didn’t take it · click + below it, or use “Show in Finder” and drag from there",
        buttonReveal: "Show in Finder",
        buttonSkip: "Not now",
        buttonReopen: "Reopen Settings",
        dragTooltip: "Drag into the System Settings list",
        permissionNames: [
            .accessibility: "Accessibility",
            .screenRecording: "Screen Recording",
            .inputMonitoring: "Input Monitoring",
            .microphone: "Microphone",
            .fullDiskAccess: "Full Disk Access",
            .systemAudioCapture: "System Audio Recording Only",
        ])

    /// 按系统首选语言挑：中文系 → zhHans，其余 → en。宿主有自己的 l10n 时不必用它。
    static func forPreferredLanguages(_ langs: [String] = Locale.preferredLanguages) -> PermissionGuideStrings {
        (langs.first ?? "zh").lowercased().hasPrefix("zh") ? .zhHans : .en
    }

    func permissionName(_ kind: PermissionKind) -> String {
        permissionNames[kind] ?? kind.rawValue
    }

    func render(_ template: String, kind: PermissionKind, reason: String = "") -> String {
        template
            .replacingOccurrences(of: "{product}", with: PermissionGuide.productName)
            .replacingOccurrences(of: "{permission}", with: permissionName(kind))
            .replacingOccurrences(of: "{reason}", with: reason)
    }
}

// MARK: - ② 检查 / 请求 / 开面板

enum PermissionCheck {
    /// 系统录音（Privacy_AudioCapture）没有查询 API；宿主（例如 Twinsub 的 tap 探针）在这里注入。
    /// 不注入时 `inProcess(.systemAudioCapture)` 恒为 false，引导窗会一直等到用户点「这次先不用」。
    nonisolated(unsafe) static var systemAudioProvider: (() -> Bool)?
    /// 完全磁盘访问：宿主已有自己的探针（例如读 TCC.db）时在这里注入，`inProcess(.fullDiskAccess)` 优先用它；
    /// 不注入则走 `fullDiskAccessProbe()` 默认探针。
    nonisolated(unsafe) static var fullDiskAccessProvider: (() -> Bool)?

    /// 进程内查询，零副作用、不弹框。注意：辅助功能 / 屏幕录制 / 输入监控带 TCC 缓存，撤销后仍可能为 true。
    static func inProcess(_ kind: PermissionKind) -> Bool {
        switch kind {
        case .accessibility: return AXIsProcessTrusted()
        case .screenRecording: return CGPreflightScreenCaptureAccess()
        case .inputMonitoring: return CGPreflightListenEventAccess()
        case .microphone: return AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        case .fullDiskAccess: return fullDiskAccessProvider?() ?? fullDiskAccessProbe()
        case .systemAudioCapture: return systemAudioProvider?() ?? false
        }
    }

    /// 活探针：自执行 `Bundle.main.executableURL --permission-probe <kind>`，读 stdout `0` / `1`。
    /// 子进程没有进程内 TCC 缓存。只对 `hasLiveProbe` 的 kind 有意义，其余直接返回 nil。
    /// 超时 / 起不来 / 输出不认识 / 沙箱内 → nil，调用方回退 `inProcess`。会阻塞调用线程最多 timeout 秒。
    static func live(_ kind: PermissionKind, timeout: TimeInterval = 2) -> Bool? {
        guard kind.hasLiveProbe else { return nil }
        // 沙箱 App 自执行会被系统直接杀掉（子进程带 app-sandbox 但没有 inherit 权限），别去试。
        if ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil { return nil }
        guard let exe = Bundle.main.executableURL else { return nil }
        let p = Process()
        p.executableURL = exe
        p.arguments = ["--permission-probe", kind.rawValue]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in done.signal() }
        do { try p.run() } catch {
            PermissionGuide.log("live permission check \(kind.rawValue) failed to start: \(error)")
            return nil
        }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            p.terminate()
            PermissionGuide.log("live permission check \(kind.rawValue) timed out (宿主 main.swift 第一行是否调了 handleProbeIfNeeded?)")
            return nil
        }
        let text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let r = parseProbeOutput(text, status: p.terminationStatus)
        if r == nil {
            PermissionGuide.log("live permission check \(kind.rawValue) unusable: rc=\(p.terminationStatus) out=\(text.prefix(40))")
        }
        return r
    }

    /// 触发系统请求（把 App 挂进列表 / 首次弹系统框）。FDA 与系统录音没有请求 API，直接走面板。
    static func request(_ kind: PermissionKind) {
        switch kind {
        case .accessibility:
            // 用字符串字面量当 key，避开 kAXTrustedCheckOptionPrompt 全局变量在 Swift 6 下的并发告警
            let opts = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
        case .screenRecording: _ = CGRequestScreenCaptureAccess()
        case .inputMonitoring: _ = CGRequestListenEventAccess()
        case .microphone: AVCaptureDevice.requestAccess(for: .audio) { _ in }
        case .fullDiskAccess, .systemAudioCapture: break
        }
    }

    /// 探针：能读到受 TCC 保护文件的首字节 = 有完全磁盘访问。文件不存在的候选跳过（不能据此判断）。
    static func fullDiskAccessProbe() -> Bool {
        let home = NSHomeDirectory()
        let candidates = [home + "/Library/Safari/CloudTabs.db",
                          home + "/Library/Application Support/com.apple.TCC/TCC.db",
                          "/Library/Application Support/com.apple.TCC/TCC.db"]
        for path in candidates {
            let fd = open(path, O_RDONLY)
            if fd >= 0 {
                var byte: UInt8 = 0
                let n = read(fd, &byte, 1)
                close(fd)
                if n >= 0 { return true }
            }
        }
        return false
    }
}

/// 探针 stdout 解析（纯函数，可测）。
func parseProbeOutput(_ text: String, status: Int32) -> Bool? {
    guard status == 0 else { return nil }
    switch text.trimmingCharacters(in: .whitespacesAndNewlines) {
    case "1": return true
    case "0": return false
    default: return nil
    }
}

enum PermissionPaneOpener {
    /// 打开系统设置对应面板并拉到最前。返回走通的路径：`workspace:<url>` / `open:<url>` / `app` / `""`。
    /// 顺序：NSWorkspace.open（进程内最稳）→ `/usr/bin/open <url>` → `open -b com.apple.systempreferences`。
    /// 成功后最多 8 × 150 ms 等设置 App 出现在运行列表里再前置（冷启动要几百毫秒；此处会阻塞主线程，最长 1.2 s）。
    @discardableResult
    static func open(_ kind: PermissionKind) -> String {
        var done = ""
        for s in kind.paneURLs {
            if let url = URL(string: s), NSWorkspace.shared.open(url) {
                done = "workspace:" + s
                break
            }
        }
        if done.isEmpty {
            for s in kind.paneURLs where runOpen([s]) {
                done = "open:" + s
                break
            }
        }
        if done.isEmpty, runOpen(["-b", "com.apple.systempreferences"]) { done = "app" }
        var front = false
        if !done.isEmpty {
            for _ in 0..<8 {
                if activateSettings() { front = true; break }
                Thread.sleep(forTimeInterval: 0.15)
            }
        }
        PermissionGuide.log("open settings pane \(kind.rawValue) -> \(done.isEmpty ? "FAILED" : done) (front=\(front))")
        return done
    }

    private static func runOpen(_ args: [String]) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            p.waitUntilExit()
            return p.terminationStatus == 0
        } catch { return false }
    }

    private static func activateSettings() -> Bool {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: settingsBundleID).first else { return false }
        app.activate(options: [.activateIgnoringOtherApps])
        return true
    }
}

let settingsBundleID = "com.apple.systempreferences"

// MARK: - ③ 纯函数（与 UI 分家，可单测）

let guideWindowSize = CGSize(width: 360, height: 280)       // 带拖图标
let guideWindowSizeNoDrag = CGSize(width: 360, height: 232) // 麦克风 / 系统录音：没有图标那一行
let guideGap: CGFloat = 16
let guideMargin: CGFloat = 16
let guideFollowThreshold: CGFloat = 40

func guideSize(for kind: PermissionKind) -> CGSize {
    kind.supportsDragIntoList ? guideWindowSize : guideWindowSizeNoDrag
}

/// 引导窗左下角 origin（AppKit 全局坐标）。
/// settingsCG：系统设置窗 frame，CG 全局坐标（主屏左上原点）；nil = 没找到。
/// visibleNS：所在屏 visibleFrame，AppKit 全局；mainHeight：主屏高度（CG ↔ NS 翻转基准）。
/// 顺序：设置窗右侧 gap → 左侧 gap → 所在屏右下角。贴设置窗时顶边对齐，上下夹在屏内。
func guideOrigin(settingsCG: CGRect?, visibleNS: CGRect, mainHeight: CGFloat, size: CGSize,
                 gap: CGFloat = guideGap, margin: CGFloat = guideMargin) -> CGPoint {
    let corner = CGPoint(x: visibleNS.maxX - size.width - margin, y: visibleNS.minY + margin)
    guard let s = settingsCG else { return corner }
    let nsY = mainHeight - (s.origin.y + s.height)             // CG → NS：设置窗底边
    var y = nsY + s.height - size.height                        // 顶边对齐
    y = max(visibleNS.minY + 8, min(y, visibleNS.maxY - size.height - 8))
    let right = s.maxX + gap
    if right + size.width <= visibleNS.maxX { return CGPoint(x: right, y: y) }
    let left = s.minX - gap - size.width
    if left >= visibleNS.minX { return CGPoint(x: left, y: y) }
    return corner
}

/// 引导窗该不该挪到 desired。重叠 → 挪；设置窗动过且理想位偏离 > thresh → 挪；其余不动
///（用户自己把引导窗拖开、设置窗没动，不跟他抢）。guideNS 为 AppKit 全局 frame。
func shouldFollow(guideNS: CGRect, desired: CGPoint, settingsCG: CGRect?, mainHeight: CGFloat,
                  settingsMoved: Bool, thresh: CGFloat = guideFollowThreshold) -> Bool {
    if let s = settingsCG {
        let guideCG = CGRect(x: guideNS.origin.x, y: mainHeight - guideNS.maxY,
                             width: guideNS.width, height: guideNS.height)
        if rectsOverlap(guideCG, s) { return true }
    }
    guard settingsMoved else { return false }
    let dx = desired.x - guideNS.origin.x, dy = desired.y - guideNS.origin.y
    return (dx * dx + dy * dy).squareRoot() > thresh
}

/// 两个同坐标系 rect 是否有面积相交（相切不算）。
func rectsOverlap(_ a: CGRect, _ b: CGRect) -> Bool {
    a.minX < b.maxX && b.minX < a.maxX && a.minY < b.maxY && b.minY < a.maxY
}

/// 拖源指向的 App bundle：`Bundle.main.bundlePath` 以 .app 结尾才用，否则（开发态、命令行）
/// 回退 `/Applications/<productName>.app`。
func bundlePathForDrag(_ path: String? = Bundle.main.bundlePath, productName: String) -> String {
    var p = path ?? ""
    while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
    return p.lowercased().hasSuffix(".app") ? p : "/Applications/\(productName).app"
}

/// `--permission-probe <kind>` → kind；缺参 / 非法 kind → nil。
func parseProbeArgument(_ args: [String]) -> PermissionKind? {
    guard let i = args.firstIndex(of: "--permission-probe"), i + 1 < args.count else { return nil }
    return PermissionKind(rawValue: args[i + 1])
}

/// 从 CGWindowList 条目里挑系统设置最大的普通窗（layer 0）的 CG frame。
/// 主判据是 PID；本地化名只作兜底。纯函数，条目由调用方传入。
func largestSettingsWindow(in infos: [[String: Any]], settingsPIDs: Set<Int32>) -> CGRect? {
    let names: Set<String> = ["System Settings", "System Preferences", "系统设置", "系統設定", "系统偏好设置"]
    var best: CGRect?
    var bestArea: CGFloat = 0
    for w in infos {
        guard (w["kCGWindowLayer"] as? NSNumber)?.intValue == 0 else { continue }
        let pid = (w["kCGWindowOwnerPID"] as? NSNumber)?.int32Value ?? -1
        let name = (w["kCGWindowOwnerName"] as? String) ?? ""
        guard settingsPIDs.contains(pid) || names.contains(name) else { continue }
        guard let b = w["kCGWindowBounds"] as? [String: Any] else { continue }
        func num(_ k: String) -> CGFloat { CGFloat((b[k] as? NSNumber)?.doubleValue ?? 0) }
        let r = CGRect(x: num("X"), y: num("Y"), width: num("Width"), height: num("Height"))
        if r.width * r.height > bestArea { best = r; bestArea = r.width * r.height }
    }
    return best
}

func findSettingsWindow() -> CGRect? {
    guard let raw = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return nil }
    let pids = Set(NSRunningApplication.runningApplications(withBundleIdentifier: settingsBundleID).map { $0.processIdentifier })
    return largestSettingsWindow(in: raw, settingsPIDs: pids)
}

private func mainScreenHeight() -> CGFloat {
    NSScreen.screens.first?.frame.height ?? NSScreen.main?.frame.height ?? 900
}

/// cg 中心所在屏的 visibleFrame；nil → 鼠标所在屏。
private func visibleFrame(forCG cg: CGRect?, mainHeight: CGFloat) -> CGRect {
    let p: CGPoint
    if let r = cg { p = CGPoint(x: r.midX, y: mainHeight - r.midY) } else { p = NSEvent.mouseLocation }
    for s in NSScreen.screens where s.frame.contains(p) { return s.visibleFrame }
    return NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
}

// MARK: - ④ 引导窗

private enum GuideColor {
    static let accent = NSColor(calibratedRed: 0.353, green: 0.322, blue: 0.851, alpha: 1)   // 靛蓝 #5A52D9
    static let text = NSColor(calibratedRed: 0.122, green: 0.102, blue: 0.075, alpha: 1)
    static let muted = NSColor(calibratedRed: 0.431, green: 0.400, blue: 0.357, alpha: 1)
    static let warn = NSColor(calibratedRed: 0.80, green: 0.42, blue: 0.10, alpha: 1)
    static let background = NSColor(calibratedRed: 0.985, green: 0.985, blue: 0.992, alpha: 1)
    static let border = NSColor(calibratedRed: 0.906, green: 0.914, blue: 0.929, alpha: 1)
}

enum GuideStatus: Equatable {
    case waiting, granted, dropped, dropMissed
}

private final class GuideContentView: NSView {
    override var isFlipped: Bool { true }       // 自上而下布局
}

/// App 图标拖源：mouseDown 起 NSDraggingSession，剪贴板写 NSURL（访达拖文件的同一条路）。
final class PermissionGuideDragView: NSView, NSDraggingSource {
    var bundlePath = ""
    var iconImage: NSImage?
    var onDragStarted: (() -> Void)?
    var onDragEnded: ((NSDragOperation) -> Void)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }   // 窗口不是 key 时第一下就能拖
    override var mouseDownCanMoveWindow: Bool { false }                      // 图标上按下是拖文件，不是拖窗

    override func draw(_ dirtyRect: NSRect) { iconImage?.draw(in: bounds) }

    override func mouseDown(with event: NSEvent) {
        // 用 NSURL 当 pasteboard writer；只写一个 public.file-url 字符串系统设置的列表不接（Shotbox 10-15 真机结论）。
        let item = NSDraggingItem(pasteboardWriter: NSURL(fileURLWithPath: bundlePath))
        item.setDraggingFrame(bounds, contents: iconImage)
        beginDraggingSession(with: [item], event: event, source: self)
        onDragStarted?()
    }

    func draggingSession(_ session: NSDraggingSession,
                         sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        [.copy, .link, .generic]
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint,
                         operation: NSDragOperation) {
        onDragEnded?(operation)        // operation 为空 = 对方没接（或松在了列表外面）
    }
}

/// 360×280（无图标变体 360×232）浮动引导窗。borderless、floating、跨 Space、不随失活隐藏。
final class PermissionGuideWindow: NSPanel {
    let kind: PermissionKind
    let strings: PermissionGuideStrings
    let dragBundlePath: String
    private(set) var status: GuideStatus = .waiting
    private weak var statusLabel: NSTextField?
    private var lastSettingsCG: CGRect?

    var onReveal: (() -> Void)?
    var onSkip: (() -> Void)?
    var onReopen: (() -> Void)?
    var onDragStarted: (() -> Void)?
    var onDragEnded: ((NSDragOperation) -> Void)?

    override var canBecomeKey: Bool { true }       // borderless 默认不能成为 key，放开拖拽与按钮才跟手

    init(kind: PermissionKind, reason: String, strings: PermissionGuideStrings = PermissionGuide.strings,
         bundlePath: String? = nil) {
        self.kind = kind
        self.strings = strings
        self.dragBundlePath = bundlePathForDrag(bundlePath ?? Bundle.main.bundlePath,
                                                productName: PermissionGuide.bundleFallbackName ?? PermissionGuide.productName)
        let size = guideSize(for: kind)
        super.init(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
                   backing: .buffered, defer: false)
        level = .floating
        isFloatingPanel = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isMovableByWindowBackground = true
        hasShadow = true
        isOpaque = false
        backgroundColor = .clear
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        contentView = buildContent(size: size, reason: reason)
    }

    // MARK: 状态行

    func setStatus(_ s: GuideStatus) {
        status = s
        let text: String, color: NSColor
        switch s {
        case .waiting: (text, color) = (strings.statusWaiting, GuideColor.muted)
        case .granted: (text, color) = (strings.statusGranted, GuideColor.accent)
        case .dropped: (text, color) = (strings.statusDropped, GuideColor.accent)
        case .dropMissed: (text, color) = (strings.statusDropMissed, GuideColor.warn)
        }
        statusLabel?.stringValue = strings.render(text, kind: kind)
        statusLabel?.textColor = color
    }

    var statusText: String { statusLabel?.stringValue ?? "" }

    // MARK: 摆位 / 跟随

    func place(settingsCG: CGRect?) {
        if let s = settingsCG { lastSettingsCG = s }
        let mh = mainScreenHeight()
        let vis = visibleFrame(forCG: settingsCG, mainHeight: mh)
        setFrameOrigin(guideOrigin(settingsCG: settingsCG, visibleNS: vis, mainHeight: mh, size: frame.size))
    }

    /// 每秒 tick 调：与设置窗重叠、或设置窗动过且偏离理想位 > 40 pt 才跟。返回是否挪了。
    @discardableResult
    func followIfNeeded(settingsCG: CGRect?) -> Bool {
        guard let s = settingsCG else { return false }
        let moved = s != lastSettingsCG
        lastSettingsCG = s
        let mh = mainScreenHeight()
        let vis = visibleFrame(forCG: s, mainHeight: mh)
        let want = guideOrigin(settingsCG: s, visibleNS: vis, mainHeight: mh, size: frame.size)
        guard shouldFollow(guideNS: frame, desired: want, settingsCG: s, mainHeight: mh, settingsMoved: moved) else { return false }
        setFrameOrigin(want)
        PermissionGuide.log("permission guide follows settings: \(frame)")
        return true
    }

    func show() {
        place(settingsCG: findSettingsWindow())
        orderFrontRegardless()
    }

    // MARK: 按钮

    @objc private func tapReveal() { onReveal?() }
    @objc private func tapSkip() { onSkip?() }
    @objc private func tapReopen() { onReopen?() }

    // MARK: 构建（自上而下，坐标系已翻转）

    private func buildContent(size: CGSize, reason: String) -> NSView {
        let w = size.width, h = size.height
        let cv = GuideContentView(frame: NSRect(origin: .zero, size: size))
        cv.wantsLayer = true
        cv.layer?.cornerRadius = 12
        cv.layer?.masksToBounds = true
        cv.layer?.borderWidth = 1
        cv.layer?.borderColor = GuideColor.border.cgColor
        cv.layer?.backgroundColor = GuideColor.background.cgColor

        var y: CGFloat = 14
        cv.addSubview(label(strings.render(strings.title, kind: kind), NSRect(x: 18, y: y, width: w - 36, height: 20),
                            size: 13, color: GuideColor.text, bold: true))
        y += 20
        if !reason.isEmpty {
            cv.addSubview(label(strings.render(strings.reasonFormat, kind: kind, reason: reason),
                                NSRect(x: 18, y: y, width: w - 36, height: 15), size: 10.5, color: GuideColor.muted))
            y += 17
        }
        y += 8

        // ① 拖源（可选）+ 文案
        if kind.supportsDragIntoList {
            cv.addSubview(stepDot("1", at: NSPoint(x: 18, y: y + 4)))
            let icon = PermissionGuideDragView(frame: NSRect(x: 42, y: y, width: 48, height: 48))
            let img = NSWorkspace.shared.icon(forFile: dragBundlePath)
            img.size = NSSize(width: 48, height: 48)
            icon.bundlePath = dragBundlePath
            icon.iconImage = img
            icon.toolTip = strings.render(strings.dragTooltip, kind: kind)
            icon.onDragStarted = { [weak self] in self?.onDragStarted?() }
            icon.onDragEnded = { [weak self] op in self?.onDragEnded?(op) }
            cv.addSubview(icon)
            cv.addSubview(label(strings.render(strings.step1Drag, kind: kind), NSRect(x: 100, y: y, width: w - 118, height: 48),
                                size: 11.5, color: GuideColor.text, wrap: true))
            y += 56
        } else {
            cv.addSubview(stepDot("1", at: NSPoint(x: 18, y: y)))
            cv.addSubview(label(strings.render(strings.step1Find, kind: kind), NSRect(x: 44, y: y, width: w - 62, height: 18),
                                size: 11.5, color: GuideColor.text))
            y += 24
        }
        // ②
        cv.addSubview(stepDot("2", at: NSPoint(x: 18, y: y)))
        cv.addSubview(label(strings.render(strings.step2, kind: kind), NSRect(x: 44, y: y, width: w - 62, height: 18),
                            size: 11.5, color: GuideColor.text))
        y += 24
        // ③ + 状态行
        cv.addSubview(stepDot("3", at: NSPoint(x: 18, y: y)))
        cv.addSubview(label(strings.render(strings.step3, kind: kind), NSRect(x: 44, y: y, width: w - 62, height: 18),
                            size: 11.5, color: GuideColor.text))
        y += 24
        let st = label(strings.render(strings.statusWaiting, kind: kind), NSRect(x: 44, y: y, width: w - 62, height: 32),
                       size: 11.5, color: GuideColor.muted, bold: true, wrap: true)
        statusLabel = st
        cv.addSubview(st)
        y += 36

        // 备注：没有「+ / −」的面板只留第二条
        let notes = (kind.supportsDragIntoList ? [strings.noteStale] : []) + [strings.noteRestart]
        for n in notes {
            cv.addSubview(label("· " + strings.render(n, kind: kind), NSRect(x: 18, y: y, width: w - 36, height: 15),
                                size: 10.5, color: GuideColor.muted))
            y += 16
        }

        // 三个按钮贴底
        let by = h - 12 - 30
        cv.addSubview(button(strings.buttonReveal, NSRect(x: 14, y: by, width: 112, height: 30), #selector(tapReveal)))
        cv.addSubview(button(strings.buttonSkip, NSRect(x: 130, y: by, width: 100, height: 30), #selector(tapSkip)))
        let reopen = button(strings.buttonReopen, NSRect(x: 234, y: by, width: w - 234 - 14, height: 30), #selector(tapReopen))
        reopen.keyEquivalent = "\r"           // 默认按钮 = 强调色
        cv.addSubview(reopen)
        return cv
    }

    private func label(_ text: String, _ frame: NSRect, size: CGFloat, color: NSColor,
                       bold: Bool = false, wrap: Bool = false) -> NSTextField {
        let t = wrap ? NSTextField(wrappingLabelWithString: text) : NSTextField(labelWithString: text)
        t.frame = frame
        t.font = bold ? .boldSystemFont(ofSize: size) : .systemFont(ofSize: size)
        t.textColor = color
        t.isSelectable = false
        t.lineBreakMode = wrap ? .byWordWrapping : .byTruncatingTail
        t.maximumNumberOfLines = wrap ? 0 : 1
        return t
    }

    private func stepDot(_ n: String, at p: NSPoint) -> NSView {
        let v = NSView(frame: NSRect(x: p.x, y: p.y, width: 18, height: 18))
        v.wantsLayer = true
        v.layer?.cornerRadius = 9
        v.layer?.backgroundColor = GuideColor.accent.cgColor
        let t = NSTextField(labelWithString: n)
        t.frame = NSRect(x: 0, y: 1, width: 18, height: 15)
        t.alignment = .center
        t.textColor = .white
        t.font = .boldSystemFont(ofSize: 11)
        v.addSubview(t)
        return v
    }

    private func button(_ title: String, _ frame: NSRect, _ action: Selector) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.frame = frame
        b.bezelStyle = .rounded
        b.font = .systemFont(ofSize: 12)
        return b
    }
}

// MARK: - ⑤ 控制器：唯一入口 ensure

final class PermissionGuideController {
    static let shared = PermissionGuideController()

    private final class Session {
        let kind: PermissionKind
        let window: PermissionGuideWindow
        var timer: Timer?
        var tick = 0
        var liveInFlight = false
        var granted = false
        var closed = false
        var grantedHandlers: [() -> Void] = []
        var skippedHandlers: [() -> Void] = []
        init(kind: PermissionKind, window: PermissionGuideWindow) { self.kind = kind; self.window = window }
    }

    private var sessions: [PermissionKind: Session] = [:]
    /// 授权到手后「✓」停留多久再关窗。
    var closeDelay: TimeInterval = 1.0
    /// 「当前是否已授权」的判定（默认：活探针优先、退回进程内值）。测试注入用。
    var checkProvider: (PermissionKind) -> Bool = { PermissionCheck.live($0) ?? PermissionCheck.inProcess($0) }
    /// 该 kind 当前是否有一扇未关闭的引导窗。
    func hasOpenGuide(for kind: PermissionKind) -> Bool {
        if let s = sessions[kind], !s.closed { return true }
        return false
    }

    /// 要权限的唯一入口。已有权限 → 立即 onGranted（不弹任何东西）；否则请求 + 开面板 + 引导窗 + 轮询，
    /// 到手后 onGranted 至多一次；用户点「这次先不用」→ onSkipped。可在任意线程调用。
    /// needsRelaunchAfterGrant 的 kind：onGranted 里自己 `RelaunchContinuation.write` + `relaunch`（见 README）。
    func ensure(_ kind: PermissionKind, reason: String, onGranted: @escaping () -> Void,
                onSkipped: (() -> Void)? = nil) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.ensure(kind, reason: reason, onGranted: onGranted, onSkipped: onSkipped) }
            return
        }
        // 同一 kind 同时只允许一扇窗：只前置已有窗，回调并进去
        if let s = sessions[kind], !s.closed {
            s.grantedHandlers.append(onGranted)
            if let sk = onSkipped { s.skippedHandlers.append(sk) }
            s.window.orderFrontRegardless()
            PermissionGuide.log("permission guide already open: \(kind.rawValue) (brought to front)")
            return
        }
        if checkProvider(kind) {
            onGranted()
            return
        }
        PermissionCheck.request(kind)
        PermissionPaneOpener.open(kind)

        let win = PermissionGuideWindow(kind: kind, reason: reason)
        let s = Session(kind: kind, window: win)
        s.grantedHandlers = [onGranted]
        if let sk = onSkipped { s.skippedHandlers = [sk] }
        sessions[kind] = s
        win.onSkip = { [weak self, weak s] in if let s = s { self?.skip(s) } }
        win.onReopen = { PermissionPaneOpener.open(kind) }
        win.onReveal = { [weak win] in
            guard let win = win else { return }
            let ok = NSWorkspace.shared.selectFile(win.dragBundlePath, inFileViewerRootedAtPath: "")
            PermissionGuide.log("permission guide reveal: \(win.dragBundlePath) -> \(ok)")
        }
        win.onDragStarted = { PermissionGuide.log("permission guide drag started: \(kind.rawValue)") }
        win.onDragEnded = { [weak win] op in
            PermissionGuide.log("permission guide drag ended(op=\(op.rawValue)): \(kind.rawValue)")
            guard let win = win, win.status == .waiting || win.status == .dropped || win.status == .dropMissed else { return }
            win.setStatus(op.isEmpty ? .dropMissed : .dropped)
        }
        win.show()
        PermissionGuide.log(PermissionGuide.logLine(kind: kind, event: "shown") + " reason=\(reason)")
        PermissionGuide.track?(kind, false)

        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self, weak s] _ in
            if let s = s { self?.onTick(s) }
        }
        RunLoop.main.add(timer, forMode: .common)
        s.timer = timer
    }

    // MARK: 轮询

    private func onTick(_ s: Session) {
        guard !s.closed, !s.granted else { return }
        s.tick += 1
        s.window.followIfNeeded(settingsCG: findSettingsWindow())
        let kind = s.kind
        let inProc = PermissionCheck.inProcess(kind)
        guard kind.hasLiveProbe else {
            if inProc { markGranted(s) }
            return
        }
        // 进程内值带 TCC 缓存：撤销后仍为 true（假阳性），授权后也可能迟迟不翻（假阴性）。
        // 所以进程内为 true 时要活探针确认；为 false 时每 3 s 也用活探针查一次。
        guard inProc || s.tick % 3 == 0, !s.liveInFlight else { return }
        s.liveInFlight = true
        DispatchQueue.global(qos: .utility).async { [weak self, weak s] in
            let live = PermissionCheck.live(kind)
            DispatchQueue.main.async {
                guard let self = self, let s = s else { return }
                s.liveInFlight = false
                if let live = live {
                    if live { self.markGranted(s) }
                } else if inProc {
                    self.markGranted(s)             // 探针不可用（沙箱 / 超时）→ 信进程内值
                }
            }
        }
    }

    private func markGranted(_ s: Session) {
        guard !s.closed, !s.granted else { return }
        s.granted = true
        s.timer?.invalidate()
        s.window.setStatus(.granted)
        PermissionGuide.log(PermissionGuide.logLine(kind: s.kind, event: "granted"))
        PermissionGuide.track?(s.kind, true)
        DispatchQueue.main.asyncAfter(deadline: .now() + closeDelay) { [weak self, weak s] in
            guard let self = self, let s = s else { return }
            let handlers = s.grantedHandlers
            self.close(s, reason: "granted")
            handlers.forEach { $0() }
        }
    }

    private func skip(_ s: Session) {
        guard !s.closed else { return }
        let handlers = s.skippedHandlers
        close(s, reason: "skipped")
        handlers.forEach { $0() }
    }

    private func close(_ s: Session, reason: String) {
        guard !s.closed else { return }
        s.closed = true
        s.timer?.invalidate()
        s.window.orderOut(nil)
        if sessions[s.kind] === s { sessions[s.kind] = nil }
        PermissionGuide.log(PermissionGuide.logLine(kind: s.kind, event: "closed(\(reason))"))
    }

    /// 宿主需要时（例如 App 退出前）强制收掉所有引导窗，不触发任何回调。
    func closeAll() {
        for s in sessions.values { close(s, reason: "closeAll") }
    }
}

// MARK: - ⑥ 授权后重启续接

enum RelaunchContinuation {
    struct Pending: Codable, Equatable {
        var kind: String
        var action: String
        var payload: [String: String]
        var savedAt: Double              // 秒，Date.timeIntervalSince1970
    }

    /// `~/Library/Application Support/<产品>/pending_permission.json`（沙箱 App 自动落在容器里）。
    static func defaultURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support")
        return base.appendingPathComponent(PermissionGuide.productName, isDirectory: true)
            .appendingPathComponent("pending_permission.json")
    }

    /// 记下「重启后接着干什么」。action 是宿主自己的动作名，payload 是它需要的参数。
    static func write(kind: PermissionKind, action: String, payload: [String: String] = [:],
                      to url: URL? = nil, now: Date = Date()) {
        let u = url ?? defaultURL()
        let p = Pending(kind: kind.rawValue, action: action, payload: payload, savedAt: now.timeIntervalSince1970)
        do {
            try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(p).write(to: u, options: .atomic)
        } catch {
            PermissionGuide.log("write pending permission failed: \(error)")
        }
    }

    /// 读出即删（只消费一次，防重启循环）。超龄 / 坏文件只删、返回 nil。
    /// 宿主要在 `applicationDidFinishLaunching` 第一件事调它。
    static func takePending(maxAge: TimeInterval = 120, from url: URL? = nil, now: Date = Date()) -> Pending? {
        let u = url ?? defaultURL()
        guard let data = try? Data(contentsOf: u) else { return nil }
        try? FileManager.default.removeItem(at: u)
        guard let p = try? JSONDecoder().decode(Pending.self, from: data) else {
            PermissionGuide.log("pending permission unreadable, dropped")
            return nil
        }
        let age = now.timeIntervalSince1970 - p.savedAt
        if age < -5 || age > maxAge {
            PermissionGuide.log("pending permission expired (age \(Int(age))s), dropped")
            return nil
        }
        return p
    }

    private static let loopGuardKey = "PermissionGuide.lastRelaunchAt"

    /// 重启本 App：先起一个脱离的 `sh`（等 1.2 s 再 `open -n <bundle路径>`），0.8 s 后 `NSApp.terminate`。
    /// 这样旧实例已退，新实例的单实例检查不会撞上；用路径不用 bundle id，免得多份拷贝（DerivedData + /Applications）启动错的那份。
    /// 防循环：loopWindow 秒内已重启过 → 不重启，返回 false（调用方提示用户手动退出再打开）。
    /// 沙箱 App 起不了 sh，同样返回 false。
    @discardableResult
    static func relaunch(reason: String, loopWindow: TimeInterval = 300) -> Bool {
        let path = Bundle.main.bundlePath
        guard path.hasSuffix(".app") else {
            PermissionGuide.log("relaunch skipped (not an .app bundle): \(reason)")
            return false
        }
        let last = UserDefaults.standard.double(forKey: loopGuardKey)
        if last > 0, Date().timeIntervalSince1970 - last < loopWindow {
            PermissionGuide.log("relaunch skipped (already relaunched \(Int(Date().timeIntervalSince1970 - last))s ago): \(reason)")
            return false
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "sleep 1.2; /usr/bin/open -n \"$0\"", path]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch {
            PermissionGuide.log("relaunch failed to spawn: \(error)")
            return false
        }
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: loopGuardKey)
        PermissionGuide.log("relaunching: \(reason)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { NSApp.terminate(nil) }
        return true
    }
}
