import AppKit
import FilewiseCore

/// Filewise 对共用件 PermissionGuide 的接线：产品名 / 探针 / 遥测 / 本地化文案，以及 FDA 的唯一入口。
/// 共用件是 _playbook/templates/PermissionGuide 的拷贝，这里之外不改它。
enum FilewisePermissions {

    /// 启动时调一次（RootView.onAppear 之前的任何时候都行；幂等）。
    static func configure() {
        PermissionGuide.productName = "Filewise"
        PermissionGuide.bundleFallbackName = "Filewise"
        PermissionGuide.logPrefix = "Filewise"
        // FDA：沿用产品原有的 TCC.db 探针（Browser.swift 的 FDAProbe），不用模板的默认探针
        PermissionCheck.fullDiskAccessProvider = { FDAProbe.hasAccess() }
        // 遥测：沿用既有 permission_result（kind=fda，status=granted/denied）。引导窗弹出记一次 denied，到手记一次 granted。
        PermissionGuide.track = { kind, granted in
            guard kind == .fullDiskAccess else { return }
            Telemetry.permission(.fda, granted ? .granted : .denied)
        }
    }

    /// 要「完全磁盘访问」：已授权 → 立即 onGranted；否则拉起面板 + 引导窗 + 轮询，到手后 onGranted 至多一次。
    /// 文案每次现取（界面语言可以运行时切换）。
    static func ensureFDA(reason: String, onGranted: @escaping () -> Void, onSkipped: @escaping () -> Void = {}) {
        configure()
        PermissionGuide.strings = localizedStrings()
        PermissionGuideController.shared.ensure(.fullDiskAccess, reason: reason, onGranted: onGranted, onSkipped: onSkipped)
    }

    /// 引导窗全部可见文案，走 Filewise 自己的 L()（zh-Hans 为源，en 在 fragments/g19-permission-guide.en.json）。
    static func localizedStrings() -> PermissionGuideStrings {
        var s = PermissionGuideStrings.zhHans
        s.title = L("把 {product} 加进「{permission}」")
        s.reasonFormat = L("用于：{reason}")
        s.step1Drag = L("把左边的图标拖进右边的列表，或点列表下方的 +，选择 {product}")
        s.step1Find = L("在列表里找到 {product}")
        s.step2 = L("打开 {product} 右边的开关")
        s.step3 = L("回到这里，授权后自动继续")
        s.noteStale = L("列表里已有 {product} 但开关没反应：先按 − 删掉再重新加")
        s.noteRestart = L("开了开关仍没反应：退出 {product} 再打开")
        s.statusWaiting = L("等待授权中…")
        s.statusGranted = L("✓ 已授权")
        s.statusDropped = L("已拖进列表 · 现在打开右边的开关")
        s.statusDropMissed = L("列表没接住 · 点列表下方的 +，或用「在访达中显示」从访达拖")
        s.buttonReveal = L("在访达中显示")
        s.buttonSkip = L("这次先不用")
        s.buttonReopen = L("重新打开设置")
        s.dragTooltip = L("拖到系统设置的列表里")
        s.permissionNames[.fullDiskAccess] = L("完全磁盘访问权限")
        return s
    }
}
