import Foundation
import FilewiseCore
import AppKit
import PDFKit
import Vision
import ImageIO

// 全部本地、零外部 CLI 依赖：PDFKit(PDF) + Vision(图片/扫描件 OCR) + NSAttributedString(Office) + 直读(文本)
//
// 内存：Foundation / PDFKit / AppKit 读文件时把内容放进自动释放池，而索引循环是一个几小时不停的 async 任务，
// 只要线程没有真正挂起，池子就不排空——连续读 3 万个文本文件，已经没人用的内容能攒到 480 MB。
// 所以每个会读文件内容的同步步骤都自带 autoreleasepool，用完当场还；新加抽取路径时照做。
enum Extractor {
    static let snippetMax = 1800
    /// 索引正文上限：避免把日志/导出文件无限塞进内存和 SQLite；搜索对绝大多数办公文件已足够，命名仍使用更小的 snippetMax。
    /// 200,000 → 50,000（v0.7.4）：索引库里文本占大头，5 万字符对找文件足够；机器生成的 json / log / csv 等另按 5,000 截（见 ContentIndexLimits）。
    static let indexMax = ContentIndexLimits.maxChars

    // 抽取质量：命名置信度的输入之一。原生文本最可信，OCR 次之，仅元数据更弱，空最弱。
    enum ExtractionQuality: Sendable { case native, ocr, metaOnly, empty }
    static func quality(of source: String) -> ExtractionQuality {
        switch source {
        case "pdf-text", "text", "office": return .native
        case "pdf-ocr", "image-ocr":       return .ocr
        case "pdf":                         return .metaOnly   // 是 PDF 但只拿到元数据/读不出正文
        default:                            return .empty       // skip / 空 / online
        }
    }

    // 云盘「在线文件」（dataless，仅云端占位）判断——纯元数据，绝不触发下载。
    // iCloud 有权威下载状态；三方 File Provider（Dropbox/Google Drive/OneDrive）无该键 →
    // 用 dataless 特征：逻辑大小>0 但本地分配 0 字节（内容没落地）。
    static func isOnlineOnly(_ url: URL) -> Bool {
        autoreleasepool {
            guard let v = try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey, .fileSizeKey, .totalFileAllocatedSizeKey]) else { return false }
            if let st = v.ubiquitousItemDownloadingStatus { return st == .notDownloaded }
            if let logical = v.fileSize, logical > 0, let alloc = v.totalFileAllocatedSize { return alloc == 0 }
            return false
        }
    }

    // 用户显式要求时才下载（materialize）在线文件：iCloud 触发下载 + 协调读等它落地；三方 File Provider 靠协调读触发。
    static func materialize(_ url: URL) async {
        try? FileManager.default.startDownloadingUbiquitousItem(at: url)   // iCloud；三方无害
        // 等最多 ~30s 落地（每 0.5s 探一次），期间用协调读推动 File Provider materialize
        for _ in 0..<60 {
            if !isOnlineOnly(url) { return }
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let coord = NSFileCoordinator(); var err: NSError?
                coord.coordinate(readingItemAt: url, options: [], error: &err) { _ in }
                cont.resume()
            }
            if !isOnlineOnly(url) { return }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
    }

    static let imageExt: Set<String> = ["png","jpg","jpeg","heic","heif","webp","gif","tiff","tif","bmp"]
    static let officeExt: Set<String> = ["doc","docx","rtf","odt","rtfd","html","htm","webarchive","pages"]
    static let textExt: Set<String> = ["txt","md","markdown","csv","tsv","json","log","yaml","yml",
        "py","js","ts","tsx","jsx","swift","go","rs","java","c","cpp","h","sh","sql","xml","srt","vtt"]

    // async：OCR 走 Vision 新版 async API（见 ocrCGImage）。非 OCR 分支是纯 CPU 同步活，
    // 因本函数 nonisolated，被 @MainActor 处 await 时整体在后台执行器上跑，不占主线程。
    static func extract(_ url: URL, allowDownload: Bool = false) async -> (text: String, source: String) {
        // 云盘在线文件：默认绝不为起名偷偷下载（省流量、守「纯本地」预期）。用户显式要求才 materialize。
        if isOnlineOnly(url) {
            if !allowDownload { return ("", "online") }
            await materialize(url)
            if isOnlineOnly(url) { return ("", "online") }   // 下载没成功（离线/超时）→ 仍不强读
        }
        let ext = url.pathExtension.lowercased()
        if ext == "pdf" { return await extractPDF(url) }
        if imageExt.contains(ext) { return (clip(await ocrImage(url)), "image-ocr") }
        if officeExt.contains(ext) { return (clip(extractAttributed(url)), "office") }
        if textExt.contains(ext) { return (clip(extractText(url, maxChars: snippetMax)), "text") }
        return ("", "skip")
    }

    /// 内容索引专用抽取：尽可能读取完整正文，不复用命名时的「前几页/1800 字」限制。
    /// 仍严格不为云盘在线文件偷偷下载；索引只收本地已经落地的内容。
    static func extractForIndex(_ url: URL) async -> (text: String, source: String) {
        if isOnlineOnly(url) { return ("", "online") }
        let ext = url.pathExtension.lowercased()
        if ext == "pdf" { return await extractPDFForIndex(url) }
        if imageExt.contains(ext) { return (clipIndex(await ocrImage(url)), "image-ocr") }
        if officeExt.contains(ext) { return (clipIndex(extractAttributed(url)), "office") }
        if textExt.contains(ext) { return (clipIndex(extractText(url, maxChars: indexMax)), "text") }
        return ("", "metadata")
    }

    static func clip(_ s: String) -> String { String(s.prefix(snippetMax)) }
    static func clipIndex(_ s: String) -> String { String(s.prefix(indexMax)) }

    /// 纯文本 / Office 读前的大小上限：整文件读入内存再截断，无上限时超大文件会直接 OOM。
    /// PDF 走 PDFKit 逐页读、不整体读入内存，不受此限制。
    static let maxPlainReadBytes = 64 * 1024 * 1024

    static func oversized(_ url: URL) -> Bool {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        return size > maxPlainReadBytes
    }

    /// 只读文件开头：调用方最多要 maxChars 个字符，一个字符最多 4 个 UTF-8 字节，所以读 maxChars × 4 字节就够。
    /// 以前是整文件读进内存再截断（上限 64 MB），索引一个大日志就白占几十 MB。
    static func extractText(_ url: URL, maxChars: Int) -> String {
        autoreleasepool { readText(url, maxChars: maxChars) }
    }

    private static func readText(_ url: URL, maxChars: Int) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        let budget = maxChars * 4
        guard let data = try? handle.read(upToCount: budget + 1), !data.isEmpty else { return "" }
        let truncated = data.count > budget
        var text = String(decoding: truncated ? data.prefix(budget) : data, as: UTF8.self)
        // 按字节截断可能把最后一个字符切成两半，解码成替换符：去掉
        if truncated { while text.unicodeScalars.last == "\u{FFFD}" { text.unicodeScalars.removeLast() } }
        return text
    }

    static func extractAttributed(_ url: URL) -> String {
        if oversized(url) { return "" }
        return autoreleasepool {
            guard let a = try? NSAttributedString(url: url, options: [:], documentAttributes: nil) else { return "" }
            // a.string 桥接过来的仍是富文本存储的引用：复制成原生字符串，富文本本身才能随池子释放
            var text = a.string
            text.makeContiguousUTF8()
            return text
        }
    }

    /// 把一页渲染成位图送 OCR。每页都重新打开一次文档：PDFKit 会把渲染过的页的解码图留在文档对象里，
    /// 带签章 / 水印叠加图（JPEG + 灰度蒙版）的扫描页每页留约 43 MB，35 页的合同一路涨到 820 MB，文档释放后分配器也迟迟不还（静置后还占 500 MB 以上）。
    /// 逐页重开后同一份文件峰值 330 MB、读完约 150 MB，识别文字逐字相同，耗时不变（2026-12-28 实测）。
    static func renderForOCR(_ url: URL, page index: Int) -> CGImage? {
        autoreleasepool {
            guard let doc = PDFDocument(url: url) else { return nil }
            if doc.isLocked { _ = doc.unlock(withPassword: "") }
            guard let page = doc.page(at: index) else { return nil }
            let box = page.bounds(for: .mediaBox)
            let scale = max(1.0, min(3.0, 2200.0 / max(box.width, box.height)))
            let size = CGSize(width: box.width * scale, height: box.height * scale)
            return page.thumbnail(of: size, for: .mediaBox).cgImage(forProposedRect: nil, context: nil, hints: nil)
        }
    }

    /// 一页的文本层，复制成原生字符串后随即释放该页的排版对象。
    private static func pageString(_ doc: PDFDocument, page index: Int) -> String? {
        autoreleasepool {
            guard var text = doc.page(at: index)?.string else { return nil }
            text.makeContiguousUTF8()
            return text
        }
    }

    static func extractPDF(_ url: URL) async -> (String, String) {
        guard let doc = autoreleasepool(invoking: { PDFDocument(url: url) }) else { return ("", "pdf") }
        if doc.isLocked { _ = doc.unlock(withPassword: "") }   // 加密：试空密码
        if doc.isLocked { return ("", "pdf") }                  // 仍锁，读不了

        // 0) 元数据收割（免费高信号：Title/Subject 常常就是好名字）
        var meta = ""
        let attrs = autoreleasepool { doc.documentAttributes ?? [:] }
        for key in [PDFDocumentAttribute.titleAttribute, PDFDocumentAttribute.subjectAttribute, PDFDocumentAttribute.keywordsAttribute] {
            if let v = (attrs[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty { meta += v + "\n" }
        }

        // 页选择：短文档（≤3 页）全读；长文档读前 2 页 + 末页（合同签署日、DOI/参考文献常在末页）
        let pageCount = doc.pageCount
        let pageIdxs: [Int] = pageCount <= 3 ? Array(0..<pageCount) : [0, 1, pageCount - 1]

        // 1) 文本层（只读选页）+ 质量门
        var pageText = ""
        for i in pageIdxs {
            if let t = pageString(doc, page: i)?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
                pageText += t + "\n"
            }
            if pageText.count >= 600 { break }   // 攒够命名所需就早停
        }
        let pt = pageText.trimmingCharacters(in: .whitespacesAndNewlines)
        // 文本层「充分且可读」才直接采信（绝大多数 PDF 的快路径，不做多余 OCR）。
        // 门槛提到 200：整页文档只解出百来字＝解码失败信号。老版增值税电子普通发票用无 ToUnicode 的 CID 字体，
        // PDFKit 只解得出发票代码/机器编号等 ASCII 字段（实测海南票仅 122 字、零发票词），必须落到 OCR 兜底。
        if pt.count >= 200 && isReadable(pt) { return (clip(meta + pt), "pdf-text") }

        // 2) 文本层稀薄/乱码 → 渲染页面 OCR。涵盖：① 扫描件（本无文本层）② CID 字体 PDFKit 解不出正文的老版发票等
        var ocrText = ""
        for i in pageIdxs {
            if let cg = renderForOCR(url, page: i) {
                let o = (await ocrCGImage(cg)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !o.isEmpty { ocrText += o + "\n" }
            }
            if ocrText.count >= 600 { break }
        }
        ocrText = ocrText.trimmingCharacters(in: .whitespacesAndNewlines)
        // OCR 明显更丰富（海南票 PDFKit 122 字 vs OCR 692 字），或文本层根本乱码 → 用 OCR；
        // 否则（OCR 没读出更多）仍采信文本层，绝不因兜底反而丢内容。
        if !ocrText.isEmpty && (ocrText.count > pt.count + 40 || !isReadable(pt)) {
            return (clip(meta + ocrText), "pdf-ocr")
        }
        if pt.count >= 20 && isReadable(pt) { return (clip(meta + pt), "pdf-text") }
        let combined = (meta + ocrText).trimmingCharacters(in: .whitespacesAndNewlines)
        return combined.isEmpty ? ("", "pdf") : (clip(combined), "pdf-ocr")
    }

    /// 索引 PDF 的完整正文。文本层 PDF 直接逐页读；扫描/CID PDF 才进入逐页 OCR，串行由索引器调度。
    static func extractPDFForIndex(_ url: URL) async -> (String, String) {
        guard let doc = autoreleasepool(invoking: { PDFDocument(url: url) }) else { return ("", "pdf") }
        if doc.isLocked { _ = doc.unlock(withPassword: "") }
        if doc.isLocked { return ("", "pdf") }

        var meta = ""
        let attrs = autoreleasepool { doc.documentAttributes ?? [:] }
        for key in [PDFDocumentAttribute.titleAttribute, PDFDocumentAttribute.subjectAttribute, PDFDocumentAttribute.keywordsAttribute] {
            if let v = (attrs[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty { meta += v + "\n" }
        }

        var pageText = ""
        for i in 0..<doc.pageCount {
            guard let t = pageString(doc, page: i), !t.isEmpty else { continue }
            pageText += t + "\n"
            if pageText.count >= indexMax { return (clipIndex(meta + pageText), "pdf-text") }
        }
        let readable = isReadable(pageText)
        if pageText.count >= 20 && readable { return (clipIndex(meta + pageText), "pdf-text") }

        var ocrText = ""
        for i in 0..<doc.pageCount {
            if let cg = renderForOCR(url, page: i) {
                let o = (await ocrCGImage(cg)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !o.isEmpty { ocrText += o + "\n" }
            }
            if ocrText.count >= indexMax { break }
        }
        if !ocrText.isEmpty { return (clipIndex(meta + ocrText), "pdf-ocr") }
        return pageText.isEmpty ? (clipIndex(meta), "pdf") : (clipIndex(meta + pageText), "pdf-text")
    }

    // 文本层质量门：可读字符（中英数 / CJK / 空白）占比 ≥50% → 真文本；否则乱码（CID 字体等）
    static func isReadable(_ s: String) -> Bool {
        var good = 0, total = 0
        for u in s.unicodeScalars {
            total += 1
            if u == " " || u == "\n" || u == "\t" || CharacterSet.alphanumerics.contains(u) || (0x2E80...0xFAFF).contains(u.value) { good += 1 }
        }
        return total > 0 && good * 2 >= total
    }

    // Vision 的 recognitionLanguages 是**优先级序列**，不是集合——排在前面的语言会被优先假设。
    // 中文恒在首位会拉低英文识别精度（英文用户的每一份 OCR 都吃这个亏），所以首位跟界面语言走。
    static var ocrLangs: [String] {
        Loc.shared.language == "en"
            ? ["en-US", "zh-Hans", "zh-Hant", "ja-JP", "ru-RU"]
            : ["zh-Hans", "zh-Hant", "en-US", "ja-JP", "ru-RU"]
    }

    static func ocrImage(_ url: URL) async -> String {
        guard let cg = decodeForOCR(url) else { return "" }
        return await ocrCGImage(cg)
    }

    /// 送进 Vision 的图片长边上限（像素）。
    /// v0.7.4 F13：5K 屏截图 / 相机原图（1,200 万～4,800 万像素）原来整图解码成位图再送 OCR，
    /// 48 MP 的 JPEG 峰值内存约 300 MB。长边超过这个值时，解码阶段直接用 ImageIO 缩略图缩到它
    /// （只读到需要的分辨率，不先解整图）。实测（同一张图、交替配对）：峰值内存 48 MP 300 → 156 MB、
    /// 24 MP 205 → 140 MB；OCR 耗时基本持平（Vision 内部本来就会缩）；识别文本在真实截图上与整图一致，
    /// 长截图（1170×10200）反而更好——整图喂给 Vision 会把正文识成乱码。
    /// 已知：Vision 对个别尺寸会静默返回空（实测 63 个「真实截图 × 缩放」里 1 个，整图尺寸同样会遇到），
    /// 与缩不缩无关，这里不为它多跑一遍（无文字的大照片会白白翻倍耗时）。
    static let ocrMaxPixel = 3000

    /// 解码一张图用于 OCR：长边 ≤ ocrMaxPixel 走原路径（NSImage，行为不变）；
    /// 更大的走 ImageIO 缩略图（保持宽高比、应用 EXIF 朝向）。缩略图失败时退回原路径。
    static func decodeForOCR(_ url: URL, maxPixel: Int = ocrMaxPixel) -> CGImage? {
        autoreleasepool { decodeImage(url, maxPixel: maxPixel) }
    }

    private static func decodeImage(_ url: URL, maxPixel: Int) -> CGImage? {
        if let src = CGImageSourceCreateWithURL(url as CFURL, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
           let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
           let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
           max(w, h) > maxPixel {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                kCGImageSourceCreateThumbnailWithTransform: true,
            ]
            if let thumbnail = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary) { return thumbnail }
        }
        guard let img = NSImage(contentsOf: url) else { return nil }
        return img.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    // OCR 核心。macOS 15+ 走 Vision 新版 Swift 原生 async API（RecognizeTextRequest）：
    // 旧的 VNRecognizeTextRequest + VNImageRequestHandler.perform 在 macOS 26/27 上会死锁不返回
    // （实测 12s 超时仍 done=false → 每张图都读成空 → 全部「内容为空」），新 API 不受此影响。
    // macOS 14 无新 API，退回旧路径（14 上旧 API 不死锁；保留超时安全网兜底）。
    static func ocrCGImage(_ cg: CGImage) async -> String {
        if Task.isCancelled { return "" }   // 取消检查点：选中已切走的识别不再占用 Vision（调用方发现已取消会整个丢弃结果）
        if #available(macOS 15.0, *) {
            var req = RecognizeTextRequest()
            req.recognitionLevel = .accurate
            req.usesLanguageCorrection = true
            req.recognitionLanguages = ocrLangs.map { Locale.Language(identifier: $0) }
            do {
                let obs = try await req.perform(on: cg)
                return obs.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
            } catch {
                NSLog("Filewise: OCR 失败 \(error)")  // loc:keep -- 诊断日志，非用户界面文案
                return ""
            }
        }
        return ocrLegacy(cg)
    }

    // macOS 14 兜底：旧 VNRecognizeTextRequest（该系统上不死锁）。硬超时仅作安全网。
    static func ocrLegacy(_ cg: CGImage) -> String {
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.usesLanguageCorrection = true
        req.recognitionLanguages = ocrLangs
        let handler = VNImageRequestHandler(cgImage: cg, options: [:])
        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            try? handler.perform([req])
            sem.signal()
        }
        if sem.wait(timeout: .now() + 10) == .timedOut {
            NSLog("Filewise: OCR 超时(>10s)，跳过内容读取")  // loc:keep -- 诊断日志，非用户界面文案
            return ""
        }
        let lines = (req.results ?? []).compactMap { $0.topCandidates(1).first?.string }
        return lines.joined(separator: "\n")
    }
}
