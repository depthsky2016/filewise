import XCTest
@testable import Guiwei
@testable import FilewiseCore

// 2026-12-28：单测曾往用户真实的撤销记录里写了 73 条。漏设 FILEWISE_HOME 的测试也必须落在临时目录。
@MainActor
final class TestHomeIsolationTests: XCTestCase {
    private var saved: String?

    override func setUp() {
        saved = ProcessInfo.processInfo.environment["FILEWISE_HOME"]
        unsetenv("FILEWISE_HOME")
    }

    override func tearDown() {
        if let saved { setenv("FILEWISE_HOME", saved, 1) } else { unsetenv("FILEWISE_HOME") }
    }

    func testBaseNeverPointsAtRealUserDataUnderXCTest() {
        let real = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].path
        XCTAssertFalse(FilewisePaths.base.path.hasPrefix(real), FilewisePaths.base.path)
        XCTAssertTrue(FilewisePaths.base.path.hasPrefix(FileManager.default.temporaryDirectory.path))
    }

    func testUndoRecordWithoutFilewiseHomeLandsInTheTestHome() throws {
        let marker = "/tmp/isolation-" + UUID().uuidString
        let url = URL(fileURLWithPath: marker)
        XCTAssertNotNil(UndoJournal().recordApplied(name: "隔离", kind: .rename, pairs: [(from: url, to: url)], collabTxID: nil))
        let written = FilewisePaths.base.appendingPathComponent("undo-journal.jsonl")
        let text = try String(contentsOf: written, encoding: .utf8).replacingOccurrences(of: "\\/", with: "/")
        XCTAssertTrue(text.contains(marker))
    }

    func testExplicitFilewiseHomeStillWins() {
        setenv("FILEWISE_HOME", "/tmp/explicit-home", 1)
        XCTAssertEqual(FilewisePaths.base.path, "/tmp/explicit-home")
    }
}
