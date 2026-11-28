import XCTest
@testable import Guiwei
import FilewiseCore

// B 线（列表视图）对 FileLister 的补充：包当文件、符号链接 / 替身指向文件夹当文件夹、修改 / 添加日期、
// 「真的空 / 无权限 / 不存在 / 卷不可用」四种目录状态的区分。
final class FileListerFMTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        let tmp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        root = tmp.appendingPathComponent("FileListerFMTests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws {
        // 测试里可能 chmod 000 过目录，先恢复再删
        if let en = FileManager.default.enumerator(atPath: root.path) {
            for case let p as String in en { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.appendingPathComponent(p).path) }
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
        try? FileManager.default.removeItem(at: root)
    }

    private func item(_ name: String, in items: [FileItem], file: StaticString = #filePath, line: UInt = #line) throws -> FileItem {
        try XCTUnwrap(items.first { $0.name == name }, "列表里没有 \(name)", file: file, line: line)
    }

    // MARK: 包

    func testPackageIsListedAsFileNotFolder() throws {
        let app = root.appendingPathComponent("Foo.app/Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("plain"), withIntermediateDirectories: true)
        let items = FileLister.list(root, showHidden: false)
        let pkg = try item("Foo.app", in: items)
        XCTAssertTrue(pkg.isPackage, "Foo.app 是包")
        XCTAssertFalse(pkg.isDir, "包当文件：双击是打开（启动），不是进入")
        XCTAssertNotEqual(pkg.kind, L("文件夹"), "类型列要显示真实种类，不是「文件夹」")
        XCTAssertFalse(pkg.kind.isEmpty)
        let plain = try item("plain", in: items)
        XCTAssertTrue(plain.isDir)
        XCTAssertFalse(plain.isPackage)
    }

    // MARK: 符号链接 / 替身

    func testSymlinkToFolderIsFolderAndResolvesTarget() throws {
        let real = root.appendingPathComponent("realdir", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: real)
        let link = try item("link", in: FileLister.list(root, showHidden: false))
        XCTAssertTrue(link.isSymlink)
        XCTAssertTrue(link.isDir, "指向文件夹的符号链接当文件夹")
        XCTAssertTrue(link.isLink)
        XCTAssertEqual(link.linkTarget?.resolvingSymlinksInPath().path, real.resolvingSymlinksInPath().path, "双击进入的是目标")
        XCTAssertEqual(link.navigationURL.resolvingSymlinksInPath().path, real.path)
        XCTAssertFalse(link.isOnline)
    }

    func testSymlinkToFileStaysFile() throws {
        let target = root.appendingPathComponent("a.txt")
        try Data("hello".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("a-link"), withDestinationURL: target)
        let link = try item("a-link", in: FileLister.list(root, showHidden: false))
        XCTAssertTrue(link.isSymlink)
        XCTAssertFalse(link.isDir)
        XCTAssertNil(link.linkTarget)
        XCTAssertFalse(link.isOnline, "符号链接的「大小」是路径长度，不能被当成云端在线文件")
    }

    func testSymlinkToPackageIsPackage() throws {
        let app = root.appendingPathComponent("Bar.app/Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("bar-link"), withDestinationURL: root.appendingPathComponent("Bar.app"))
        let link = try item("bar-link", in: FileLister.list(root, showHidden: false))
        XCTAssertTrue(link.isPackage)
        XCTAssertFalse(link.isDir)
    }

    func testFinderAliasToFolderIsFolder() throws {
        let real = root.appendingPathComponent("target-folder", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        let alias = root.appendingPathComponent("alias-to-folder")
        try URL.writeBookmarkData(try real.bookmarkData(options: .suitableForBookmarkFile), to: alias)
        let it = try item("alias-to-folder", in: FileLister.list(root, showHidden: false))
        XCTAssertTrue(it.isAlias)
        XCTAssertTrue(it.isDir, "指向文件夹的替身当文件夹")
        XCTAssertEqual(it.linkTarget?.resolvingSymlinksInPath().path, real.path)
    }

    // MARK: 日期

    func testModifiedAndAddedDates() throws {
        let f = root.appendingPathComponent("dated.txt")
        try Data("x".utf8).write(to: f)
        let past = Date(timeIntervalSinceNow: -86_400 * 3)
        try FileManager.default.setAttributes([.modificationDate: past], ofItemAtPath: f.path)
        let it = try item("dated.txt", in: FileLister.list(root, showHidden: false))
        XCTAssertEqual(it.modified.timeIntervalSince1970, past.timeIntervalSince1970, accuracy: 2, "修改日期读的是 contentModificationDate")
        XCTAssertNotEqual(it.added, .distantPast, "添加日期要读出来")
        XCTAssertEqual(it.added.timeIntervalSinceNow, 0, accuracy: 120, "刚写进目录的文件，添加日期就是现在")
        XCTAssertGreaterThan(it.added, it.modified, "改过修改日期后，添加日期仍是写入时刻，两者不再相等")
    }

    // MARK: 四种目录状态

    func testEmptyFolderIsTrulyEmptyWithoutError() {
        let r = FileLister.listing(root, showHidden: false)
        XCTAssertNil(r.error)
        XCTAssertTrue(r.items.isEmpty)
    }

    func testMissingFolderIsNotFound() {
        let r = FileLister.listing(root.appendingPathComponent("不存在的目录"), showHidden: false)
        XCTAssertEqual(r.error, .notFound)
        XCTAssertTrue(r.items.isEmpty)
    }

    func testUnreadableFolderIsPermissionDenied() throws {
        try XCTSkipIf(getuid() == 0, "root 不受权限位限制")
        let locked = root.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: locked.appendingPathComponent("inside.txt"))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        let r = FileLister.listing(locked, showHidden: false)
        XCTAssertEqual(r.error, .permissionDenied, "无权限不能被当成「空文件夹」")
        XCTAssertTrue(r.items.isEmpty)
        XCTAssertFalse(r.error?.shouldFallBack ?? true, "无权限不回退，要给出授权入口")
    }

    func testMissingVolumeIsVolumeUnavailable() {
        let r = FileLister.listing(URL(fileURLWithPath: "/Volumes/__fw_no_such_volume__/sub/dir"), showHidden: false)
        XCTAssertEqual(r.error, .volumeUnavailable, "卷根都不存在 = 卷被推出，不是文件夹被删")
        XCTAssertTrue(r.error?.shouldFallBack ?? false)
    }

    func testClassifyByErrnoAndCocoaCode() {
        let folder = URL(fileURLWithPath: "/Users/nobody/x")
        func posix(_ e: Int32) -> NSError { NSError(domain: NSPOSIXErrorDomain, code: Int(e)) }
        XCTAssertEqual(FileLister.classify(posix(EACCES), folder: folder), .permissionDenied)
        XCTAssertEqual(FileLister.classify(posix(EPERM), folder: folder), .permissionDenied, "系统隐私（TCC）拦截是 EPERM")
        XCTAssertEqual(FileLister.classify(posix(ENOENT), folder: folder), .notFound)
        XCTAssertEqual(FileLister.classify(posix(ENOTDIR), folder: folder), .notFound)
        // 网络卷抖一下、磁盘偶发 I/O 错误是暂时的：不能当成「不存在」去回退（复审 #6）
        for e in [EIO, ETIMEDOUT, ESTALE, EHOSTDOWN, EHOSTUNREACH, ENOTCONN, ENETDOWN, ENETUNREACH, ECONNRESET] {
            XCTAssertEqual(FileLister.classify(posix(e), folder: folder), .temporarilyUnavailable, "errno \(e) 是暂时性错误")
        }
        XCTAssertFalse(DirectoryListError.temporarilyUnavailable.shouldFallBack, "暂时性错误留在原地")
        XCTAssertEqual(FileLister.classify(posix(ENXIO), folder: folder), .volumeUnavailable, "设备没了才算卷不可用")
        XCTAssertEqual(FileLister.classify(posix(ENODEV), folder: folder), .volumeUnavailable)
        let cocoaNoPerm = NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileReadNoPermission.rawValue)
        XCTAssertEqual(FileLister.classify(cocoaNoPerm, folder: folder), .permissionDenied)
        // Cocoa 错误把 POSIX 码放在 underlying 里
        let wrapped = NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileReadUnknown.rawValue, userInfo: [NSUnderlyingErrorKey: posix(EPERM)])
        XCTAssertEqual(FileLister.classify(wrapped, folder: folder), .permissionDenied)
        // /Volumes/<卷>/… 下 ENOENT：卷根还在 = 只是文件夹没了；卷根没了 = 卷被推出
        let onVolume = URL(fileURLWithPath: "/Volumes/USB/a/b")
        XCTAssertEqual(FileLister.classify(posix(ENOENT), folder: onVolume, volumeRootExists: { _ in true }), .notFound)
        XCTAssertEqual(FileLister.classify(posix(ENOENT), folder: onVolume, volumeRootExists: { _ in false }), .volumeUnavailable)
        // 暂时性错误：卷根还在 = 还是暂时的；卷根没了 = 已经卸载
        XCTAssertEqual(FileLister.classify(posix(ETIMEDOUT), folder: onVolume, volumeRootExists: { _ in true }), .temporarilyUnavailable)
        XCTAssertEqual(FileLister.classify(posix(ETIMEDOUT), folder: onVolume, volumeRootExists: { _ in false }), .volumeUnavailable)
        if case .other = FileLister.classify(NSError(domain: "x", code: 1), folder: folder) {} else { XCTFail("未知错误应归入 other") }
    }

    func testNearestExistingAncestor() throws {
        let deep = root.appendingPathComponent("a/b/c/d", isDirectory: true)
        XCTAssertEqual(FileLister.nearestExistingAncestor(of: deep).path, root.path, "只有 root 存在")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("a/b"), withIntermediateDirectories: true)
        XCTAssertEqual(FileLister.nearestExistingAncestor(of: deep).path, root.appendingPathComponent("a/b").path)
        // 文件不能当落点
        try Data("x".utf8).write(to: root.appendingPathComponent("a/b/c"))
        XCTAssertEqual(FileLister.nearestExistingAncestor(of: deep).path, root.appendingPathComponent("a/b").path)
        XCTAssertEqual(FileLister.nearestExistingAncestor(of: URL(fileURLWithPath: "/Volumes/__fw_no_such_volume__/x")).path, "/Volumes")
    }

    func testCancelledListingStopsEarly() throws {
        for i in 0..<600 { try Data("x".utf8).write(to: root.appendingPathComponent("f\(i).txt")) }
        let r = FileLister.listing(root, showHidden: false, isCancelled: { true })
        XCTAssertLessThan(r.items.count, 600, "过期的列举要尽早放弃，不把整个目录读完")
    }
}
