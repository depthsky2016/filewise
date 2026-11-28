import AppKit
import Foundation
import Observation
import FilewiseCore

@MainActor
@Observable
final class CollaborationStore {
    static let shared = CollaborationStore()
    var workspaces: [Workspace] = []
    var transactions: [Transaction] = []
    var lastError = ""

    private init() { refresh() }

    func refresh() {
        do {
            workspaces = try WorkspaceRegistry.shared.list()
            transactions = Array(try FilewiseCore.recentHistory(limit: 30).reversed())
            lastError = ""
        } catch { lastError = error.localizedDescription }
    }

    func add(_ url: URL) {
        do { _ = try WorkspaceRegistry.shared.add(url); refresh() }
        catch { lastError = error.localizedDescription }
    }

    func addFromPicker() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = L("授权工作区")
        panel.message = L("Filewise 和终端工具只会在你授权的工作区内读取、检索或生成操作计划。")
        if panel.runModal() == .OK, let url = panel.url { add(url) }
    }

    func remove(_ workspace: Workspace) {
        do { try WorkspaceRegistry.shared.remove(workspace.id); refresh() }
        catch { lastError = error.localizedDescription }
    }

    func addCurrentFolder(_ url: URL) { add(url) }
}
