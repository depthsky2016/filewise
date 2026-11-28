import XCTest
@testable import Guiwei

// 外部「在 Filewise 中显示」/「用 Filewise 打开」交来的 URL 怎么处理（AppHooks.openExternal 的纯函数部分）。
// 2026-11-02 探针实证：别的 App 的 reveal 到 NSFileViewer 指向的 App 是普通 'odoc'，带文件 URL——文件就得按 reveal 处理。
final class RevealIntentTests: XCTestCase {
    private func dir(_ p: String) -> URL { URL(fileURLWithPath: p, isDirectory: true) }
    private func file(_ p: String) -> URL { URL(fileURLWithPath: p) }
    /// 约定：带结尾斜杠的是文件夹，否则是文件；都存在
    private let exists: (URL) -> Bool? = { $0.hasDirectoryPath }

    func testFileRevealsInParent() {
        let f = file("/Users/x/Downloads/a.pdf")
        guard case .locate(let files, let folder) = RevealIntent.make([f], isDirectory: exists) else { return XCTFail("应是 locate") }
        XCTAssertEqual(files.map(\.path), [f.path])
        XCTAssertEqual(folder.path, "/Users/x/Downloads")
    }

    func testFolderEnters() {
        let d = dir("/Users/x/Projects")
        XCTAssertEqual(RevealIntent.make([d], isDirectory: exists), .enter(d))
    }

    func testMissingIgnored() {
        XCTAssertEqual(RevealIntent.make([file("/nope/a.txt")], isDirectory: { _ in nil }), .none)
    }

    func testFilesAcrossFoldersKeepFirstFolderOnly() {
        let a = file("/A/a.txt"), b = file("/B/b.txt"), a2 = file("/A/c.txt")
        guard case .locate(let files, let folder) = RevealIntent.make([a, b, a2], isDirectory: exists) else { return XCTFail("应是 locate") }
        XCTAssertEqual(folder.path, "/A")
        XCTAssertEqual(files.map(\.path), [a.path, a2.path])
    }

    func testFileWinsOverFolder() {
        let d = dir("/Users/x/Projects"), f = file("/Users/x/Downloads/a.pdf")
        guard case .locate = RevealIntent.make([d, f], isDirectory: exists) else { return XCTFail("有文件就按 reveal 处理") }
    }
}
