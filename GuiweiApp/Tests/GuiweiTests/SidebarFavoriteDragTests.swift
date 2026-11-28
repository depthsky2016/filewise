import XCTest
import AppKit
import SwiftUI
import UniformTypeIdentifiers
@testable import Guiwei

// 侧栏收藏拖动排序（复审 #5）：拖拽载荷不能是文件 URL，否则落到最近 / 云盘 / 位置行、面包屑、文件列表上
// 都会被当成「把这个文件夹移进去」，真实文件夹被物理移走。以及侧栏拖放光标与实际操作一致（MINOR 15）、
// 设置页清除收藏（MINOR 12）。
@MainActor
final class SidebarFavoriteDragTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("SidebarFavoriteDrag-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func mkdir(_ name: String) throws -> URL {
        let u = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    // MARK: 载荷

    func testFavoriteDragPayloadCarriesNoFileURL() {
        let p = SidebarDrag.favoriteProvider(path: "/Users/someone/Projects")
        XCTAssertTrue(p.hasItemConformingToTypeIdentifier(SidebarDrag.favoriteType.identifier), "带收藏排序的私有类型")
        XCTAssertFalse(p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier),
                       "不能带文件 URL：列表 / 面包屑 / 图标视图 / 侧栏其他行都认文件 URL，会把真实文件夹移走")
        XCTAssertFalse(p.hasItemConformingToTypeIdentifier(UTType.url.identifier))
        for id in p.registeredTypeIdentifiers {
            XCTAssertFalse(UTType(id)?.conforms(to: .fileURL) ?? false, "\(id) 不该是文件 URL 类")
        }
        XCTAssertFalse(SidebarDrag.favoriteType.conforms(to: .fileURL))
    }

    func testFavoriteDragPayloadRoundTripsThePath() async throws {
        let p = SidebarDrag.favoriteProvider(path: "/Users/someone/项目 A")
        let data: Data = try await withCheckedThrowingContinuation { cont in
            _ = p.loadDataRepresentation(forTypeIdentifier: SidebarDrag.favoriteType.identifier) { d, err in
                if let d { cont.resume(returning: d) } else { cont.resume(throwing: err ?? CocoaError(.fileReadUnknown)) }
            }
        }
        XCTAssertEqual(String(data: data, encoding: .utf8), "/Users/someone/项目 A")
    }

    // MARK: 落点

    func testReorderNeverDropsIntoAndNonFavoriteRowsReject() {
        let h = SidebarMetrics.rowHeight
        for y in stride(from: CGFloat(0), through: h, by: 1) {
            let z = sidebarReorderZone(y: y, height: h, isFavoriteRow: true)
            XCTAssertNotNil(z)
            XCTAssertNotEqual(z, .into, "拖动排序整行一分为二，绝不能落成「移入」")
            XCTAssertNil(sidebarReorderZone(y: y, height: h, isFavoriteRow: false), "最近 / 云盘 / 位置行拒收收藏排序")
        }
        XCTAssertEqual(sidebarReorderZone(y: 1, height: h, isFavoriteRow: true), .before)
        XCTAssertEqual(sidebarReorderZone(y: h - 1, height: h, isFavoriteRow: true), .after)
    }

    // MARK: 光标与实际操作一致

    func testIntoCursorFollowsTheSameRulesAsTheRealDrop() throws {
        let src = try mkdir("src"), dest = try mkdir("dest")
        let file = src.appendingPathComponent("a.txt")
        try Data("x".utf8).write(to: file)
        XCTAssertEqual(sidebarIntoOperation(modifiers: [], sources: [file], destination: dest), .move, "同卷不按键：移动")
        XCTAssertEqual(sidebarIntoOperation(modifiers: .option, sources: [file], destination: dest), .copy, "⌥ 拷贝")
        XCTAssertEqual(sidebarIntoOperation(modifiers: .command, sources: [file], destination: dest), .move, "⌘ 移动")
        XCTAssertEqual(sidebarIntoOperation(modifiers: [], sources: [file], destination: src), .forbidden, "来源本来就在目标里：不可放，别显示成能移动")
        XCTAssertEqual(sidebarIntoOperation(modifiers: [], sources: [], destination: dest), .move, "还读不到被拖的东西：保守显示移动")
        // 与真正执行的操作同源：DropRules.dragOperation
        for mods: NSEvent.ModifierFlags in [[], .option, .command] {
            let real = DropRules.dragOperation(modifiers: mods, sources: [file], destination: dest)
            let shown = sidebarIntoOperation(modifiers: mods, sources: [file], destination: dest)
            XCTAssertEqual(shown == .copy, real == .copy)
            XCTAssertEqual(shown == .move, real == .move)
        }
    }

    // MARK: 设置页「清除自己添加的收藏」

    func testClearUserAddedFavoritesKeepsSystemDefaults() throws {
        let store = Store(dir: root.appendingPathComponent("support"))
        let defaults = store.favorites
        XCTAssertTrue(store.userAddedFavoriteURLs.isEmpty)
        let mine = try mkdir("我的项目")
        store.addFavorite(mine)
        XCTAssertEqual(store.userAddedFavoriteURLs.map(\.lastPathComponent), ["我的项目"])
        store.clearUserAddedFavorites()
        XCTAssertEqual(store.favorites, defaults, "只清自己加的，系统默认项保留")
        XCTAssertTrue(store.userAddedFavoriteURLs.isEmpty)
    }
}
