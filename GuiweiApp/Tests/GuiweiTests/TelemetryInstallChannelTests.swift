import XCTest
@testable import Guiwei

// F1 回归（2026-09-24）：D1 遥测 09-05~09-23 共 30 台设备的 launch channel 全是 "dmg"，
// curl/brew 零记录。逐行核对过 install.sh 的写入与 Telemetry.installChannel() 的读取——
// 路径、内容、写入时机（写在 open 之前）三者一致，直接读写一份临时文件也复现不出任何解析
// 差异；真正结构性缺失的只有 brew：两个 Homebrew tap 的 cask（各自独立的
// gatheon-apps/homebrew-tap、depthsky2016/homebrew-tap 仓库）都没有 postflight 块，
// brew 安装从未有任何写 install-channel 标记的途径，只能实报为「未实现」，不在本卡修——
// 那两个 cask .rb 属于发版流程的一部分，且是另外的 git 仓库，本卡明确不发版。
// 这条测试把"install.sh 写的路径/内容"与"Telemetry 读的路径/解析"钉在一起，防止两边
// 未来各自改动时再次漂移。
final class TelemetryInstallChannelTests: XCTestCase {

    private func installShSource() throws -> String? {
        let pkgRoot = URL(fileURLWithPath: #filePath)      // …/Tests/GuiweiTests/本文件
            .deletingLastPathComponent()                   // …/Tests/GuiweiTests
            .deletingLastPathComponent()                   // …/Tests
            .deletingLastPathComponent()                   // …/GuiweiApp
            .deletingLastPathComponent()                   // …/Filewise
        let installSh = pkgRoot.appendingPathComponent("install.sh")
        guard FileManager.default.fileExists(atPath: installSh.path) else { return nil }
        return try String(contentsOf: installSh, encoding: .utf8)
    }

    func testInstallShWritePathAndContentMatchTelemetryRead() throws {
        guard let source = try installShSource() else {
            throw XCTSkip("找不到 install.sh（源码树外运行，跳过）")
        }
        // 钉住 install.sh 里那一行的路径与内容，逐字符匹配 Telemetry.installChannelPath()
        // 拼出的路径（$HOME/Library/Application Support/Filewise/install-channel）。
        // 任何一边改了这行都会让测试变红，逼着同步改另一边。
        XCTAssertTrue(
            source.contains(#"printf 'curl' > "$HOME/Library/Application Support/Filewise/install-channel""#),
            "install.sh 的写入语句变了，需要同步核对 Telemetry.installChannelPath() 的读取路径"
        )
        XCTAssertTrue(Telemetry.installChannelPath().path.hasSuffix("Library/Application Support/Filewise/install-channel"))

        // install.sh 只在「本机版本落后」分支才会走到 mkdir+printf；「已是最新版」的快速路径
        // （line 56-62：build 号比较通过就直接 open + exit 0）不会重写标记——这是有意的，
        // 沿用上一次真实安装方式的记录，不是本次复核要修的缺口。
        XCTAssertTrue(source.contains("is_build_up_to_date"), "本测试假设该函数仍存在，用于人工核对上面这条注释仍然成立")
    }

    func testParseInstallChannelAcceptsExactlyCurlAndBrew() {
        XCTAssertEqual(Telemetry.parseInstallChannel("curl"), "curl")
        XCTAssertEqual(Telemetry.parseInstallChannel("brew"), "brew")
        XCTAssertEqual(Telemetry.parseInstallChannel("curl\n"), "curl")     // 容忍未来给内容加换行
        XCTAssertEqual(Telemetry.parseInstallChannel("  curl  "), "curl")  // 容忍首尾空白
        XCTAssertEqual(Telemetry.parseInstallChannel(nil), "dmg")          // 文件不存在（如手动拖拽 DMG 安装）
        XCTAssertEqual(Telemetry.parseInstallChannel(""), "dmg")
        XCTAssertEqual(Telemetry.parseInstallChannel("garbage"), "dmg")    // 文件被意外写坏
    }
}

// brew 侧的结论未写成测试：filewise 的 Homebrew cask 源码不在本仓库（在独立的
// gatheon-apps/homebrew-tap、depthsky2016/homebrew-tap 仓库），这里没有文件可钉。
// 人工核实两份 filewise.rb 都只有标准 `app "Filewise.app"` stanza、没有 postflight
// 块——brew 安装从未有任何写 install-channel 标记的途径，这是「未实现」而非「有 bug」，
// 修法是给 cask 加 postflight 写标记，但那是另一个仓库的发版改动，本卡不做。
