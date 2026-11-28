import XCTest
@testable import Guiwei

// P7-FW 回归测试：flow_result / permission_result / empty_state_shown 三个新摩擦事件的编码
// 与契约（官方统计服务）对齐——
// extra 形状（^[A-Za-z0-9._-]{0,32}$）、reason 枚举取值、FlowTimer 的「只生效一次」语义。
//
// 全程把 Telemetry.isEnabled 设为 false：track() 第一行就是 `guard isEnabled else { return }`，
// 关掉后 FlowTimer.finish 内部的幂等判断仍会正常求值，但绝不会真的打生产遥测端点
// （测试环境不该给 官方统计服务 灌合成数据）。
final class TelemetryFrictionEventsTests: XCTestCase {
    private var originalEnabled = true

    override func setUpWithError() throws {
        originalEnabled = Telemetry.isEnabled
        Telemetry.isEnabled = false
    }

    override func tearDownWithError() throws {
        Telemetry.isEnabled = originalEnabled
    }

    // MARK: - flow_result 编码

    func testFlowResultOkEncoding() {
        let event = Telemetry.Event.flowResult(flow: Telemetry.Flow.modelLoad.rawValue, ok: true, reason: nil, ms: 42)
        XCTAssertEqual(event.type, "flow_result")
        let (extra, primary, secondary) = event.payload
        XCTAssertEqual(extra, "model_load.ok")
        XCTAssertEqual(primary, 42)
        XCTAssertEqual(secondary, 0)
    }

    func testFlowResultFailureEncodingUsesReason() {
        let event = Telemetry.Event.flowResult(flow: Telemetry.Flow.extract.rawValue, ok: false,
                                                reason: Telemetry.Reason.empty.rawValue, ms: 7)
        XCTAssertEqual(event.type, "flow_result")
        let (extra, primary, _) = event.payload
        XCTAssertEqual(extra, "extract.empty")
        XCTAssertEqual(primary, 7)
    }

    func testFlowResultFailureWithoutReasonDefaultsToUnknown() {
        let event = Telemetry.Event.flowResult(flow: Telemetry.Flow.indexBuild.rawValue, ok: false, reason: nil, ms: 3)
        XCTAssertEqual(event.payload.0, "index_build.unknown")
    }

    // MARK: - permission_result 编码

    func testPermissionResultEncoding() {
        let event = Telemetry.Event.permissionResult(kind: Telemetry.PermissionKind.fda.rawValue,
                                                       status: Telemetry.PermissionStatus.denied.rawValue)
        XCTAssertEqual(event.type, "permission_result")
        let (extra, primary, secondary) = event.payload
        XCTAssertEqual(extra, "fda.denied")
        XCTAssertEqual(primary, 0)
        XCTAssertEqual(secondary, 0)
    }

    // MARK: - empty_state_shown 编码

    func testEmptyStateShownEncoding() {
        let event = Telemetry.Event.emptyStateShown(screen: Telemetry.Screen.noFiles.rawValue)
        XCTAssertEqual(event.type, "empty_state_shown")
        let (extra, primary, secondary) = event.payload
        XCTAssertEqual(extra, "no_files")
        XCTAssertEqual(primary, 0)
        XCTAssertEqual(secondary, 0)
    }

    // MARK: - extra 形状约束（sanitize 两种格式并存，互不放宽）

    func testSanitizeAcceptsFrictionDotFormat() {
        XCTAssertEqual(Telemetry.sanitize("model_download.ok"), "model_download.ok")
        XCTAssertEqual(Telemetry.sanitize("fda.denied"), "fda.denied")
        XCTAssertEqual(Telemetry.sanitize("no_files"), "no_files")
    }

    func testSanitizeStillAcceptsLegacyPipeAndColonFormat() {
        XCTAssertEqual(Telemetry.sanitize("cold|dmg"), "cold|dmg")
        XCTAssertEqual(Telemetry.sanitize("fda:granted"), "fda:granted")
    }

    func testSanitizeRejectsContentLikeStrings() {
        XCTAssertEqual(Telemetry.sanitize("invoice 2026.pdf"), "")           // 空格
        XCTAssertEqual(Telemetry.sanitize("/Users/alice/invoice.pdf"), "")   // 斜杠
        XCTAssertEqual(Telemetry.sanitize("发票.pdf"), "")                    // 中文
        XCTAssertEqual(Telemetry.sanitize(String(repeating: "a", count: 40)), "")   // 超长（>32）
    }

    // MARK: - 非法 flow / reason / kind / status 名被枚举拒绝

    func testUnknownFlowNameIsRejectedByEnum() {
        XCTAssertNil(Telemetry.Flow(rawValue: "not_a_real_flow"))
        XCTAssertNotNil(Telemetry.Flow(rawValue: "model_load"))
    }

    func testReasonEnumMatchesContractElevenValues() {
        let expected: Set<String> = ["timeout", "network", "auth", "quota", "permission", "empty",
                                      "invalid_input", "cancelled", "unsupported", "internal", "unknown"]
        XCTAssertEqual(expected.count, 11, "契约固定 11 个 reason 取值")
        for raw in expected {
            XCTAssertNotNil(Telemetry.Reason(rawValue: raw), "契约 reason 取值 \(raw) 必须能被枚举解析")
        }
        XCTAssertNil(Telemetry.Reason(rawValue: "not_a_reason"))
    }

    func testPermissionKindAndStatusEnumsRejectUnknownValues() {
        XCTAssertNil(Telemetry.PermissionKind(rawValue: "camera"))
        XCTAssertNotNil(Telemetry.PermissionKind(rawValue: "fda"))
        XCTAssertNil(Telemetry.PermissionStatus(rawValue: "unsure"))
        XCTAssertNotNil(Telemetry.PermissionStatus(rawValue: "not_determined"))
    }

    // MARK: - FlowTimer 幂等语义：finish 只在第一次调用时生效

    func testFlowTimerFinishOnlyTakesEffectOnce() {
        let timer = Telemetry.flow(.modelLoad)
        XCTAssertTrue(timer.finish(ok: true), "第一次调用应真正生效")
        XCTAssertFalse(timer.finish(ok: false, reason: .internal), "第二次调用必须是 no-op")
        XCTAssertFalse(timer.finish(ok: true), "第三次调用同样必须是 no-op")
    }

    // MARK: - file_move 失败归因

    func testClassifyFileMoveErrorMapsPermissionCodesToPermissionReason() {
        let noPermission = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError)
        XCTAssertEqual(Telemetry.classifyFileMoveError(noPermission), .permission)

        let readOnlyVolume = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteVolumeReadOnlyError)
        XCTAssertEqual(Telemetry.classifyFileMoveError(readOnlyVolume), .permission)
    }

    func testClassifyFileMoveErrorFallsBackToInternal() {
        let other = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError)
        XCTAssertEqual(Telemetry.classifyFileMoveError(other), .internal)
    }
}
