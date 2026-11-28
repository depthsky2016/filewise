import XCTest
@testable import Guiwei

/// 静默更新：新版下载好 → 工具条「重启以更新」→ 点了等文件任务做完再装（2026-11-18）。安装动作是注入的闭包，不碰 Sparkle。
@MainActor
final class PendingUpdateTests: XCTestCase {
    func testNotReadyUntilSparkleHandsOverTheDownloadedUpdate() {
        let p = PendingUpdate()
        XCTAssertFalse(p.isReady, "没下载好之前工具条不出现按钮")
        var installs = 0
        p.restartNow(whenIdle: { $0() })
        XCTAssertEqual(installs, 0)
        p.markReady(version: "0.8.4") { installs += 1 }
        XCTAssertTrue(p.isReady)
        XCTAssertEqual(p.readyVersion, "0.8.4")
        XCTAssertTrue(p.helpText.contains("0.8.4"))
    }

    func testRestartWaitsForRunningFileTasksAndIgnoresDoubleClicks() {
        let p = PendingUpdate()
        var installs = 0
        p.markReady(version: "0.8.4") { installs += 1 }
        var parked: [() -> Void] = []
        p.restartNow(whenIdle: { parked.append($0) })   // 有文件任务在跑：先挂起
        XCTAssertEqual(installs, 0, "文件任务没做完不重启")
        XCTAssertTrue(p.installing)
        p.restartNow(whenIdle: { parked.append($0) })   // 连点
        XCTAssertEqual(parked.count, 1, "连点只排一次")
        parked.forEach { $0() }
        XCTAssertEqual(installs, 1, "任务做完即安装重启")
    }

    func testANewerDownloadReplacesTheOlderOne() {
        let p = PendingUpdate()
        var which = ""
        p.markReady(version: "0.8.4") { which = "0.8.4" }
        p.markReady(version: "0.8.5") { which = "0.8.5" }
        p.restartNow(whenIdle: { $0() })
        XCTAssertEqual(which, "0.8.5")
        XCTAssertEqual(p.readyVersion, "0.8.5")
    }
}
