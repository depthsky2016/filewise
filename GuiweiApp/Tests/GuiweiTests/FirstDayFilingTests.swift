import XCTest
import AppKit
@testable import Guiwei
import FilewiseCore

// 2026-12-09 首日路径：改名之后「全部归位」、截图无主题不提改名、首行标题过滤。
@MainActor
final class FirstDayFilingTests: XCTestCase {
    private var telemetryWasEnabled = true
    var dir: URL!

    override func setUpWithError() throws {
        telemetryWasEnabled = Telemetry.isEnabled
        Telemetry.isEnabled = false
        dir = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("FirstDayFilingTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        setenv("FILEWISE_HOME", dir.appendingPathComponent("support").path, 1)
    }

    override func tearDownWithError() throws {
        Telemetry.isEnabled = telemetryWasEnabled
        unsetenv("FILEWISE_HOME")
        try? FileManager.default.removeItem(at: dir)
    }

    func testLooksLikeTitle() {
        for ok in ["Attention Is All You Need", "2026年度报告", "房屋租赁合同", "Q3 2026 OKR 复盘"] {
            XCTAssertTrue(ScenarioDetector.looksLikeTitle(ok), "应当算标题：\(ok)")
        }
        for bad in ["https://example.com/a", "www.example.com", "Page 3", "第 2 页", "3 / 12", "2026-06-18 14:32", "------", "hr@example.com"] {
            XCTAssertFalse(ScenarioDetector.looksLikeTitle(bad), "不该算标题：\(bad)")
        }
    }

    // 有主题的截图照常给改名；没主题的系统截图名不给（原名已带时刻）
    func testScreenshotWithoutTopicKeepsName() async {
        let m = await ScenarioDetector.detect(url: dir.appendingPathComponent("Screenshot 2026-06-18 at 14.32.01.png"),
                                              text: "", src: "image-ocr", model: "")
        XCTAssertEqual(m.kind, .screenshot)
        XCTAssertFalse(m.renameReady)
    }

    // 示例发票（引导第 3 步）走基础命名也要能归位：首日用户亲眼看到「文件去了对的地方」靠它
    func testSampleInvoiceIsFilingReady() async {
        let invoice = SampleGen.samples(language: "zh-Hans")[0]
        let m = await ScenarioDetector.detect(url: dir.appendingPathComponent(invoice.name), text: invoice.body, src: "pdf-text", model: "")
        XCTAssertEqual(m.kind, .invoice)
        XCTAssertTrue(m.renameReady)
        XCTAssertTrue(m.filingReady, "示例发票应当给出归宿")
        XCTAssertNotNil(m.folderHint)
    }

    // 改名成功的文件按改名前的计划挂成归位候选；改名失败 / 不在计划里的不挂
    func testOfferFilingMapsRenamedFiles() {
        let s = BrowserState()
        let a = dir.appendingPathComponent("a.pdf"), a2 = dir.appendingPathComponent("2026-06-18_发票.pdf")
        let b = dir.appendingPathComponent("b.pdf"), b2 = dir.appendingPathComponent("b2.pdf")
        var outcome = FileTaskOutcome()
        outcome.completedSources = [a, b]; outcome.completed = [a2, b2]
        s.offerFiling([a: (folder: "财务/2026-06", kind: "invoice")], outcome)   // loc:keep
        XCTAssertEqual(s.filingOffer.count, 1)
        XCTAssertEqual(s.filingOffer.first?.url, a2)
        XCTAssertEqual(s.filingOffer.first?.folder, "财务/2026-06")   // loc:keep
        s.dismissFilingOffer()
        XCTAssertTrue(s.filingOffer.isEmpty)
    }

    // 全部归位：建子文件夹、移动、同名避让、出结果条
    func testFileAllOfferedMovesFilesAndReports() async throws {
        let s = BrowserState()
        let f1 = dir.appendingPathComponent("发票一.pdf"), f2 = dir.appendingPathComponent("凭证.txt")   // loc:keep
        try Data("x".utf8).write(to: f1); try Data("y".utf8).write(to: f2)
        let target = dir.appendingPathComponent("财务/2026-06")   // loc:keep
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: target.appendingPathComponent("发票一.pdf"))   // 同名已在 → 应避让   // loc:keep
        s.filingOffer = [FilingCandidate(url: f1, folder: "财务/2026-06", kind: "invoice"),   // loc:keep
                         FilingCandidate(url: f2, folder: "财务/凭证/2026-06", kind: "payment")]   // loc:keep
        s.fileAllOffered()
        XCTAssertTrue(s.filingOffer.isEmpty)
        let deadline = Date().addingTimeInterval(5)
        while s.filingResult == nil && Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        let r = try XCTUnwrap(s.filingResult)
        XCTAssertEqual(r.count, 2)
        XCTAssertEqual(r.folderURL.standardizedFileURL, target.standardizedFileURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f1.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: f2.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: r.fileURL.path))
        XCTAssertNotEqual(r.fileURL.lastPathComponent, "发票一.pdf", "同名应避让，不能覆盖")   // loc:keep
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("财务/凭证/2026-06/凭证.txt").path))   // loc:keep
    }
}
