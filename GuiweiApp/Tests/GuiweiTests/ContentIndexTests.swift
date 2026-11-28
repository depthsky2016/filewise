import XCTest
import CoreServices
@testable import Guiwei

final class ContentIndexTests: XCTestCase {
    private var temporaryDirectory: URL!

    override func setUpWithError() throws {
        let name = "FilewiseContentIndexTests-" + UUID().uuidString
        temporaryDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let temporaryDirectory {
            try? FileManager.default.removeItem(at: temporaryDirectory)
        }
    }

    func testEnglishAndChineseSearchReturnIndexedDocuments() async throws {
        let db = try ContentIndexDatabase(url: temporaryDirectory.appendingPathComponent("index.sqlite"))
        try await db.upsert(document(path: "/tmp/contract.pdf", name: "杭州酒店合同.pdf", text: "杭州盈阳酒店的违约金为合同总额的百分之十。"))
        try await db.upsert(document(path: "/tmp/notes.txt", name: "launch-notes.txt", text: "Release checklist for Filewise content search."))
        let chinese = try await db.search("违约金", limit: 10)
        let english = try await db.search("release checklist", limit: 10)
        XCTAssertEqual(chinese.map { $0.path }, ["/tmp/contract.pdf"])
        XCTAssertEqual(english.map { $0.path }, ["/tmp/notes.txt"])
        XCTAssertTrue(chinese[0].snippet.contains("违约金"))
    }

    func testRemovingRootAndClearingDatabaseRemoveSearchableData() async throws {
        let db = try ContentIndexDatabase(url: temporaryDirectory.appendingPathComponent("index.sqlite"))
        try await db.upsert(document(path: "/root-a/keep.txt", name: "keep.txt", text: "alpha private notes"))
        try await db.upsert(document(path: "/root-b/remove.txt", name: "remove.txt", text: "beta private notes"))
        try await db.removeUnder(root: "/root-b")
        let remainingAfterRootRemoval = try await db.count()
        let betaAfterRootRemoval = try await db.search("beta", limit: 10)
        XCTAssertEqual(remainingAfterRootRemoval, 1)
        XCTAssertEqual(betaAfterRootRemoval.count, 0)
        try await db.clearAll()
        let remainingAfterClear = try await db.count()
        let alphaAfterClear = try await db.search("alpha", limit: 10)
        XCTAssertEqual(remainingAfterClear, 0)
        XCTAssertEqual(alphaAfterClear.count, 0)
    }

    func testModifiedOrResizedFileNeedsReindexing() async throws {
        let db = try ContentIndexDatabase(url: temporaryDirectory.appendingPathComponent("index.sqlite"))
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try await db.upsert(document(path: "/tmp/plan.txt", name: "plan.txt", text: "initial", modified: date, size: 7))
        let unchanged = try await db.needsIndex(path: "/tmp/plan.txt", modified: date, size: 7)
        let modified = try await db.needsIndex(path: "/tmp/plan.txt", modified: date.addingTimeInterval(1), size: 7)
        let resized = try await db.needsIndex(path: "/tmp/plan.txt", modified: date, size: 8)
        XCTAssertFalse(unchanged)
        XCTAssertTrue(modified)
        XCTAssertTrue(resized)
    }

    func testScannerSkipsHiddenDevelopmentAndApplicationPackages() throws {
        try write("visible", to: temporaryDirectory.appendingPathComponent("notes/visible.txt"))
        try write("hidden", to: temporaryDirectory.appendingPathComponent(".hidden/secret.txt"))
        try write("dependency", to: temporaryDirectory.appendingPathComponent("node_modules/pkg/readme.txt"))
        try write("bundle", to: temporaryDirectory.appendingPathComponent("Demo.app/Contents/info.txt"))
        try write("source can be searched", to: temporaryDirectory.appendingPathComponent("source/example.swift"))
        let names = Set(ContentIndexScanner.files(in: [temporaryDirectory]).map { $0.url.lastPathComponent })
        XCTAssertEqual(names, Set(["visible.txt", "example.swift"]))
    }

    func testScannerEnumeratesTenThousandFilesWithinLocalDevelopmentBudget() throws {
        for index in 0..<10_000 {
            try write("fixture", to: temporaryDirectory.appendingPathComponent("fixtures/file-\(index).txt"))
        }
        let start = Date()
        let files = ContentIndexScanner.files(in: [temporaryDirectory])
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(files.count, 10_000)
        XCTAssertLessThan(elapsed, 20, "10,000 fixtures should not block a local development machine")
    }

    func testIndexRoundTripForTextAndOfficeFixtures() async throws {
        let textURL = temporaryDirectory.appendingPathComponent("contract.txt")
        let htmlURL = temporaryDirectory.appendingPathComponent("release-notes.html")
        try write("杭州盈阳酒店的违约金为合同总额的百分之十。", to: textURL)
        try write("<html><body><h1>Filewise release checklist</h1><p>Content search acceptance fixture.</p></body></html>", to: htmlURL)

        let textExtraction = await Extractor.extractForIndex(textURL)
        let officeExtraction = await Extractor.extractForIndex(htmlURL)
        XCTAssertEqual(textExtraction.source, "text")
        XCTAssertTrue(textExtraction.text.contains("违约金"))
        XCTAssertEqual(officeExtraction.source, "office")
        XCTAssertTrue(officeExtraction.text.localizedCaseInsensitiveContains("release checklist"))

        let db = try ContentIndexDatabase(url: temporaryDirectory.appendingPathComponent("round-trip.sqlite"))
        try await db.upsert(document(path: textURL.path, name: textURL.lastPathComponent, text: textExtraction.text))
        try await db.upsert(document(path: htmlURL.path, name: htmlURL.lastPathComponent, text: officeExtraction.text))
        let chinese = try await db.search("违约金", limit: 10)
        let english = try await db.search("release checklist", limit: 10)
        XCTAssertEqual(chinese.map { row in row.path }, [textURL.path])
        XCTAssertEqual(english.map { row in row.path }, [htmlURL.path])
    }

    func testQueryHelpersAndRecoveryFlags() {
        XCTAssertEqual(ContentIndexQuery.cleaned("  alpha  "), "alpha")
        XCTAssertEqual(ContentIndexQuery.cjkFallbackTerms("违约金"), ["违约金", "违约", "约金"])
        XCTAssertTrue(ContentIndexEventRecovery.requiresFullRescan(UInt32(kFSEventStreamEventFlagUserDropped)))
        XCTAssertTrue(ContentIndexEventRecovery.requiresFullRescan(UInt32(kFSEventStreamEventFlagMustScanSubDirs)))
        XCTAssertFalse(ContentIndexEventRecovery.requiresFullRescan(UInt32(kFSEventStreamEventFlagItemModified)))
    }

    private func document(path: String, name: String, text: String, modified: Date = .now, size: Int64? = nil) -> ContentIndexDocument {
        ContentIndexDocument(path: path, name: name, directory: URL(fileURLWithPath: path).deletingLastPathComponent().path,
                             extensionName: URL(fileURLWithPath: path).pathExtension, modified: modified,
                             size: size ?? Int64(text.utf8.count), source: "text", text: text)
    }

    private func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }
}
