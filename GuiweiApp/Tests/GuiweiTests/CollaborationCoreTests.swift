import XCTest
@testable import FilewiseCore

final class CollaborationCoreTests: XCTestCase {
    var home: URL!
    var root: URL!

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        root = home.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("inbox"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("archive"), withIntermediateDirectories: true)
        setenv("FILEWISE_HOME", home.path, 1)
    }

    override func tearDownWithError() throws {
        unsetenv("FILEWISE_HOME")
        try? FileManager.default.removeItem(at: home)
    }

    func testPlanApplyAndUndo() throws {
        let source = root.appendingPathComponent("inbox/source.txt")
        try Data("hello".utf8).write(to: source)
        let workspace = try WorkspaceRegistry.shared.add(root)
        let plan = try FilewiseCore.plan(try request(workspace.id, "inbox/source.txt", "archive/source.txt"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: FilewisePaths.plans.appendingPathComponent(plan.id + ".json").path))
        let transaction = try FilewiseCore.apply(plan.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("archive/source.txt").path))
        _ = try FilewiseCore.undo(transaction.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    func testApplyRejectsRevokedWorkspace() throws {
        let source = root.appendingPathComponent("inbox/source.txt")
        try Data("hello".utf8).write(to: source)
        let workspace = try WorkspaceRegistry.shared.add(root)
        let plan = try FilewiseCore.plan(try request(workspace.id, "inbox/source.txt", "archive/source.txt"))
        try WorkspaceRegistry.shared.remove(workspace.id)   // 撤权发生在 plan 创建之后
        XCTAssertThrowsError(try FilewiseCore.apply(plan.id)) { error in
            guard case CollaborationError.workspaceRevoked = error else {
                XCTFail("期望 CollaborationError.workspaceRevoked，实际 \(error)"); return
            }
        }
        // 撤权后 apply 不能执行任何操作：源文件原地不动，目标位置不应出现新文件
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("archive/source.txt").path))
    }

    func testUndoTwiceThrowsAlreadyUndone() throws {
        let source = root.appendingPathComponent("inbox/source.txt")
        try Data("hello".utf8).write(to: source)
        let workspace = try WorkspaceRegistry.shared.add(root)
        let plan = try FilewiseCore.plan(try request(workspace.id, "inbox/source.txt", "archive/source.txt"))
        let transaction = try FilewiseCore.apply(plan.id)
        _ = try FilewiseCore.undo(transaction.id)
        XCTAssertThrowsError(try FilewiseCore.undo(transaction.id)) { error in
            guard case CollaborationError.alreadyUndone = error else {
                XCTFail("期望 CollaborationError.alreadyUndone，实际 \(error)"); return
            }
        }
    }

    func testPlannerRejectsEscape() throws {
        let workspace = try WorkspaceRegistry.shared.add(root)
        XCTAssertThrowsError(try FilewiseCore.plan(request(workspace.id, "inbox/source.txt", "../outside.txt")))
    }

    func testContextAndFindStayInsideAuthorizedRoot() throws {
        try Data("hello".utf8).write(to: root.appendingPathComponent("inbox/contract-draft.txt"))
        let workspace = try WorkspaceRegistry.shared.add(root)
        XCTAssertEqual(try FilewiseCore.context(root).count, 2)
        XCTAssertEqual(try FilewiseCore.find("contract", rootID: workspace.id).map(\.name), ["contract-draft.txt"])
        XCTAssertThrowsError(try FilewiseCore.context(home))
    }

    private func request(_ workspace: String, _ from: String, _ to: String) throws -> PlanRequest {
        let payload: [String: Any] = [
            "schemaVersion": 1,
            "workspaceID": workspace,
            "operations": [["id": UUID().uuidString, "kind": "move", "from": from, "to": to]]
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        return try JSONDecoder().decode(PlanRequest.self, from: data)
    }
}
