import SwiftUI
import AppKit
import ServiceManagement
import FilewiseCore

// app 级钩子：接收「用 Filewise 打开文件夹」「设为默认」等系统集成。
@MainActor
final class AppHooks {
    static let shared = AppHooks()
    weak var active: BrowserState?
    private var pending: [URL] = []

    static let mainWindowID = "main"
    /// 由菜单命令注入（那里拿得到 openWindow），窗口全关时 AppDelegate 用它重开主窗口。
    var openMainWindow: (() -> Void)?

    var badgeUpdater: ((Int) -> Void)?
    /// 状态栏入口默认显示，保持升级前的行为；用户关闭后只隐藏入口，不停止后台盯梢。
    var menuBarAgentVisible: Bool {
        get { UserDefaults.standard.object(forKey: "menuBarAgentVisible") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "menuBarAgentVisible") }
    }

    /// 由 AppDelegate 注入，避免设置页直接持有 AppDelegate。
    var menuBarVisibilityUpdater: ((Bool) -> Void)?

    func onAgentPending(_ count: Int) { badgeUpdater?(count) }

    func setMenuBarAgentVisible(_ visible: Bool) {
        menuBarAgentVisible = visible
        menuBarVisibilityUpdater?(visible)
    }

    func register(_ s: BrowserState) {
        active = s
        if !pending.isEmpty { let p = pending; pending = []; openExternal(p, ensureWindow: false) }   // 窗口正在出来，不再查可见性
    }
    // 别的 App / Open With / NSFileViewer reveal 把文件夹/文件交给 Filewise。
    // 2026-11-02 探针实证（macOS 27）：别的 App 的「在访达中显示」（activateFileViewerSelecting / selectFile / open -R）到了
    // NSFileViewer 指向的 App，一律是普通的 'odoc' 打开事件，带的是文件本身的 URL，没有任何「这是 reveal」的标记。
    // 所以：文件 → reveal 语义（进父目录、选中、滚进视野、键盘焦点给列表，见 BrowserState.locate）；
    // 文件夹 → 进入它（「用 Filewise 打开文件夹」主用例）。
    // 窗口全关 / 最小化时先把主窗口拿回来，否则导航发生在看不见的窗口里，用户以为什么都没发生。
    func openExternal(_ urls: [URL], ensureWindow: Bool = true) {
        let intent = RevealIntent.make(urls) { u in
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir) ? isDir.boolValue : nil
        }
        guard intent != .none else { return }
        guard let s = active, !ensureWindow || ensureMainWindowVisible() else { pending = urls; return }   // 新开的窗口 register 时接手
        switch intent {
        case .enter(let folder): s.navigate(to: folder)
        case .locate(let files, let folder): s.locate(files, in: folder)
        case .none: break
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    /// 有可见主窗口 → true；只剩最小化的 → 还原它，true；一个都没有 → 开一个新主窗口并返回 false（新窗口的 BrowserState 注册时再处理 pending）。
    private func ensureMainWindowVisible() -> Bool {
        var mains = NSApp.windows.filter { ($0.identifier?.rawValue ?? "").hasPrefix(Self.mainWindowID) }
        if mains.isEmpty { mains = NSApp.windows.filter { $0.canBecomeMain && !($0 is NSPanel) } }
        if mains.contains(where: { $0.isVisible }) { return true }
        if let m = mains.first(where: { $0.isMiniaturized }) { m.deminiaturize(nil); return true }
        guard let open = openMainWindow else { return true }   // 没有开窗能力（极早期）：只能在现有状态上做
        open()
        return false
    }
}

/// 外部交来的一组 URL 该怎么处理（纯函数，可测）。
/// isDirectory 返回 nil = 不存在，忽略；有文件 → 进第一个文件的父目录并选中同一目录里的那些文件；全是文件夹 → 进第一个文件夹。
enum RevealIntent: Equatable {
    case none
    case enter(URL)
    case locate(files: [URL], in: URL)

    static func make(_ urls: [URL], isDirectory: (URL) -> Bool?) -> RevealIntent {
        var folders: [URL] = [], files: [URL] = []
        for u in urls {
            guard let dir = isDirectory(u) else { continue }
            if dir { folders.append(u) } else { files.append(u) }
        }
        if let first = files.first {
            let parent = first.deletingLastPathComponent()
            let same = files.filter { $0.deletingLastPathComponent().selectionKey == parent.selectionKey }
            return .locate(files: same, in: parent)
        }
        if let f = folders.first { return .enter(f) }
        return .none
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem?
    let popover = NSPopover()

    // Sparkle 即将安装更新并重启时置真 → 退出走正常 teardown 而非 _exit（见 applicationWillTerminate）
    static var sparkleWillRelaunch = false

    /// 关掉系统自动加的窗口标签（2026-10-06 复审 D-5）：Filewise 自己有窗格级标签（⌃Tab / ⇧⌃Tab、⌘T），
    /// 系统的窗口标签会在「窗口」菜单里加同键的「显示上 / 下一个标签页」，用户还能同时拥有两种「标签」。
    /// 必须在第一个窗口建出来之前设。
    func applicationWillFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = false
        // 「在访达中显示」的另一种送法：'misc'/'mvis'（kAEMakeObjectsVisible，访达的 reveal 动词）。本机 macOS 27 实测三种 reveal 都走 'odoc'，
        // 这里只是兜底（老系统 / 直接给文件查看器发 reveal 事件的 App），到了就按 openExternal 同一条路走。
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(handleRevealEvent(_:reply:)),
                                                     forEventClass: AEEventClass(kAEMiscStandards), andEventID: AEEventID(kAEMakeObjectsVisible))
    }

    @objc private func handleRevealEvent(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let list = event.paramDescriptor(forKeyword: keyDirectObject) else { return }
        var urls: [URL] = []
        if list.numberOfItems > 0 {
            for i in 1...list.numberOfItems { if let u = list.atIndex(i)?.fileURLValue { urls.append(u) } }
        } else if let u = list.fileURLValue { urls.append(u) }
        guard !urls.isEmpty else { return }
        Task { @MainActor in AppHooks.shared.openExternal(urls) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 截图渲染钩子（-FilewiseRenderOnboarding <目录>）：渲染完直接退出，
        // 放在最前面，不启动盯梢/菜单栏/系统集成，也不碰任何真实状态。
        OnboardingRenderer.runIfRequested()
        // 启动即创建 Sparkle 更新器。Updater.shared 是懒加载的 static，以前只有菜单「检查更新…」会碰到它，
        // 不点那个菜单 SPUStandardUpdaterController 就从没建出来、后台定时检查一次都不跑——
        // 0.6.0～0.7.2 的用户因此都收不到自动更新（2026-09-25 实证：本机 SULastCheckTime 停在 09-16）。
        _ = Updater.shared
        // 单实例由 Info.plist 的 LSMultipleInstancesProhibited 交给 LaunchServices 从根上保证：
        // 双击/打开文件夹/Sparkle 重启都路由到现有实例，不再手动 terminate 旧进程
        // （手动终结会误杀 Sparkle 升级链路、丢掉「打开文件夹」时已有窗口的会话状态）。
        Integration.reassertIfWanted()        // 每次启动把「设为默认」抢回来，保持稳定
        WatchAgent.shared.bootIfEnabled()      // 后台盯梢（若已开启）
        AppHooks.shared.menuBarVisibilityUpdater = { [weak self] visible in
            guard let self else { return }
            if visible { self.setupMenuBar() } else { self.removeMenuBar() }
        }
        if AppHooks.shared.menuBarAgentVisible { setupMenuBar() }
        // 系统内存吃紧：把 3 GB 的模型权重提前还回去（平时要等闲置 3 分钟）。缩略图用 NSCache，系统自己会清。
        let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))
        pressure.setEventHandler { Task { await LocalLLM.shared.unloadForMemoryPressure() } }
        pressure.resume()
        memoryPressureSource = pressure
    }
    private var memoryPressureSource: DispatchSourceMemoryPressure?

    // 退出保护：有文件任务（含撤销，M4）在跑时 ⌘Q 不能直接走到下面的 _exit(0)——那会把拷贝 / 移动砍在半路，
    // 目的地留下半个临时文件，已完成的部分也来不及写撤销记录。先问用户：等完成再退 / 取消任务再退 / 不退。
    // 等待期间显示一个可以「放弃退出」的面板（m5：旧版进了 .terminateLater 就没有回头路，任务卡在不可中断的
    // 读写上时只能强制退出）。等到的任务里有失败，先把失败列给用户看、再决定退不退（M3：旧版 reply(true) 之后
    // 立刻 _exit，失败汇总一闪就没了——比如从存储卡导入照片，以为都拷好了就去格式化）。
    // 全程在这个回调里同步完成（模态面板期间主队列照常运转，任务的完成回调照常执行），之后照原路径进入
    // applicationWillTerminate（_exit 与 Sparkle 重启分支都不变）。
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let center = FileTaskCenter.shared
        guard center.hasRunning else { return .terminateNow }
        center.beginQuitWatch()   // 从现在起结束的任务，失败都记下来
        let alert = NSAlert()
        alert.messageText = L("还有 %lld 个文件任务没完成", Int64(center.tasks.count))
        alert.informativeText = L("现在退出会中断正在进行的拷贝或移动。可以等它们完成后自动退出，或者取消任务（已完成的部分仍可撤销）后退出。")
        alert.addButton(withTitle: L("等待完成后退出"))
        alert.addButton(withTitle: L("取消任务并退出"))
        alert.addButton(withTitle: L("不退出"))
        let choice = alert.runModal()
        if choice == .alertThirdButtonReturn { _ = center.endQuitWatch(); return .terminateCancel }
        if choice == .alertSecondButtonReturn { center.cancelAll() }
        if center.hasRunning && !waitForFileTasks(center) { _ = center.endQuitWatch(); return .terminateCancel }
        let failures = center.endQuitWatch()
        return failures.isEmpty || confirmQuitDespite(failures) ? .terminateNow : .terminateCancel
    }

    /// 模态等待所有文件任务结束。返回 true = 都结束了；false = 用户点了「放弃退出」（任务照常在后台跑）。
    private func waitForFileTasks(_ center: FileTaskCenter) -> Bool {
        let waiting = NSAlert()
        waiting.messageText = L("正在等待 %lld 个文件任务结束…", Int64(center.tasks.count))
        waiting.informativeText = L("任务结束后会自动退出。放弃退出不会中断任务。")
        waiting.addButton(withTitle: L("放弃退出"))
        var finished = false
        var armed = true   // 放弃之后任务才结束：这个等待者必须失效，不能去中止别的模态窗口
        center.whenIdle {
            guard armed else { return }
            finished = true
            // 在模态循环之外（主队列上的任务完成回调）叫停：stopModal 要等到下一个事件才生效，补投一个空事件把
            // 循环唤醒。不用 abortModal：老 AppKit 靠抛 NSAbortModalException 实现它，ObjC 异常穿过 Swift 栈帧是未定义行为。
            NSApp.stopModal(withCode: .OK)
            if let wake = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
                                             windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
                NSApp.postEvent(wake, atStart: true)
            }
        }
        _ = waiting.runModal()
        armed = false
        return finished
    }

    /// 有失败时问一次：默认按钮是「不退出」，留下来就能在窗口里看到完整的失败汇总、可以重试。
    private func confirmQuitDespite(_ failures: [FileFailure]) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L("有 %lld 项没有完成", Int64(failures.count))
        let shown = failures.prefix(8).map { L("%@：%@", $0.url.lastPathComponent, $0.reason) }
        alert.informativeText = shown.joined(separator: "\n") + (failures.count > 8 ? "\n" + L("……另有 %lld 项", Int64(failures.count - 8)) : "")
        alert.addButton(withTitle: L("不退出"))
        alert.addButton(withTitle: L("仍然退出"))
        return alert.runModal() == .alertSecondButtonReturn
    }

    func applicationWillTerminate(_ notification: Notification) {
        // 退出即摘图标：确保进程退出后菜单栏不残留状态栏图标
        removeMenuBar()
        ContentIndex.shared.stop()
        // llama.cpp 的 Metal 后端在进程退出的静态析构里（ggml_metal_rsets_free）会 ggml_abort → SIGABRT 崩溃弹框。
        // 模型每次启动都预热加载，故任何退出都中招 → 普通退出用 _exit(0) 跳过 C++ 静态析构，干净退出不弹崩溃框。
        // 会话/布局/设置都在导航时即时落盘，_exit 不丢数据。
        // 例外：Sparkle 安装更新/重启时**不**能 _exit —— 要让 AppKit + Sparkle 走完交接，不能让更新装不上。
        // 这条路径走正常进程析构，所以先同步 lb_free 把模型释放掉（模型已释放则 ggml-metal 的析构断言不会触发，不再弹崩溃框）。
        CrashMarker.markCleanExit()   // 正常退出：拿掉哨兵，下次启动不会记成「没走正常退出」
        UserDefaults.standard.synchronize()
        if AppDelegate.sparkleWillRelaunch { LocalLLM.releaseForExit() } else { _exit(0) }
    }
    // 窗口全关后点程序坞图标 / 再次双击 App：没有可见窗口就开一个主窗口。
    // 不能指望 SwiftUI 的默认行为——0.8.0-beta.2 实测全关后点图标什么都不出来。最小化的窗口交回系统去还原。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if flag { return true }
        if sender.windows.contains(where: { $0.isMiniaturized }) { return true }
        guard let open = AppHooks.shared.openMainWindow else { return true }
        open()
        return false
    }
    func applicationDidBecomeActive(_ notification: Notification) {
        Integration.reassertIfWanted()        // 回到 Filewise 时也抢回来（抓中途被别的 app 偷走）
        AppHooks.shared.active?.checkFDA()     // 重新检测 FDA：刚在系统设置授权完切回来 → 横幅秒消，不用重启
    }
    private func setupMenuBar() {
        // 幂等：防止重复创建第二个状态栏图标（如被多次调用或单实例守护未及时生效时）
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let b = item.button {
            b.image = NSImage(systemSymbolName: "wand.and.stars", accessibilityDescription: "Filewise")
            b.imagePosition = .imageLeading
            b.action = #selector(togglePopover(_:)); b.target = self
        }
        statusItem = item
        popover.behavior = .transient
        popover.contentSize = NSSize(width: 370, height: 440)
        popover.contentViewController = NSHostingController(rootView: AgentPopover())
        item.button?.title = WatchAgent.shared.pending.count > 0 ? " \(WatchAgent.shared.pending.count)" : ""
        AppHooks.shared.badgeUpdater = { [weak self] n in
            self?.statusItem?.button?.title = n > 0 ? " \(n)" : ""
        }
    }

    private func removeMenuBar() {
        popover.performClose(nil)
        if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
        }
        AppHooks.shared.badgeUpdater = nil
    }
    @objc private func togglePopover(_ sender: Any?) {
        guard let b = statusItem?.button else { return }
        if popover.isShown { popover.performClose(sender) }
        else {
            popover.show(relativeTo: b.bounds, of: b, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }
    func application(_ application: NSApplication, open urls: [URL]) {
        Task { @MainActor in AppHooks.shared.openExternal(urls) }
    }
    func application(_ sender: NSApplication, openFile filename: String) -> Bool {
        Task { @MainActor in AppHooks.shared.openExternal([URL(fileURLWithPath: filename)]) }
        return true
    }
}

// 「设为默认」诚实集成：macOS 不让替代 Finder，但能做这些半默认。
enum Integration {
    static var bundleID: String { Bundle.main.bundleIdentifier ?? "dev.local.filewise" }
    static var appURL: URL { Bundle.main.bundleURL }
    static var isInApplications: Bool {
        appURL.path.hasPrefix("/Applications/") || appURL.path.hasPrefix(NSHomeDirectory() + "/Applications/")
    }
    // NSFileViewer 全局重定向：别的 App 的「在访达中显示」→ Filewise
    static var isDefaultFileViewer: Bool {
        (CFPreferencesCopyValue("NSFileViewer" as CFString, kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? String) == bundleID
    }
    static func setDefaultFileViewer(_ on: Bool) {
        let v: CFString = on ? bundleID as CFString : "com.apple.finder" as CFString
        CFPreferencesSetValue("NSFileViewer" as CFString, v, kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        CFPreferencesSynchronize(kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    }
    // 用户意图（持久化）：即使别的 app 偷走 NSFileViewer，下次启动也重新抢回来 → 稳定
    static var userWantsDefault: Bool {
        get { UserDefaults.standard.bool(forKey: "beDefaultFileViewer") }
        set { UserDefaults.standard.set(newValue, forKey: "beDefaultFileViewer") }
    }
    static func reassertIfWanted() {
        guard userWantsDefault, isInApplications else { return }
        if !isDefaultFileViewer { setDefaultFileViewer(true) }   // 被抢走了就抢回来
    }
    // 开机启动
    static var loginEnabled: Bool { SMAppService.mainApp.status == .enabled }
    static func setLogin(_ on: Bool) throws {
        if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
    }
    // 复制到 /Applications 并重启（Services/登录项/NSFileViewer 在 /Applications + Dev ID 下才可靠）
    @discardableResult static func installToApplications() -> Bool {
        let dst = URL(fileURLWithPath: "/Applications").appendingPathComponent(appURL.lastPathComponent)
        do {
            if FileManager.default.fileExists(atPath: dst.path) { try? FileManager.default.removeItem(at: dst) }
            try FileManager.default.copyItem(at: appURL, to: dst)
            // 干净交接：等本进程完全退出后再启动新副本，避免新旧副本短暂并存触发双图标。
            // /bin/sh 子进程轮询本进程 PID，消失后再 open 目标路径，与单实例守护配合不会并存。
            let pid = ProcessInfo.processInfo.processIdentifier
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/bin/sh")
            // PID 与路径作为位置参数 $1/$2 传入，不拼进脚本串 → 路径含空格/特殊字符也不会被 shell 解析或注入
            task.arguments = ["-c", #"while kill -0 "$1" 2>/dev/null; do sleep 0.2; done; open "$2""#, "sh", String(pid), dst.path]
            try? task.run()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { NSApp.terminate(nil) }
            return true
        } catch { return false }
    }
}
