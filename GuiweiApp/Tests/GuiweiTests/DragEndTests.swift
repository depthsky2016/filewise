import XCTest
import AppKit
@testable import Guiwei

// 2026-12-28：文件列表的 draggingEnded 里调了 super，而系统的表格没有实现这个可选方法，当场抛异常。
// 系统的拖放收尾被打断，之后每次拖动都报「A previous drag has not finished」，直到重开 App。
@MainActor
final class DragEndTests: XCTestCase {
    func testDragEndAndExitOverTheListDoNotThrow() {
        let table = FileNSTableView()
        let info = FakeDraggingInfo()
        table.draggingExited(info)
        table.draggingEnded(info)
    }
}

private final class FakeDraggingInfo: NSObject, NSDraggingInfo {
    var draggingDestinationWindow: NSWindow? { nil }
    var draggingSourceOperationMask: NSDragOperation { [.copy, .move] }
    var draggingLocation: NSPoint { .zero }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    var draggingPasteboard: NSPasteboard { NSPasteboard(name: .init("DragEndTests")) }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions = [], for view: NSView?, classes: [AnyClass],
                                searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
                                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    func resetSpringLoading() {}
}
