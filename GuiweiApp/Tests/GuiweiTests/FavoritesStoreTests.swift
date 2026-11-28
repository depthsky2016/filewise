import XCTest
@testable import Guiwei

// 侧栏收藏的持久化与迁移（C 线）：旧「置顶」并入、默认项只在首次出现、排序落盘。
// 每个用例自己建临时目录并显式把目录交给 Store(dir:)，不碰真实数据。
@MainActor
final class FavoritesStoreTests: XCTestCase {
    var dir: URL!
    let defaults = ["/Users/t", "/Users/t/Desktop", "/Users/t/Documents", "/Users/t/Downloads", "/Applications"]

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("FavoritesStoreTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func makeStore() -> Store { Store(dir: dir, defaultFavoritePaths: defaults) }
    private func names(_ s: Store) -> [String] { s.favorites }

    func testFirstLaunchSeedsDefaults() {
        let s = makeStore()
        XCTAssertEqual(names(s), defaults)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("favorites.json").path), "播种后立刻落盘，之后「文件存在」= 已播种")
    }

    func testOldPinsAreMergedOnFirstLaunch() throws {
        // 旧置顶：一个和默认项重复、两个是用户自己置顶的
        let pins = ["/Users/t/Documents", "/Volumes/Work/项目 A", "/Users/t/Pictures"]
        try JSONEncoder().encode(pins).write(to: dir.appendingPathComponent("pins.json"))
        let s = makeStore()
        XCTAssertEqual(names(s), defaults + ["/Volumes/Work/项目 A", "/Users/t/Pictures"], "默认项在前，旧置顶按原顺序并入，重复的不再加")
        // 旧文件原地保留（不删、不再读）
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("pins.json").path))
    }

    func testDeletedDefaultDoesNotComeBack() {
        let s1 = makeStore()
        s1.removeFavorite(URL(fileURLWithPath: "/Users/t/Desktop"))
        XCTAssertFalse(s1.favorites.contains("/Users/t/Desktop"))
        let s2 = makeStore()   // 模拟重启
        XCTAssertEqual(names(s2), defaults.filter { $0 != "/Users/t/Desktop" }, "用户删掉的默认项不能在下次启动被补回")
    }

    func testPinsFileAddedAfterSeedingIsIgnored() throws {
        _ = makeStore()
        try JSONEncoder().encode(["/Users/t/Ghost"]).write(to: dir.appendingPathComponent("pins.json"))
        XCTAssertEqual(names(makeStore()), defaults, "迁移只在首次发生一次")
    }

    func testAddFavoriteIsIdempotentAndPersists() {
        let s = makeStore()
        s.addFavorite(URL(fileURLWithPath: "/Users/t/Pictures"))
        s.addFavorite(URL(fileURLWithPath: "/Users/t/Pictures"))
        s.addFavorite(URL(fileURLWithPath: "/Users/t/Pictures/"))   // 带结尾斜杠也是同一个
        XCTAssertEqual(names(s), defaults + ["/Users/t/Pictures"])
        XCTAssertEqual(names(makeStore()), defaults + ["/Users/t/Pictures"])
        XCTAssertTrue(s.isFavorite(URL(fileURLWithPath: "/Users/t/Pictures")))
    }

    func testInsertAtPositionAndReorderPersist() {
        let s = makeStore()
        // 新项插到下标 1
        s.insertFavorites([URL(fileURLWithPath: "/X/new")], at: 1)
        XCTAssertEqual(names(s), ["/Users/t", "/X/new", "/Users/t/Desktop", "/Users/t/Documents", "/Users/t/Downloads", "/Applications"])
        // 已有项向后拖：把「个人」(下标 0) 插到「文稿」之前(插入点 4，以插入前的列表计)
        s.insertFavorites([URL(fileURLWithPath: "/Users/t")], at: 4)
        XCTAssertEqual(names(s), ["/X/new", "/Users/t/Desktop", "/Users/t/Documents", "/Users/t", "/Users/t/Downloads", "/Applications"],
                       "被移走的项在插入点之前时，插入点要补偿，否则会多跳一格")
        // 已有项向前拖：把「应用程序」插到最前
        s.insertFavorites([URL(fileURLWithPath: "/Applications")], at: 0)
        XCTAssertEqual(names(s).first, "/Applications")
        // 排序结果在重启后保持
        XCTAssertEqual(names(makeStore()), names(s))
    }

    func testInsertIndexIsClampedAndMultipleKeepOrder() {
        let s = makeStore()
        s.insertFavorites([URL(fileURLWithPath: "/A"), URL(fileURLWithPath: "/B")], at: 999)
        XCTAssertEqual(Array(names(s).suffix(2)), ["/A", "/B"])
        s.insertFavorites([URL(fileURLWithPath: "/C")], at: -5)
        XCTAssertEqual(names(s).first, "/C")
    }

    func testInsertSamePositionIsNoOp() {
        let s = makeStore()
        // 把「桌面」拖到自己上沿 / 下沿：顺序不变
        s.insertFavorites([URL(fileURLWithPath: "/Users/t/Desktop")], at: 1)
        s.insertFavorites([URL(fileURLWithPath: "/Users/t/Desktop")], at: 2)
        XCTAssertEqual(names(s), defaults)
    }

    func testRemoveFavoritePersists() {
        let s = makeStore()
        s.removeFavorite(URL(fileURLWithPath: "/Applications"))
        XCTAssertEqual(names(makeStore()), Array(defaults.dropLast()))
    }

    func testRankedRecentsExcludeFavorites() {
        let s = makeStore()
        s.recordVisit(URL(fileURLWithPath: "/Users/t/Documents"))     // 已是收藏 → 不进「最近」
        s.recordVisit(URL(fileURLWithPath: "/Users/t/Projects"))
        s.recordVisit(URL(fileURLWithPath: "/Users/t/Projects"))
        s.recordVisit(URL(fileURLWithPath: "/Users/t/Other"))
        XCTAssertEqual(s.rankedRecentPaths(), ["/Users/t/Projects", "/Users/t/Other"])
        s.addFavorite(URL(fileURLWithPath: "/Users/t/Projects"))
        XCTAssertEqual(s.rankedRecentPaths(), ["/Users/t/Other"], "加入收藏后从最近里消失")
    }

    func testLegacyPinAPIMapsToFavorites() {
        let s = makeStore()
        let u = URL(fileURLWithPath: "/Users/t/Pinned")
        XCTAssertFalse(s.isPinned(u))
        s.togglePin(u)
        XCTAssertTrue(s.isPinned(u))
        XCTAssertTrue(s.favorites.contains("/Users/t/Pinned"))
        s.togglePin(u)
        XCTAssertFalse(s.isFavorite(u))
    }
}
