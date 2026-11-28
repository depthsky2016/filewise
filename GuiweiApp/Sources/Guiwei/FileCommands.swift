import Foundation
import AppKit
import FilewiseCore

// 文件操作补全（2026-10-06 G 线）的界面一侧：新建文件、制作替身 / 符号链接、放回原处、粘贴剪贴板内容为文件、
// 接收文件承诺。文件系统的活在 FileCreation.swift / FilePromiseIntake.swift，这里只做接线——
// 起后台任务（FileTaskCenter）、记撤销（pushUndo）、选中结果、汇报失败。
// 放在单独的文件而不是 Browser.swift 里：D 线同时在改 Browser.swift 的导航与会话，这样两条线的改动不会撞在一起。

@MainActor
extension BrowserState {

    // MARK: 新建文件（⌥⌘N）

    /// 在当前文件夹里新建一个文件，建好即选中并进入改名（只选主名）。可撤销：撤销 = 把这个文件移进废纸篓，
    /// 但只在它还是「刚建出来的样子」时（字节数、修改时间都没变）——用户已经往里写了内容就不碰（见 UndoPair.size / mtime）。
    func newFile(_ kind: NewFileKind) {
        guard folderActionAllowed() else { return }   // 搜索结果里没有「当前文件夹」，所有入口（菜单、⌥⌘N、右键）共用这一道
        let dir = current
        guard !FileOps.isTrashLocation(dir) else { status = L("不能在废纸篓里新建文件"); return }
        let data: Data
        do { data = try kind.makeData() } catch {
            reportSingleFailure(L("新建文件失败"), statusText: L("新建文件失败：%@", L("无法生成文档模板")), url: dir, reason: L("无法生成文档模板"))
            return
        }
        let name = kind.defaultName
        FileTaskCenter.shared.run(title: L("正在新建文件"), work: { _ in
            Result { try FileOps.createFile(in: dir, name: name, data: data) }
        }) { result in
            switch result {
            case .success(let url):
                self.softRefresh()
                if self.current.selectionKey == dir.selectionKey { self.selection = [url]; self.startRenameURL(url) }
                self.recordCreatedFile(url, size: Int64(data.count), name: L("新建文件"))
            case .failure(let error):
                let reason = FileOps.describe(error)
                self.reportSingleFailure(L("新建文件失败"), statusText: L("新建文件失败：%@", reason), url: dir, reason: reason)
            }
        }
    }

    /// 新建出来的文件进撤销日志（kind = create，from = to，带创建时的字节数和修改时间）。落盘失败时告诉用户，不装作成功。
    @discardableResult
    private func recordCreatedFile(_ url: URL, size: Int64, name: String) -> Bool {
        let step = UndoStep(kind: .create, pairs: [UndoPair(from: url.path, to: url.path, size: size, mtime: FileOps.modificationNanos(url))])
        let saved = pushUndo(name, kind: .create, pairs: [(from: url, to: url)], steps: [step])
        if !saved { status = L("已完成，但撤销记录未能保存") }
        return saved
    }

    // MARK: 替身与符号链接

    func makeAliases(_ urls: [URL]) { makeLinks(urls, symbolic: false) }
    func makeSymlinks(_ urls: [URL]) { makeLinks(urls, symbolic: true) }

    /// 菜单栏「制作替身 / 创建符号链接」可不可用：有选中，且不在废纸篓里（G-7；右键菜单的规则见 FileMenuModel）
    var linkActionAllowed: Bool {
        !selection.isEmpty && !FileOps.isTrashLocation(current) && !selection.allSatisfy { FileOps.isInTrash($0) }
    }

    /// 每项在自己所在的文件夹里建一个「名称 替身」/「名称 符号链接」。逐项、单项失败不连坐；记 create（撤销 = 链接进废纸篓，原件不动）。
    /// 废纸篓里的项跳过（链接会建在废纸篓里）。
    private func makeLinks(_ urls: [URL], symbolic: Bool) {
        let urls = urls.filter { !FileOps.isInTrash($0) }
        guard !urls.isEmpty else { return }
        let title = symbolic ? L("正在创建符号链接") : L("正在制作替身")
        let verb = symbolic ? L("创建符号链接") : L("制作替身")
        let retry: ([URL]) -> Void = { [weak self] in self?.makeLinks($0, symbolic: symbolic) }
        FileTaskCenter.shared.run(title: title, work: { control in
            var out = FileTaskOutcome()
            control.update { $0.itemsTotal = urls.count }
            for u in urls {
                if control.isCancelled { out.cancelled = true; break }
                control.update { $0.currentName = u.lastPathComponent }
                do {
                    let link = try (symbolic ? FileOps.makeSymlink(to: u) : FileOps.makeAlias(of: u))
                    out.actions.append(FileAction(kind: .create, from: u, to: link, identity: FileIdentity(of: link)))
                    out.completed.append(link); out.completedSources.append(u)
                } catch {
                    out.failures.append(FileFailure(url: u, reason: FileOps.describe(error)))
                }
                control.finishItem()
            }
            return out
        }) { outcome in
            self.finishFileTask(outcome, undoName: verb, preferred: .create, verb: verb, select: true,
                                success: { symbolic ? L("已创建 %lld 个符号链接", Int64($0)) : L("已制作 %lld 个替身", Int64($0)) },
                                retry: retry)
        }
    }

    /// 「显示原身」：进入原身所在的文件夹并选中它
    func revealOriginal(of url: URL) {
        guard let target = FileOps.resolveOriginal(of: url) else {
            status = L("找不到「%@」的原身（已被移动或删除）", url.lastPathComponent)
            return
        }
        activePane.navigate(to: target.deletingLastPathComponent(), selecting: [target])
    }

    // MARK: 放回原处

    /// 废纸篓里的项放回原来的位置。只对 Filewise 自己移进去的项有效（原路径在撤销日志里）；
    /// 原位置被占用走冲突窗口，原来所在的文件夹没了就列为失败；别的 App 删的项说明原因并提供「在访达中显示」。
    /// 撤销 = 再移回废纸篓（记成一次普通的移动）。
    func putBack(_ urls: [URL]) {
        let trashed = urls.filter { FileOps.isInTrash($0) }
        guard !trashed.isEmpty else { return }
        let plan = FileOps.planPutBack(trashed, origins: UndoJournal.shared.originsOfTrashed(trashed))
        if !plan.unknown.isEmpty { explainUnknownTrashItems(plan.unknown) }
        let retry: ([URL]) -> Void = { [weak self] in self?.putBack($0) }
        startEntries(plan.entries, mode: .move, undoName: L("放回原处"), verb: L("放回原处"), selectResult: false,
                     extraFailures: plan.failures, success: { L("已放回原处 %lld 项", Int64($0)) }, retry: retry)
    }

    private func explainUnknownTrashItems(_ urls: [URL]) {
        let alert = NSAlert()
        alert.messageText = urls.count == 1 ? L("无法放回「%@」", urls[0].lastPathComponent) : L("有 %lld 项无法放回原处", Int64(urls.count))
        alert.informativeText = L("这些项目不是 Filewise 移到废纸篓的，Filewise 不知道它们原来在哪个文件夹。可以在访达中显示它们，用访达的「放回原处」。")
        alert.addButton(withTitle: L("在访达中显示"))
        alert.addButton(withTitle: L("好"))
        if let window = NSApp.keyWindow {
            alert.beginSheetModal(for: window) { response in
                if response == .alertFirstButtonReturn { Task { @MainActor in self.reveal(urls) } }
            }
        } else if alert.runModal() == .alertFirstButtonReturn {
            reveal(urls)
        }
    }

    // MARK: 粘贴剪贴板内容为文件（QSpace 细节 #41）

    /// ⌘V 时剪贴板里没有文件：只有图片 → 「粘贴的图片 <日期时间>.png」，只有文本 → 「粘贴的文本 ….txt」
    /// （图片和文本都有按图片处理）。可撤销（同新建文件）。返回剪贴板里有没有能变成文件的内容。
    @discardableResult
    func pasteClipboardAsFile(pasteboard: NSPasteboard = .general, now: Date = Date()) -> Bool {
        guard let content = ClipboardFile.read(from: pasteboard) else { return false }
        let dir = current
        guard !FileOps.isTrashLocation(dir) else { status = L("不能在废纸篓里粘贴文件"); return true }
        let name = content.fileName(at: now)
        let data = content.data
        FileTaskCenter.shared.run(title: L("正在粘贴"), work: { _ in
            Result { try FileOps.createFile(in: dir, name: name, data: data) }
        }) { result in
            switch result {
            case .success(let url):
                self.softRefresh()
                if self.current.selectionKey == dir.selectionKey { self.selection = [url] }
                if self.recordCreatedFile(url, size: Int64(data.count), name: L("粘贴")) {
                    self.status = L("已粘贴为 %@", url.lastPathComponent)
                }
            case .failure(let error):
                let reason = FileOps.describe(error)
                self.reportSingleFailure(L("粘贴失败"), statusText: L("粘贴失败：%@", reason), url: dir, reason: reason)
            }
        }
        return true
    }

    // MARK: 从照片 / 邮件 / 浏览器拖入（文件承诺）

    /// 接收文件承诺并落进 dir。两个任务：先「正在接收」（对方现写数据，可取消），再走文件任务引擎落地
    /// （冲突窗口、进度、失败汇总、撤销）。细节与理由见 FilePromiseIntake.swift 文件头。
    func receivePromises(_ sources: [PromisedFileSource], into dir: URL) {
        guard !sources.isEmpty else { return }
        let staging = FileOps.tempURL(in: dir, "promise")
        do { try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false) } catch {
            let reason = FileOps.describe(error)
            reportSingleFailure(L("无法接收拖入的内容"), statusText: L("无法接收拖入的内容：%@", reason), url: dir, reason: reason)
            return
        }
        let collector = PromiseCollector(expected: sources.reduce(0) { $0 + $1.promisedCount }, staging: staging)
        let queue = OperationQueue()
        queue.name = "fyi.filewise.promise-intake"
        queue.maxConcurrentOperationCount = 1
        for source in sources { source.receive(into: staging, on: queue) { url, error in collector.got(url, error) } }
        FileTaskCenter.shared.run(title: L("正在接收"), work: { control in
            withExtendedLifetime((queue, sources)) { (FilePromiseIntake.wait(for: collector, control: control), collector.snapshot()) }
        }) { result in
            self.placeReceived(result.0, urls: result.1.urls, errors: result.1.errors, staging: staging, into: dir)
        }
    }

    func placeReceived(_ wait: PromiseWait, urls reported: [URL], errors: [String], staging: URL, into dir: URL) {
        var failures = errors.map { FileFailure(url: dir, reason: $0, retryable: false) }
        // 只认暂存目录里的项（G-1）：越界的地址既不落地（不把别处的文件移进来），收尾也不碰
        let urls = reported.filter { FilePromiseIntake.isInsideStaging($0, staging) }
        for u in reported where !FilePromiseIntake.isInsideStaging(u, staging) {
            failures.append(FileFailure(url: dir, reason: FilePromiseIntake.outsideReason(u), retryable: false))
        }
        switch wait {
        case .cancelled:
            FilePromiseIntake.cleanUp(staging: staging, staged: urls, failed: [])
            status = L("已取消接收")
            return
        case .timedOut:
            failures.append(FileFailure(url: dir, reason: L("对方一直没有写出文件，已停止等待"), retryable: false))
        case .complete:
            break
        }
        let entries = urls.map { TransferEntry(source: $0, destination: dir.appendingPathComponent($0.lastPathComponent)) }
        startEntries(entries, mode: .move, undoName: L("拖入"), verb: L("拖入"),
                     selectResult: dir.selectionKey == current.selectionKey,
                     extraFailures: failures, success: { L("已拖入 %lld 项", Int64($0)) },
                     convertActions: FilePromiseIntake.asArrivals,
                     onFinished: { outcome in
                         FilePromiseIntake.cleanUp(staging: staging, staged: urls, failed: outcome.failures)
                     })
    }
}
