import Foundation

public struct Workspace: Codable, Identifiable, Hashable {
    public let id, name, path: String
    public let createdAt: Date
    public var url: URL { URL(fileURLWithPath: path, isDirectory: true) }
    public init(id: String, name: String, path: String, createdAt: Date = Date()) { self.id = id; self.name = name; self.path = path; self.createdAt = createdAt }
}

public enum CoreError: LocalizedError {
    case message(String)
    public var errorDescription: String? { if case .message(let value) = self { return value }; return nil }
}

// AI 协作层专属错误：apply/undo 的授权与重复撤销检查用明确 case，而不是拼字符串消息，
// 方便调用方（fw CLI / MCP）按错误类型分支处理，不必解析文案。
public enum CollaborationError: LocalizedError, Equatable {
    case workspaceRevoked   // plan 创建后，工作区被移除或根路径已变更 —— 不执行任何操作
    case alreadyUndone      // 该事务已经被撤销过一次，不能再撤销
    public var errorDescription: String? {
        switch self {
        case .workspaceRevoked: return L("工作区授权已失效或路径已变更，操作未执行")
        case .alreadyUndone: return L("该操作已撤销，无法重复撤销")
        }
    }
}

public enum FilewisePaths {
    public static var base: URL {
        if let raw = ProcessInfo.processInfo.environment["FILEWISE_HOME"], !raw.isEmpty { return URL(fileURLWithPath: raw, isDirectory: true) }
        if let testHome { return testHome }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Filewise", isDirectory: true)
    }
    /// 单测进程没设 FILEWISE_HOME（漏设，或 tearDown 清掉之后异步收尾才写）时落到这里，绝不碰用户真实的撤销记录和设置。
    /// 按「XCTest 有没有加载」判断：直接用 xcrun xctest 跑时没有 XCTestConfigurationFilePath。
    static let testHome: URL? = NSClassFromString("XCTestCase") == nil ? nil
        : FileManager.default.temporaryDirectory.appendingPathComponent("FilewiseTests-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
    public static var roots: URL { base.appendingPathComponent("workspaces.json") }
    public static var plans: URL { base.appendingPathComponent("plans", isDirectory: true) }
    public static var journal: URL { base.appendingPathComponent("transactions.jsonl") }
    public static func prepare() throws { try FileManager.default.createDirectory(at: plans, withIntermediateDirectories: true) }
}

public final class WorkspaceRegistry {
    public static let shared = WorkspaceRegistry(); public init() {}
    public func list() throws -> [Workspace] { try FilewisePaths.prepare(); guard FileManager.default.fileExists(atPath: FilewisePaths.roots.path) else { return [] }; return try decoder.decode([Workspace].self, from: Data(contentsOf: FilewisePaths.roots)) }
    @discardableResult public func add(_ url: URL) throws -> Workspace {
        let root = url.standardizedFileURL.resolvingSymlinksInPath(); var dir = ObjCBool(false)
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &dir), dir.boolValue else { throw CoreError.message(L("不是文件夹：%@", root.path)) }
        var all = try list(); guard !all.contains(where: { $0.path == root.path }) else { throw CoreError.message(L("工作区已存在：%@", root.path)) }
        var id = slug(root.lastPathComponent), n = 2; while all.contains(where: { $0.id == id }) { id = "\(slug(root.lastPathComponent))-\(n)"; n += 1 }
        let value = Workspace(id: id, name: root.lastPathComponent, path: root.path); all.append(value); try encoder.encode(all).write(to: FilewisePaths.roots, options: .atomic); return value
    }
    public func remove(_ id: String) throws { var all = try list(); guard all.contains(where: { $0.id == id }) else { throw CoreError.message(L("未找到工作区：%@", id)) }; all.removeAll { $0.id == id }; try encoder.encode(all).write(to: FilewisePaths.roots, options: .atomic) }
    public func root(_ id: String) throws -> Workspace { guard let item = try list().first(where: { $0.id == id }) else { throw CoreError.message(L("未找到工作区：%@", id)) }; return item }
    public func root(containing url: URL) throws -> Workspace? { let path = url.standardizedFileURL.resolvingSymlinksInPath().path; return try list().filter { inside(path, $0.path) }.max { $0.path.count < $1.path.count } }
}

public func inside(_ path: String, _ root: String) -> Bool { let p = URL(fileURLWithPath: path).standardizedFileURL.path, r = URL(fileURLWithPath: root).standardizedFileURL.path; return p == r || p.hasPrefix(r + "/") }
private func slug(_ value: String) -> String { let output = value.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init).joined(separator: "-"); return output.isEmpty ? "workspace" : output }
private let encoder: JSONEncoder = { let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]; e.dateEncodingStrategy = .iso8601; return e }()
private let decoder: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }()

public enum OpKind: String, Codable { case move, rename, mkdir }
public struct FilewiseOperation: Codable, Identifiable { public let id: UUID; public let kind: OpKind; public let from: String?; public let to: String; public init(id: UUID = UUID(), kind: OpKind, from: String? = nil, to: String) { self.id = id; self.kind = kind; self.from = from; self.to = to } }
public struct PlanRequest: Codable { public let schemaVersion: Int; public let workspaceID: String; public let operations: [FilewiseOperation] }
public struct Plan: Codable, Identifiable { public let id: String; public let workspace: Workspace; public let createdAt: Date; public let operations: [FilewiseOperation]; public init(id: String = UUID().uuidString, workspace: Workspace, createdAt: Date = Date(), operations: [FilewiseOperation]) { self.id = id; self.workspace = workspace; self.createdAt = createdAt; self.operations = operations } }
public struct Transaction: Codable, Identifiable { public let id: String; public let planID, workspaceID: String; public let status: String; public let createdAt: Date; public let operations: [FilewiseOperation]; public init(id: String = UUID().uuidString, planID: String, workspaceID: String, status: String, createdAt: Date = Date(), operations: [FilewiseOperation]) { self.id = id; self.planID = planID; self.workspaceID = workspaceID; self.status = status; self.createdAt = createdAt; self.operations = operations } }

public enum FilewiseCore {
    public static func plan(_ request: PlanRequest) throws -> Plan {
        guard request.schemaVersion == 1, !request.operations.isEmpty else { throw CoreError.message(L("计划必须为 schemaVersion=1 且包含操作")) }
        let root = try WorkspaceRegistry.shared.root(request.workspaceID); let manager = FileManager.default; var targets = Set<String>()
        for op in request.operations {
            let target = try resolve(op.to, root.url); guard !targets.contains(target.path), !manager.fileExists(atPath: target.path) else { throw CoreError.message(L("目标已存在：%@", op.to)) }; guard manager.fileExists(atPath: target.deletingLastPathComponent().path) else { throw CoreError.message(L("目标父目录不存在：%@", op.to)) }; targets.insert(target.path)
            if op.kind != .mkdir { guard let from = op.from else { throw CoreError.message(L("%@ 需要 from", op.kind.rawValue)) }; let source = try resolve(from, root.url); guard manager.fileExists(atPath: source.path) else { throw CoreError.message(L("源文件不存在：%@", from)) } }
        }
        let output = Plan(workspace: root, operations: request.operations); try encoder.encode(output).write(to: FilewisePaths.plans.appendingPathComponent("\(output.id).json"), options: .atomic); return output
    }
    public static func apply(_ id: String) throws -> Transaction {
        let file = FilewisePaths.plans.appendingPathComponent("\(id).json"), plan = try decoder.decode(Plan.self, from: Data(contentsOf: file)); let manager = FileManager.default
        // plan 里的 workspace 只是创建时刻的快照——执行前必须用 id 重新向注册表查一次；
        // 工作区被移除、或同一 id 的根路径已经变了（重新授权到别的目录），一律当撤权处理，不执行任何操作。
        guard let current = try? WorkspaceRegistry.shared.root(plan.workspace.id), current.path == plan.workspace.path else {
            throw CollaborationError.workspaceRevoked
        }
        for op in plan.operations { let target = try resolve(op.to, current.url); if op.kind == .mkdir { try manager.createDirectory(at: target, withIntermediateDirectories: false) } else if let source = op.from { try manager.moveItem(at: resolve(source, current.url), to: target) } }
        let value = Transaction(planID: plan.id, workspaceID: plan.workspace.id, status: "applied", operations: plan.operations); try append(value); return value
    }
    public static func undo(_ id: String) throws -> Transaction {
        // 找同一事务 id 的最新一条记录（不再只挑 status=="applied" 的那条）：
        // 若最新记录已经是 "undone"，说明这个事务已被撤销过一次，明确拒绝而不是继续跑撤销逻辑
        // （继续跑会去移动一个已经不在原位的文件，报出的是底层 FileManager 错误，而不是「已撤销过」这个真实原因）。
        guard let prior = try history().last(where: { $0.id == id }) else { throw CoreError.message(L("没有可回退的事务：%@", id)) }
        guard prior.status == "applied" else { throw CollaborationError.alreadyUndone }
        let root = try WorkspaceRegistry.shared.root(prior.workspaceID).url, manager = FileManager.default
        for op in prior.operations.reversed() { let target = try resolve(op.to, root); if op.kind == .mkdir { guard try manager.contentsOfDirectory(atPath: target.path).isEmpty else { throw CoreError.message(L("目录非空，无法安全回退：%@", op.to)) }; try manager.removeItem(at: target) } else if let source = op.from { let original = try resolve(source, root); guard !manager.fileExists(atPath: original.path) else { throw CoreError.message(L("原路径已被占用：%@", source)) }; try manager.moveItem(at: target, to: original) } }
        let value = Transaction(id: prior.id, planID: prior.planID, workspaceID: prior.workspaceID, status: "undone", operations: prior.operations); try append(value); return value
    }
    public static func history() throws -> [Transaction] { guard FileManager.default.fileExists(atPath: FilewisePaths.journal.path) else { return [] }; return try Data(contentsOf: FilewisePaths.journal).split(separator: 10).map { try decoder.decode(Transaction.self, from: Data($0)) } }
    public static func record(_ value: Transaction) throws { try append(value) }
    /// 最近 limit 条事务（按文件顺序，即 `history().suffix(limit)`），只从文件尾部向前读，不整文件解码。
    /// 给 GUI 的协作面板用：事务日志只增不减，每次文件操作后整文件读 + 解码会越来越慢。
    /// 与 history() 的一处差别：尾部范围内无法解码的行直接跳过，不抛错（history() 整份读，一行坏就整体失败）。
    public static func recentHistory(limit: Int) throws -> [Transaction] {
        guard limit > 0 else { return [] }
        var found: [Transaction] = []
        try forEachJournalLineFromEnd { line in
            if let tx = try? decoder.decode(Transaction.self, from: line) { found.append(tx) }
            return found.count < limit
        }
        return found.reversed()
    }
    /// 同一事务 id 的最新一条记录（等价于 `history().last(where: { $0.id == id })`），从尾部向前扫，命中即停。
    public static func latestTransaction(id: String) throws -> Transaction? {
        var hit: Transaction?
        try forEachJournalLineFromEnd { line in
            if let tx = try? decoder.decode(Transaction.self, from: line), tx.id == id { hit = tx; return false }
            return true
        }
        return hit
    }
    /// 从 transactions.jsonl 末尾向前，按 64 KB 一块读，逐行（从最后一行到第一行）交给 body；body 返回 false 即停。
    private static func forEachJournalLineFromEnd(_ body: (Data) -> Bool) throws {
        guard FileManager.default.fileExists(atPath: FilewisePaths.journal.path) else { return }
        let handle = try FileHandle(forReadingFrom: FilewisePaths.journal)
        defer { try? handle.close() }
        var offset = try handle.seekToEnd()
        var carry = Data()   // 已读区域最前面那段不完整的行
        while offset > 0 {
            let n = min(UInt64(64 * 1024), offset)
            offset -= n
            try handle.seek(toOffset: offset)
            let chunk = try handle.read(upToCount: Int(n)) ?? Data()
            var segments = (chunk + carry).split(separator: 10, omittingEmptySubsequences: false)
            // 还没读到文件开头时，第一段可能被切在半行里，留到下一块再拼；读到开头了则整段都是完整的行
            carry = offset > 0 ? Data(segments.removeFirst()) : Data()
            for segment in segments.reversed() where !segment.isEmpty { if !body(Data(segment)) { return } }
        }
    }
    public static func context(_ url: URL) throws -> [FileEntry] { guard try WorkspaceRegistry.shared.root(containing: url) != nil else { throw CoreError.message(L("目录不在已授权工作区内")) }; return try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey], options: [.skipsHiddenFiles]).prefix(100).map(FileEntry.init) }
    public static func find(_ query: String, rootID: String, limit: Int = 50) throws -> [FileEntry] { let root = try WorkspaceRegistry.shared.root(rootID); guard let e = FileManager.default.enumerator(at: root.url, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey], options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }; var output: [FileEntry] = []; for case let url as URL in e { if [".git", ".build", "node_modules"].contains(url.lastPathComponent) { e.skipDescendants(); continue }; if url.lastPathComponent.localizedCaseInsensitiveContains(query) { output.append(FileEntry(url)); if output.count == min(max(limit, 1), 200) { break } } }; return output }
    private static func resolve(_ value: String, _ root: URL) throws -> URL { guard !value.hasPrefix("/") else { throw CoreError.message(L("必须使用工作区内相对路径：%@", value)) }; let output = root.appendingPathComponent(value).standardizedFileURL; guard inside(output.path, root.path) else { throw CoreError.message(L("路径越界：%@", value)) }; return output }
    private static func append(_ value: Transaction) throws { try FilewisePaths.prepare(); let compact = JSONEncoder(); compact.dateEncodingStrategy = .iso8601; let row = try compact.encode(value) + Data([10]); if FileManager.default.fileExists(atPath: FilewisePaths.journal.path) { let h = try FileHandle(forWritingTo: FilewisePaths.journal); defer { try? h.close() }; try h.seekToEnd(); try h.write(contentsOf: row) } else { try row.write(to: FilewisePaths.journal, options: .atomic) } }
}

public struct FileEntry: Codable, Identifiable { public let path, name, kind: String; public let size: Int?; public let modifiedAt: Date?; public var id: String { path }; public init(_ url: URL) { path = url.path; name = url.lastPathComponent; let v = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]); kind = v?.isDirectory == true ? "directory" : "file"; size = v?.fileSize; modifiedAt = v?.contentModificationDate } }
