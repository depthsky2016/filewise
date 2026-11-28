import XCTest
import AppKit
import SwiftUI
@testable import Guiwei
import FilewiseCore

// E 线：图标视图的 AppKit / SwiftUI 接缝。重命名框的提交 / 取消只算一次，视图能在多窗格下真的搭起来。
@MainActor
final class IconViewTests: XCTestCase {
    private var telemetryWasEnabled = true
    private var home: URL!
    private var suite = ""

    override func setUpWithError() throws {
        telemetryWasEnabled = Telemetry.isEnabled
        Telemetry.isEnabled = false
        suite = "IconViewTests-" + UUID().uuidString
        ViewPrefs.defaults = UserDefaults(suiteName: suite)!
        home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("IconViewTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        setenv("FILEWISE_HOME", home.appendingPathComponent("support").path, 1)
    }
    override func tearDownWithError() throws {
        ViewPrefs.defaults.removePersistentDomain(forName: suite)
        ViewPrefs.defaults = .standard
        Telemetry.isEnabled = telemetryWasEnabled
        try? FileManager.default.removeItem(at: home)
        unsetenv("FILEWISE_HOME")
    }

    // MARK: 重命名框

    private final class Probe { var text = ""; var commits = 0; var cancels = 0 }
    private func makeField(_ p: Probe, name: String = "报告.pdf") -> (IconRenameField.Coordinator, NSTextField) {
        let field = IconRenameField(text: Binding(get: { p.text }, set: { p.text = $0 }), name: name, isDir: false,
                                    onCommit: { p.commits += 1 }, onCancel: { p.cancels += 1 })
        let c = IconRenameField.Coordinator(field)
        return (c, NSTextField(string: name))
    }

    func testReturnCommitsOnceEvenWhenEditingEndsAfterwards() {
        let p = Probe()
        let (c, f) = makeField(p)
        let tv = NSTextView(); tv.string = "新名字.pdf"
        XCTAssertTrue(c.control(f, textView: tv, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        XCTAssertEqual(p.commits, 1); XCTAssertEqual(p.text, "新名字.pdf", "提交前先把输入写回绑定（commitRename 读的是 renameText）")
        c.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification, object: f))   // Return 之后控件失焦
        XCTAssertEqual(p.commits, 1, "提交只算一次")
        XCTAssertEqual(p.cancels, 0)
    }

    func testEscapeCancelsAndLaterEndEditingDoesNotCommit() {
        let p = Probe()
        let (c, f) = makeField(p)
        XCTAssertTrue(c.control(f, textView: NSTextView(), doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        XCTAssertEqual(p.cancels, 1)
        c.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification, object: f))
        XCTAssertEqual(p.commits, 0, "Esc 之后失焦不能再提交")
    }

    func testClickingElsewhereCommits() {
        let p = Probe()
        let (c, f) = makeField(p)
        f.stringValue = "改过了.pdf"
        c.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification, object: f))
        XCTAssertEqual(p.commits, 1); XCTAssertEqual(p.text, "改过了.pdf")
    }

    func testReturnWhileComposingChineseOnlyCommitsTheComposition() {
        let p = Probe()
        let (c, f) = makeField(p)
        let tv = MarkedTextView()
        XCTAssertTrue(c.control(f, textView: tv, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        XCTAssertEqual(p.commits, 0, "输入法组字时的 Return 只上屏，不提交改名")
        XCTAssertTrue(tv.unmarked)
    }
    private final class MarkedTextView: NSTextView {
        var unmarked = false
        override func hasMarkedText() -> Bool { true }
        override func unmarkText() { unmarked = true }
    }

    func testRenameFieldSelectsOnlyTheMainName() {
        XCTAssertEqual(RenameRules.mainNameRange(name: "报告.pdf", isDir: false), NSRange(location: 0, length: 2))
        XCTAssertEqual(RenameRules.mainNameRange(name: "资料", isDir: true), NSRange(location: 0, length: 2))
    }

    // MARK: 搭起来

    func testIconViewBuildsForEachPaneOfAMultiPaneLayoutAndHandlesEmptyFolders() async throws {
        let a = home.appendingPathComponent("a", isDirectory: true), b = home.appendingPathComponent("b", isDirectory: true)
        for d in [a, b] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        for i in 0..<9 { try Data("x".utf8).write(to: a.appendingPathComponent("f\(i).txt")) }
        let browser = BrowserState()
        browser.viewMode = .icon
        let p1 = PaneState(a, owner: browser), p2 = PaneState(b, owner: browser)
        browser.panes = [p1, p2]; browser.layout = .dual
        p1.go(a, record: false); p2.go(b, record: false)
        let root = HStack(spacing: 0) { FileIconView(pane: p1); FileIconView(pane: p2) }.environment(browser)
        let host = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        host.frame = NSRect(x: 0, y: 0, width: 900, height: 400)
        window.layoutIfNeeded()
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(p1.items.count, 9)
        XCTAssertTrue(p2.items.isEmpty, "空文件夹的图标视图不崩")
        // 缩放：模型里改了，视图不崩
        browser.zoomIcons(by: 32)
        try await Task.sleep(nanoseconds: 150_000_000)
        window.contentView = nil
    }
}
