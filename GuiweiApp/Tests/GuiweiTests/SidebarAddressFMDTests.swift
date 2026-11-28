import XCTest
import AppKit
import SwiftUI
@testable import Guiwei

// D 线：侧栏键盘与折叠（第一批遗留）、地址栏点补全候选的焦点问题（第一批遗留 #19）。
@MainActor
final class SidebarAddressFMDTests: XCTestCase {
    private var root: URL!
    private var window: NSWindow?

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("SidebarAddressFMD-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws {
        window?.contentView = nil
        window = nil
        try? FileManager.default.removeItem(at: root)
    }
    private func spin(_ s: TimeInterval = 0.1) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
    private func wait(_ what: String, timeout: TimeInterval = 5, _ cond: () -> Bool) async throws {
        let t0 = Date()
        while !cond() {
            if Date().timeIntervalSince(t0) > timeout { XCTFail("等待超时：\(what)"); return }
            await spin(0.03)
        }
    }
    private func u(_ p: String) -> URL { URL(fileURLWithPath: p, isDirectory: true) }

    // MARK: 侧栏行顺序与折叠

    private func sampleEntries() -> [SidebarNavEntry] {
        SidebarNav.entries(favorites: ["/f1", "/f2"], recents: [u("/r1")], collab: [(id: "w1", url: u("/w1"))],
                           iCloud: u("/ic"), cloudDrives: [u("/cd")], volumes: [u("/Volumes/V")], tags: ["Red"], trash: u("/t"))
    }

    func testEntriesFollowSidebarOrder() {
        XCTAssertEqual(sampleEntries().map(\.id),
                       ["fav:/f1", "fav:/f2", "rec:/r1", "collab:w1", "icloud", "cloud:/cd", "vol:/Volumes/V", "tag:Red", "trash"],
                       "与界面同序；行 id 与 SidebarFolderRow 的 id 一致")
        XCTAssertEqual(sampleEntries().last?.section, nil, "废纸篓不属于可折叠分区")
    }

    func testCollapsedSectionsAreSkipped() {
        let vis = SidebarNav.visible(sampleEntries(), collapsed: ["favorites", "cloud", "tags"])
        XCTAssertEqual(vis.map(\.id), ["rec:/r1", "collab:w1", "vol:/Volumes/V", "trash"])
    }

    func testMoveClampsAndStartsFromCurrentFolder() {
        let e = sampleEntries()
        XCTAssertEqual(SidebarNav.move(from: "fav:/f1", by: 1, in: e, current: nil), "fav:/f2")
        XCTAssertEqual(SidebarNav.move(from: "fav:/f1", by: -1, in: e, current: nil), "fav:/f1", "到头停住，不绕回")
        XCTAssertEqual(SidebarNav.move(from: "trash", by: 1, in: e, current: nil), "trash")
        XCTAssertEqual(SidebarNav.move(from: nil, by: 1, in: e, current: u("/r1")), "rec:/r1", "第一次按键：落到当前文件夹那一行")
        XCTAssertEqual(SidebarNav.move(from: nil, by: 1, in: e, current: u("/elsewhere")), "fav:/f1")
        XCTAssertEqual(SidebarNav.move(from: nil, by: -1, in: e, current: nil), "trash")
        let vis = SidebarNav.visible(e, collapsed: ["favorites"])
        XCTAssertEqual(SidebarNav.move(from: "fav:/f2", by: 1, in: vis, current: u("/w1")), "collab:w1", "光标所在分区被折叠：从当前文件夹重新开始")
        XCTAssertNil(SidebarNav.move(from: nil, by: 1, in: [], current: nil))
    }

    func testCollapsedSectionsPersist() {
        let s1 = Store(dir: root, defaultFavoritePaths: [])
        XCTAssertFalse(s1.isSidebarSectionCollapsed("recents"))
        s1.setSidebarSection("recents", collapsed: true)
        s1.setSidebarSection("tags", collapsed: true)
        let s2 = Store(dir: root, defaultFavoritePaths: [])
        XCTAssertEqual(s2.collapsedSidebarSections, ["recents", "tags"], "重启后保持")
        s2.setSidebarSection("recents", collapsed: false)
        XCTAssertEqual(Store(dir: root, defaultFavoritePaths: []).collapsedSidebarSections, ["tags"])
    }

    // MARK: 侧栏键盘接收器

    func testKeyMapping() {
        let arrow: NSEvent.ModifierFlags = [.numericPad, .function]
        XCTAssertEqual(SidebarKeyView.key(for: 125, modifiers: arrow), .down, "方向键自带的 numericPad / function 不算修饰键")
        XCTAssertEqual(SidebarKeyView.key(for: 126, modifiers: arrow), .up)
        XCTAssertEqual(SidebarKeyView.key(for: 36, modifiers: []), .activate)
        XCTAssertEqual(SidebarKeyView.key(for: 76, modifiers: []), .activate, "小键盘 Enter")
        XCTAssertEqual(SidebarKeyView.key(for: 48, modifiers: []), .leave)
        XCTAssertEqual(SidebarKeyView.key(for: 48, modifiers: .shift), .leave)
        XCTAssertEqual(SidebarKeyView.key(for: 53, modifiers: []), .leave)
        XCTAssertNil(SidebarKeyView.key(for: 125, modifiers: arrow.union(.command)), "⌘↓ 交给菜单（打开）")
        XCTAssertNil(SidebarKeyView.key(for: 0, modifiers: []), "字母键往上传")
    }

    func testKeyViewTakesFocusAndForwardsKeys() async throws {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window = w
        let v = SidebarKeyView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
        w.contentView = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        w.contentView!.addSubview(v)
        var focused: [Bool] = []
        var keys: [SidebarKey] = []
        v.onFocusChange = { focused.append($0) }
        v.onKey = { keys.append($0); return true }
        XCTAssertTrue(w.makeFirstResponder(v))
        let down = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.numericPad, .function], timestamp: 0,
                                    windowNumber: w.windowNumber, context: nil, characters: "\u{F701}", charactersIgnoringModifiers: "\u{F701}",
                                    isARepeat: false, keyCode: 125)!
        let ret = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber,
                                   context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!
        v.keyDown(with: down); v.keyDown(with: ret)
        XCTAssertEqual(keys, [.down, .activate])
        w.makeFirstResponder(nil)
        try await wait("焦点变化回报") { focused == [true, false] }
    }

    // MARK: 地址栏补全候选：点下去直接前往

    func testClickingCompletionGoesWithoutLosingTheEditToBlur() async throws {
        let base = root.appendingPathComponent("base")
        try FileManager.default.createDirectory(at: base.appendingPathComponent("alpha"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: base.appendingPathComponent("beta"), withIntermediateDirectories: true)
        let model = PathEntryModel(text: base.path + "/", base: base, showHidden: false)
        var went: PathResolution?
        var cancelled = 0
        let view = PathEntryView(model: model, onGo: { went = $0 }, onCancel: { cancelled += 1 }, cancelOnBlur: true)
            .frame(width: 400, height: 200, alignment: .top)
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window = w
        let h = NSHostingView(rootView: view)
        h.frame = NSRect(x: 0, y: 0, width: 400, height: 200)
        w.contentView = h
        w.layoutIfNeeded()
        try await wait("输入框拿到焦点") { w.firstResponder is NSTextView }
        model.text = base.path + "/a"
        model.textChanged()
        try await wait("出现候选") { model.candidates.count == 1 }
        await spin(0.2)
        w.layoutIfNeeded()
        let catcher = try XCTUnwrap(findCatcher(in: h), "候选行上有按下即触发的点击层")
        XCTAssertFalse(catcher.acceptsFirstResponder, "点击层不抢焦点：窗口按下鼠标时不会把焦点从输入框挪走，输入框不会先失焦退出")
        // 不显示的测试窗口不派发鼠标事件：这里按窗口自己的命中测试找到落点，再把按下事件交给它（即窗口会做的事）
        let pt = catcher.convert(NSPoint(x: catcher.bounds.midX, y: catcher.bounds.midY), to: nil)
        let frame = try XCTUnwrap(w.contentView?.superview)
        let hit = try XCTUnwrap(frame.hitTest(frame.convert(pt, from: nil)) as? MouseDownCatcherView, "候选行上按下鼠标落在点击层上")
        XCTAssertFalse(hit.acceptsFirstResponder)
        let down = NSEvent.mouseEvent(with: .leftMouseDown, location: pt, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                      windowNumber: w.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
        hit.mouseDown(with: down)
        guard case .folder(let dest)? = went else { return XCTFail("按下候选应直接前往，实际：\(String(describing: went))") }
        XCTAssertEqual(dest.lastPathComponent, "alpha")
        XCTAssertTrue(w.firstResponder is NSTextView, "按下那一刻输入框仍在编辑")
        XCTAssertEqual(cancelled, 0, "没有先被当成失焦退出")
    }

    private func findCatcher(in v: NSView) -> MouseDownCatcherView? {
        if let c = v as? MouseDownCatcherView { return c }
        for s in v.subviews { if let c = findCatcher(in: s) { return c } }
        return nil
    }
}
