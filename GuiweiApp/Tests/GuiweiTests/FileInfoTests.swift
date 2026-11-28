import XCTest
import AppKit
import AVFoundation
@testable import Guiwei
import FilewiseCore

// E 线：简介面板的数据层。权限展示、所有者 / 群组、图片尺寸与色彩空间、PDF 页数、音频时长与编码、访达备注、
// 多选概况，以及切换选中后旧项目的慢结果不能写到新项目上（审计 1.12 的竞态）。
@MainActor
final class FileInfoTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("FileInfoTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func wait(_ what: String, timeout: TimeInterval = 5, _ cond: () -> Bool) async throws {
        let t0 = Date()
        while !cond() {
            if Date().timeIntervalSince(t0) > timeout { XCTFail("等待超时：\(what)"); return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    // MARK: 权限

    func testPermissionSymbolicOctalAndSummary() {
        let p = PermissionInfo(mode: 0o755, canRead: true, canWrite: true)
        XCTAssertEqual(p.symbolic, "rwxr-xr-x"); XCTAssertEqual(p.octal, "755")
        XCTAssertEqual(PermissionInfo(mode: 0o640, canRead: true, canWrite: false).symbolic, "rw-r-----")
        XCTAssertEqual(PermissionInfo(mode: 0o000, canRead: false, canWrite: false).octal, "000")
        XCTAssertEqual(PermissionInfo(mode: 0o644, canRead: true, canWrite: true).summary, L("你可以读取与写入"))
        XCTAssertEqual(PermissionInfo(mode: 0o444, canRead: true, canWrite: false).summary, L("你只能读取"))
        XCTAssertEqual(PermissionInfo(mode: 0o000, canRead: false, canWrite: false).summary, L("你没有访问权限"))
    }

    func testLoadBasicReportsOwnerGroupPermissionSizeAndDates() throws {
        let f = dir.appendingPathComponent("a.txt")
        try Data(repeating: 0x61, count: 1234).write(to: f)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: f.path)
        let snap = FileInfoLoader.loadBasic(f)
        XCTAssertEqual(snap.name, "a.txt")
        XCTAssertEqual(snap.size, 1234)
        XCTAssertFalse(snap.isDirectory)
        XCTAssertEqual(snap.owner, NSUserName(), "所有者是当前用户")
        XCTAssertFalse(snap.group.isEmpty)
        XCTAssertEqual(snap.permission?.octal, "640")
        XCTAssertEqual(snap.permission?.canWrite, true)
        XCTAssertNotNil(snap.created); XCTAssertNotNil(snap.modified); XCTAssertNotNil(snap.added)
        XCTAssertFalse(snap.kind.isEmpty)
    }

    func testLoadBasicForFolderLeavesSizeToTheAsyncMeasure() throws {
        let d = dir.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        let snap = FileInfoLoader.loadBasic(d)
        XCTAssertTrue(snap.isDirectory)
        XCTAssertNil(snap.size, "文件夹大小由 FolderSizeService 异步量，不在快照里")
        XCTAssertNil(snap.image); XCTAssertNil(snap.pdfPages)
    }

    func testDatalessFilesAreRecognisedSoTheirContentIsNeverRead() {
        XCTAssertTrue(FileInfoLoader.isDataless(logical: 5_000_000, allocated: 0), "有逻辑大小、本地没有块 = 还在云端")
        XCTAssertFalse(FileInfoLoader.isDataless(logical: 5_000_000, allocated: 5_001_000))
        XCTAssertFalse(FileInfoLoader.isDataless(logical: 0, allocated: 0), "空文件不是在线文件")
        let f = dir.appendingPathComponent("local.png")
        try? Data(repeating: 1, count: 3000).write(to: f)
        XCTAssertFalse(FileInfoLoader.loadBasic(f).isOnline)
    }

    // MARK: 图片 / PDF / 音频 / 备注

    func testImagePixelSizeAndColorSpace() throws {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 7, pixelsHigh: 5, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let f = dir.appendingPathComponent("pic.png")
        try rep.representation(using: .png, properties: [:])!.write(to: f)
        let snap = FileInfoLoader.loadBasic(f)
        XCTAssertEqual(snap.image?.pixelWidth, 7)
        XCTAssertEqual(snap.image?.pixelHeight, 5)
        XCTAssertNotNil(snap.image?.colorSpace, "至少有色彩模型（RGB）")
        XCTAssertNil(snap.pdfPages)
    }

    func testPDFPageCount() throws {
        let f = dir.appendingPathComponent("doc.pdf")
        var box = CGRect(x: 0, y: 0, width: 200, height: 200)
        let ctx = CGContext(f as CFURL, mediaBox: &box, nil)!
        for _ in 0..<3 { ctx.beginPDFPage(nil); ctx.endPDFPage() }
        ctx.closePDF()
        XCTAssertEqual(FileInfoLoader.loadBasic(f).pdfPages, 3)
    }

    func testAudioDurationAndCodec() async throws {
        let f = dir.appendingPathComponent("tone.wav")
        try Self.makeWAV(seconds: 0.5).write(to: f)
        let m = await FileInfoLoader.loadMedia(f)
        let info = try XCTUnwrap(m)
        XCTAssertEqual(try XCTUnwrap(info.duration), 0.5, accuracy: 0.05)
        XCTAssertTrue(info.codecs.contains("PCM"), "编码：\(info.codecs)")
        XCTAssertTrue(FileInfoLoader.isAudioVideo(FileInfoLoader.loadBasic(f).contentType), "wav 属于音视频，面板才去读时长")
        XCTAssertEqual(InfoFormat.duration(0.5), "0:01")
        XCTAssertEqual(InfoFormat.duration(75), "1:15")
        XCTAssertEqual(InfoFormat.duration(3725), "1:02:05")
    }

    /// 8 kHz 单声道 8 位 PCM 静音（约 4 KB / 0.5 秒）
    static func makeWAV(seconds: Double) -> Data {
        let rate = 8000, n = Int(Double(rate) * seconds)
        var d = Data()
        func u32(_ v: Int) { var x = UInt32(v).littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: Int) { var x = UInt16(v).littleEndian; d.append(Data(bytes: &x, count: 2)) }
        d.append("RIFF".data(using: .ascii)!); u32(36 + n); d.append("WAVE".data(using: .ascii)!)
        d.append("fmt ".data(using: .ascii)!); u32(16); u16(1); u16(1); u32(rate); u32(rate); u16(1); u16(8)
        d.append("data".data(using: .ascii)!); u32(n)
        d.append(Data(repeating: 0x80, count: n))
        return d
    }

    func testFinderCommentComesFromTheExtendedAttribute() throws {
        let f = dir.appendingPathComponent("noted.txt")
        try Data("x".utf8).write(to: f)
        XCTAssertNil(FileInfoLoader.loadBasic(f).comment)
        let plist = try PropertyListSerialization.data(fromPropertyList: "发票，待报销", format: .binary, options: 0)
        let rc = plist.withUnsafeBytes { setxattr(f.path, FileInfoLoader.commentAttr, $0.baseAddress, plist.count, 0, 0) }
        XCTAssertEqual(rc, 0)
        XCTAssertEqual(FileInfoLoader.loadBasic(f).comment, "发票，待报销")
    }

    func testOpenWithReportsADefaultAppForPlainText() throws {
        let f = dir.appendingPathComponent("t.txt")
        try Data("x".utf8).write(to: f)
        let app = OpenWithBinding.current(for: f)
        try XCTSkipIf(app == nil, "这台机器没有任何能打开 txt 的 App")
        XCTAssertTrue(app!.pathExtension == "app")
    }

    // MARK: 多选

    func testMultiSelectionSummaryGroupsByKindAndSplitsOutFolders() {
        func item(_ n: String, kind: String, dir: Bool = false, size: Int64 = 0, pkg: Bool = false) -> FileItem {
            var it = FileItem(url: URL(fileURLWithPath: "/tmp/ms/\(n)"), name: n, isDir: dir, size: size,
                              modified: Date(timeIntervalSince1970: 1), created: Date(timeIntervalSince1970: 1))
            it.kind = kind; it.isPackage = pkg
            return it
        }
        let r = MultiSelectionSummary.make([
            item("a.pdf", kind: "PDF 文稿", size: 1_000), item("b.pdf", kind: "PDF 文稿", size: 2_000),
            item("c.png", kind: "PNG 图像", size: 500), item("d", kind: "文件夹", dir: true, size: 160),
            item("e.app", kind: "应用程序", size: 96, pkg: true),
        ])
        XCTAssertEqual(r.kinds.first, MultiSelectionSummary.Kind(name: "PDF 文稿", count: 2), "个数多的在前")
        XCTAssertEqual(r.kinds.count, 4)
        XCTAssertEqual(r.fileTotal, 3_500, "文件夹和包不按目录项大小计，留给异步量")
        XCTAssertEqual(r.folders.map(\.name).sorted(), ["d", "e.app"])
    }

    // MARK: 过期结果

    func testSlowResultsFromThePreviousItemNeverOverwriteTheCurrentOne() async throws {
        let a = dir.appendingPathComponent("A", isDirectory: true), b = dir.appendingPathComponent("B", isDirectory: true)
        for u in [a, b] { try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true) }
        let svc = FolderSizeService(cache: FolderSizeCache(), limit: 2) { url, _ in
            if url.lastPathComponent == "A" { Thread.sleep(forTimeInterval: 0.4); return FolderMeasure(logical: 111, allocated: 111, fileCount: 1) }
            return FolderMeasure(logical: 222, allocated: 222, fileCount: 2)
        }
        let model = FileInfoModel(service: svc)
        let first = Task { await model.load(a) }
        try await wait("A 的基础信息出来") { model.snapshot?.url == a }
        let second = Task { await model.load(b) }
        await second.value
        first.cancel()
        await first.value
        try await Task.sleep(nanoseconds: 600_000_000)   // 给 A 那条慢测量足够的时间「迟到」
        XCTAssertEqual(model.snapshot?.url, b)
        XCTAssertEqual(model.folder?.logical, 222, "A 的 111 迟到了也不能写到 B 上")
    }

    func testModelLoadsFolderMeasureAndMediaForTheRightKinds() async throws {
        let d = dir.appendingPathComponent("F", isDirectory: true)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        let svc = FolderSizeService(cache: FolderSizeCache(), limit: 2) { _, _ in FolderMeasure(logical: 5, allocated: 8, fileCount: 3) }
        let model = FileInfoModel(service: svc)
        await model.load(d)
        XCTAssertEqual(model.folder?.fileCount, 3)
        XCTAssertNil(model.media)

        let w = dir.appendingPathComponent("a.wav")
        try Self.makeWAV(seconds: 0.25).write(to: w)
        await model.load(w)
        XCTAssertNil(model.folder, "切到文件后文件夹的结果被清掉")
        XCTAssertNotNil(model.media?.duration)
    }
}
