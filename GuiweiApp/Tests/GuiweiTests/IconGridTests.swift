import XCTest
import CoreGraphics
@testable import Guiwei

// E 线：图标视图的纯逻辑（格子几何、方向键、点选 / 连选 / 框选）。视图层只把这些结果接到 SwiftUI 上。
final class IconGridTests: XCTestCase {
    /// 图标 84 → 格子 120 × 156；宽 640：可用 608，每列占 128，一行 4 列
    private let lay = IconGridLayout(iconSize: 84, width: 640)

    func testColumnsFollowWidthAndIconSize() {
        XCTAssertEqual(lay.cellWidth, 120)
        XCTAssertEqual(lay.columns, 4)
        XCTAssertEqual(IconGridLayout(iconSize: 84, width: 100).columns, 1, "再窄也至少一列")
        XCTAssertEqual(IconGridLayout(iconSize: 48, width: 640).columns, 6, "图标小了列数变多")
        XCTAssertEqual(IconGridLayout(iconSize: 192, width: 640).columns, 2)
        XCTAssertEqual(lay.rows(count: 0), 0); XCTAssertEqual(lay.rows(count: 4), 1); XCTAssertEqual(lay.rows(count: 5), 2)
    }

    func testFramesTileWithoutOverlapAndFitContentHeight() {
        let f0 = lay.frame(of: 0), f1 = lay.frame(of: 1), f4 = lay.frame(of: 4)
        XCTAssertEqual(f0.origin, CGPoint(x: 16, y: 16))
        XCTAssertEqual(f1.minX, f0.maxX + IconGridLayout.columnSpacing)
        XCTAssertEqual(f4.minY, f0.maxY + IconGridLayout.rowSpacing, "第 5 个换到第二行")
        XCTAssertEqual(f4.minX, f0.minX)
        XCTAssertEqual(lay.contentHeight(count: 5), f4.maxY + IconGridLayout.padding)
        XCTAssertFalse(lay.frame(of: 0).intersects(lay.frame(of: 1)))
        // 4 列占的宽度 + 左右边距不超过可用宽度
        XCTAssertLessThanOrEqual(lay.frame(of: 3).maxX + IconGridLayout.padding, 640)
    }

    func testHitTestingFindsCellsAndMissesGaps() {
        XCTAssertEqual(lay.index(at: CGPoint(x: 20, y: 20), count: 10), 0)
        XCTAssertEqual(lay.index(at: CGPoint(x: lay.frame(of: 5).midX, y: lay.frame(of: 5).midY), count: 10), 5)
        XCTAssertNil(lay.index(at: CGPoint(x: lay.frame(of: 0).maxX + 3, y: 30), count: 10), "列间隙")
        XCTAssertNil(lay.index(at: CGPoint(x: 5, y: 5), count: 10), "内边距")
        XCTAssertNil(lay.index(at: CGPoint(x: lay.frame(of: 7).midX, y: lay.frame(of: 7).midY), count: 6), "超出个数的位置没有格子")
        XCTAssertNil(lay.index(at: CGPoint(x: 20, y: 20), count: 0))
    }

    func testRubberBandHitsExactlyTheIntersectingCells() {
        // 框住第 0、1 格的一部分
        let r1 = CGRect(x: lay.frame(of: 0).midX, y: 30, width: lay.cellWidth, height: 40)
        XCTAssertEqual(lay.indices(in: r1, count: 20), [0, 1])
        // 跨两行两列：1、2、5、6
        let r2 = CGRect(x: lay.frame(of: 1).midX, y: lay.frame(of: 1).maxY - 10, width: lay.cellWidth, height: 40)
        XCTAssertEqual(lay.indices(in: r2, count: 20), [1, 2, 5, 6])
        // 只在列间隙里的细框：什么都不中
        let gap = CGRect(x: lay.frame(of: 0).maxX + 1, y: 30, width: 4, height: 40)
        XCTAssertEqual(lay.indices(in: gap, count: 20), [])
        // 超出个数的格子不算
        XCTAssertEqual(lay.indices(in: CGRect(x: 0, y: 0, width: 640, height: 2000), count: 6), Array(0..<6))
        // 没有任何格子
        XCTAssertEqual(lay.indices(in: CGRect(x: 0, y: 0, width: 640, height: 2000), count: 0), [])
        // 框在内边距以外（左上角空白）
        XCTAssertEqual(lay.indices(in: CGRect(x: 0, y: 0, width: 10, height: 10), count: 20), [])
    }

    func testArrowNavigationByRowsAndColumns() {
        XCTAssertEqual(lay.neighbor(of: 5, .right, count: 10), 6)
        XCTAssertEqual(lay.neighbor(of: 3, .right, count: 10), 4, "行尾再右 = 下一行行首（访达行为）")
        XCTAssertEqual(lay.neighbor(of: 4, .left, count: 10), 3)
        XCTAssertEqual(lay.neighbor(of: 0, .left, count: 10), 0, "到头不动")
        XCTAssertEqual(lay.neighbor(of: 9, .right, count: 10), 9)
        XCTAssertEqual(lay.neighbor(of: 5, .up, count: 10), 1, "上 = 少一行")
        XCTAssertEqual(lay.neighbor(of: 2, .up, count: 10), 2, "第一行再上不动")
        XCTAssertEqual(lay.neighbor(of: 1, .down, count: 10), 5)
        XCTAssertEqual(lay.neighbor(of: 3, .down, count: 10), 7)
        XCTAssertEqual(lay.neighbor(of: 3, .down, count: 6), 5, "下一行比较短：落在最后一个")
        XCTAssertEqual(lay.neighbor(of: 5, .down, count: 6), 5, "最后一行再下不动")
        XCTAssertEqual(lay.neighbor(of: 0, .down, count: 1), 0)
    }

    func testClickSemantics() {
        // 普通点击：只选它
        XCTAssertEqual(IconSelection.click(3, command: false, shift: false, current: [1, 2], anchor: 1),
                       IconSelectionResult(selected: [3], anchor: 3, lead: 3))
        // ⌘ 点击：切换
        XCTAssertEqual(IconSelection.click(3, command: true, shift: false, current: [1], anchor: 1).selected, [1, 3])
        XCTAssertEqual(IconSelection.click(1, command: true, shift: false, current: [1, 3], anchor: 1).selected, [3])
        // ⇧ 点击：从起点连到这里，起点不变
        let r = IconSelection.click(5, command: false, shift: true, current: [2], anchor: 2)
        XCTAssertEqual(r.selected, [2, 3, 4, 5]); XCTAssertEqual(r.anchor, 2); XCTAssertEqual(r.lead, 5)
        XCTAssertEqual(IconSelection.click(0, command: false, shift: true, current: [2], anchor: 2).selected, [0, 1, 2], "往回连")
        // 没有起点时用现有选区里最前面的
        XCTAssertEqual(IconSelection.click(4, command: false, shift: true, current: [3], anchor: nil).selected, [3, 4])
        // ⌘⇧：并进现有选区
        XCTAssertEqual(IconSelection.click(7, command: true, shift: true, current: [0, 5], anchor: 5).selected, [0, 5, 6, 7])
    }

    func testMovingWithTheKeyboard() {
        // 没选中任何东西：任意方向先落到第一个
        for d in [GridDirection.left, .right, .up, .down] {
            XCTAssertEqual(IconSelection.move(d, shift: false, current: [], anchor: nil, lead: nil, layout: lay, count: 10).selected, [0])
        }
        // 从选中项出发
        let down = IconSelection.move(.down, shift: false, current: [1], anchor: 1, lead: 1, layout: lay, count: 10)
        XCTAssertEqual(down, IconSelectionResult(selected: [5], anchor: 5, lead: 5))
        // 没有 lead 记录（例如鼠标框选后）：向后走从选区最大的出发，向前走从最小的出发
        XCTAssertEqual(IconSelection.move(.right, shift: false, current: [2, 3], anchor: nil, lead: nil, layout: lay, count: 10).selected, [4])
        XCTAssertEqual(IconSelection.move(.left, shift: false, current: [2, 3], anchor: nil, lead: nil, layout: lay, count: 10).selected, [1])
        // ⇧ 扩选：起点不动，lead 前进
        let s1 = IconSelection.move(.right, shift: true, current: [2], anchor: 2, lead: 2, layout: lay, count: 10)
        XCTAssertEqual(s1.selected, [2, 3]); XCTAssertEqual(s1.anchor, 2)
        let s2 = IconSelection.move(.down, shift: true, current: s1.selected, anchor: s1.anchor, lead: s1.lead, layout: lay, count: 10)
        XCTAssertEqual(s2.selected, Set(2...7), "从起点 2 到新落点 7")
        // ⇧ 往回收
        let s3 = IconSelection.move(.up, shift: true, current: s2.selected, anchor: s2.anchor, lead: s2.lead, layout: lay, count: 10)
        XCTAssertEqual(s3.selected, [2, 3])
        // 空列表
        XCTAssertEqual(IconSelection.move(.down, shift: false, current: [], anchor: nil, lead: nil, layout: lay, count: 0).selected, [])
    }

    func testRubberBandAdditiveKeepsTheBaseSelection() {
        XCTAssertEqual(IconSelection.rubber(base: [9], hits: [1, 2], additive: true), [1, 2, 9])
        XCTAssertEqual(IconSelection.rubber(base: [9], hits: [1, 2], additive: false), [1, 2])
        XCTAssertEqual(IconSelection.rubber(base: [], hits: [], additive: false), [])
    }

    func testIconSizePrefsClampAndPersist() {
        XCTAssertEqual(ViewPrefs.clampIconSize(10), ViewPrefs.iconSizeRange.lowerBound)
        XCTAssertEqual(ViewPrefs.clampIconSize(1000), ViewPrefs.iconSizeRange.upperBound)
        XCTAssertEqual(ViewPrefs.clampIconSize(100), 100)
    }
}
