import Foundation
import AppKit
import FilewiseCore

// 暂存台账（2026-10-06 G 线第 9 项，第一批复审 m1 遗留）。
//
// 问题：「替换」「只改大小写的改名」这两处会先把用户的原件挪到同目录的隐藏临时名（.fw-replace-* / .fw-rename-*），
// 再换成正式名。正常走完、失败回滚都会还原；只有崩溃、强退、断电落在这两次改名之间时，原件会留在隐藏名下，
// 用户看到的是「文件不见了」，也没有任何入口找回。
//
// 办法：动手前把「临时名 ↔ 原路径」记进一份小台账（JSON），这一步正常结束（成功或回滚）就删掉条目；
// 下次启动发现还有条目，说明上次在这个窗口里被打断了——按现状分三种：
//   · 临时名还在、原路径空着 → 可以「恢复」（移回原路径）；
//   · 临时名还在、原路径已被别的东西占了 → 不能自动恢复，绝不覆盖：改成同一文件夹里一个可见的名字「名称（找回的原件）」；
//   · 临时名已经不在 → 条目作废，静默清掉。
// 只有原件回到原路径、或者已经改成可见的名字，才从台账里销账；用户选「以后再说」就留着下次再问——
// 隐藏名下的原件不能在用户点掉一个对话框之后就再也没人提起（2026-10-06 复审 G-9）。
// 台账只记「原件被暂存」的两个窗口。拷贝过程中的 .fw-copy-* 是我们自己写了一半的副本，不是用户数据，
// 不进台账（逐文件写台账会拖慢上万个小文件的拷贝）。绝不自动删除任何东西。

struct TempLedgerEntry: Codable, Equatable, Sendable {
    let id: String
    /// 隐藏临时名的完整路径（原件现在在这里）
    let temp: String
    /// 原件本来的路径（恢复就是移回这里）
    let original: String
    let ts: Date
}

enum TempLedger {
    private static let lock = NSLock()
    private static var fileURL: URL { FilewisePaths.base.appendingPathComponent("temp-ledger.json") }

    private static func load() -> [TempLedgerEntry] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601
        return (try? d.decode([TempLedgerEntry].self, from: data)) ?? []
    }

    private static func save(_ entries: [TempLedgerEntry]) {
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601
        guard let data = try? e.encode(entries) else { return }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
    }

    /// 动手挪原件之前登记。返回条目 id，交给 end。写不进台账（磁盘满之类）不挡操作：台账只是兜底。
    @discardableResult
    static func begin(temp: URL, original: URL) -> String {
        let entry = TempLedgerEntry(id: UUID().uuidString, temp: temp.path, original: original.path, ts: Date())
        lock.lock(); defer { lock.unlock() }
        save(load() + [entry])
        return entry.id
    }

    /// 这一步正常结束（成功换位，或者失败后原件已经回到原处）。
    static func end(_ id: String?) {
        guard let id else { return }
        lock.lock(); defer { lock.unlock() }
        let rest = load().filter { $0.id != id }
        save(rest)
    }

    static func pending() -> [TempLedgerEntry] {
        lock.lock(); defer { lock.unlock() }
        return load()
    }

    /// 一条残留条目现在的状况
    enum State: Equatable {
        case restorable   // 临时名还在，原路径空着
        case blocked      // 临时名还在，原路径已被占用：不能自动恢复
        case stale        // 临时名已经不在：条目作废
    }

    static func state(of entry: TempLedgerEntry) -> State {
        guard FileOps.exists(URL(fileURLWithPath: entry.temp)) else { return .stale }
        return FileOps.exists(URL(fileURLWithPath: entry.original)) ? .blocked : .restorable
    }

    /// 把暂存的原件移回原路径（不覆盖）。成功后条目从台账里删掉；失败原样保留，返回原因。
    @discardableResult
    static func restore(_ entry: TempLedgerEntry) -> Result<URL, Error> {
        let temp = URL(fileURLWithPath: entry.temp), original = URL(fileURLWithPath: entry.original)
        do {
            try FileOps.moveNoClobber(temp, original)
            end(entry.id)
            return .success(original)
        } catch {
            return .failure(error)
        }
    }

    /// 把暂存的原件改成同一文件夹里一个可见的名字（「名称（找回的原件）.扩展名」，重名顺延编号），成功后销账。
    /// 原路径被占、或者用户想先在访达里看看时用：隐藏文件在访达里通常看不到。
    @discardableResult
    static func makeVisible(_ entry: TempLedgerEntry) -> Result<URL, Error> {
        let temp = URL(fileURLWithPath: entry.temp), original = URL(fileURLWithPath: entry.original)
        let name = original.lastPathComponent
        let stem = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        let visible = L("%@（找回的原件）", stem) + (ext.isEmpty ? "" : "." + ext)
        do {
            let dest = FileOps.collisionFree(temp.deletingLastPathComponent(), visible)
            try FileOps.moveNoClobber(temp, dest)
            end(entry.id)
            return .success(dest)
        } catch {
            return .failure(error)
        }
    }

    /// 启动时提示框的三个选择
    enum LeftoverChoice { case restore, reveal, later }

    /// 按用户的选择处理残留条目，返回要在访达中显示的位置：
    ///   · 恢复：能放回原路径的放回去；原路径被占的改成可见的名字（并显示出来，让用户知道放在了哪）；
    ///   · 在访达中显示：全部改成可见的名字再显示（改名失败的显示隐藏名本身）；
    ///   · 以后再说：什么都不动，台账留着，下次启动再问。
    /// 没处理成功的条目一律留在台账里。
    @discardableResult
    static func settle(restorable: [TempLedgerEntry], blocked: [TempLedgerEntry], choice: LeftoverChoice) -> [URL] {
        switch choice {
        case .later:
            return []
        case .restore:
            for entry in restorable { restore(entry) }
            return blocked.compactMap { try? makeVisible($0).get() }
        case .reveal:
            return (restorable + blocked).map { entry in (try? makeVisible(entry).get()) ?? URL(fileURLWithPath: entry.temp) }
        }
    }

    @MainActor private static var checkedThisLaunch = false

    /// 每次启动只检查一次（多个窗口各自的 onAppear 都会调到这里）
    @MainActor
    static func checkLeftoversOnce() {
        guard !checkedThisLaunch else { return }
        checkedThisLaunch = true
        checkLeftovers()
    }

    /// 作废的条目静默清掉；还有东西要处理就弹窗。
    @MainActor
    static func checkLeftovers() {
        var restorable: [TempLedgerEntry] = [], blocked: [TempLedgerEntry] = []
        for entry in pending() {
            switch state(of: entry) {
            case .stale: end(entry.id)
            case .restorable: restorable.append(entry)
            case .blocked: blocked.append(entry)
            }
        }
        guard !restorable.isEmpty || !blocked.isEmpty else { return }
        present(restorable: restorable, blocked: blocked)
    }

    @MainActor
    private static func present(restorable: [TempLedgerEntry], blocked: [TempLedgerEntry]) {
        let all = restorable + blocked
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L("上次有文件正在被替换或改名时被打断")
        let names = all.prefix(5).map { "· " + URL(fileURLWithPath: $0.original).lastPathComponent }.joined(separator: "\n")
        let more = all.count > 5 ? "\n" + L("……另有 %lld 项", Int64(all.count - 5)) : ""
        alert.informativeText = L("下面这些文件的原件暂存在了同一文件夹里的隐藏文件中，可以放回原来的位置：") + "\n" + names + more
            + (blocked.isEmpty ? "" : "\n\n" + L("其中 %lld 项的原位置已经有了别的文件，不会覆盖：会改成同一文件夹里的「名称（找回的原件）」。", Int64(blocked.count)))
        alert.addButton(withTitle: L("恢复"))
        alert.addButton(withTitle: L("在访达中显示"))
        alert.addButton(withTitle: L("以后再说"))
        let choice: LeftoverChoice
        switch alert.runModal() {
        case .alertFirstButtonReturn: choice = .restore
        case .alertSecondButtonReturn: choice = .reveal
        default: choice = .later
        }
        let show = settle(restorable: restorable, blocked: blocked, choice: choice)
        if !show.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(show) }
    }
}
