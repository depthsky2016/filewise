import XCTest
import AppKit
@testable import Guiwei
import GatheonFamily

// 家族卡冷启动集成测试：空缓存目录、不注入图标、走真实网络，经与线上相同的创建路径（FamilyCardModel.make）。
// 0.9.1 的坑：取表挂在卡片视图 .task 上，图标没下到时卡片是空视图 → 永远下不到。这里断言模型自己发起取表后 pick 非空且图标落盘。
@MainActor
final class FamilyColdStartTests: XCTestCase {
    func testFamilyColdStartFetchesRegistryAndIconsWithoutCardView() async throws {
        var probe = URLRequest(url: URL(string: "https://gatheon.com/family/v1.json")!); probe.timeoutInterval = 8
        do { _ = try await URLSession.shared.data(for: probe) } catch { throw XCTSkip("gatheon.com 不可达，跳过联网集成测试：\(error.localizedDescription)") }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("FamilyColdStart-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = FamilyCardModel.make(directory: dir, installed: NoneInstalled(), remoteEnabled: true)
        // 注意：不创建任何卡片视图、不手动调用 refreshRemote
        let deadline = Date().addingTimeInterval(30)
        while model.pick == nil && Date() < deadline { try await Task.sleep(nanoseconds: 300_000_000) }
        let pick = try XCTUnwrap(model.pick, "冷启动 30 秒内 pick 仍为空：取表没有被模型自己发起")
        let png = dir.appendingPathComponent("icons/\(pick.primary.key).png")
        XCTAssertTrue(FileManager.default.fileExists(atPath: png.path), "主卡图标没有落盘")
    }

    func testFamilyPreviewIgnoreInstalledTreatsEverythingAsNotInstalled() {
        let key = MacInstallChecker.previewKey
        XCTAssertEqual(key, "FamilyPreviewIgnoreInstalled")
        let prev = UserDefaults.standard.object(forKey: key)
        defer { if let prev { UserDefaults.standard.set(prev, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) } }
        let finder = FamilyProduct(platform: .mac, name: ["en": "Finder"], tagline: ["en": "x"], bundleIds: ["com.apple.finder"])
        UserDefaults.standard.removeObject(forKey: key)
        XCTAssertTrue(MacInstallChecker().isInstalled(finder))     // 关：真检测，系统自带 Finder 一定在
        UserDefaults.standard.set(true, forKey: key)
        XCTAssertFalse(MacInstallChecker().isInstalled(finder))    // 开：一律当没装
    }
}
