import Foundation
import AppKit
import AVFoundation
import CoreServices
import ImageIO
import PDFKit
import Observation
import UniformTypeIdentifiers
import FilewiseCore

// 简介面板的数据层：读元数据的纯函数（后台线程跑，可单测）+ 一个带「过期结果丢弃」的模型。
// 面板只读展示；权限不在 Filewise 里改（改权限是系统级动作，交给访达的简介窗口）。

/// 文件权限的展示（只读）。
struct PermissionInfo: Equatable, Sendable {
    var mode: UInt16            // st_mode 的低 9 位
    var canRead: Bool           // 当前用户
    var canWrite: Bool

    /// rwxr-xr-x
    var symbolic: String {
        let bits = Array("rwxrwxrwx")
        return String((0..<9).map { mode & (1 << UInt16(8 - $0)) != 0 ? bits[$0] : "-" })
    }
    var octal: String { String(format: "%03o", mode & 0o777) }

    /// 一句话汇总（与访达简介同一类说法）
    var summary: String {
        switch (canRead, canWrite) {
        case (true, true): return L("你可以读取与写入")
        case (true, false): return L("你只能读取")
        case (false, true): return L("你只能写入")
        case (false, false): return L("你没有访问权限")
        }
    }
}

struct ImageInfo: Equatable, Sendable {
    var pixelWidth: Int
    var pixelHeight: Int
    var colorSpace: String?     // 优先 ICC 描述名（sRGB IEC61966-2.1），没有就用色彩模型（RGB / Gray / CMYK）
    var dpi: Double?
}

struct MediaInfo: Equatable, Sendable {
    var duration: TimeInterval?
    var videoSize: CGSize?
    var codecs: [String]        // 如 ["H.264", "AAC"]
}

/// 一个文件的元数据快照（不含需要异步量的：文件夹大小、音视频时长）。
struct FileInfoSnapshot: Equatable, Sendable {
    var url: URL
    var name: String
    var kind: String
    var isDirectory: Bool
    var isPackage: Bool
    var size: Int64?            // 文件的逻辑大小；文件夹 / 包为 nil（异步量）
    var allocated: Int64?
    var created: Date?
    var modified: Date?
    var added: Date?
    var lastOpened: Date?
    var owner: String
    var group: String
    var permission: PermissionInfo?
    var image: ImageInfo?
    var pdfPages: Int?
    var comment: String?
    var tags: [String]
    var contentType: UTType?
    var isOnline = false        // 云盘文件还没下载到本地：读内容会触发下载，所以不读图片 / PDF / 音视频的内容信息
}

enum FileInfoLoader {
    /// 云盘在线文件（dataless）：逻辑大小 > 0 但本地一个块都没有（与列表里 isOnline 同一判据）
    static func isDataless(logical: Int64, allocated: Int64) -> Bool { logical > 0 && allocated == 0 }

    /// 同步读基础元数据。调用方放在后台线程（Spotlight 属性、ImageIO、PDF 都可能慢）。
    static func loadBasic(_ url: URL) -> FileInfoSnapshot {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isPackageKey, .contentTypeKey, .localizedTypeDescriptionKey,
                                         .creationDateKey, .contentModificationDateKey, .addedToDirectoryDateKey,
                                         .tagNamesKey, .fileSizeKey, .totalFileAllocatedSizeKey]
        let v = try? url.resourceValues(forKeys: keys)
        let isPkg = v?.isPackage ?? false
        let isDir = (v?.isDirectory ?? false) && !isPkg
        let type = v?.contentType
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        var perm: PermissionInfo?
        if let p = attrs?[.posixPermissions] as? NSNumber {
            let fm = FileManager.default
            perm = PermissionInfo(mode: UInt16(p.intValue & 0o777), canRead: fm.isReadableFile(atPath: url.path), canWrite: fm.isWritableFile(atPath: url.path))
        }
        var snap = FileInfoSnapshot(
            url: url, name: url.lastPathComponent,
            kind: v?.localizedTypeDescription ?? type?.localizedDescription ?? (isDir ? L("文件夹") : L("文件")),
            isDirectory: isDir, isPackage: isPkg,
            size: (isDir || isPkg) ? nil : Int64(v?.fileSize ?? 0),
            allocated: (isDir || isPkg) ? nil : Int64(v?.totalFileAllocatedSize ?? 0),
            created: v?.creationDate, modified: v?.contentModificationDate, added: v?.addedToDirectoryDate,
            lastOpened: lastOpenedDate(url),
            owner: (attrs?[.ownerAccountName] as? String) ?? "",
            group: (attrs?[.groupOwnerAccountName] as? String) ?? "",
            permission: perm,
            image: nil, pdfPages: nil,
            comment: finderComment(url),
            tags: v?.tagNames ?? [], contentType: type)
        snap.isOnline = !isDir && !isPkg && isDataless(logical: Int64(v?.fileSize ?? 0), allocated: Int64(v?.totalFileAllocatedSize ?? 0))
        if let type, !isDir, !snap.isOnline {   // 在线文件不读内容，免得点一下简介就把它下载下来
            if type.conforms(to: .image) { snap.image = imageInfo(url) }
            else if type.conforms(to: .pdf) { snap.pdfPages = pdfPageCount(url) }
        }
        return snap
    }

    /// ImageIO 只读文件头，不解码整张图。
    static func imageInfo(_ url: URL) -> ImageInfo? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int else { return nil }
        let space = (p[kCGImagePropertyProfileName] as? String) ?? (p[kCGImagePropertyColorModel] as? String)
        let dpi = (p[kCGImagePropertyDPIWidth] as? NSNumber)?.doubleValue
        return ImageInfo(pixelWidth: w, pixelHeight: h, colorSpace: space, dpi: dpi)
    }

    static func pdfPageCount(_ url: URL) -> Int? {
        guard let doc = PDFDocument(url: url) else { return nil }
        return doc.pageCount
    }

    /// 音视频：时长、画面尺寸、编码。AVAsset 的属性是异步加载的；不是音视频的文件调用方不要调。
    static func loadMedia(_ url: URL) async -> MediaInfo? {
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration) else { return nil }
        var codecs: [String] = []
        var size: CGSize?
        if let tracks = try? await asset.load(.tracks) {
            for t in tracks {
                if let descs = try? await t.load(.formatDescriptions) {
                    for d in descs {
                        let name = codecName(CMFormatDescriptionGetMediaSubType(d))
                        if !codecs.contains(name) { codecs.append(name) }
                    }
                }
                if t.mediaType == .video, size == nil, let s = try? await t.load(.naturalSize) { size = s }
            }
        }
        let secs = duration.isNumeric ? CMTimeGetSeconds(duration) : nil
        return MediaInfo(duration: (secs?.isFinite ?? false) ? secs : nil, videoSize: size, codecs: codecs)
    }

    /// 四字符编码 → 人话；认不出的原样给四字符码
    static func codecName(_ code: FourCharCode) -> String {
        switch code {
        case kCMVideoCodecType_H264: return "H.264"
        case kCMVideoCodecType_HEVC: return "HEVC"
        case kCMVideoCodecType_AppleProRes422, kCMVideoCodecType_AppleProRes4444: return "Apple ProRes"
        case kCMVideoCodecType_JPEG: return "JPEG"
        case kAudioFormatMPEG4AAC: return "AAC"
        case kAudioFormatMPEGLayer3: return "MP3"
        case kAudioFormatLinearPCM: return "PCM"
        case kAudioFormatAppleLossless: return "Apple Lossless"
        case kAudioFormatFLAC: return "FLAC"
        case kAudioFormatOpus: return "Opus"
        default:
            let bytes = [UInt8((code >> 24) & 0xFF), UInt8((code >> 16) & 0xFF), UInt8((code >> 8) & 0xFF), UInt8(code & 0xFF)]
            let s = String(bytes: bytes, encoding: .ascii)?.trimmingCharacters(in: .whitespaces) ?? ""
            return s.isEmpty ? String(code) : s
        }
    }

    static func isAudioVideo(_ type: UTType?) -> Bool { type?.conforms(to: .audiovisualContent) ?? false }

    // MARK: 访达备注与「上次打开」

    static let commentAttr = "com.apple.metadata:kMDItemFinderComment"

    /// 访达备注存在扩展属性里（二进制 plist 里的一个字符串），不依赖 Spotlight 有没有建索引。
    static func finderComment(_ url: URL) -> String? {
        guard let data = readXattr(url, commentAttr),
              let s = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? String, !s.isEmpty else { return nil }
        return s
    }

    static func readXattr(_ url: URL, _ name: String) -> Data? {
        let n = getxattr(url.path, name, nil, 0, 0, 0)
        guard n > 0 else { return nil }
        var buf = Data(count: n)
        let got = buf.withUnsafeMutableBytes { getxattr(url.path, name, $0.baseAddress, n, 0, 0) }
        return got > 0 ? buf.prefix(got) : nil
    }

    /// 访达的「上次打开」是 Spotlight 的 kMDItemLastUsedDate。没建索引的位置读不到，返回 nil。
    static func lastOpenedDate(_ url: URL) -> Date? {
        guard let item = MDItemCreateWithURL(nil, url as CFURL) else { return nil }
        return MDItemCopyAttribute(item, kMDItemLastUsedDate) as? Date
    }
}

// MARK: - 打开方式

/// 「这个文件用哪个 App 打开」。读：NSWorkspace 按「在访达里双击」的口径给出（含单文件的绑定）；
/// 写：单文件用 setDefaultApplication(at:toOpenFileAt:)（只影响这一个文件），「全部更改…」用 toOpenContentType（这一类文件的系统默认）。
/// 两个写入口都是系统 API，需要对文件有写权限，某些类型系统会自己弹窗征求用户同意。
enum OpenWithBinding {
    static func current(for file: URL) -> URL? { NSWorkspace.shared.urlForApplication(toOpen: file) }

    static func setForFile(_ app: URL, file: URL) async throws {
        try await NSWorkspace.shared.setDefaultApplication(at: app, toOpenFileAt: file)
    }
    static func setForAll(_ app: URL, type: UTType) async throws {
        try await NSWorkspace.shared.setDefaultApplication(at: app, toOpen: type)
    }
}

// MARK: - 多选概况

enum MultiSelectionSummary {
    struct Kind: Equatable { var name: String; var count: Int }
    /// 按种类计数（个数多的在前，同数按名字）+ 文件的大小合计 + 需要异步量的文件夹
    static func make(_ items: [FileItem]) -> (kinds: [Kind], fileTotal: Int64, folders: [FileItem]) {
        var counts: [String: Int] = [:]
        var total: Int64 = 0
        var folders: [FileItem] = []
        for it in items {
            counts[it.kind.isEmpty ? (it.isDir ? L("文件夹") : L("文件")) : it.kind, default: 0] += 1
            if FolderSizePolicy.isMeasurable(it) { folders.append(it) }
            else if !(it.isDir || it.isPackage) { total += it.size }
        }
        let kinds = counts.map { Kind(name: $0.key, count: $0.value) }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return (kinds, total, folders)
    }
}

// MARK: - 模型

/// 单个项目的简介状态。load 每次递增代号：切换选中后，旧项目慢到的结果（文件夹大小、音视频时长）不会写到新项目上。
@MainActor
@Observable
final class FileInfoModel {
    var snapshot: FileInfoSnapshot?
    var folder: FolderMeasure?
    var folderUnavailable = false
    var media: MediaInfo?
    private(set) var generation = 0

    @ObservationIgnored private let loadBasic: @Sendable (URL) -> FileInfoSnapshot
    @ObservationIgnored private let loadMedia: @Sendable (URL) async -> MediaInfo?
    @ObservationIgnored private let service: FolderSizeService
    /// 这个文件夹能不能量（网络卷默认不量，与列表同一个开关）。测试里注入，模拟网络卷
    @ObservationIgnored private let measureAllowed: @Sendable (URL) -> Bool

    init(service: FolderSizeService? = nil,
         loadBasic: @escaping @Sendable (URL) -> FileInfoSnapshot = { FileInfoLoader.loadBasic($0) },
         loadMedia: @escaping @Sendable (URL) async -> MediaInfo? = { await FileInfoLoader.loadMedia($0) },
         measureAllowed: @escaping @Sendable (URL) -> Bool = { FolderSizePolicy.allowsMeasuring($0) }) {
        self.service = service ?? .shared
        self.loadBasic = loadBasic
        self.loadMedia = loadMedia
        self.measureAllowed = measureAllowed
    }

    /// modified：文件夹自己的修改日期（缓存键的一部分）；不知道就传 nil，用快照里的
    func load(_ url: URL, modified: Date? = nil) async {
        generation += 1
        let gen = generation
        snapshot = nil; folder = nil; folderUnavailable = false; media = nil   // 先清掉旧项目的数据，免得新项目的信息还没出来时显示着上一个
        let loader = loadBasic, allowed = measureAllowed
        let (snap, canMeasure) = await Task.detached(priority: .userInitiated) { () -> (FileInfoSnapshot, Bool) in
            let s = loader(url)
            return (s, (s.isDirectory || s.isPackage) ? allowed(url) : false)   // 卷信息也在后台读
        }.value
        guard gen == generation, !Task.isCancelled else { return }
        snapshot = snap
        if snap.isDirectory || snap.isPackage {
            guard canMeasure else { folderUnavailable = true; return }   // 网络卷、开关关着：大小显示「—」，不递归枚举（复审 4 #10）
            let m = await service.measure(url, modified: modified ?? snap.modified ?? .distantPast)
            guard gen == generation, !Task.isCancelled else { return }
            folder = m; folderUnavailable = (m == nil)
        } else if FileInfoLoader.isAudioVideo(snap.contentType), !snap.isOnline {
            let m = await loadMedia(url)
            guard gen == generation, !Task.isCancelled else { return }
            media = m
        }
    }
}

// MARK: - 展示用的格式化

enum InfoFormat {
    static func duration(_ secs: TimeInterval) -> String {
        let t = Int(secs.rounded())
        let h = t / 3600, m = (t % 3600) / 60, s = t % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
    static func pixels(_ w: Int, _ h: Int) -> String { "\(w) × \(h)" }
}
