import Foundation
import Observation
import FilewiseCore
import Sparkle

// Sparkle 即将安装更新/重启时通知 AppDelegate：那条退出路径不能 _exit(0)（要让 Sparkle 走完交接）。
final class UpdaterDelegate: NSObject, SPUUpdaterDelegate {
    func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        // 回调已在主线程 → 同步直置标志。不能包 Task：那会延到下个 runloop，可能晚于 applicationWillTerminate 读取 → 仍误 _exit。
        MainActor.assumeIsolated { AppDelegate.sparkleWillRelaunch = true }
    }
    // 必须返回 Bool（协议签名），否则可选方法签名不匹配 → Sparkle 永不调用此回调。
    // 新版已在后台静默下载好：返回 true = 由我们决定安装时机——窗口工具条亮「重启以更新」，用户点了才立即装并重启。
    // Sparkle 文档：无论返回什么，App 退出时都会安装这份更新，所以不点也不会丢（下次退出时装好、再打开就是新版）。
    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem, immediateInstallationBlock: @escaping () -> Void) -> Bool {
        MainActor.assumeIsolated {
            AppDelegate.sparkleWillRelaunch = true
            Updater.shared.pending.markReady(version: item.displayVersionString, install: immediateInstallationBlock)
        }
        return true
    }
}

/// 「新版已下载好、等重启」的状态。和 Sparkle 解耦（安装动作是注入的闭包），单测直接钉住。
@MainActor
@Observable
final class PendingUpdate {
    private(set) var readyVersion: String?
    private(set) var installing = false
    @ObservationIgnored private var install: (() -> Void)?

    var isReady: Bool { readyVersion != nil }

    func markReady(version: String, install: @escaping () -> Void) {
        readyVersion = version
        self.install = install
        installing = false
    }

    /// 用户点了「重启以更新」。正在拷贝 / 移动 / 写撤销记录的文件任务先做完再重启（whenIdle），不打断文件操作。
    /// Sparkle 2.3 起安装闭包可重复调用（退出被取消时），所以 installing 只防连点，不永久锁死。
    func restartNow(whenIdle: (@escaping () -> Void) -> Void) {
        guard let install, !installing else { return }
        installing = true
        whenIdle { [weak self] in
            install()
            // 退出被取消（如退出保护拦下）时进程还活着：几秒后允许再点
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { self?.installing = false }
        }
    }

    /// 菜单 / 工具条标题
    var buttonTitle: String { L("重启以更新") }
    var statusText: String { L("新版 %@ 已下载好 · 重启以更新", readyVersion ?? "") }
    var helpText: String {
        L("新版 %@ 已下载好，点一下重启就能用上；不点的话，下次退出 Filewise 时会自动装好", readyVersion ?? "")
    }
}

// Sparkle 自动更新：appcast(SUFeedURL) + EdDSA(SUPublicEDKey) 在 Info.plist。
// startingUpdater:true → 按计划后台检查；SUAutomaticallyUpdate=true → 发现新版在后台静默下载，好了在工具条提示重启。
// 菜单「检查更新…」手动触发。
@MainActor
final class Updater {
    static let shared = Updater()
    private let updaterDelegate = UpdaterDelegate()   // 强引用持有，否则被释放
    let controller: SPUStandardUpdaterController
    let pending = PendingUpdate()
    /// 只有 Info.plist 里同时有 SUFeedURL 和 SUPublicEDKey 才启动更新器。
    /// 自行构建默认两个都没有（见 build.sh），此时不启动 Sparkle，菜单里也没有「检查更新」。
    static var isConfigured: Bool {
        func nonEmpty(_ key: String) -> Bool {
            ((Bundle.main.object(forInfoDictionaryKey: key) as? String) ?? "").trimmingCharacters(in: .whitespaces).isEmpty == false
        }
        return nonEmpty("SUFeedURL") && nonEmpty("SUPublicEDKey")
    }
    private init() {
        controller = SPUStandardUpdaterController(startingUpdater: Updater.isConfigured, updaterDelegate: updaterDelegate, userDriverDelegate: nil)
    }
    func checkForUpdates() { controller.checkForUpdates(nil) }
    var canCheck: Bool { controller.updater.canCheckForUpdates }
    func restartToUpdate() { pending.restartNow(whenIdle: { FileTaskCenter.shared.whenIdle($0) }) }
}
