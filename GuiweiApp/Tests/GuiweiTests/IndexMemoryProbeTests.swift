import XCTest
import Darwin
@testable import Guiwei

/// 手动测量：FW_MEM_LIST 指向一份「每行一个文件路径」的清单，只读这些文件、写进临时库，打印内存走势。
/// FW_MEM_SECONDS 限时（默认 45 秒），FW_MEM_IDLE 收尾后再静置多少秒看能不能回落。
final class IndexMemoryProbeTests: XCTestCase {
    static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        _ = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) } }
        return Double(info.phys_footprint) / 1_048_576
    }

    func testIndexListPeakMemory() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let list = env["FW_MEM_LIST"] else { throw XCTSkip("手动测量用") }
        let tag = env["FW_MEM_TAG"] ?? "-"
        let limit = Double(env["FW_MEM_SECONDS"] ?? "") ?? 45
        let idle = Double(env["FW_MEM_IDLE"] ?? "") ?? 5
        let paths = try String(contentsOfFile: list, encoding: .utf8).split(separator: "\n").map(String.init)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fw-mem-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = try ContentIndexDatabase(url: dir.appendingPathComponent("i.sqlite"))
        let before = Self.footprintMB()
        final class Peak: @unchecked Sendable { var v = 0.0; var file = 0.0; var stop = false }
        let peak = Peak()
        let sampler = Thread { while !peak.stop { let f = Self.footprintMB(); peak.v = max(peak.v, f); peak.file = max(peak.file, f); usleep(20_000) } }
        sampler.start()
        let start = Date()
        var budget = 0, n = 0, nextLog = 5.0
        for path in paths {
            let t = Date().timeIntervalSince(start)
            if t > limit { break }
            if t > nextLog { nextLog += 5; print(String(format: "MEM %@ t=%.0f n=%d now=%.0f peak=%.0f", tag, t, n, Self.footprintMB(), peak.v)) }
            let url = URL(fileURLWithPath: path)
            let values = try? url.resourceValues(forKeys: ContentIndexScanner.resourceKeys)
            guard values != nil else { continue }
            let file = IndexedFile(url: url, size: ContentIndexScanner.size(of: values), modified: values?.contentModificationDate ?? .distantPast)
            // 和 App 一样每个文件之间真正挂起一次（App 里是回主线程报进度），这样量到的是单个文件自己的峰值
            if env["FW_MEM_YIELD"] == "1" { try? await Task.sleep(for: .milliseconds(1)) }
            let floor = Self.footprintMB(), t0 = Date()
            peak.file = floor
            _ = try? await ContentIndexPipeline.indexIfNeeded(file, db: db, extractBudget: &budget)
            if peak.file - floor > 80 {
                print(String(format: "MEM-FILE %@ +%.0f (now %.0f) %.1fs %.1fMB %@", tag, peak.file - floor, Self.footprintMB(), Date().timeIntervalSince(t0), Double(file.size) / 1e6, path))
            }
            n += 1
        }
        let end = Self.footprintMB(), secs = Date().timeIntervalSince(start)
        try await Task.sleep(for: .seconds(idle))
        peak.stop = true
        print(String(format: "MEM-DONE %@ files=%d secs=%.1f before=%.0f peak=%.0f end=%.0f idle%.0fs=%.0f", tag, n, secs, before, peak.v, end, idle, Self.footprintMB()))
        if let hold = Double(env["FW_MEM_HOLD"] ?? "") { print("MEM-HOLD pid=\(getpid())"); fflush(stdout); try await Task.sleep(for: .seconds(hold)) }
    }

    /// 手动测量：FW_MEM_PRUNE_DB 指向真实索引库的副本，走一遍收尾清理的逐行判断。
    /// 默认只判断不删行；FW_MEM_PRUNE_DELETE=1 真删（只许对副本用），看升级后第一次大清理的耗时和内存。
    func testPruneCheckPeakMemory() async throws {
        guard let path = ProcessInfo.processInfo.environment["FW_MEM_PRUNE_DB"] else { throw XCTSkip("手动测量用") }
        let db = try ContentIndexDatabase(url: URL(fileURLWithPath: path))
        let reallyDelete = ProcessInfo.processInfo.environment["FW_MEM_PRUNE_DELETE"] == "1"
        if reallyDelete, path.contains("/Application Support/Filewise/") { return XCTFail("不许对正式索引库真删") }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        final class Box: @unchecked Sendable { var n = 0; var stale = 0; var peak = 0.0; var stop = false }
        let box = Box(), before = Self.footprintMB(), start = Date()
        let sampler = Thread { while !box.stop { box.peak = max(box.peak, Self.footprintMB()); usleep(20_000) } }
        sampler.start()
        defer { box.stop = true }
        let probe = Task.detached(priority: .userInitiated) { () -> (Int, Double) in
            var n = 0, worst = 0.0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                let t = Date()
                guard (try? await db.search("filewise", limit: 100)) != nil else { continue }
                n += 1; worst = max(worst, Date().timeIntervalSince(t))
            }
            return (n, worst)
        }
        try await db.prune(roots: [home + "/Downloads", home + "/Desktop"], isStale: {
            let stale = ContentIndexScanner.isStale($0, excluding: [])
            if stale { box.stale += 1 }
            box.n += 1
            return stale && reallyDelete
        })
        print(String(format: "MEM-PRUNE rows=%d stale=%d secs=%.1f before=%.0f peak=%.0f", box.n, box.stale, Date().timeIntervalSince(start), before, box.peak))
        probe.cancel()
        let (searches, worst) = await probe.value
        print(String(format: "MEM-PRUNE searches=%d worst=%.2fs", searches, worst))
        if reallyDelete { print("MEM-PRUNE left=\(try await db.count())") }
    }

    /// 手动核对：把清单里每个文件的抽取结果（来源、长度、指纹）写到 FW_MEM_DUMP，改抽取代码前后各跑一次再 diff。
    func testDumpExtractionFingerprints() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let list = env["FW_MEM_LIST"], let out = env["FW_MEM_DUMP"] else { throw XCTSkip("手动核对用") }
        var lines: [String] = []
        for path in try String(contentsOfFile: list, encoding: .utf8).split(separator: "\n").map(String.init) {
            let r = await Extractor.extractForIndex(URL(fileURLWithPath: path))
            var hash: UInt64 = 14_695_981_039_346_656_037
            for byte in r.text.utf8 { hash = (hash ^ UInt64(byte)) &* 1_099_511_628_211 }
            lines.append("\(r.source) \(r.text.utf8.count) \(hash) \(path)")
        }
        try lines.joined(separator: "\n").write(toFile: out, atomically: true, encoding: .utf8)
    }
}
