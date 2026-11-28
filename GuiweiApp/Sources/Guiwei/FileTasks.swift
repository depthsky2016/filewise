import Foundation
import Observation
import FilewiseCore

// 文件任务的调度层：后台跑 FileOperations.swift 里的引擎，主线程上管进度展示、冲突窗口、撤销落盘与结果汇报。
//
// 任务列表是全局的（FileTaskCenter.shared）而不是每个窗口一份：⌘Q 的退出保护要看所有窗口的任务，
// 一个窗口发起的拷贝在另一个窗口的状态栏里也看得到。冲突窗口、失败汇总是发起它的那个窗口的弹窗，
// 放在 BrowserState（conflictRequest / taskReport）。

@MainActor
@Observable
final class FileTask: Identifiable {
    let id = UUID()
    let title: String                 // 「正在拷贝」「正在移到废纸篓」……
    var progress = FileTaskProgress()
    /// 跑满 0.5 秒还没结束才显示——不足 0.5 秒的任务不弹任何进度界面（避免一闪而过）
    var visible = false
    var cancelling = false
    @ObservationIgnored let control = FileTaskControl()

    init(title: String) { self.title = title }

    func cancel() { cancelling = true; control.cancel() }

    /// 「正在拷贝 3 / 120 · 45%」。项数取「正在做第几项」；没有总量（压缩 / 解压）时只显示标题。
    var summary: String {
        let p = progress
        guard let f = p.fraction else { return title }
        let pct = Int64((f * 100).rounded(.down))
        if p.itemsTotal > 1 {
            return L("%@ %lld / %lld · %lld%%", title, Int64(min(p.itemsDone + 1, p.itemsTotal)), Int64(p.itemsTotal), pct)
        }
        return L("%@ · %lld%%", title, pct)
    }
}

@MainActor
@Observable
final class FileTaskCenter {
    static let shared = FileTaskCenter()

    private(set) var tasks: [FileTask] = []
    @ObservationIgnored private var idleWaiters: [() -> Void] = []

    var visibleTasks: [FileTask] { tasks.filter(\.visible) }
    var hasRunning: Bool { !tasks.isEmpty }

    /// 起一个文件任务：work 在后台队列上跑（拿到可查取消、可报进度的 control），结束后回主线程调 completion。
    /// 用 GCD 而不是 Task.detached：拷贝大文件是长时间阻塞的同步 I/O，占住 Swift 并发的协作线程池
    /// （线程数 = 核数）会饿死别的 async 工作（场景识别、缩略图）。
    /// completion 先于「任务从列表移除」执行——退出保护等的是撤销记录写完，而不只是文件动完。
    @discardableResult
    func run<T>(title: String, work: @escaping (FileTaskControl) -> T, completion: @escaping @MainActor (T) -> Void) -> FileTask {
        let task = FileTask(title: title)
        tasks.append(task)
        let control = task.control
        control.onProgress = { [weak task, weak self] p in MainActor.assumeIsolated { task?.progress = p; self?.updateDock() } }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self, weak task] in
            MainActor.assumeIsolated {
                guard let self, let task, self.tasks.contains(where: { $0 === task }) else { return }
                task.visible = true
                self.updateDock()
            }
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let result = work(control)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    completion(result)
                    self.finish(task)
                }
            }
        }
        return task
    }

    private func finish(_ task: FileTask) {
        tasks.removeAll { $0 === task }
        updateDock()
        guard tasks.isEmpty, !idleWaiters.isEmpty else { return }
        let waiters = idleWaiters
        idleWaiters = []
        waiters.forEach { $0() }
    }

    func cancelAll() { tasks.forEach { $0.cancel() } }

    /// Dock 图标上的进度百分比（使用习惯里可关）：只算已经显示出来的任务，不足 0.5 秒的短任务不闪
    func updateDock() { DockProgress.refresh(visible: tasks.filter(\.visible).map(\.progress)) }

    /// 所有任务（含它们的撤销落盘）结束后调用一次；当前就没有任务时立即调用。退出保护用。
    func whenIdle(_ body: @escaping () -> Void) {
        if tasks.isEmpty { body() } else { idleWaiters.append(body) }
    }

    // MARK: 失败汇总的去处（M3）

    /// 开着的窗口（各自的状态栏出现时登记、消失时注销）。失败汇总是 sheet，挂在已经关掉的窗口上没人看得到。
    @ObservationIgnored private let hosts = NSHashTable<BrowserState>.weakObjects()
    func attach(_ s: BrowserState) { hosts.add(s) }
    func detach(_ s: BrowserState) { hosts.remove(s) }

    /// 失败汇总弹在哪个窗口：发起任务的窗口还开着就是它；已经关掉就转给当前活动窗口，再不行任意一个开着的窗口。
    func reportHost(for s: BrowserState) -> BrowserState {
        if hosts.contains(s) { return s }
        if let active = AppHooks.shared.active, hosts.contains(active) { return active }
        return hosts.allObjects.first ?? s
    }

    /// ⌘Q 等待任务期间结束的任务里的失败：退出前要先给用户看（M3——旧版 reply(true) 后立刻 _exit，汇总一闪就没了）。
    /// nil = 不在退出流程里。
    @ObservationIgnored private var quitFailures: [FileFailure]?
    func beginQuitWatch() { quitFailures = [] }
    func endQuitWatch() -> [FileFailure] { defer { quitFailures = nil }; return quitFailures ?? [] }
    func noteFailures(_ failures: [FileFailure]) { if quitFailures != nil { quitFailures?.append(contentsOf: failures) } }
}

// MARK: - 冲突窗口的请求（逐个冲突问，可「应用到全部」，可停止）

@MainActor
@Observable
final class ConflictRequest: Identifiable {
    let id = UUID()
    let conflicts: [FileConflict]
    let mode: TransferMode
    private(set) var index = 0
    /// 冲突窗口真的出现过（FileConflictSheet.onAppear 置位）。一直没出现 = 弹不出来，到时限就安全地停止（M5）。
    @ObservationIgnored var presented = false
    /// 超时停止的：给用户的说明不同于「用户点了停止」
    @ObservationIgnored private(set) var stoppedUnshown = false
    /// 冲突窗口最多等多久必须出现（M5 兜底）。测试里调小。
    static var presentTimeout: TimeInterval = 5
    @ObservationIgnored private var resolution = ConflictResolution()
    @ObservationIgnored private var continuation: CheckedContinuation<ConflictResolution?, Never>?

    init(conflicts: [FileConflict], mode: TransferMode, continuation: CheckedContinuation<ConflictResolution?, Never>) {
        self.conflicts = conflicts
        self.mode = mode
        self.continuation = continuation
    }

    var current: FileConflict { conflicts[min(index, conflicts.count - 1)] }
    /// 当前这个之后还剩几个冲突（「应用到全部」只在还有剩余时出现）
    var remaining: Int { max(0, conflicts.count - index - 1) }

    /// 记下当前冲突的决定；返回 true = 全部问完（调用方关窗口）。
    func choose(_ choice: ConflictChoice, applyToAll: Bool) -> Bool {
        if applyToAll {
            resolution.applyAll = choice
            for c in conflicts[index...] { resolution.decisions[c.source] = Self.normalized(choice, c) }
            finish(resolution)
            return true
        }
        resolution.decisions[current.source] = Self.normalized(choice, current)
        if index + 1 < conflicts.count { index += 1; return false }
        finish(resolution)
        return true
    }

    /// 停止 / 窗口被关掉：整次操作不执行。已经问完再调用是空操作。
    func stop() { finish(nil) }

    /// 冲突窗口一直没能弹出来：按停止处理（什么都不改），不让发起的操作和排在后面的拖放永远卡住
    func stopIfNeverShown() {
        guard !presented, continuation != nil else { return }
        stoppedUnshown = true
        finish(nil)
    }

    private func finish(_ r: ConflictResolution?) {
        continuation?.resume(returning: r)
        continuation = nil
    }

    /// 「合并」只对文件夹对文件夹有意义，其余组合按保留两者处理
    static func normalized(_ choice: ConflictChoice, _ c: FileConflict) -> ConflictChoice {
        choice == .merge && !c.canMerge ? .keepBoth : choice
    }
}

/// 失败汇总（sheet）：列出失败项与原因，可「重试失败项」。不再只是一行会被下一条状态覆盖的灰字。
struct FileTaskReport: Identifiable {
    let id = UUID()
    let title: String
    let failures: [FileFailure]
    let retry: (@MainActor () -> Void)?
}

// MARK: - BrowserState 接线

@MainActor
extension BrowserState {
    /// 弹冲突窗口并等用户逐个决定。nil = 用户点了停止（或窗口被关、或窗口弹不出来），整次操作不执行；
    /// 返回 nil 时状态栏已经写好原因。
    func askConflicts(_ conflicts: [FileConflict], mode: TransferMode) async -> ConflictResolution? {
        // 一个窗口同时只显示一个冲突窗口：前一个还没问完（连着拖了两批进来）就排队等它，
        // 不能覆盖掉前一个请求——那样前一次操作的等待永远不会被唤醒，悄悄地什么都不做。
        while conflictRequest != nil { try? await Task.sleep(for: .milliseconds(150)) }
        var request: ConflictRequest?
        let result = await withCheckedContinuation { cont in
            let r = ConflictRequest(conflicts: conflicts, mode: mode, continuation: cont)
            request = r
            conflictRequest = r
            // 兜底：到时限还没出现（被别的弹窗挡住、窗口已经不在）就按停止处理，绝不永远等下去
            DispatchQueue.main.asyncAfter(deadline: .now() + ConflictRequest.presentTimeout) { [weak self, weak r] in
                MainActor.assumeIsolated {
                    guard let r, !r.presented else { return }
                    r.stopIfNeverShown()
                    if self?.conflictRequest === r { self?.conflictRequest = nil }
                }
            }
        }
        if result == nil {
            status = request?.stoppedUnshown == true ? L("冲突窗口没能弹出来，已停止，没有改动任何文件") : L("已停止，没有改动任何文件")
        }
        return result
    }

    /// 拷贝 / 移动 / 重复 / 拖放 / 粘贴的统一入口：规划 → 预扫冲突 →（有冲突）问用户 → 后台任务 → 撤销 + 汇报。
    /// - quietNoop：「已经在这个文件夹里」时不提示（拖放在原处松手是常见的手滑，不值得一句话）。
    /// - onStarted：真正开始执行时回调（剪切后粘贴在这时清掉剪切标记；停止 / 无事可做时不清）。
    func startTransfer(_ sources: [URL], into dir: URL, mode: TransferMode, undoName: String, verb: String,
                       selectResult: Bool, quietNoop: Bool = false,
                       success: @escaping (Int) -> String, onStarted: (() -> Void)? = nil) {
        let plan = FileOps.planTransfer(sources, into: dir, mode: mode)
        guard !plan.entries.isEmpty else {
            if let b = plan.blocked.first {
                status = plan.blocked.count > 1 ? L("%@（另有 %lld 项同样无法处理）", b.reason, Int64(plan.blocked.count - 1)) : b.reason
            } else if !plan.alreadyThere.isEmpty && !quietNoop {
                status = L("已经在这个文件夹里了，不用移动")
            }
            return
        }
        let entries = plan.entries
        Task { @MainActor [weak self] in
            guard let self else { return }
            let conflicts = await Task.detached { FileOps.scanConflicts(entries) }.value
            var resolution = ConflictResolution()
            if !conflicts.isEmpty {
                guard let r = await askConflicts(conflicts, mode: mode) else { return }
                resolution = r
            }
            onStarted?()
            FileTaskCenter.shared.run(title: mode == .copy ? L("正在拷贝") : L("正在移动"), work: { control in
                FileOps.runTransfer(entries, mode: mode, resolution: resolution, control: control)
            }) { outcome in
                // 重试按每一项本来要去的文件夹分组（M2：合并时子项失败要回到对应的那层子文件夹，不是顶层目标）
                let into = Dictionary(outcome.failures.map { ($0.url, $0.retryInto ?? dir) }, uniquingKeysWith: { first, _ in first })
                let retry: ([URL]) -> Void = { [weak owner = self] failed in   // 存进失败汇总：弱引用，窗口关了不被它拽着
                    for (target, urls) in Dictionary(grouping: failed, by: { into[$0] ?? dir }) {
                        owner?.startTransfer(urls, into: target, mode: mode, undoName: undoName, verb: verb, selectResult: selectResult, success: success)
                    }
                }
                // 强引用 self：任务跑到一半关掉窗口，也必须把撤销记录写完（任务结束即释放，不会长期循环引用）
                self.finishFileTask(outcome, undoName: undoName, preferred: mode == .copy ? .copy : .move, verb: verb,
                                    select: selectResult, extraFailures: plan.blocked, success: success, retry: retry)
            }
        }
    }

    /// 已经规划好目标的条目（目标名不等于源名：放回原处、文件承诺落地）走同一套「预扫冲突 → 问用户 → 后台任务 →
    /// 撤销 + 汇报」。和 startTransfer 的区别只在没有 planTransfer 这一步，其余全部复用。
    /// - convertActions：撤销记录要的形状和引擎记的不一样时转换（文件承诺落地：引擎把暂存区的文件「移动」进目标，
    ///   撤销要的却是「把新来的文件移进废纸篓」，所以改记成 copy）。
    /// - onFinished：这次操作的最后一步（任务结束，或者用户在冲突窗口点了停止）后调用一次，做收尾（清暂存区）。
    func startEntries(_ entries: [TransferEntry], mode: TransferMode, undoName: String, verb: String, selectResult: Bool,
                      extraFailures: [FileFailure] = [], success: @escaping (Int) -> String,
                      retry: (([URL]) -> Void)? = nil,
                      convertActions: (([FileAction]) -> [FileAction])? = nil,
                      onFinished: ((FileTaskOutcome) -> Void)? = nil) {
        guard !entries.isEmpty else {
            if !extraFailures.isEmpty {
                FileTaskCenter.shared.noteFailures(extraFailures)
                FileTaskCenter.shared.reportHost(for: self).taskReport =
                    FileTaskReport(title: L("%@：成功 %lld 项，失败 %lld 项", verb, Int64(0), Int64(extraFailures.count)),
                                   failures: extraFailures, retry: nil)
            }
            onFinished?(FileTaskOutcome())
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { onFinished?(FileTaskOutcome()); return }
            let conflicts = await Task.detached { FileOps.scanConflicts(entries) }.value
            var resolution = ConflictResolution()
            if !conflicts.isEmpty {
                guard let r = await askConflicts(conflicts, mode: mode) else { onFinished?(FileTaskOutcome()); return }
                resolution = r
            }
            FileTaskCenter.shared.run(title: mode == .copy ? L("正在拷贝") : L("正在移动"), work: { control in
                FileOps.runTransfer(entries, mode: mode, resolution: resolution, control: control)
            }) { outcome in
                var outcome = outcome
                if let convertActions { outcome.actions = convertActions(outcome.actions) }
                self.finishFileTask(outcome, undoName: undoName, preferred: mode == .copy ? .copy : .move, verb: verb,
                                    select: selectResult, extraFailures: extraFailures, success: success, retry: retry)
                onFinished?(outcome)
            }
        }
    }

    /// 任务结束的统一收尾：刷新 → 选中结果 → 撤销记录（只记实际完成的动作，部分成功也记）→ 状态栏报实际完成数 →
    /// 有失败就弹汇总。retry 拿到可重试的失败项的源 URL（被拦下的、已经拷到目标只差移除原件的不重试）。
    func finishFileTask(_ outcome: FileTaskOutcome, undoName: String, preferred: UndoKind, verb: String, select: Bool,
                        extraFailures: [FileFailure] = [], success: (Int) -> String,
                        retry: (([URL]) -> Void)? = nil) {
        softRefresh()
        if select && !outcome.completed.isEmpty { selection = Set(outcome.completed) }
        var saved = true
        if let payload = FileOps.undoPayload(outcome.actions, preferred: preferred) {
            saved = pushUndo(undoName, kind: payload.kind, pairs: payload.pairs, steps: payload.steps)
        }
        let done = outcome.completed.count
        var message = success(done)
        if !outcome.skipped.isEmpty { message += L("，跳过 %lld 项", Int64(outcome.skipped.count)) }
        if outcome.cancelled { message = L("已取消，%@", message) }
        let failures = extraFailures + outcome.failures
        if !failures.isEmpty { message += L("，失败 %lld 项", Int64(failures.count)) }
        reportUndoSave(saved, success: message)
        guard !failures.isEmpty else { return }
        FileTaskCenter.shared.noteFailures(failures)
        let retryURLs = outcome.failures.filter(\.retryable).map(\.url)
        var retryAction: (@MainActor () -> Void)?
        if let retry, !retryURLs.isEmpty { retryAction = { retry(retryURLs) } }
        FileTaskCenter.shared.reportHost(for: self).taskReport =
            FileTaskReport(title: L("%@：成功 %lld 项，失败 %lld 项", verb, Int64(done), Int64(failures.count)),
                           failures: failures, retry: retryAction)
    }

    /// 单个操作失败（压缩 / 解压 / 新建文件夹）：状态栏一句 + 汇总窗口，原因不会被下一条状态冲掉。
    func reportSingleFailure(_ title: String, statusText: String, url: URL, reason: String, retry: (@MainActor () -> Void)? = nil) {
        status = statusText
        let failure = FileFailure(url: url, reason: reason)
        FileTaskCenter.shared.noteFailures([failure])
        FileTaskCenter.shared.reportHost(for: self).taskReport = FileTaskReport(title: title, failures: [failure], retry: retry)
    }
}
