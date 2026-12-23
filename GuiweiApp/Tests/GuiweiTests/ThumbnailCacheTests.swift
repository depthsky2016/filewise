import XCTest
import AppKit
@testable import Guiwei

// v0.7.4 F11：缩略图缓存改 NSCache（有界）+ 同键并发去重。生成器注入替身，不碰 QuickLook。
final class ThumbnailCacheTests: XCTestCase {

    /// 线程安全的调用计数（生成器跑在并发上下文里）
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var counts: [String: Int] = [:]
        func hit(_ key: String) { lock.lock(); counts[key, default: 0] += 1; lock.unlock() }
        func count(_ key: String) -> Int { lock.lock(); defer { lock.unlock() }; return counts[key, default: 0] }
        var total: Int { lock.lock(); defer { lock.unlock() }; return counts.values.reduce(0, +) }
    }

    /// 造一张指定像素尺寸的位图图片（NSBitmapImageRep，pixelsWide/High 可读）
    private static func bitmapImage(pixels: Int) -> NSImage {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        let image = NSImage(size: NSSize(width: pixels, height: pixels))
        image.addRepresentation(rep)
        return image
    }

    private func file(_ n: Int) -> URL { URL(fileURLWithPath: "/tmp/fw-thumb-test/file\(n).png") }

    // MARK: 成本

    func testCostIsPixelsTimesFourBytes() {
        XCTAssertEqual(ThumbnailCache.cost(of: Self.bitmapImage(pixels: 100)), 100 * 100 * 4)
        XCTAssertEqual(ThumbnailCache.cost(of: Self.bitmapImage(pixels: 264)), 264 * 264 * 4, "Retina 缩略图按像素算，不按点算")
    }

    func testCostFallsBackToPointSizeForRepresentationlessImage() {
        let image = NSImage(size: NSSize(width: 10, height: 20))
        XCTAssertEqual(ThumbnailCache.cost(of: image), 10 * 20 * 4)
        XCTAssertGreaterThanOrEqual(ThumbnailCache.cost(of: NSImage(size: .zero)), 1, "成本至少为 1，免得 NSCache 当成「无成本」")
    }

    // MARK: 命中

    func testSecondRequestHitsCache() async {
        let counter = Counter()
        let cache = ThumbnailCache(generate: { url, _, _ in counter.hit(url.path); return Self.bitmapImage(pixels: 8) })
        let a = await cache.thumbnail(file(1), size: 64, scale: 2)
        let b = await cache.thumbnail(file(1), size: 64, scale: 2)
        XCTAssertNotNil(a)
        XCTAssertTrue(a === b, "第二次应命中缓存、返回同一个对象")
        XCTAssertEqual(counter.count(file(1).path), 1)
    }

    func testKeyChangesWhenFileIsModified() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("fw-thumbkey-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("one".utf8).write(to: url)
        let first = ThumbnailCache.cacheKey(url, size: 64)
        XCTAssertEqual(first, ThumbnailCache.cacheKey(url, size: 64), "没改过：键稳定")
        try Data("three".utf8).write(to: url)
        XCTAssertNotEqual(first, ThumbnailCache.cacheKey(url, size: 64), "内容改了（字节数或修改时间变了）：换键，不再给旧图")
    }

    func testDifferentSizeIsDifferentKey() async {
        let counter = Counter()
        let cache = ThumbnailCache(generate: { url, size, _ in counter.hit("\(url.path)|\(Int(size))"); return Self.bitmapImage(pixels: 8) })
        _ = await cache.thumbnail(file(1), size: 64, scale: 2)
        _ = await cache.thumbnail(file(1), size: 132, scale: 2)
        XCTAssertEqual(counter.total, 2, "同一文件不同尺寸（列表 24 / 详情 132）各生成一次")
    }

    func testFailureIsNotCached() async {
        let counter = Counter()
        let cache = ThumbnailCache(generate: { url, _, _ in counter.hit(url.path); return nil })
        let a = await cache.thumbnail(file(1), size: 64, scale: 2)
        let b = await cache.thumbnail(file(1), size: 64, scale: 2)
        XCTAssertNil(a); XCTAssertNil(b)
        XCTAssertEqual(counter.count(file(1).path), 2, "生成失败（nil）不进缓存，下次还会重试")
    }

    // MARK: 同键并发去重

    func testConcurrentRequestsForSameKeyGenerateOnce() async {
        let counter = Counter()
        let cache = ThumbnailCache(generate: { url, _, _ in
            counter.hit(url.path)
            try? await Task.sleep(nanoseconds: 80_000_000)   // 拉长生成窗口，让所有请求都撞在「生成中」
            return Self.bitmapImage(pixels: 8)
        })
        let target = file(7)
        let results = await withTaskGroup(of: NSImage?.self, returning: [NSImage?].self) { group in
            for _ in 0..<12 { group.addTask { await cache.thumbnail(target, size: 64, scale: 2) } }
            var out: [NSImage?] = []
            for await r in group { out.append(r) }
            return out
        }
        XCTAssertEqual(results.count, 12)
        XCTAssertEqual(counter.count(target.path), 1, "12 个并发请求同一个键，只该生成 1 次")
        let first = results[0]
        XCTAssertNotNil(first)
        XCTAssertTrue(results.allSatisfy { $0 === first }, "所有等待者拿到的是同一张图")
    }

    func testConcurrentRequestsForDifferentKeysRunIndependently() async {
        let counter = Counter()
        let cache = ThumbnailCache(generate: { url, _, _ in
            counter.hit(url.path)
            try? await Task.sleep(nanoseconds: 30_000_000)
            return Self.bitmapImage(pixels: 8)
        })
        await withTaskGroup(of: Void.self) { group in
            for n in 0..<6 { group.addTask { _ = await cache.thumbnail(self.file(n), size: 64, scale: 2) } }
        }
        XCTAssertEqual(counter.total, 6)
        for n in 0..<6 { XCTAssertEqual(counter.count(file(n).path), 1) }
    }

    func testInFlightClearedAfterCompletionSoEvictedKeyRegenerates() async {
        // 生成完成后 inFlight 必须清掉：否则后面同键请求会拿到过期的 task 而不是重新生成
        let counter = Counter()
        let cache = ThumbnailCache(countLimit: 1, generate: { url, _, _ in counter.hit(url.path); return Self.bitmapImage(pixels: 8) })
        _ = await cache.thumbnail(file(1), size: 64, scale: 2)
        _ = await cache.thumbnail(file(2), size: 64, scale: 2)   // 挤掉 file1（countLimit = 1）
        _ = await cache.thumbnail(file(1), size: 64, scale: 2)
        XCTAssertEqual(counter.count(file(1).path), 2, "被挤出后再请求要重新生成")
    }

    // MARK: 淘汰

    func testCountLimitEvictsOldEntries() async {
        let counter = Counter()
        let limit = 5
        let cache = ThumbnailCache(countLimit: limit, generate: { url, _, _ in counter.hit(url.path); return Self.bitmapImage(pixels: 8) })
        let total = 40
        for n in 0..<total { _ = await cache.thumbnail(file(n), size: 64, scale: 2) }
        XCTAssertEqual(counter.total, total)
        // 再扫一遍：仍在缓存里的不会重新生成，被淘汰的会。NSCache 不保证精确淘汰顺序，只断言「上限有效」。
        for n in 0..<total { _ = await cache.thumbnail(file(n), size: 64, scale: 2) }
        let regenerated = counter.total - total
        XCTAssertGreaterThanOrEqual(regenerated, total - limit - 1, "常驻数量不能明显超过 countLimit（重新生成 \(regenerated) / \(total)）")
    }

    func testTotalCostLimitEvictsByCost() async {
        let counter = Counter()
        // 每张 64×64×4 = 16,384 字节；总成本上限 50,000 字节 → 常驻不该超过 3 张
        let cache = ThumbnailCache(countLimit: 1000, totalCostLimit: 50_000,
                                   generate: { url, _, _ in counter.hit(url.path); return Self.bitmapImage(pixels: 64) })
        let total = 30
        for n in 0..<total { _ = await cache.thumbnail(file(n), size: 64, scale: 2) }
        for n in 0..<total { _ = await cache.thumbnail(file(n), size: 64, scale: 2) }
        let regenerated = counter.total - total
        XCTAssertGreaterThanOrEqual(regenerated, total - 3 - 2, "总成本上限必须生效（重新生成 \(regenerated) / \(total)）")
    }

    func testProductionDefaultsKeepFourHundredSmallThumbnails() async {
        // 方案 F11：countLimit≈400、totalCostLimit≈64 MB。默认构造下 400 张小图应基本全部常驻，不被误淘汰。
        let counter = Counter()
        let cache = ThumbnailCache(generate: { url, _, _ in counter.hit(url.path); return Self.bitmapImage(pixels: 8) })
        for n in 0..<400 { _ = await cache.thumbnail(file(n), size: 64, scale: 2) }
        for n in 0..<400 { _ = await cache.thumbnail(file(n), size: 64, scale: 2) }
        XCTAssertLessThanOrEqual(counter.total - 400, 4, "默认上限下 400 张小图应基本全部常驻（重新生成 \(counter.total - 400)）")
    }

    // MARK: 生产生成器冒烟（真 QuickLook，不注入替身）

    func testQuickLookGeneratorStillProducesThumbnailAndCostsItProperly() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ThumbnailCacheTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 400, pixelsHigh: 300, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        let url = dir.appendingPathComponent("probe.png")
        try png.write(to: url)
        let cache = ThumbnailCache()
        guard let image = await cache.thumbnail(url, size: 64, scale: 2) else {
            throw XCTSkip("本环境 QuickLook 缩略图服务不可用（无图形会话），跳过生产生成器冒烟")
        }
        XCTAssertGreaterThan(ThumbnailCache.cost(of: image), 0)
        let again = await cache.thumbnail(url, size: 64, scale: 2)
        XCTAssertTrue(image === again, "真实生成器的结果同样进缓存")
    }
}
