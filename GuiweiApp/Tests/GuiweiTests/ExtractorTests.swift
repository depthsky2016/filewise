import XCTest
@testable import Guiwei

final class ExtractorTests: XCTestCase {
    private var temporaryDirectory: URL!

    override func setUpWithError() throws {
        let name = "FilewiseExtractorTests-" + UUID().uuidString
        temporaryDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let temporaryDirectory {
            try? FileManager.default.removeItem(at: temporaryDirectory)
        }
    }

    // 65MB 纯文本文件：只读开头（索引上限 × 4 字节），不整文件读入内存。
    // 以前超过 64 MB 的直接跳过、搜不到；现在开头照样进索引，并且明显没有整读（<2s）。
    func testExtractForIndexReadsOnlyHeadOfOversizedTextFile() async throws {
        let url = temporaryDirectory.appendingPathComponent("huge.txt")
        let size = 65 * 1024 * 1024
        let data = Data(repeating: 0x61, count: size)
        try data.write(to: url)

        let start = Date()
        let result = await Extractor.extractForIndex(url)
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertEqual(result.text.count, Extractor.indexMax)
        XCTAssertLessThan(elapsed, 2.0)
    }

    // 按字节截断切在多字节字符中间：不能留下替换符
    func testExtractTextDropsHalfCharacterAtByteCut() throws {
        let url = temporaryDirectory.appendingPathComponent("cjk.txt")
        try Data(("a" + String(repeating: "文", count: 100)).utf8).write(to: url)   // 1 + 300 字节，预算 40 字节切在字中间
        let text = Extractor.extractText(url, maxChars: 10)
        XCTAssertFalse(text.unicodeScalars.contains("\u{FFFD}"))
        XCTAssertEqual(text, "a" + String(repeating: "文", count: 13))
    }

    // 对照组：远小于上限的文本文件必须照常读出内容，确认限制没有误伤正常文件。
    func testExtractForIndexReadsNormalSizedTextFile() async throws {
        let url = temporaryDirectory.appendingPathComponent("small.txt")
        try Data("hello filewise".utf8).write(to: url)
        let result = await Extractor.extractForIndex(url)
        XCTAssertEqual(result.text, "hello filewise")
    }

    // MARK: v0.7.4 F13 大图 OCR 降采样

    /// 渲染一张带文字的位图并写成 PNG / JPEG（系统字体，中英混排，铺满画面）。
    @discardableResult
    private func writeTextImage(_ name: String, width: Int, height: Int, fontSize: CGFloat) throws -> URL {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0.97, green: 0.97, blue: 0.98, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let lines = [
            "Quarterly Report 2026 Revenue grew 18 percent year over year",
            "发票号码 12345678 开票日期 2026年09月18日 价税合计 1200.00 元",
            "Attention Is All You Need Vaswani NeurIPS 2017 arXiv 1706.03762",
            "会议纪要 产品评审会 议题 v0.7.4 发布范围 参会人 张三 李四",
        ]
        let previous = NSGraphicsContext.current
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        var y = CGFloat(height) - fontSize * 2, i = 0
        while y > fontSize * 2 {
            (lines[i % lines.count] as NSString).draw(at: NSPoint(x: fontSize * 2, y: y),
                withAttributes: [.font: NSFont.systemFont(ofSize: fontSize), .foregroundColor: NSColor(white: 0.1, alpha: 1)])
            y -= fontSize * 1.7; i += 1
        }
        NSGraphicsContext.current = previous
        let url = temporaryDirectory.appendingPathComponent(name)
        let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
        let data = try XCTUnwrap(rep.representation(using: name.hasSuffix(".png") ? .png : .jpeg, properties: [:]))
        try data.write(to: url)
        return url
    }

    func testDecodeForOCRLeavesImagesWithinLimitUntouched() throws {
        let small = try writeTextImage("small.png", width: 2000, height: 1200, fontSize: 28)
        let cgSmall = try XCTUnwrap(Extractor.decodeForOCR(small))
        XCTAssertEqual(cgSmall.width, 2000); XCTAssertEqual(cgSmall.height, 1200)
        // 正好等于上限：不缩（只有「超过」才缩）
        let edge = try writeTextImage("edge.png", width: 3000, height: 1500, fontSize: 28)
        let cgEdge = try XCTUnwrap(Extractor.decodeForOCR(edge))
        XCTAssertEqual(cgEdge.width, 3000); XCTAssertEqual(cgEdge.height, 1500)
    }

    func testDecodeForOCRDownsamplesLongEdgeToLimitKeepingAspect() throws {
        let wide = try writeTextImage("wide.png", width: 4096, height: 2304, fontSize: 30)
        let cgWide = try XCTUnwrap(Extractor.decodeForOCR(wide))
        XCTAssertEqual(max(cgWide.width, cgWide.height), Extractor.ocrMaxPixel)
        XCTAssertEqual(Double(cgWide.width) / Double(cgWide.height), 4096.0 / 2304.0, accuracy: 0.01, "宽高比必须保持")

        let tall = try writeTextImage("tall.png", width: 1170, height: 6000, fontSize: 24)   // 长截图
        let cgTall = try XCTUnwrap(Extractor.decodeForOCR(tall))
        XCTAssertEqual(cgTall.height, Extractor.ocrMaxPixel)
        XCTAssertEqual(Double(cgTall.width) / Double(cgTall.height), 1170.0 / 6000.0, accuracy: 0.01)
    }

    func testDecodeForOCRHonoursCustomLimitAndRejectsNonImages() throws {
        let url = try writeTextImage("mid.png", width: 1600, height: 900, fontSize: 24)
        let cg = try XCTUnwrap(Extractor.decodeForOCR(url, maxPixel: 800))
        XCTAssertEqual(max(cg.width, cg.height), 800)
        let junk = temporaryDirectory.appendingPathComponent("not-an-image.png")
        try Data("this is not an image".utf8).write(to: junk)
        XCTAssertNil(Extractor.decodeForOCR(junk), "不是图片：返回 nil，不崩")
        XCTAssertNil(Extractor.decodeForOCR(temporaryDirectory.appendingPathComponent("missing.png")))
    }

    /// 降采样前后 OCR 文本对比：整图（旧路径：NSImage 解整图）vs 现路径（长边 > 3000 缩到 3000）。
    /// 比较用去掉空白后的字符二元组 Dice 系数。Vision 对个别尺寸会静默返回空——整图那一侧为空就只报告、不比较。
    func testOCRTextBeforeAndAfterDownsample() async throws {
        let url = try writeTextImage("doc4k.png", width: 4096, height: 2304, fontSize: 30)
        let full = try XCTUnwrap(NSImage(contentsOf: url)?.cgImage(forProposedRect: nil, context: nil, hints: nil))
        XCTAssertEqual(max(full.width, full.height), 4096)
        let before = await Extractor.ocrCGImage(full)
        let after = await Extractor.ocrImage(url)
        func bigrams(_ s: String) -> [String: Int] {
            let chars = Array(s.filter { !$0.isWhitespace })
            var counts: [String: Int] = [:]
            if chars.count > 1 { for i in 0..<(chars.count - 1) { counts[String(chars[i...i + 1]), default: 0] += 1 } }
            return counts
        }
        func dice(_ a: String, _ b: String) -> Double {
            let x = bigrams(a), y = bigrams(b)
            let total = x.values.reduce(0, +) + y.values.reduce(0, +)
            guard total > 0 else { return 1 }
            let common = x.reduce(0) { $0 + min($1.value, y[$1.key] ?? 0) }
            return Double(2 * common) / Double(total)
        }
        print(String(format: "[F13 ocr] 4096x2304 文字图：整图 %d 字 · 降采样后 %d 字 · Dice = %.3f", before.count, after.count, dice(before, after)))
        XCTAssertGreaterThan(after.count, 200, "降采样后必须仍能读出文字")
        XCTAssertTrue(after.contains("12345678"), "发票号要原样读出")
        if before.isEmpty { return }
        XCTAssertGreaterThan(dice(before, after), 0.9, "降采样前后识别文本应基本一致")
    }
}
