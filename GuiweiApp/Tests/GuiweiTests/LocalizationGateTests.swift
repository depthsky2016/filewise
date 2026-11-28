import XCTest

// 把多语言闸接进 `swift test`。
// 复审指出：闸只长在 build.sh 里，日常 `swift build` / `swift test` 根本不跑它 ——
// 将来谁重新引入一个裸中文字面量或写错占位符，测试照样全绿、没有任何信号，
// 直到有人想起来手动跑一次。能被忘记的闸不算闸。
final class LocalizationGateTests: XCTestCase {

    func testLocalizationGatePasses() throws {
        let pkgRoot = URL(fileURLWithPath: #filePath)      // …/Tests/GuiweiTests/本文件
            .deletingLastPathComponent()                   // …/Tests/GuiweiTests
            .deletingLastPathComponent()                   // …/Tests
            .deletingLastPathComponent()                   // …/GuiweiApp
        let script = pkgRoot.appendingPathComponent("Localization/loc.py")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: script.path),
                          "找不到 \(script.path)（源码树外运行，跳过）")

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        proc.arguments = ["python3", script.path, "check"]
        proc.currentDirectoryURL = pkgRoot
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        try proc.run()
        // 先读干管道再等退出，否则输出超过管道缓冲会互锁
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        proc.waitUntilExit()

        XCTAssertEqual(proc.terminationStatus, 0, "多语言闸未通过：\n\(out)")
    }
}
