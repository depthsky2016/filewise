import XCTest
@testable import Guiwei

/// 孤儿旧模型清理：一律在临时目录里跑，绝不碰真实的 ~/Library/Application Support/Filewise。
final class LegacyModelCleanupTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("FilewiseCleanupTests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let dir { try? FileManager.default.removeItem(at: dir) }
    }

    private func put(_ name: String, bytes: Int = 16) throws {
        try Data(repeating: 1, count: bytes).write(to: dir.appendingPathComponent(name))
    }

    /// 稀疏文件：长度对得上 3B，却不占磁盘。
    private func putSparse(_ name: String, length: Int64) throws {
        let url = dir.appendingPathComponent(name)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(length))
        try handle.close()
    }

    private func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path) }

    func testLiteralNamesStayInSyncWithLocalLLM() {
        XCTAssertEqual(LegacyModelCleanup.orphanNames[0], LocalLLM.modelFilename)
        XCTAssertEqual(LegacyModelCleanup.orphanNames[1], LocalLLM.downloaded05B.lastPathComponent)
        XCTAssertEqual(LegacyModelCleanup.legacy3BName, LocalLLM.downloaded3B.lastPathComponent)
        XCTAssertEqual(LegacyModelCleanup.defaultName, LocalLLM.defaultModelFilename)
        XCTAssertEqual(LegacyModelCleanup.defaultName, LocalLLM.downloadedDefault.lastPathComponent)
        XCTAssertEqual(ModelDownload.Spec.defaultModel.targetPath, LocalLLM.downloadedDefault.path)
        XCTAssertEqual(LegacyModelCleanup.orphanNames.count, 2, "只有这两个精确文件名")
        XCTAssertEqual(ModelDownload.Spec.defaultModel.sha256, "00fe7986ff5f6b463e62455821146049db6f9313603938a70800d1fb69ef11a4")
        XCTAssertEqual(LegacyModelCleanup.defaultBytes, 2_740_937_888)
        XCTAssertGreaterThan(ModelDownload.Spec.defaultModel.needBytes, LegacyModelCleanup.defaultBytes + 400_000_000, "磁盘预检要留下载临时区 + 落地峰值余量")
        XCTAssertTrue(ModelDownload.Spec.defaultModel.urls.allSatisfy { $0.hasSuffix("/" + LegacyModelCleanup.defaultName) })
    }

    func testRemovesExactlyTheTwoOrphansAndNothingElse() throws {
        try putSparse(LegacyModelCleanup.legacy3BName, length: LegacyModelCleanup.legacy3BBytes)
        try put("Qwen3-1.7B-Q4_K_M.gguf")
        try put("qwen2.5-0.5b-instruct-q4_k_m.gguf")
        // 负对照：名字相近、同目录的别的文件一个都不许删
        // （不放大小写变体：APFS 默认不区分大小写，qwen3-1.7b-q4_k_m.gguf 和 Qwen3-1.7B-Q4_K_M.gguf 在这类卷上本来就是同一个文件）
        let bystanders = ["Qwen3-1.7B-Q4_K_M.gguf.bak", "Qwen3-1.7B-Q4_K_M.gguf.partial", "Qwen3-1.7B-Q4_K_M-extra.gguf",
                          "qwen2.5-0.5b-instruct-q4_k_m.gguf.meta", "my-own-model.gguf", "notes.txt", ".DS_Store"]
        for name in bystanders { try put(name) }
        try FileManager.default.createDirectory(at: dir.appendingPathComponent(".partial"), withIntermediateDirectories: true)
        try put(".partial/qwen2.5-3b-instruct-q4_k_m.gguf")   // 在途的 3B 半成品

        let ready = LegacyModelCleanup.isReady(modelDir: dir, bundledDefault: nil)
        XCTAssertTrue(ready)
        let removed = LegacyModelCleanup.remove(in: dir, ready: ready)

        XCTAssertEqual(Set(removed), Set(LegacyModelCleanup.orphanNames))
        XCTAssertFalse(exists("Qwen3-1.7B-Q4_K_M.gguf"))
        XCTAssertFalse(exists("qwen2.5-0.5b-instruct-q4_k_m.gguf"))
        XCTAssertTrue(exists(LegacyModelCleanup.legacy3BName), "孤儿清理绝不删 3B 本体（3B 走另一道闸）")
        for name in bystanders { XCTAssertTrue(exists(name), "\(name) 不是孤儿，不能被误删") }
        XCTAssertTrue(exists(".partial/qwen2.5-3b-instruct-q4_k_m.gguf"))
        XCTAssertEqual(LegacyModelCleanup.remove(in: dir, ready: ready), [], "幂等：再跑一次什么都不删")
    }

    func testNothingIsDeletedUntilThe3BIsReady() throws {
        try put("Qwen3-1.7B-Q4_K_M.gguf")
        try put("qwen2.5-0.5b-instruct-q4_k_m.gguf")
        XCTAssertFalse(LegacyModelCleanup.isReady(modelDir: dir, bundledDefault: nil), "没有 3B")
        XCTAssertEqual(LegacyModelCleanup.remove(in: dir, ready: false), [])

        try put(LegacyModelCleanup.legacy3BName, bytes: 1_000)      // 长度不对的「3B」（截断 / 别人放的）
        XCTAssertFalse(LegacyModelCleanup.isReady(modelDir: dir, bundledDefault: nil), "长度不对不算就绪")
        XCTAssertEqual(LegacyModelCleanup.remove(in: dir, ready: LegacyModelCleanup.isReady(modelDir: dir, bundledDefault: nil)), [])
        XCTAssertTrue(exists("Qwen3-1.7B-Q4_K_M.gguf"))
        XCTAssertTrue(exists("qwen2.5-0.5b-instruct-q4_k_m.gguf"))
    }

    func testBundled3BCountsAsReady() throws {
        try put("Qwen3-1.7B-Q4_K_M.gguf")
        let bundled = dir.appendingPathComponent("bundle-3b.gguf")
        try Data("x".utf8).write(to: bundled)
        let ready = LegacyModelCleanup.isReady(modelDir: dir, bundledDefault: bundled)
        XCTAssertTrue(ready)
        XCTAssertEqual(LegacyModelCleanup.remove(in: dir, ready: ready), ["Qwen3-1.7B-Q4_K_M.gguf"])
        XCTAssertFalse(LegacyModelCleanup.isReady(modelDir: dir, bundledDefault: dir.appendingPathComponent("nope.gguf")))
    }

    func testDirectoriesAndSymlinksWithOrphanNamesAreLeftAlone() throws {
        try putSparse(LegacyModelCleanup.legacy3BName, length: LegacyModelCleanup.legacy3BBytes)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("Qwen3-1.7B-Q4_K_M.gguf"), withIntermediateDirectories: true)
        try put("Qwen3-1.7B-Q4_K_M.gguf/inner.txt")
        let target = dir.appendingPathComponent("somewhere-else.gguf")
        try Data("keep".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("qwen2.5-0.5b-instruct-q4_k_m.gguf"), withDestinationURL: target)

        XCTAssertEqual(LegacyModelCleanup.remove(in: dir, ready: true), [])
        XCTAssertTrue(exists("Qwen3-1.7B-Q4_K_M.gguf/inner.txt"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
        XCTAssertNotNil(try? FileManager.default.destinationOfSymbolicLink(atPath: dir.appendingPathComponent("qwen2.5-0.5b-instruct-q4_k_m.gguf").path))
    }

    func testEnvironmentSwitchMakesCleanupANoOp() throws {
        try put("Qwen3-1.7B-Q4_K_M.gguf")
        setenv("FILEWISE_SKIP_MODEL_CLEANUP", "1", 1)
        defer { unsetenv("FILEWISE_SKIP_MODEL_CLEANUP") }
        XCTAssertTrue(LegacyModelCleanup.disabledByEnvironment)
        XCTAssertEqual(LegacyModelCleanup.remove(in: dir, ready: true), [], "开发副本设了开关：即使 3B 就绪也一个文件都不删")
        XCTAssertEqual(LegacyModelCleanup.removeAfterInstall(of: dir.appendingPathComponent(LegacyModelCleanup.defaultName)), [])
        XCTAssertTrue(exists("Qwen3-1.7B-Q4_K_M.gguf"))
        unsetenv("FILEWISE_SKIP_MODEL_CLEANUP")
        XCTAssertFalse(LegacyModelCleanup.disabledByEnvironment)
        XCTAssertEqual(LegacyModelCleanup.remove(in: dir, ready: true), ["Qwen3-1.7B-Q4_K_M.gguf"])
    }

    func testAfterInstallOnlyActsWhenTheInstalledFileIsThe3B() throws {
        try put("Qwen3-1.7B-Q4_K_M.gguf")
        try put("qwen2.5-0.5b-instruct-q4_k_m.gguf")
        // 装好的是别的模型（比如 upgrade17B / base05B 的 Spec）：不清理
        XCTAssertEqual(LegacyModelCleanup.removeAfterInstall(of: dir.appendingPathComponent("Qwen3-1.7B-Q4_K_M.gguf")), [])
        XCTAssertEqual(LegacyModelCleanup.removeAfterInstall(of: dir.appendingPathComponent("qwen2.5-0.5b-instruct-q4_k_m.gguf")), [])
        XCTAssertTrue(exists("Qwen3-1.7B-Q4_K_M.gguf"))
        // 装好的是 3B：清
        XCTAssertEqual(Set(LegacyModelCleanup.removeAfterInstall(of: dir.appendingPathComponent(LegacyModelCleanup.defaultName))),
                       Set(LegacyModelCleanup.orphanNames))
    }

    // MARK: 0.9.0 换模型：先有新再删旧

    func testLegacy3BSurvivesUntilNewModelIsReadyAndProven() throws {
        try putSparse(LegacyModelCleanup.legacy3BName, length: LegacyModelCleanup.legacy3BBytes)
        // 新模型还没下（或下到一半：半成品在 .partial/，不在落点）→ 不删
        try FileManager.default.createDirectory(at: dir.appendingPathComponent(".partial"), withIntermediateDirectories: true)
        try put(".partial/" + LegacyModelCleanup.defaultName)
        var ready = LegacyModelCleanup.isDefaultReady(modelDir: dir, bundledDefault: nil)
        XCTAssertFalse(ready)
        XCTAssertEqual(LegacyModelCleanup.removeSuperseded3B(in: dir, defaultReady: ready, defaultProven: true), [], "新模型不在：旧 3B 是唯一能用的")
        // 落点有个长度不对的新模型（截断 / 别人放的）→ 不算就绪
        try put(LegacyModelCleanup.defaultName, bytes: 1_000)
        ready = LegacyModelCleanup.isDefaultReady(modelDir: dir, bundledDefault: nil)
        XCTAssertFalse(ready)
        XCTAssertEqual(LegacyModelCleanup.removeSuperseded3B(in: dir, defaultReady: ready, defaultProven: true), [])
        // 新模型校验落地、长度对，但还没在本机跑通 → 不删
        try FileManager.default.removeItem(at: dir.appendingPathComponent(LegacyModelCleanup.defaultName))
        try putSparse(LegacyModelCleanup.defaultName, length: LegacyModelCleanup.defaultBytes)
        ready = LegacyModelCleanup.isDefaultReady(modelDir: dir, bundledDefault: nil)
        XCTAssertTrue(ready)
        XCTAssertEqual(LegacyModelCleanup.removeSuperseded3B(in: dir, defaultReady: ready, defaultProven: false), [], "落地了但没跑通过：旧 3B 留着当回退")
        XCTAssertTrue(exists(LegacyModelCleanup.legacy3BName))
        // 就绪 + 跑通 → 只删旧 3B
        XCTAssertEqual(LegacyModelCleanup.removeSuperseded3B(in: dir, defaultReady: ready, defaultProven: true), [LegacyModelCleanup.legacy3BName])
        XCTAssertFalse(exists(LegacyModelCleanup.legacy3BName))
        XCTAssertTrue(exists(LegacyModelCleanup.defaultName), "新模型本体绝不能删")
        XCTAssertTrue(exists(".partial/" + LegacyModelCleanup.defaultName))
        XCTAssertEqual(LegacyModelCleanup.removeSuperseded3B(in: dir, defaultReady: ready, defaultProven: true), [], "幂等")
    }

    func testInstallingNewModelClearsOrphansButNeverTheLegacy3B() throws {
        try putSparse(LegacyModelCleanup.legacy3BName, length: LegacyModelCleanup.legacy3BBytes)
        try put("Qwen3-1.7B-Q4_K_M.gguf")
        let removed = LegacyModelCleanup.removeAfterInstall(of: dir.appendingPathComponent(LegacyModelCleanup.defaultName))
        XCTAssertEqual(removed, ["Qwen3-1.7B-Q4_K_M.gguf"])
        XCTAssertTrue(exists(LegacyModelCleanup.legacy3BName), "刚落地还没跑过：旧 3B 要等首次跑通")
    }

    func testEnvironmentSwitchAlsoProtectsLegacy3B() throws {
        try putSparse(LegacyModelCleanup.legacy3BName, length: LegacyModelCleanup.legacy3BBytes)
        setenv("FILEWISE_SKIP_MODEL_CLEANUP", "1", 1)
        defer { unsetenv("FILEWISE_SKIP_MODEL_CLEANUP") }
        XCTAssertEqual(LegacyModelCleanup.removeSuperseded3B(in: dir, defaultReady: true, defaultProven: true), [])
        XCTAssertTrue(exists(LegacyModelCleanup.legacy3BName))
    }

    func testProvenMarkIsTiedToTheDefaultFilename() {
        let key = LegacyModelCleanup.provenKey
        let saved = UserDefaults.standard.object(forKey: key)
        defer { if let saved { UserDefaults.standard.set(saved, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) } }
        UserDefaults.standard.removeObject(forKey: key)
        XCTAssertFalse(LegacyModelCleanup.defaultProven)
        UserDefaults.standard.set("some-older-model.gguf", forKey: key)
        XCTAssertFalse(LegacyModelCleanup.defaultProven, "记的是别的模型：以后再换模型自动作废")
        LegacyModelCleanup.markDefaultProven()
        XCTAssertTrue(LegacyModelCleanup.defaultProven)
    }
}
