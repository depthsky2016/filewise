import AppKit
import FilewiseCore
import Foundation

// 从照片 / 邮件 / 浏览器拖入文件（2026-10-06 G 线，审计 5.5 遗留）。这些 App 拖出来的不是文件，而是「文件承诺」
// （NSFilePromiseProvider）：数据要等我们接收时才由对方现写出来。流程：
//   1. 接收：让对方把文件写进目标文件夹里的隐藏暂存目录（.fw-promise-<uuid>），作为一个任务显示「正在接收 1 / 3」，可取消；
//   2. 落地：暂存里的文件走和粘贴 / 拖放同一套任务引擎（同卷改名就位、冲突窗口、进度、取消、失败汇总），
//      撤销记录改记成「新来了这些文件」——撤销 = 把它们移进废纸篓，绝不是搬回那个转瞬即逝的暂存目录；
//   3. 收尾：暂存区里没落地的（跳过 / 停止 / 取消）移进废纸篓——多半只是对方为我们写出来的临时副本，
//      但截图浮窗这类来源拖出后不另存，副本就是唯一一份，所以不直接删；落地失败的留着（数据只在这里了），失败汇总里有原因。
//   对方报回的文件地址必须是暂存目录里的直接一项（按解析符号链接后的真实路径判断）：带 ../、指到别处的一律记为失败，
//   既不落地（不会把别处的文件移进来），收尾也绝不碰它（2026-10-06 复审 G-1）。
// 暂存区放在目标文件夹里而不是系统临时目录：落地是同卷改名，不用把大视频再拷一遍。

/// 一个「承诺给文件」的来源。生产里是 NSFilePromiseReceiver，测试里换替身。
protocol PromisedFileSource: AnyObject {
    /// 这个来源承诺了几个文件（读不到按 1 个算）
    var promisedCount: Int { get }
    /// 让对方把文件写进 destination；每写完一个（或失败）在 queue 上回调一次
    func receive(into destination: URL, on queue: OperationQueue, each: @escaping (URL?, Error?) -> Void)
}

extension NSFilePromiseReceiver: PromisedFileSource {
    var promisedCount: Int { max(fileNames.count, 1) }
    func receive(into destination: URL, on queue: OperationQueue, each: @escaping (URL?, Error?) -> Void) {
        receivePromisedFiles(atDestination: destination, options: [:], operationQueue: queue) { url, error in
            each(error == nil ? url : nil, error)
        }
    }
}

/// 收集各来源的回调结果（回调在 OperationQueue 的线程上，等待在任务的后台线程上）
final class PromiseCollector: @unchecked Sendable {
    let expected: Int
    /// 对方应该把文件写在这里；报回的地址不在这里面的记为失败，不进 urls（G-1）。nil = 不核对（只有测试这么用）。
    let staging: URL?
    private let lock = NSLock()
    private var urls: [URL] = []
    private var errors: [String] = []

    init(expected: Int, staging: URL? = nil) { self.expected = max(expected, 1); self.staging = staging }

    func got(_ url: URL?, _ error: Error?) {
        lock.lock(); defer { lock.unlock() }
        if let url {
            if let staging, !FilePromiseIntake.isInsideStaging(url, staging) { errors.append(FilePromiseIntake.outsideReason(url)); return }
            urls.append(url)
        } else {
            errors.append(error.map(FileOps.describe) ?? L("对方没有提供文件"))
        }
    }

    var finishedCount: Int { lock.lock(); defer { lock.unlock() }; return urls.count + errors.count }
    func snapshot() -> (urls: [URL], errors: [String]) { lock.lock(); defer { lock.unlock() }; return (urls, errors) }
}

enum PromiseWait: Sendable { case complete, cancelled, timedOut }

enum FilePromiseIntake {
    /// 目标文件夹接受哪些拖入类型（加在 .fileURL 之外）
    static var draggedTypes: [NSPasteboard.PasteboardType] {
        NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }
    }

    static func hasPromises(_ pasteboard: NSPasteboard) -> Bool {
        pasteboard.canReadObject(forClasses: [NSFilePromiseReceiver.self], options: nil)
    }

    static func receivers(from pasteboard: NSPasteboard) -> [NSFilePromiseReceiver] {
        (pasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self], options: nil) as? [NSFilePromiseReceiver]) ?? []
    }

    /// 正在进行的这次拖拽（SwiftUI 的落点拿不到 NSDraggingInfo，直接读拖拽剪贴板）。只在拖放回调里同步调用。
    static func dragPromises() -> [NSFilePromiseReceiver] { receivers(from: NSPasteboard(name: .drag)) }
    static func dragHasPromises() -> Bool { hasPromises(NSPasteboard(name: .drag)) }

    /// 在任务的后台线程上等：收满 / 用户取消 / 一直没有任何动静（silenceTimeout 秒，默认 10 分钟——
    /// 大视频导出可以很久，但对方彻底没了响应时不能让任务永远挂在列表里）。进度 = 已收到的文件数。
    static func wait(for collector: PromiseCollector, control: FileTaskControl,
                     silenceTimeout: TimeInterval = 600, poll: TimeInterval = 0.1) -> PromiseWait {
        control.update { $0.itemsTotal = collector.expected }
        var last = -1
        var lastChange = Date()
        while true {
            if control.isCancelled { return .cancelled }
            let n = collector.finishedCount
            if n != last { last = n; lastChange = Date(); control.update { $0.itemsDone = n } }
            if n >= collector.expected { return .complete }
            if Date().timeIntervalSince(lastChange) > silenceTimeout { return .timedOut }
            Thread.sleep(forTimeInterval: poll)
        }
    }

    /// 引擎把暂存区的文件「移动」进了目标，撤销要的是「新来了这个文件」：move 改记成 copy（撤销 = 目标那份进废纸篓）。
    /// 替换产生的「旧文件进废纸篓」原样保留，撤销时先撤新文件、再把旧文件放回。
    static func asArrivals(_ actions: [FileAction]) -> [FileAction] {
        actions.map { $0.kind == .move ? FileAction(kind: .copy, from: $0.from, to: $0.to, identity: $0.identity) : $0 }
    }

    /// 收尾时没落地的暂存副本送去哪：默认系统废纸篓。测试换成替身，不碰真实废纸篓。
    nonisolated(unsafe) static var leftoverTrash: FileOps.TrashAction = FileOps.systemTrash

    /// 收尾：暂存区里没落地、也没有失败的（用户跳过、停止、取消）移进废纸篓（G-5：多半是对方为我们写出来的临时副本，
    /// 但截图浮窗这类来源拖出后不另存，副本可能是唯一一份，不直接删）；落地失败的留着，数据只在这里了。
    /// 只碰确实在暂存目录里的项（G-1）：对方报回的地址带 ../、或经由符号链接指到别处的，一律不碰——
    /// 否则「同一个文件 → 引擎跳过 → 当成没落地的临时副本」会把目标文件夹里用户已有的文件处理掉。
    /// 暂存目录本身只在空了才删（rmdir 遇到非空会失败，正好）。返回越界、没有碰的项。
    @discardableResult
    static func cleanUp(staging: URL, staged: [URL], failed: [FileFailure], trash: FileOps.TrashAction = leftoverTrash) -> [URL] {
        let keep = Set(failed.map { $0.url.selectionKey })
        var outside: [URL] = []
        for u in staged where FileOps.exists(u) && !keep.contains(u.selectionKey) {
            guard isInsideStaging(u, staging) else { outside.append(u); continue }
            _ = try? trash(u)   // 进不了废纸篓（卷不支持之类）就留在暂存目录里：留一个隐藏文件夹，好过删掉唯一的一份
        }
        rmdir(staging.path)
        return outside
    }

    /// u 是不是暂存目录里的直接一项：先按字面去掉 . / ..，再把父目录解析符号链接，必须正好是（同样解析过的）暂存目录。
    /// 对方报回 <暂存>/../别的文件、<暂存>/某个指向别处的链接/文件，都不算。
    static func isInsideStaging(_ u: URL, _ staging: URL) -> Bool {
        let item = u.standardizedFileURL
        let name = item.lastPathComponent
        guard !name.isEmpty, name != ".", name != "..", name != "/" else { return false }
        let parent = item.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        let root = staging.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL
        return parent.selectionKey == root.selectionKey
    }

    static func outsideReason(_ u: URL) -> String {
        L("对方报回的「%@」不在接收位置，没有处理", u.lastPathComponent)
    }
}
