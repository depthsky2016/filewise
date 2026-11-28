import XCTest
@testable import Guiwei

// 侧栏：落点判定、后台缓存快照、收藏「不存在」判定（C 线）。
@MainActor
final class SidebarModelTests: XCTestCase {
    var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("SidebarModelTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func mkdir(_ rel: String) throws -> URL {
        let u = root.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    // MARK: 落点判定

    func testDropZoneOnlyFavoriteRowsHaveGaps() {
        let h = SidebarMetrics.rowHeight
        // 非收藏行（最近 / 云盘 / 位置）：哪里都是「移入」
        for y in [CGFloat(1), h / 2, h - 1] {
            XCTAssertEqual(sidebarDropZone(y: y, height: h, isFavoriteRow: false, foldersOnly: true, reordering: false), .into)
        }
        // 收藏行 + 拖的是文件夹：上沿 = 插到它前面，下沿 = 插到它后面，中间 = 移入
        XCTAssertEqual(sidebarDropZone(y: 1, height: h, isFavoriteRow: true, foldersOnly: true, reordering: false), .before)
        XCTAssertEqual(sidebarDropZone(y: h / 2, height: h, isFavoriteRow: true, foldersOnly: true, reordering: false), .into)
        XCTAssertEqual(sidebarDropZone(y: h - 1, height: h, isFavoriteRow: true, foldersOnly: true, reordering: false), .after)
    }

    func testDropZoneFilesAlwaysMoveInto() {
        let h = SidebarMetrics.rowHeight
        for y in [CGFloat(0), h / 2, h] {
            XCTAssertEqual(sidebarDropZone(y: y, height: h, isFavoriteRow: true, foldersOnly: false, reordering: false), .into, "拖的是文件：不能加收藏，只能移入")
        }
    }

    func testDropZoneReorderingNeverMovesRealFolders() {
        let h = SidebarMetrics.rowHeight
        // 拖动排序（被拖的全是收藏）：整行一分为二，绝不出现「移入」——否则手一偏就把真实文件夹物理移进别的收藏夹
        for y in stride(from: CGFloat(0), through: h, by: 1) {
            let z = sidebarDropZone(y: y, height: h, isFavoriteRow: true, foldersOnly: true, reordering: true)
            XCTAssertNotEqual(z, .into)
            XCTAssertEqual(z, y < h / 2 ? .before : .after)
        }
    }

    // MARK: 后台快照

    func testSnapshotBuild() throws {
        let home = try mkdir("home")
        let docs = try mkdir("home/Documents")
        let recentA = try mkdir("home/RecentA")
        let recentB = try mkdir("home/RecentB")
        _ = try mkdir("home/Library/CloudStorage/Dropbox")
        _ = try mkdir("home/Library/CloudStorage/OneDrive-个人")
        _ = try mkdir("home/Library/CloudStorage/iCloud Drive")
        try Data("x".utf8).write(to: home.appendingPathComponent("Library/CloudStorage/stray.txt"))
        _ = try mkdir("home/Library/Mobile Documents/com~apple~CloudDocs")

        let snap = SidebarSnapshot.build(
            favorites: [docs.path, home.appendingPathComponent("Gone").path],
            rankedRecents: [recentA.path, home.appendingPathComponent("GoneRecent").path, recentB.path, docs.path],
            volumes: [], home: home, recentLimit: 2)
        XCTAssertEqual(snap.existingFavorites, [docs.path], "不存在的收藏不在集合里")
        XCTAssertEqual(snap.recents.map { $0.lastPathComponent }, ["RecentA", "RecentB"], "跳过不存在的，按序取够 limit 个")
        XCTAssertEqual(snap.cloudDrives.map { $0.lastPathComponent }, ["Dropbox", "OneDrive-个人"], "不含 iCloud Drive 和散落的文件")
        XCTAssertNotNil(snap.iCloud)
        XCTAssertEqual(SidebarSnapshot.build(favorites: [], rankedRecents: [], volumes: [], home: try mkdir("empty-home")).iCloud, nil)
    }

    func testSnapshotRecentLimitStopsProbing() throws {
        // 候选很多时，够 limit 就停，不把 300 条都探一遍
        let ranked = (0..<300).map { root.appendingPathComponent("nope\($0)").path }
        let t0 = Date()
        let snap = SidebarSnapshot.build(favorites: [], rankedRecents: ranked, volumes: [], home: root)
        XCTAssertTrue(snap.recents.isEmpty)
        XCTAssertLessThan(Date().timeIntervalSince(t0), 2)
    }

    // MARK: SidebarModel：缓存、不存在判定

    func testModelMarksMissingOnlyAfterFirstSnapshot() async throws {
        let docs = try mkdir("Documents")
        let store = Store(dir: root.appendingPathComponent("support"),
                          defaultFavoritePaths: [docs.path, root.appendingPathComponent("Unplugged").path])
        let model = SidebarModel()
        XCTAssertFalse(model.isMissing(root.appendingPathComponent("Unplugged").path), "第一份快照到手前不能把收藏判成不存在（启动瞬间整排变灰）")
        model.refresh(store: store, volumes: [])
        for _ in 0..<200 where !model.loaded { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(model.loaded)
        XCTAssertTrue(model.isMissing(root.appendingPathComponent("Unplugged").path))
        XCTAssertFalse(model.isMissing(docs.path))
    }

    func testModelRecentsExcludeFavoritesAndFollowStore() async throws {
        let a = try mkdir("A"), b = try mkdir("B")
        let store = Store(dir: root.appendingPathComponent("support"), defaultFavoritePaths: [])
        store.recordVisit(a); store.recordVisit(b)
        let model = SidebarModel()
        model.refresh(store: store, volumes: [])
        for _ in 0..<200 where !model.loaded { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(Set(model.recents.map { $0.path }), [a.path, b.path])
        store.addFavorite(a)             // 加入收藏后，下一次刷新它从「最近」里消失
        model.refresh(store: store, volumes: [])
        for _ in 0..<200 where model.recents.count != 1 { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(model.recents.map { $0.path }, [b.path])
    }
}
