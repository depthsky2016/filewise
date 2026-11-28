import XCTest
@testable import Guiwei

/// 审查 F8：退出路径（Sparkle 更新重启前的 releaseForExit）与正在进行的模型装载互斥。
/// 只测锁的语义，装载体用假的闭包（睡一会儿、返回 nil），不加载任何真实模型。
final class LocalLLMHandleTests: XCTestCase {
    private func startSlowLoad(_ handle: LocalLLM.Handle, seconds: TimeInterval) -> XCTestExpectation {
        let started = expectation(description: "load started")
        DispatchQueue.global().async {
            _ = handle.loadIfNeeded {
                started.fulfill()
                Thread.sleep(forTimeInterval: seconds)
                return nil
            }
        }
        return started
    }

    func testCloseForExitWaitsForAnInFlightLoadAndForbidsLaterLoads() {
        let handle = LocalLLM.Handle()
        let started = startSlowLoad(handle, seconds: 0.6)
        wait(for: [started], timeout: 5)
        let t0 = Date()
        handle.closeForExit(timeout: 5)
        let waited = Date().timeIntervalSince(t0)
        // 此前装载在锁外进行：closeForExit 立即拿到锁并返回，主线程随即开始正常析构，后台线程还在初始化 Metal
        XCTAssertGreaterThan(waited, 0.3, "必须等装载结束才释放（实际等了 \(waited) s）")
        XCTAssertLessThan(waited, 3)
        var ran = false
        XCTAssertEqual(handle.loadIfNeeded { ran = true; return nil }, .closed, "退出之后永不再装载")
        XCTAssertFalse(ran)
        XCTAssertFalse(handle.isLoaded)
    }

    func testCloseForExitGivesUpAfterTheTimeoutInsteadOfBlockingTheMainThreadForever() {
        let handle = LocalLLM.Handle()
        let started = startSlowLoad(handle, seconds: 1.0)
        wait(for: [started], timeout: 5)
        let t0 = Date()
        handle.closeForExit(timeout: 0.1)
        XCTAssertLessThan(Date().timeIntervalSince(t0), 0.6, "等不到就放弃（退回旧行为，不比以前差）")
        Thread.sleep(forTimeInterval: 1.2)                       // 让那次装载收尾
        XCTAssertEqual(handle.loadIfNeeded { nil }, .failed, "没有真正关闭：之后还能照常装载（这里装载体返回 nil = 失败）")
    }

    func testLoadIfNeededIsANoOpOnceLoadedOrWhenNotLoadable() {
        let handle = LocalLLM.Handle()
        XCTAssertEqual(handle.loadIfNeeded { nil }, .failed)
        XCTAssertFalse(handle.isLoaded)
        XCTAssertNil(handle.generate("p", gbnf: "root ::= \"a\"", maxTokens: 1), "没有上下文时生成直接返回 nil")
        handle.closeForExit(timeout: 1)                          // 没装载过也能安全关闭
        XCTAssertEqual(handle.loadIfNeeded { nil }, .closed)
    }
}

/// 内存：模型不再从启动常驻到退出（2026-11-18）。只测纯逻辑，不加载真实模型。
final class LocalLLMIdleUnloadTests: XCTestCase {
    func testLaunchWarmupOnlyOncePerBuild() {
        XCTAssertTrue(LocalLLM.shouldWarmupAtLaunch(currentBuild: "38", lastWarmedBuild: nil), "新装：预热一次，把 Metal 现编跑掉")
        XCTAssertTrue(LocalLLM.shouldWarmupAtLaunch(currentBuild: "38", lastWarmedBuild: "37"), "升级后第一次启动：再预热一次")
        XCTAssertFalse(LocalLLM.shouldWarmupAtLaunch(currentBuild: "38", lastWarmedBuild: "38"), "同一版本后续启动：不预热，等第一次整理再装")
    }

    func testIdleWindowIsMinutesNotSeconds() {
        // 太短会在一次整理的间隙反复装卸；太长等于常驻
        XCTAssertGreaterThanOrEqual(LocalLLM.idleUnloadSeconds, 60)
        XCTAssertLessThanOrEqual(LocalLLM.idleUnloadSeconds, 600)
    }

    func testUnloadIfIdleIsSafeWhenNothingLoaded() async {
        let llm = LocalLLM()
        await llm.unloadIfIdle(now: Date().addingTimeInterval(3600))   // 没装载过：什么都不做、不崩
    }
}
