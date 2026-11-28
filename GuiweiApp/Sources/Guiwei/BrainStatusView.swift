import SwiftUI
import AppKit
import FilewiseCore

// MARK: - 本地大脑状态（0.8.0）：全 App 唯一的下载 / 失败 / 就绪表达
//
// 之前同一件事在引导页、顶部横幅、右栏、设置页各写一套（各说各话、各有各的英文系统报错）。
// 现在状态只有一个值（BrainViewState），表达只有一个视图（BrainStatusView）：
//  · 总量、已下、预计时间、来源、取消齐全；失败分三类人话（网络断了 / 下载源连不上 / 文件不完整）外加磁盘不足，
//    每类带下一步按钮。
//  · 视图是纯参数（状态 + 动作闭包），离屏渲染与测试直接喂任意一态，不碰真实下载。

/// 失败属于哪一类。界面据此写人话和下一步；ModelDownload.state 的 .failed 文案也取自这里。
enum BrainFailureKind: Equatable {
    case network                                        // 网络断了：已下的部分保留，恢复后续传
    case source                                         // 下载源连不上 / 返回错误：已自动试过备用源
    case incomplete                                     // 校验没通过：坏文件已清掉
    case disk(needBytes: Int64, freeBytes: Int64)       // 磁盘空间不足（预检）
    case storage(String)                                // 本地写盘失败

    /// 由「最后一个放弃的源是怎么挂的」归类。sourceReason 取值见 ModelFetcher.Events.sourceFailed：sha256 / http / mismatch / network；
    /// nil = 没有任何源报过失败，只可能是本地写盘出错。
    static func classify(sourceReason: String?, message: String) -> BrainFailureKind {
        switch sourceReason {
        case "sha256":            return .incomplete
        case "http", "mismatch":  return .source
        case "network":           return .network
        default:                  return .storage(message)
        }
    }

    static func gbText(_ bytes: Int64) -> String { String(format: "%.1f GB", Double(bytes) / 1_000_000_000) }

    var title: String {
        switch self {
        case .network:    return L("网络断开了，下载已暂停")
        case .source:     return L("下载源暂时连不上")
        case .incomplete: return L("下载的文件不完整，已清掉重新下载")
        case .disk(let need, _): return L("磁盘空间不足：需要至少 %@ 可用空间", Self.gbText(need))
        case .storage:    return L("无法保存下载的文件")
        }
    }

    var retryLabel: String { self == .incomplete ? L("重新下载") : L("重试") }
}

/// 视图要显示的一切。live() 从真实下载状态映射；渲染与测试直接构造。
struct BrainViewState: Equatable {
    enum Phase: Equatable { case needsSetup, queued, downloading, verifying, failed(BrainFailureKind), ready }
    var phase: Phase
    var fraction = 0.0
    var downloadedMB = 0
    var totalMB = 0
    var etaSeconds: Int?
    var source = ""
    var modelLine: String?      // 就绪态的脚注：「Qwen3.5-4B · 2.7 GB · 本机运行」

    var isReady: Bool { phase == .ready }

    /// 失败时停在百分之几；总量未知时 nil。
    var failedPercent: Int? { totalMB > 0 ? min(100, downloadedMB * 100 / totalMB) : nil }

    /// 一句话标题（视图与测试同一份）。
    var headline: String {
        switch phase {
        case .needsSetup: return L("本地大脑还没准备好")
        case .queued:     return L("排队中，马上开始下载")
        case .downloading: return L("正在下载本地大脑 %lld%%", Int(fraction * 100))
        case .verifying:  return L("下载完成，正在校验完整性…")
        case .failed(let kind):
            if case .network = kind, let pct = failedPercent { return L("网络断开了，下载停在 %lld%%", pct) }
            return kind.title
        case .ready:      return L("本地大脑已就绪")
        }
    }

    /// 标题下面的说明：多少、还要多久、下一步做什么。
    var detail: String {
        switch phase {
        case .needsSetup: return L("Filewise 用一个纯本地小模型读懂文件内容、自动起名。约 2.7 GB，只下载一次，之后完全离线。")
        case .queued:     return L("本地大脑约 2.7 GB，只下载一次，之后完全离线")
        case .downloading: return progressLine
        case .verifying:  return L("最后一步，通常几秒钟；校验通过后才会启用。")
        case .ready:      return L("读文件内容、本地起名，全程不上传文件；之后完全离线。")
        case .failed(let kind):
            switch kind {
            case .network:
                return downloadedMB > 0
                    ? L("已下载的 %@ 都保留着。网络恢复后点「重试」，从断点继续。", BrainViewState.mb(downloadedMB))
                    : L("网络恢复后点「重试」继续下载。")
            case .source:     return L("已自动试过备用源，也没成功。通常几分钟后恢复，已下载的部分保留着。")
            case .incomplete: return L("这次没通过完整性检查，已删掉坏文件。再试一次通常就好。")
            case .disk(_, let free): return L("现在只剩 %@ 可用。腾出空间后点「重试」，不用重新选择。", BrainFailureKind.gbText(free))
            case .storage(let m):    return m + "\n" + L("检查磁盘空间和写入权限后点「重试」。")
            }
        }
    }

    /// 「900 MB / 2,105 MB · 约 3 分钟」；总量还没拿到时只写已下。
    var progressLine: String {
        var parts: [String] = []
        if totalMB > 0 { parts.append("\(Self.mb(downloadedMB)) / \(Self.mb(totalMB))") } else { parts.append(L("已下 %@", Self.mb(downloadedMB))) }
        if let eta = etaSeconds { parts.append(Self.etaText(eta)) }
        return parts.joined(separator: " · ")
    }

    static func mb(_ v: Int) -> String { NumberFormatter.localizedString(from: NSNumber(value: v), number: .decimal) + " MB" }

    static func etaText(_ seconds: Int) -> String {
        if seconds < 60 { return L("约 %lld 秒", max(5, (seconds + 4) / 5 * 5)) }
        return L("约 %lld 分钟", (seconds + 59) / 60)
    }

    @MainActor
    static func live(ollamaUp: Bool) -> BrainViewState {
        let dl = ModelDownload.shared
        switch LocalBrain.status(ollamaUp: ollamaUp) {
        case .ready:
            return BrainViewState(phase: .ready, modelLine: LocalLLM.hasDefaultModel ? L("Qwen3.5-4B · 约 2.7 GB · 本机运行") : nil)
        case .preparing(let f):
            guard let f else { return BrainViewState(phase: .verifying) }
            let fresh = f == 0 && dl.downloadedMB == 0 && dl.sourceLabel.isEmpty
            return BrainViewState(phase: fresh ? .queued : .downloading, fraction: f, downloadedMB: dl.downloadedMB,
                                  totalMB: dl.totalMB, etaSeconds: dl.etaSeconds, source: dl.sourceLabel)
        case .failed:
            return BrainViewState(phase: .failed(dl.failureKind), downloadedMB: dl.downloadedMB, totalMB: dl.totalMB, source: dl.sourceLabel)
        case .needsSetup:
            return BrainViewState(phase: .needsSetup)
        }
    }
}

struct BrainStatusActions {
    var start: () -> Void = {}
    var retry: () -> Void = {}
    var cancel: () -> Void = {}
}

struct BrainStatusView: View {
    enum Style { case card, banner }
    let state: BrainViewState
    var style: Style = .card
    var actions = BrainStatusActions()

    var body: some View {
        VStack(alignment: .leading, spacing: style == .card ? 9 : 5) {
            content
        }
        .padding(.horizontal, style == .card ? 14 : 16).padding(.vertical, style == .card ? 14 : 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.09), in: RoundedRectangle(cornerRadius: style == .card ? 10 : 0))
    }

    private var tint: Color {
        switch state.phase {
        case .queued, .downloading, .verifying: return .fwCobalt
        case .ready: return .green
        case .failed: return .orange
        case .needsSetup: return .secondary
        }
    }

    @ViewBuilder private var content: some View {
        switch state.phase {
        case .needsSetup:
            row("brain", .secondary, state.headline, trailing: nil, button: RowButton(title: L("准备本地大脑"), prominent: true, action: actions.start))
            sub(state.detail)
        case .queued:
            row("clock.fill", .fwCobalt, state.headline, trailing: sourceText, button: cancelButton)
            OnboardingProgressBar(value: 0)
            sub(state.detail)
        case .downloading:
            row("arrow.down.circle.fill", .fwCobalt, state.headline, trailing: sourceText, button: cancelButton)
            OnboardingProgressBar(value: state.fraction)
            sub(state.detail)
            if style == .card { foot(L("可以关掉这个窗口，下载会在后台继续；中断后从断点续传。")) }
        case .verifying:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(state.headline).font(.callout).fontWeight(.medium)
                Spacer(minLength: 0)
            }
            sub(state.detail)
        case .failed(let kind):
            row(icon(kind), .orange, state.headline, trailing: nil,
                button: RowButton(title: kind.retryLabel, prominent: true, help: L("从断点继续，失败自动换源"), action: actions.retry))
            sub(state.detail)
        case .ready:
            row("checkmark.circle.fill", .green, state.headline, trailing: nil, button: nil)
            sub(state.detail)
            if let line = state.modelLine { foot(line) }
        }
    }

    // MARK: 文案

    private var sourceText: String? { state.source.isEmpty ? nil : L("来源 %@", state.source) }

    private var cancelButton: RowButton { RowButton(title: L("取消"), prominent: false, action: actions.cancel) }

    private struct RowButton { let title: String; var prominent: Bool; var help: String?; let action: () -> Void
        init(title: String, prominent: Bool, help: String? = nil, action: @escaping () -> Void) { self.title = title; self.prominent = prominent; self.help = help; self.action = action } }

    private func icon(_ kind: BrainFailureKind) -> String {
        switch kind {
        case .network: return "wifi.slash"
        case .disk:    return "internaldrive.fill"
        default:       return "exclamationmark.triangle.fill"
        }
    }

    // MARK: 部件

    private func row(_ symbol: String, _ color: Color, _ title: String, trailing: String?, button: RowButton?) -> some View {
        HStack(spacing: 7) {
            Image(systemName: symbol).foregroundStyle(color)
            Text(title).font(.callout).fontWeight(.medium).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if let trailing { Text(trailing).font(.caption).foregroundStyle(.secondary) }
            if let button {
                if button.prominent {
                    Button(button.title, action: button.action).controlSize(.small).buttonStyle(.borderedProminent).tint(.fwCobalt)
                        .help(button.help ?? "")
                } else {
                    Button(button.title, action: button.action).controlSize(.small)
                }
            }
        }
    }
    private func sub(_ t: String) -> some View {
        Text(t).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
    private func foot(_ t: String) -> some View {
        Text(t).font(.caption2).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
    }
}
