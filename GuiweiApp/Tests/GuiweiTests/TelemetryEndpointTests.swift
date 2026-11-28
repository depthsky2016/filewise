import XCTest
@testable import Guiwei

// 公开仓库自行构建默认不带统计地址：端点来自 Info.plist 的 FilewiseTelemetryEndpoint / FilewiseOptInEndpoint，
// 官方发行版在构建时设置。端点为空时 track() 与 submitOptIn() 什么都不发。
// swift test 下 Bundle.main 是 xctest 自己，没有这两个键，所以这里等价于「自行构建」的状态。
final class TelemetryEndpointTests: XCTestCase {

    func testEndpointsAreEmptyWithoutBuildTimeConfiguration() {
        XCTAssertNil(Telemetry.endpoint)
        XCTAssertNil(Telemetry.optInEndpoint)
        XCTAssertFalse(Telemetry.isConfigured)
    }

    func testConfiguredURLIsNilForMissingKey() {
        XCTAssertNil(Telemetry.configuredURL("NoSuchKeyInInfoPlist"))
    }

    func testTrackAndOptInReturnWithoutEndpoint() {
        let was = Telemetry.isEnabled
        Telemetry.isEnabled = true
        defer { Telemetry.isEnabled = was }
        Telemetry.track(.launch(mode: "cold", channel: "dmg", lang: "en"))
        Telemetry.submitOptIn(email: "someone@example.invalid")
    }
}
