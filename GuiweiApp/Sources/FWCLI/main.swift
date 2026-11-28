import Foundation
import Darwin
import FilewiseCore

struct CLIError: LocalizedError { let value: String; var errorDescription: String? { value } }
struct Args {
    let values: [String]
    func flag(_ name: String) -> String? { guard let i = values.firstIndex(of: name), values.indices.contains(i + 1) else { return nil }; return values[i + 1] }
    func positional() -> [String] { var out: [String] = []; var skip = false; for value in values { if skip { skip = false; continue }; if value == "--json" { continue }; if value == "--root" || value == "--limit" { skip = true; continue }; if !value.hasPrefix("--") { out.append(value) } }; return out }
}
struct Roots: Codable { let schemaVersion: Int; let workspaces: [Workspace] }
struct FindResult: Codable { let schemaVersion: Int; let workspace: Workspace; let query: String; let match: String; let results: [FileEntry] }
struct ContextResult: Codable { let schemaVersion: Int; let workspace: Workspace; let path: String; let entries: [FileEntry] }
struct PlanResult: Codable { let schemaVersion: Int; let plan: Plan; let next: String }
struct TransactionResult: Codable { let schemaVersion: Int; let transaction: Transaction; let next: String? }
struct HistoryResult: Codable { let schemaVersion: Int; let transactions: [Transaction] }
struct ErrorResult: Codable { let ok: Bool; let error: String }

@main struct FW {
    static func main() {
        let raw = Array(CommandLine.arguments.dropFirst()); let wantsJSON = raw.contains("--json")
        do { guard let command = raw.first, command != "help", command != "--help" else { help(); return }; print(try run(command, Args(values: Array(raw.dropFirst())))) }
        catch { if wantsJSON { print(json(ErrorResult(ok: false, error: error.localizedDescription))) } else { fputs("fw: \(error.localizedDescription)\n", stderr) }; exit(1) }
    }
    static func run(_ command: String, _ args: Args) throws -> String {
        switch command {
        case "roots":
            let roots = try WorkspaceRegistry.shared.list()
            return args.values.contains("--json") ? json(Roots(schemaVersion: 1, workspaces: roots)) : (roots.isEmpty ? L("尚未授权任何协作工作区。请在 Filewise 设置中添加。") : roots.map { "\($0.id)\t\($0.name)\t\($0.path)" }.joined(separator: "\n"))
        case "context":
            guard let raw = args.positional().first else { throw CLIError(value: L("用法：fw context <目录> --json")) }
            let url = resolve(raw); guard let root = try WorkspaceRegistry.shared.root(containing: url) else { throw CLIError(value: L("目录不在已授权工作区内")) }
            return json(ContextResult(schemaVersion: 1, workspace: root, path: url.path, entries: try FilewiseCore.context(url)))
        case "find":
            guard let query = args.positional().first, let rootID = args.flag("--root") else { throw CLIError(value: L("用法：fw find <关键词> --root <工作区ID> [--limit N] --json")) }
            let root = try WorkspaceRegistry.shared.root(rootID); let limit = Int(args.flag("--limit") ?? "50") ?? 50
            return json(FindResult(schemaVersion: 1, workspace: root, query: query, match: "filename", results: try FilewiseCore.find(query, rootID: rootID, limit: limit)))
        case "stat":
            guard let raw = args.positional().first else { throw CLIError(value: L("用法：fw stat <路径> --json")) }
            let url = resolve(raw); guard try WorkspaceRegistry.shared.root(containing: url) != nil else { throw CLIError(value: L("目标不在已授权工作区内")) }; return json(FileEntry(url))
        case "reveal":
            guard let raw = args.positional().first else { throw CLIError(value: L("用法：fw reveal <路径>")) }
            let url = resolve(raw); guard try WorkspaceRegistry.shared.root(containing: url) != nil else { throw CLIError(value: L("目标不在已授权工作区内")) }
            let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/open"); process.arguments = ["-a", "Filewise", "-R", url.path]; try process.run(); return L("已在 Filewise 中定位：%@", url.path)
        case "plan":
            guard let raw = args.positional().first else { throw CLIError(value: L("用法：fw plan <operations.json> --json")) }
            let request = try decode(PlanRequest.self, Data(contentsOf: resolve(raw))); let plan = try FilewiseCore.plan(request)
            return json(PlanResult(schemaVersion: 1, plan: plan, next: "fw apply \(plan.id) --json"))
        case "apply":
            guard let id = args.positional().first else { throw CLIError(value: L("用法：fw apply <plan-id> --json")) }
            let tx = try FilewiseCore.apply(id); return json(TransactionResult(schemaVersion: 1, transaction: tx, next: "fw undo \(tx.id) --json"))
        case "undo":
            guard let id = args.positional().first else { throw CLIError(value: L("用法：fw undo <transaction-id> --json")) }
            return json(TransactionResult(schemaVersion: 1, transaction: try FilewiseCore.undo(id), next: nil))
        case "history": return json(HistoryResult(schemaVersion: 1, transactions: try FilewiseCore.history()))
        default: throw CLIError(value: L("未知命令：%@", command))
        }
    }
    static func resolve(_ raw: String) -> URL {
        let path: String
        if raw.hasPrefix("~") { path = (raw as NSString).expandingTildeInPath }
        else if raw.hasPrefix("/") { path = raw }
        else { path = FileManager.default.currentDirectoryPath + "/" + raw }
        return URL(fileURLWithPath: path).standardizedFileURL
    }
    static func json<T: Encodable>(_ value: T) -> String { let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]; e.dateEncodingStrategy = .iso8601; return String(data: (try? e.encode(value)) ?? Data("{}".utf8), encoding: .utf8) ?? "{}" }
    static func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return try d.decode(type, from: data) }
    static func help() { print(L("Filewise 本地协作工具（fw）\n\n只读：fw roots --json | fw context <目录> --json | fw find <关键词> --root <ID> --json | fw stat <路径> --json | fw reveal <路径>\n写入：fw plan <operations.json> --json | fw apply <plan-id> --json | fw undo <transaction-id> --json\n\n所有调用都限制在用户在 Filewise 中授权的工作区；写入必须先计划、后执行、可回退。")) }
}
