import Foundation
import FilewiseCore

func encoded<T: Encodable>(_ value: T) throws -> Any {
    let coder = JSONEncoder()
    coder.dateEncodingStrategy = .iso8601
    let data = try coder.encode(value)
    return try JSONSerialization.jsonObject(with: data)
}

func text(_ value: Any) -> String {
    let data = (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])) ?? Data("{}".utf8)
    return String(decoding: data, as: UTF8.self)
}

func reply(_ id: Any, _ result: [String: Any]? = nil, _ error: String? = nil) {
    var response: [String: Any] = ["jsonrpc": "2.0", "id": id]
    if let result { response["result"] = result }
    if let error { response["error"] = ["code": -32000, "message": error] }
    FileHandle.standardOutput.write(Data((text(response) + "\n").utf8))
}

func output(_ value: Any) -> [String: Any] {
    ["content": [["type": "text", "text": text(value)]]]
}
func need(_ values: [String: Any], _ key: String) throws -> String {
    guard let value = values[key] as? String, !value.isEmpty else {
        throw NSError(domain: "FilewiseMCP", code: 1, userInfo: [NSLocalizedDescriptionKey: "Missing parameter: \(key)"])
    }
    return value
}
let tools: [[String: Any]] = [
    ["name": "filewise_list_workspaces", "description": "List Filewise workspaces explicitly authorized by the user. All later calls must stay inside these roots.", "inputSchema": ["type": "object", "properties": [:]], "annotations": ["readOnlyHint": true]],
    ["name": "filewise_directory_context", "description": "Read direct children and metadata of an authorized directory. Does not read file contents.", "inputSchema": ["type": "object", "properties": ["path": ["type": "string"]], "required": ["path"]], "annotations": ["readOnlyHint": true]],
    ["name": "filewise_find_files", "description": "Find files by name inside one authorized workspace. Does not search content.", "inputSchema": ["type": "object", "properties": ["query": ["type": "string"], "workspace_id": ["type": "string"]], "required": ["query", "workspace_id"]], "annotations": ["readOnlyHint": true]],
    ["name": "filewise_file_info", "description": "Read metadata for one authorized path. Does not read file content.", "inputSchema": ["type": "object", "properties": ["path": ["type": "string"]], "required": ["path"]], "annotations": ["readOnlyHint": true]],
    ["name": "filewise_create_plan", "description": "Create a move, rename, or mkdir plan. It does not modify files; show the plan to the user before execution.", "inputSchema": ["type": "object", "properties": ["workspace_id": ["type": "string"], "operations": ["type": "array"]], "required": ["workspace_id", "operations"]], "annotations": ["readOnlyHint": false, "destructiveHint": false]],
    ["name": "filewise_transaction_history", "description": "Read Filewise transaction history to explain prior file changes and reversals.", "inputSchema": ["type": "object", "properties": [:]], "annotations": ["readOnlyHint": true]]
]
func invoke(_ name: String, _ values: [String: Any]) throws -> [String: Any] {
    switch name {
    case "filewise_list_workspaces":
        return output(["workspaces": try encoded(WorkspaceRegistry.shared.list())])
    case "filewise_directory_context":
        let path = try need(values, "path")
        return output(["entries": try encoded(FilewiseCore.context(URL(fileURLWithPath: path)))])
    case "filewise_find_files":
        let query = try need(values, "query")
        let root = try need(values, "workspace_id")
        return output(["match": "filename", "entries": try encoded(FilewiseCore.find(query, rootID: root))])
    case "filewise_file_info":
        let url = URL(fileURLWithPath: try need(values, "path"))
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw NSError(domain: "FilewiseMCP", code: 2, userInfo: [NSLocalizedDescriptionKey: "Path does not exist: \(url.path)"])
        }
        _ = try FilewiseCore.context(url.deletingLastPathComponent())
        return output(["entry": try encoded(FileEntry(url))])
    case "filewise_create_plan":
        let workspace = try need(values, "workspace_id")
        let ops = values["operations"] ?? []
        let value: [String: Any] = ["schemaVersion": 1, "workspaceID": workspace, "operations": ops]
        let request = try JSONDecoder().decode(PlanRequest.self, from: JSONSerialization.data(withJSONObject: value))
        let plan = try FilewiseCore.plan(request)
        return output(["plan": try encoded(plan), "next": "Plan created only. It did not modify files. Show it to the user before execution."])
    case "filewise_transaction_history":
        return output(["transactions": try encoded(FilewiseCore.history())])
    default:
        throw NSError(domain: "FilewiseMCP", code: 3, userInfo: [NSLocalizedDescriptionKey: "Unknown tool: \(name)"])
    }
}
while let line = readLine() {
    guard let data = line.data(using: .utf8) else { continue }
    guard let request = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
    guard let method = request["method"] as? String else { continue }
    guard let id = request["id"] else { continue }
    do {
        switch method {
        case "initialize":
            let result: [String: Any] = ["protocolVersion": "2024-11-05", "capabilities": ["tools": [:]], "serverInfo": ["name": "Filewise", "version": "0.6.0"]]
            reply(id, result)
        case "tools/list":
            reply(id, ["tools": tools])
        case "tools/call":
            let parameters = request["params"] as? [String: Any] ?? [:]
            let name = try need(parameters, "name")
            let arguments = parameters["arguments"] as? [String: Any] ?? [:]
            reply(id, try invoke(name, arguments))
        case "ping":
            reply(id, [:])
        default:
            reply(id, nil, "Unsupported method: \(method)")
        }
    } catch {
        reply(id, nil, error.localizedDescription)
    }
}
