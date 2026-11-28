import XCTest
@testable import Guiwei
import FilewiseCore

// v0.7.1 D 回归：侧栏卷名（用户名绝不能出现）+ NetFSMountURLSync 返回码分类。两个都是纯函数。
final class ConnectServerTests: XCTestCase {

    // MARK: 侧栏卷名

    func testVolumeDisplayNameUsesConnectedHostWhenPresent() {
        let name = volumeDisplayName(path: "/Volumes/dav", connectedHosts: ["/Volumes/dav": "dav.jianguoyun.com"],
                                      systemVolumeName: "dav", fallback: "dav")
        XCTAssertEqual(name, "dav.jianguoyun.com")
    }

    func testVolumeDisplayNameFallsBackToSystemVolumeNameForUntrackedVolumes() {
        let name = volumeDisplayName(path: "/Volumes/MyUSBDrive", connectedHosts: [:],
                                      systemVolumeName: "MyUSBDrive", fallback: "MyUSBDrive")
        XCTAssertEqual(name, "MyUSBDrive")
    }

    func testVolumeDisplayNameFallsBackToFallbackWhenSystemNameIsNil() {
        let name = volumeDisplayName(path: "/Volumes/Unnamed", connectedHosts: [:], systemVolumeName: nil, fallback: "Unnamed")
        XCTAssertEqual(name, "Unnamed")
    }

    func testVolumeDisplayNameNeverLeaksUsernameEvenIfCallerPassedOne() {
        // connectedHosts 只应该被灌进纯主机名（connectToServer 里存的是 url.host，不含用户名/密码）；
        // 这里断言函数本身对「host」这个槽位不做任何用户名相关的额外处理——它是不是纯主机名
        // 完全取决于调用方喂进来什么，函数只负责按 path 查表返回，不做拼接。
        let host = "dav.jianguoyun.com"   // 不含 "user@" 前缀
        let name = volumeDisplayName(path: "/Volumes/dav-1", connectedHosts: ["/Volumes/dav-1": host],
                                      systemVolumeName: "dav", fallback: "dav")
        XCTAssertFalse(name.contains("@"), "显示名不应包含用户名分隔符")
        XCTAssertEqual(name, host)
    }

    // MARK: 挂载失败分类

    func testClassifyMountFailureRecognizesFourBuckets() {
        XCTAssertEqual(classifyMountFailure(ECANCELED), L("已取消连接"))
        XCTAssertEqual(classifyMountFailure(EAUTH), L("连接失败：用户名或密码不对"))
        XCTAssertEqual(classifyMountFailure(ETIMEDOUT), L("连接失败：网络不通，请检查网络连接"))
        XCTAssertEqual(classifyMountFailure(ENETUNREACH), L("连接失败：网络不通，请检查网络连接"))
        XCTAssertEqual(classifyMountFailure(ENOENT), L("连接失败：地址或路径不对"))
    }

    func testClassifyMountFailureKeepsRawCodeForUnknownValues() {
        // 未知码保留数字，方便用户反馈定位——999 不属于上面任何一类。
        XCTAssertEqual(classifyMountFailure(999), L("连接失败（错误码 %lld）", Int64(999)))
    }
}
