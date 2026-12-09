import SwiftUI
import AppKit
import FilewiseCore

// MARK: - 首启引导（v0.6.0）
//
// 规格：docs/2026-09-03-v0.6.0-首启激活方案.md 第 2.1 ~ 2.3 节。
// 只解决三件事：拿到完全磁盘访问、把本地大脑准备好、让用户看到第一次「起对名字」。
//
// 视图刻意分两层：
// - OnboardingSheetBody 是纯参数视图（状态注入 + 动作闭包），所以截图渲染钩子和真机预览参数
//   能渲染任意一态，既不碰真实 UserDefaults，也不会启动真实下载。
// - OnboardingSheet 是接线层，把 BrowserState / LocalBrain / ModelDownload 的实时状态映射进去。


extension Color {
    /// Filewise 主色（官网钴蓝 #155FBE）
    static let fwCobalt = Color(red: 0x15 / 255.0, green: 0x5F / 255.0, blue: 0xBE / 255.0)
}

// MARK: - 持久化键

enum OnboardingFlags {
    static let completed = "onboardingCompleted"
    static let acceptedRename = "hasAcceptedRename"
    static let firstWinShown = "firstWinBannerShown"
    static let sampleRan = "sampleDemoRan"

    static var isCompleted: Bool { UserDefaults.standard.bool(forKey: completed) }
    static var hasAcceptedRename: Bool { UserDefaults.standard.bool(forKey: acceptedRename) }
    static var sampleDemoRan: Bool { UserDefaults.standard.bool(forKey: sampleRan) }

    /// 用户接受了一次 AI 建议的命名（含「修改后再用」）。首胜横幅据此判断「还没赢过」。
    static func markAcceptedRename() { UserDefaults.standard.set(true, forKey: acceptedRename) }
    static func markSampleRan() { UserDefaults.standard.set(true, forKey: sampleRan) }
    static func markCompleted() { UserDefaults.standard.set(true, forKey: completed) }

    /// 第 3 步的「目标已达成」：跑过示例，或已经真的接受过一次改名。
    /// （规格写的是「示例已跑或用户已拖入文件」；「拖入文件」本身不留痕，用「接受过改名」这个更强的信号代替。）
    static var hadFirstWin: Bool { sampleDemoRan || hasAcceptedRename }

    // MARK: 首胜遥测（2026-12-07）
    static let firstWinEligibleKey = "firstWinEligible"
    static let firstWinSentKey = "firstWinSent"

    /// 启动时定一次「这台算不算新装」：还没完成引导、没跑过示例、没改过名 → 算；之后不再改。
    /// 老用户升级上来已经赢过或走完了引导 → 不算，永远不发 first_win。
    static func primeFirstWin(_ d: UserDefaults = .standard) {
        guard d.object(forKey: firstWinEligibleKey) == nil else { return }
        let fresh = !d.bool(forKey: completed) && !d.bool(forKey: acceptedRename) && !d.bool(forKey: sampleRan)
        d.set(fresh, forKey: firstWinEligibleKey)
    }

    /// 第一次真的改成了名：新装设备发一次 first_win。返回这次有没有发。
    @discardableResult
    static func noteFirstWin(demo: Bool, ai: Bool, _ d: UserDefaults = .standard,
                             send: (Telemetry.Event) -> Void = { Telemetry.track($0) }) -> Bool {
        guard d.bool(forKey: firstWinEligibleKey), !d.bool(forKey: firstWinSentKey) else { return false }
        d.set(true, forKey: firstWinSentKey)
        send(.firstWin(path: demo ? "demo" : "real", tier: ai ? "ai" : "basic"))
        return true
    }
}

// MARK: - 步骤与注入态

enum OnboardingStep: Int, CaseIterable, Identifiable {
    case permission = 1, brain = 2, firstWin = 3
    var id: Int { rawValue }

    var shortTitle: String {
        switch self {
        case .permission: return L("读得到文件")
        case .brain:      return L("准备本地大脑")
        case .firstWin:   return L("试一试")
        }
    }
    var title: String {
        switch self {
        case .permission: return L("先让 Filewise 能读到你的文件")
        case .brain:      return L("准备本地大脑（约 2.7 GB，一次性）")
        case .firstWin:   return L("拖几个文件试试，或先看示例")
        }
    }
    var detail: String {
        switch self {
        case .permission:
            return L("Filewise 在你的 Mac 上本地读文件内容来起名，不上传任何文件。macOS 要求你手动授予「完全磁盘访问」。")
        case .brain:
            return L("命名靠一个跑在你 Mac 上的本地模型，下载一次就够，之后完全离线。下载期间可以继续下一步，好了会提醒你。")
        case .firstWin:
            return L("Filewise 只改名、永不删除，每一步都可撤销。")
        }
    }
}

struct OnboardingState: Equatable {
    var step: OnboardingStep = .permission
    var hasFDA = false
    var brain = BrainViewState(phase: .needsSetup)
    var sampleRan = false
}

/// 纯动作闭包：截图渲染传全 no-op，真机由 OnboardingSheet 接线。
struct OnboardingActions {
    var openFDASettings: () -> Void = {}
    var pickFolder: () -> Void = {}
    var advance: () -> Void = {}
    var skip: () -> Void = {}
    var retryBrain: () -> Void = {}
    var cancelBrain: () -> Void = {}
    var runSample: () -> Void = {}
    var finish: () -> Void = {}
}

// MARK: - sheet 主体（纯参数，可离屏渲染）

struct OnboardingSheetBody: View {
    let state: OnboardingState
    var actions = OnboardingActions()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            VStack(alignment: .leading, spacing: 14) {
                Text(L("第 %lld 步 · %@", state.step.rawValue, state.step.title)).font(.title3).bold()
                Text(state.step.detail)
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                statusArea
                Spacer(minLength: 0)
                buttons
            }
            .padding(22)
        }
        .frame(width: 520, alignment: .leading)
        .frame(minHeight: 300, alignment: .top)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            stepBar
            Spacer(minLength: 0)
            Button { actions.finish() } label: { Image(systemName: "xmark") }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .help(L("关闭（我自己来）"))
        }
        .padding(.horizontal, 18).padding(.vertical, 12)
    }

    private var stepBar: some View {
        HStack(spacing: 4) {
            ForEach(OnboardingStep.allCases) { st in
                if st != .permission {
                    Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                }
                HStack(spacing: 5) {
                    ZStack {
                        Circle().fill(dotFill(st)).frame(width: 18, height: 18)
                        if isDone(st) {
                            Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
                        } else {
                            Text("\(st.rawValue)").font(.system(size: 10, weight: .bold))
                                .foregroundStyle(st == state.step ? Color.white : Color.secondary)
                        }
                    }
                    Text(st.shortTitle).font(.caption)
                        .fontWeight(st == state.step ? .semibold : .regular)
                        .foregroundStyle(st == state.step ? Color.primary : Color.secondary)
                }
                .padding(.horizontal, 8).padding(.vertical, 5)
                .background(st == state.step ? Color.fwCobalt.opacity(0.12) : Color.clear, in: Capsule())
            }
        }
    }

    private func isDone(_ st: OnboardingStep) -> Bool {
        switch st {
        case .permission: return state.hasFDA
        case .brain:      return state.brain.isReady
        case .firstWin:   return state.sampleRan
        }
    }
    private func dotFill(_ st: OnboardingStep) -> Color {
        if isDone(st) { return .green }
        if st == state.step { return .fwCobalt }
        return Color.secondary.opacity(0.28)
    }

    // MARK: 每步的状态区

    @ViewBuilder private var statusArea: some View {
        switch state.step {
        case .permission: fdaStatus
        case .brain:      brainStatus
        case .firstWin:   firstWinStatus
        }
    }

    private var fdaStatus: some View {
        HStack(spacing: 8) {
            if state.hasFDA {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text(L("已授权，Filewise 现在读得到 Downloads / Desktop 里的文件内容"))
                    .font(.callout).foregroundStyle(.primary)
            } else {
                Circle().fill(Color.secondary.opacity(0.5)).frame(width: 9, height: 9)
                Text(L("未授权 · 在「完全磁盘访问」列表里勾选 Filewise（不是「文件和文件夹」）"))
                    .font(.callout).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background((state.hasFDA ? Color.green : Color.secondary).opacity(0.09),
                    in: RoundedRectangle(cornerRadius: 10))
    }

    /// 第 2 步的大脑状态：与顶部横幅、设置页同一个视图（BrainStatusView），不再另写一套。
    private var brainStatus: some View {
        BrainStatusView(state: state.brain, style: .card,
                        actions: BrainStatusActions(start: actions.retryBrain, retry: actions.retryBrain, cancel: actions.cancelBrain))
    }

    private var firstWinStatus: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                trustPill("lock.fill", L("纯本地不上云"))
                trustPill("trash.slash.fill", L("永不删除"))
                trustPill("arrow.uturn.backward", L("每步可撤销"))
                Spacer(minLength: 0)
            }
            if !state.brain.isReady {
                Text(L("你也可以先拖文件进来，现在给出的是基础命名。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
    }

    // 与 EmptyState 的信任三件套同款，视觉保持一致
    private func trustPill(_ icon: String, _ text: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon).font(.caption2)
            Text(text).font(.caption).fontWeight(.medium)
        }
        .foregroundStyle(.green)
        .padding(.horizontal, 9).padding(.vertical, 4)
        .background(Color.green.opacity(0.1), in: Capsule())
    }

    // MARK: 按钮

    @ViewBuilder private var buttons: some View {
        HStack(spacing: 12) {
            switch state.step {
            case .permission:
                if state.hasFDA {
                    Button(L("继续")) { actions.advance() }
                        .buttonStyle(.borderedProminent).tint(.fwCobalt).controlSize(.large)
                } else {
                    Button(L("打开系统设置")) { actions.openFDASettings() }
                        .buttonStyle(.borderedProminent).tint(.fwCobalt).controlSize(.large)
                    // 12-09：不想给完全磁盘访问也有路——只选一个文件夹，照样能读内容起名
                    Button(L("只整理一个文件夹")) { actions.pickFolder() }
                        .controlSize(.large)
                }
                Button(L("暂时跳过")) { actions.skip() }.buttonStyle(.plain).foregroundStyle(.secondary)
            case .brain:
                Button(L("继续")) { actions.advance() }
                    .buttonStyle(.borderedProminent).tint(.fwCobalt).controlSize(.large)
                Button(L("暂时跳过")) { actions.skip() }.buttonStyle(.plain).foregroundStyle(.secondary)
            case .firstWin:
                // 12-07：大脑没下完也能看示例——发票、付款凭证两份走基础命名照样能改出好名字（标题会标「基础」）
                Button(state.brain.isReady ? L("用示例文件看看效果") : L("先用基础命名看看示例")) { actions.runSample() }
                    .buttonStyle(.borderedProminent).tint(.fwCobalt).controlSize(.large)
                Button(L("我自己来")) { actions.finish() }.buttonStyle(.plain).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
    }
}

/// 自绘进度条：SwiftUI 的 ProgressView(value:) 在 macOS 上是 NSProgressIndicator 包装，
/// ImageRenderer 渲染不出来（评审截图会是空占位），而引导第 2 步必须能被截图评审。
struct OnboardingProgressBar: View {
    let value: Double
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.22))
                Capsule().fill(Color.fwCobalt)
                    .frame(width: max(0, min(1, value)) * geo.size.width)
            }
        }
        .frame(height: 6)
    }
}

// MARK: - 接线层（真机）

struct OnboardingSheet: View {
    @Environment(BrowserState.self) private var s
    @State private var dl = ModelDownload.shared     // 订阅下载进度变化
    // step 提升给父视图（ContentView）持有：sheet 用 onDismiss 兜底关闭语义时（P1-2），
    // 需要在这个 view 已经销毁之后仍知道用户关闭前停在哪一步，不能再是本地 @State。
    @Binding var step: OnboardingStep
    let onClose: () -> Void

    var body: some View {
        OnboardingSheetBody(state: liveState, actions: liveActions)
    }

    private var brain: BrainViewState {
        if let forced = OnboardingRenderer.previewBrain { return forced }
        return BrainViewState.live(ollamaUp: s.ollamaUp)
    }

    private var liveState: OnboardingState {
        OnboardingState(step: step, hasFDA: s.hasFDA, brain: brain, sampleRan: OnboardingFlags.sampleDemoRan)
    }

    private var liveActions: OnboardingActions {
        OnboardingActions(
            // PermissionGuide：授权到手 → 引导窗打 ✓ 收掉，引导页自己推进到第 2 步，不用再点「继续」。
            // 回调到来时用户可能已经手动继续 / 跳过 / 关了引导：只有还停在第 1 步才推进。
            openFDASettings: {
                s.requestFDA(reason: L("读取文件内容来起名")) {
                    guard step == .permission, !OnboardingFlags.isCompleted else { return }
                    advance()
                }
            },
            pickFolder: {
                guard s.pickFolderWithoutFDA() else { return }
                advance()
            },
            advance: { advance() },
            skip: { advance() },
            retryBrain: { LocalBrain.prepareOrUpgrade() },
            cancelBrain: { ModelDownload.shared.cancel() },
            runSample: {
                Telemetry.track(.onboardingStep(step: 3, done: true))
                OnboardingFlags.markCompleted()
                onClose()
                s.startSampleDemo()
            },
            finish: { finish() }
        )
    }

    /// 下一步；离开当前步时打点（done = 该步目标是否已达成）。
    private func advance() {
        switch step {
        case .permission:
            Telemetry.track(.onboardingStep(step: 1, done: s.hasFDA))
            step = .brain
            startBrainIfNeeded()
        case .brain:
            Telemetry.track(.onboardingStep(step: 2, done: brain.isReady))
            step = .firstWin
        case .firstWin:
            finish()
        }
    }

    /// 关闭 = 「我自己来」：仍为当前步补一条离开打点，然后标记完成。
    private func finish() {
        switch step {
        case .permission: Telemetry.track(.onboardingStep(step: 1, done: s.hasFDA))
        case .brain:      Telemetry.track(.onboardingStep(step: 2, done: brain.isReady))
        case .firstWin:   Telemetry.track(.onboardingStep(step: 3, done: OnboardingFlags.hadFirstWin))
        }
        OnboardingFlags.markCompleted()
        onClose()
    }

    /// 进入第 2 步时若大脑未就绪且没在下载 → 立即开始准备（规格 2.1）。预览态永不触发真实下载。
    private func startBrainIfNeeded() {
        guard !OnboardingRenderer.isSimulating else { return }
        guard brain.phase == .needsSetup else { return }
        LocalBrain.prepareOrUpgrade()
    }
}

// MARK: - 首胜横幅（规格 2.2）

struct FirstWinBanner: View {
    var onTry: () -> Void = {}
    var onDismiss: () -> Void = {}

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkles").foregroundStyle(Color.fwCobalt)
            VStack(alignment: .leading, spacing: 1) {
                Text(L("本地大脑就绪了，用示例文件看看效果？")).font(.callout)
                Text(L("4 个名字看不出内容的示例文件，读内容后重新命名；只改名，⌘Z 可撤销。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button(L("试试")) { onTry() }.buttonStyle(.borderedProminent).tint(.fwCobalt)
            Button { onDismiss() } label: { Image(systemName: "xmark") }.buttonStyle(.plain)
        }
        .padding(.horizontal).padding(.vertical, 8)
        .background(Color.fwCobalt.opacity(0.12))
    }
}

// MARK: - 诚实的命名档位标题（规格 2.3）

/// 大脑没就绪时，建议列表不许再自称「AI 读了内容」——那时候跑的是文件名与内容规则。
struct NamingTierHeader: View {
    let ready: Bool
    var readyTitle: String = L("AI 读了内容，建议这样命名")
    var compact = false        // ActionPane 的小标题版
    var staleHint = false      // 建议是在未就绪时生成的、此刻大脑已就绪 → 提示重新扫描

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                // 未就绪用 list.bullet（规则清单）而非 textformat.abc：后者在中文环境会显示成「甲乙丙」
                Image(systemName: ready ? "sparkles" : "list.bullet")
                    .font(compact ? .caption2 : .callout)
                    .foregroundStyle(ready ? Color.fwCobalt : Color.secondary)
                Text(ready ? readyTitle : L("本地大脑未就绪，以下是根据文件名与内容规则的基础命名"))
                    .font(compact ? .caption2 : .headline)
                    .foregroundStyle(ready ? (compact ? Color.fwCobalt : Color.primary) : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if !ready {
                    Text(L("基础")).font(.caption2).fontWeight(.medium)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Color.secondary.opacity(0.16), in: Capsule())
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            if ready && staleHint {
                Text(L("本地大脑已就绪，重新扫描可获得更准的建议。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - 「看示例」入口

extension BrowserState {
    /// 引导第 3 步与首胜横幅共用：先进一个空的示例文件夹（EmptyStateView 因此出现），
    /// 再由该视图跑既有的 SampleGen → demoProposals 流程，不复制第二份演示代码。
    func startSampleDemo() {
        let dir = SampleGen.makeDir()
        navigate(to: dir)
        sampleDemoDir = dir
        OnboardingFlags.markSampleRan()
    }
}

// MARK: - 截图渲染钩子与预览参数
//
// 都只认 NSUserDefaults 参数域（`-Key value`），不落盘、不影响真实配置：
//   -FilewiseRenderOnboarding <输出目录>              渲染 8 张评审 PNG 后退出
//   -FilewiseOnboardingPreview downloading|failed|ready   真机预览第 2 步各态
//   -onboardingCompleted 0                            强制弹出引导

@MainActor
enum OnboardingRenderer {
    private static let renderKey = "FilewiseRenderOnboarding"
    private static let previewKey = "FilewiseOnboardingPreview"

    static var outputDir: String? {
        let v = UserDefaults.standard.string(forKey: renderKey) ?? ""
        return v.isEmpty ? nil : v
    }

    /// 注入的第 2 步大脑态（截图与真机预览共用），永远不代表真实下载状态。
    static var previewBrain: BrainViewState? {
        switch UserDefaults.standard.string(forKey: previewKey) {
        case "downloading": return BrainViewState(phase: .downloading, fraction: 0.43, downloadedMB: 900, totalMB: 2_105, etaSeconds: 170, source: "ModelScope")
        case "failed":      return BrainViewState(phase: .failed(.network), downloadedMB: 900, totalMB: 2_105)
        case "ready":       return BrainViewState(phase: .ready)
        default:            return nil
        }
    }

    /// 处于任何模拟态（截图渲染或预览）→ 绝不启动真实下载。
    static var isSimulating: Bool { outputDir != nil || previewBrain != nil }

    /// 参数域里显式给了 -onboardingCompleted / -FilewiseOnboardingPreview → 就是来看引导的，
    /// 此时跳过「FDA 与大脑都齐的老用户静默完成」这条捷径，否则本机永远看不到引导。
    static var isForced: Bool {
        UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)[OnboardingFlags.completed] != nil
            || previewBrain != nil
    }

    /// 由 AppDelegate 在最早的启动钩子调用：有输出目录就渲染完退出，否则原样返回。
    static func runIfRequested() {
        guard let dir = outputDir else { return }
        let out = URL(fileURLWithPath: dir, isDirectory: true)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        for (name, view) in shots {
            write(view, to: out.appendingPathComponent(name), width: name.hasPrefix("08") ? 620 : 520)
        }
        write(basicSampleShot(), to: out.appendingPathComponent("09-无模型示例结果.png"), width: 620)  // loc:keep
        CrashMarker.markCleanExit()   // 渲染进程的 exit 是正常退出
        exit(0)
    }

    private static var shots: [(String, AnyView)] {
        func sheet(_ st: OnboardingState) -> AnyView { AnyView(OnboardingSheetBody(state: st)) }
        return [
            ("01-step1-未授权.png",  // loc:keep
             sheet(OnboardingState(step: .permission, hasFDA: false, brain: BrainViewState(phase: .needsSetup)))),
            ("02-step1-已授权.png",  // loc:keep
             sheet(OnboardingState(step: .permission, hasFDA: true, brain: BrainViewState(phase: .needsSetup)))),
            ("03-step2-下载中.png",  // loc:keep
             sheet(OnboardingState(step: .brain, hasFDA: true,
                                   brain: BrainViewState(phase: .downloading, fraction: 0.43, downloadedMB: 900, totalMB: 2_105, etaSeconds: 170, source: "ModelScope")))),
            ("04-step2-失败.png",  // loc:keep
             sheet(OnboardingState(step: .brain, hasFDA: true, brain: BrainViewState(phase: .failed(.network), downloadedMB: 900, totalMB: 2_105)))),
            ("05-step2-已就绪.png",  // loc:keep
             sheet(OnboardingState(step: .brain, hasFDA: true, brain: BrainViewState(phase: .ready)))),
            ("06-step3.png",
             sheet(OnboardingState(step: .firstWin, hasFDA: true, brain: BrainViewState(phase: .ready)))),
            ("06b-step3-大脑下载中.png",  // loc:keep
             sheet(OnboardingState(step: .firstWin, hasFDA: true,
                                   brain: BrainViewState(phase: .downloading, fraction: 0.43, downloadedMB: 900, totalMB: 2_105, etaSeconds: 170, source: "ModelScope")))),
            ("07-基础命名标题.png", AnyView(tierShot)),  // loc:keep
            ("08-首胜横幅.png", AnyView(FirstWinBanner().frame(width: 620))),  // loc:keep
        ]
    }

    /// 12-07：大脑没下完时点「先用基础命名看看示例」看到的结果——四份示例文件逐个走真实的识别（model 传空 = 不用大脑），
    /// 只留和 demoProposals 同一道筛子能出名字的，画进真的 EmptyStateView。识别在后台线程跑，主线程转 RunLoop 等，最多 60 秒。
    private static func basicSampleShot() -> AnyView {
        let dir = SampleGen.makeDir()
        let urls = SampleGen.fill(dir)
        let texts = SampleGen.texts(language: Loc.shared.language)
        let box = DemoBox()
        Task.detached {
            var out: [DemoItem] = []
            for (u, t) in zip(urls, texts) {
                let src = u.pathExtension.lowercased() == "pdf" ? "pdf-text" : "text"
                let m = await ScenarioDetector.detect(url: u, text: t, src: src, model: "")
                guard m.hit, m.renameReady, !m.base.isEmpty else { continue }
                let nn = NamingTemplate.current.render(base: m.base, date: m.datePrefix, ext: u.pathExtension)
                if nn != u.lastPathComponent { out.append(DemoItem(url: u, oldName: u.lastPathComponent, newName: nn, recognized: m.recognized)) }
            }
            box.items = out
            box.done = true
        }
        // 不能用信号量死等：识别里有回主线程的步骤，主线程被锁住就一直等到超时、结果为空。转主 RunLoop 等（最多 60 秒）。
        let deadline = Date().addingTimeInterval(60)
        while !box.done && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        if !box.done { FileHandle.standardError.write("[render] 09 无模型示例：60 秒内没识别完\n".data(using: .utf8)!) }  // loc:keep
        let state = BrowserState()
        let pane = PaneState(dir, owner: state)
        return AnyView(EmptyStateView(pane: pane, preview: box.items, basic: true)
            .environment(state)
            .frame(width: 620, height: 460)
            .background(Color(nsColor: .windowBackgroundColor)))
    }

    private final class DemoBox: @unchecked Sendable { var items: [DemoItem] = []; var done = false }

    /// 未就绪时两处「AI 建议」标题的真实样子：上= EmptyState 的列表标题，下= ActionPane 的建议标题。
    private static var tierShot: some View {
        VStack(alignment: .leading, spacing: 16) {
            NamingTierHeader(ready: false)
            Divider()
            NamingTierHeader(ready: false, readyTitle: L("建议命名"), compact: true)
        }
        .padding(20)
        .frame(width: 520, alignment: .leading)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    /// 评审截图：cacheDisplay 离屏渲染（ImageRenderer 画不出 AppKit 控件，会出黄色禁止符占位）。引导 sheet 宽 520，横幅 620。
    private static func write(_ view: AnyView, to url: URL, width: CGFloat) {
        OffscreenRender.write(view, to: url, width: width)
    }
}
