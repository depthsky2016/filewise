import XCTest
@testable import Guiwei

// P1-1 回归测试：consumePendingCrash(at:) 是 reportPendingCrashIfAny() 的可测试核心——
// 读取标记文件内容并删除文件，路径可注入，不触碰真实 Application Support 目录。
final class CrashMarkerTests: XCTestCase {
    private var tempDir: URL!
    private var markerPath: String!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FilewiseCrashMarkerTests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        markerPath = tempDir.appendingPathComponent("crash-marker").path
    }

    override func tearDownWithError() throws {
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
    }

    func testConsumePendingCrashReadsContentAndClearsFile() throws {
        try "SIGSEGV".write(toFile: markerPath, atomically: true, encoding: .utf8)

        let first = CrashMarker.consumePendingCrash(at: markerPath)
        XCTAssertEqual(first, "SIGSEGV")
        XCTAssertFalse(FileManager.default.fileExists(atPath: markerPath), "标记文件应在读取后被清除")

        let second = CrashMarker.consumePendingCrash(at: markerPath)
        XCTAssertNil(second, "文件已被清除，再次读取应返回 nil")
    }

    func testConsumePendingCrashReturnsNilWhenFileMissing() {
        XCTAssertNil(CrashMarker.consumePendingCrash(at: markerPath))
    }

    // F2 回归（2026-09-24）：唯一一条真实上报过的 client_crash 记录，extra 是
    // "SIGSEGVSIGSEGV" —— 原来的写入用 write()，落盘位置跟随 fd 当前偏移量；一次崩溃里
    // 同一个信号完全可能投递给不止一个线程，handler 被调用不止一次时，旧实现会把新内容
    // 追加在旧内容后面。这里直接模拟"同一个信号处理器被调用两次"（不真的发信号，
    // 那样会杀掉测试进程），断言 writeMarker 的落盘位置恒为文件开头，不会累积。
    func testWriteMarkerOverwritesInsteadOfAppendingOnRepeatedCalls() throws {
        let path = tempDir.appendingPathComponent("write-marker").path
        let fd = open(path, O_RDWR | O_CREAT | O_TRUNC, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }

        let name = Array("SIGSEGV".utf8)
        name.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            CrashMarker.writeMarker(fd: fd, base, buf.count)
            CrashMarker.writeMarker(fd: fd, base, buf.count)   // 模拟第二个线程也命中了同一个信号
        }

        let content = String(data: FileManager.default.contents(atPath: path) ?? Data(), encoding: .utf8)
        XCTAssertEqual(content, "SIGSEGV", "重复调用必须覆盖而不是把内容累积追加")
    }

    // 先写一个较长的名字，再写一个较短的：不能在文件尾留下旧内容的残留字节
    //（比如先 SIGSEGV 后 SIGFPE 不能变成 "SIGFPEV"）。
    func testWriteMarkerLeavesNoTrailingGarbageWhenFollowupIsShorter() throws {
        let path = tempDir.appendingPathComponent("write-marker-shrink").path
        let fd = open(path, O_RDWR | O_CREAT | O_TRUNC, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }

        let longer = Array("SIGSEGV".utf8)   // 7 字节
        let shorter = Array("SIGFPE".utf8)   // 6 字节
        longer.withUnsafeBufferPointer { buf in CrashMarker.writeMarker(fd: fd, buf.baseAddress!, buf.count) }
        shorter.withUnsafeBufferPointer { buf in CrashMarker.writeMarker(fd: fd, buf.baseAddress!, buf.count) }

        let content = String(data: FileManager.default.contents(atPath: path) ?? Data(), encoding: .utf8)
        XCTAssertEqual(content, "SIGFPE")
    }

    // MARK: 2026-11-02 回溯归档 + 哨兵

    private let sampleTrace = """
    0   Guiwei                              0x0000000104a1b2c4 $s6Guiwei11CrashMarkerO17handleFatalSignal33_ABCLLyys5Int32VcvpfiAEcfU_ + 40
    1   libsystem_platform.dylib            0x000000018c1f0a24 _sigtramp + 56
    2   Guiwei                              0x0000000104b0c0d8 $s6Guiwei12BrowserStateC6locate_2inySayAA3URLVG_AGtF + 212
    3   SwiftUI                             0x00000001c0000000 something + 1
    """

    func testTopSlugPicksFirstAppFrameAndFitsBudget() {
        let top = CrashMarker.topSlug(signal: "SIGSEGV", trace: sampleTrace)
        XCTAssertEqual(top, "SIGSEGV-12BrowserStateC6locate_2")
        XCTAssertLessThanOrEqual(top.count, 32)
        XCTAssertNil(top.unicodeScalars.first { !($0.properties.isAlphabetic || $0.properties.numericType != nil || $0 == "_" || $0 == "-") })
    }

    func testTopSlugFallsBackToImageWhenNoAppFrame() {
        let trace = """
        0   Guiwei                              0x0000000104a1b2c4 $s6Guiwei11CrashMarkerO17handleFatalSignal + 40
        1   libsystem_platform.dylib            0x000000018c1f0a24 _sigtramp + 56
        2   llama                               0x0000000110000000 ggml_metal_graph_compute + 1024
        """
        XCTAssertEqual(CrashMarker.topSlug(signal: "SIGABRT", trace: trace), "SIGABRT-llama")
        XCTAssertEqual(CrashMarker.topSlug(signal: "SIGABRT", trace: ""), "SIGABRT")
    }

    func testConsumePendingArchivesTraceAndClearsEverything() throws {
        let trace = tempDir.appendingPathComponent("crash-backtrace").path
        let sentinel = tempDir.appendingPathComponent("running").path
        let logs = tempDir.appendingPathComponent("crash-logs", isDirectory: true)
        try "SIGSEGV".write(toFile: markerPath, atomically: true, encoding: .utf8)
        try sampleTrace.write(toFile: trace, atomically: true, encoding: .utf8)
        try "running".write(toFile: sentinel, atomically: true, encoding: .utf8)

        let r = CrashMarker.consumePending(markerPath: markerPath, tracePath: trace, sentinelPath: sentinel, logsDir: logs)
        XCTAssertEqual(r?.top, "SIGSEGV-12BrowserStateC6locate_2")
        let file = try XCTUnwrap(r?.logFile)
        let body = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(body.hasPrefix("signal: SIGSEGV\n"))
        XCTAssertTrue(body.contains("BrowserStateC6locate"), "回溯原文应归档")
        for p in [markerPath!, trace, sentinel] { XCTAssertFalse(FileManager.default.fileExists(atPath: p), p) }
        XCTAssertNil(CrashMarker.consumePending(markerPath: markerPath, tracePath: trace, sentinelPath: sentinel, logsDir: logs), "第二次什么都没有")
    }

    func testConsumePendingUncleanExitOnlyLogsLocally() throws {
        let trace = tempDir.appendingPathComponent("crash-backtrace").path
        let sentinel = tempDir.appendingPathComponent("running").path
        let logs = tempDir.appendingPathComponent("crash-logs", isDirectory: true)
        try "running".write(toFile: sentinel, atomically: true, encoding: .utf8)
        let r = try XCTUnwrap(CrashMarker.consumePending(markerPath: markerPath, tracePath: trace, sentinelPath: sentinel, logsDir: logs))
        XCTAssertNil(r.top, "没有信号标记：不发遥测")
        XCTAssertNil(r.logFile)
        let note = try String(contentsOf: logs.appendingPathComponent("unclean-exits.log"), encoding: .utf8)
        XCTAssertTrue(note.contains("unclean exit"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sentinel))
    }

    func testPruneKeepsLatestFive() throws {
        let logs = tempDir.appendingPathComponent("crash-logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        for i in 1...7 { try "x".write(to: logs.appendingPathComponent(String(format: "20261102-%06d-SIGSEGV.txt", i)), atomically: true, encoding: .utf8) }
        try "x".write(to: logs.appendingPathComponent("unclean-exits.log"), atomically: true, encoding: .utf8)
        CrashMarker.prune(logs, keep: 5)
        let left = try FileManager.default.contentsOfDirectory(atPath: logs.path).sorted()
        XCTAssertEqual(left, ["20261102-000003-SIGSEGV.txt", "20261102-000004-SIGSEGV.txt", "20261102-000005-SIGSEGV.txt",
                              "20261102-000006-SIGSEGV.txt", "20261102-000007-SIGSEGV.txt", "unclean-exits.log"])
    }
}
