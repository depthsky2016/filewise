import XCTest
import AppKit
import PDFKit
@testable import Guiwei

/// 扫描版 PDF 逐页渲染时，内存不能随页数一直涨（2026-12-28：35 页的扫描合同曾把 App 顶到 820 MB）。
final class ScannedPDFMemoryTests: XCTestCase {
    private var dir: URL!
    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("fw-scan-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    /// 每页一张整页 JPEG，上面叠一张带灰度蒙版的 JPEG（电子签章 / 水印的常见存法）。
    /// 叠加图是关键：真实合同里只有带它的页会被 PDFKit 留下约 43 MB 解码图，只有整页 JPEG 的页不会。
    private func makeScan(pages: Int) throws -> URL {
        let url = dir.appendingPathComponent("scan.pdf")
        var box = CGRect(x: 0, y: 0, width: 595, height: 842)
        let pdf = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &box, nil))
        for i in 0..<pages {
            try autoreleasepool {
                let ctx = try XCTUnwrap(CGContext(data: nil, width: 2100, height: 2970, bitsPerComponent: 8, bytesPerRow: 0,
                                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
                ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 2100, height: 2970))
                ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1)); ctx.fill(CGRect(x: 100, y: 60 * i, width: 1500, height: 40))
                let jpeg = try XCTUnwrap(NSBitmapImageRep(cgImage: try XCTUnwrap(ctx.makeImage())).representation(using: .jpeg, properties: [:]))
                let image = try XCTUnwrap(CGImage(jpegDataProviderSource: try XCTUnwrap(CGDataProvider(data: jpeg as CFData)), decode: nil,
                                                  shouldInterpolate: false, intent: .defaultIntent))
                pdf.beginPDFPage(nil); pdf.draw(image, in: box); pdf.draw(try stamp(i), in: box); pdf.endPDFPage()
            }
        }
        pdf.closePDF()
        return url
    }

    /// JPEG 底图 + 单独的灰度蒙版（PDF 里是 DCTDecode + SMask）。
    private func stamp(_ i: Int) throws -> CGImage {
        let w = 2100, h = 2970
        func context(_ space: CGColorSpace, _ info: CGImageAlphaInfo) throws -> CGContext {
            try XCTUnwrap(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: info.rawValue))
        }
        let color = try context(CGColorSpaceCreateDeviceRGB(), .noneSkipLast)
        color.setFillColor(CGColor(red: 0.8, green: 0, blue: 0, alpha: 1)); color.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let jpeg = try XCTUnwrap(NSBitmapImageRep(cgImage: try XCTUnwrap(color.makeImage())).representation(using: .jpeg, properties: [:]))
        let base = try XCTUnwrap(CGImage(jpegDataProviderSource: try XCTUnwrap(CGDataProvider(data: jpeg as CFData)), decode: nil,
                                         shouldInterpolate: false, intent: .defaultIntent))
        let mask = try context(CGColorSpaceCreateDeviceGray(), .none)
        mask.setFillColor(CGColor(gray: 0.5, alpha: 1)); mask.fillEllipse(in: CGRect(x: 900, y: 200 + 10 * i, width: 400, height: 400))
        return try XCTUnwrap(base.masking(try XCTUnwrap(mask.makeImage())))
    }

    func testRenderingManyScannedPagesDoesNotAccumulateMemory() throws {
        let url = try makeScan(pages: 30)
        for i in 0..<3 { XCTAssertNotNil(Extractor.renderForOCR(url, page: i)) }   // 先热身，排除首次加载框架的固定开销
        let before = IndexMemoryProbeTests.footprintMB()
        for i in 3..<30 {
            let page = try XCTUnwrap(Extractor.renderForOCR(url, page: i))
            XCTAssertEqual(max(page.width, page.height), 2200, accuracy: 2)
        }
        let growth = IndexMemoryProbeTests.footprintMB() - before
        print(String(format: "SCAN-PDF-MEM 27 pages growth=%.0f MB", growth))
        XCTAssertLessThan(growth, 200, "渲染过的页不应留在内存里（旧写法 27 页实测涨 655 MB）")
    }

    func testRenderOutOfRangeAndUnreadableReturnNil() throws {
        let url = try makeScan(pages: 1)
        XCTAssertNil(Extractor.renderForOCR(url, page: 5))
        XCTAssertNil(Extractor.renderForOCR(dir.appendingPathComponent("missing.pdf"), page: 0))
    }
}
