import Foundation
import Darwin

// 崩溃标记：给下次启动看的「上次是不是崩了、崩在哪」纸条。
//
// 信号处理器内绝不能碰 Swift runtime（内存分配 / ARC 都不是 async-signal-safe），
// 所以处理器只做最小的事：往启动时预先 open() 好的 fd 里 write() 一个短字符串常量，
// 再把 backtrace() 的符号写进第二个预开的 fd（backtrace_symbols_fd 只走 dladdr + write，不分配 Swift 对象），
// 然后恢复默认处理并 raise，让系统照常生成崩溃报告、正常终止进程。
// 上报（读文件、发遥测、归档、删标记）全部挪到下次启动、在正常 Swift 环境里做。
//
// 2026-11-02 起多记两样（作者 报「选中压缩包交给别的 App 解压时闪退」，本机既无 .ips 崩溃报告、遥测也只有一个信号名，查无可查）：
//  · 回溯：崩溃时的调用栈归档到 Application Support/Filewise/crash-logs/（留最近 5 份），下次启动遥测 top 带上崩溃顶帧；
//  · 哨兵：启动时写 running，正常退出时删；下次启动若哨兵还在却没有信号标记 = 没走正常退出（被系统杀 / 强退 / 掉电），
//    只在本地 crash-logs/unclean-exits.log 记一行，不发遥测（强退、注销都会触发，发了只是噪声）。
enum CrashMarker {
    // 故意不挂 actor：信号处理器运行在触发信号的任意线程上，天然在 Swift 并发模型之外，
    // 全程只在启动时写一次、崩溃时写一次、下次启动读一次，无需真正的并发保护。
    private static var markerFD: Int32 = -1
    private static var traceFD: Int32 = -1
    /// backtrace() 的帧缓冲：启动时分配好，信号处理器里不能分配
    private static let traceCapacity: Int32 = 96
    private static let traceFrames = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: Int(traceCapacity))

    private static var markerDir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Filewise", isDirectory: true)
    }
    private static var markerPath: String { markerDir.appendingPathComponent("crash-marker").path }
    private static var tracePath: String { markerDir.appendingPathComponent("crash-backtrace").path }
    private static var sentinelPath: String { markerDir.appendingPathComponent("running").path }
    /// 崩溃回溯归档目录
    static var logsDir: URL { markerDir.appendingPathComponent("crash-logs", isDirectory: true) }
    static let keepLogs = 5

    /// App 启动最早处调用一次：预开 fd + 安装未捕获异常 / 致命信号处理器 + 写哨兵。
    /// 双保险之一：下面的 open(O_TRUNC) 会清空标记文件，必须先把上次崩溃内容读走上报，
    /// 否则不论外部调用顺序如何，这里都会抢在 reportPendingCrashIfAny() 之前把待上报内容清零。
    static func install() {
        reportPendingCrashIfAny()
        try? FileManager.default.createDirectory(at: markerDir, withIntermediateDirectories: true)
        let fd = open(markerPath, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        guard fd >= 0 else { return }
        markerFD = fd
        traceFD = open(tracePath, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        _ = traceFrames   // 在正常环境里完成惰性初始化，信号处理器里不能再触发 swift_once
        FileManager.default.createFile(atPath: sentinelPath, contents: Data("running\n".utf8))

        // 未捕获 Swift/ObjC 异常：不在 POSIX 信号处理器里，属于正常调用栈展开阶段，可以用 String。
        NSSetUncaughtExceptionHandler { ex in
            "NSException".withCString { cstr in
                let p = UnsafeRawPointer(cstr).assumingMemoryBound(to: UInt8.self)
                CrashMarker.writeMarker(fd: CrashMarker.markerFD, p, strlen(cstr))
            }
            let text = "NSException \(ex.name.rawValue): \(ex.reason ?? "")\n" + ex.callStackSymbols.joined(separator: "\n") + "\n"
            CrashMarker.writeText(fd: CrashMarker.traceFD, text)
        }
        // 致命信号：处理器是纯 C 函数指针，闭包不能捕获任何上下文，只能碰 static 存储 + POSIX API。
        for sig in [SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGFPE] {
            signal(sig, CrashMarker.handleFatalSignal)
        }
    }

    /// 正常退出前调用（applicationWillTerminate / 渲染进程 exit 前）：拿掉哨兵，下次启动不会记成「没走正常退出」。
    static func markCleanExit() {
        unlink(sentinelPath)
    }

    private static let handleFatalSignal: @convention(c) (Int32) -> Void = { sig in
        let name: StaticString
        switch sig {
        case SIGABRT: name = "SIGABRT"
        case SIGSEGV: name = "SIGSEGV"
        case SIGBUS:  name = "SIGBUS"
        case SIGILL:  name = "SIGILL"
        case SIGTRAP: name = "SIGTRAP"
        case SIGFPE:  name = "SIGFPE"
        default:      name = "SIGUNKNOWN"
        }
        CrashMarker.writeMarker(fd: CrashMarker.markerFD, name.utf8Start, name.utf8CodeUnitCount)
        signal(sig, SIG_DFL)   // 先恢复默认处理：下面取回溯若再出错，按默认处理直接终止，不会递归回到这里
        if CrashMarker.traceFD >= 0 {
            let n = backtrace(CrashMarker.traceFrames, CrashMarker.traceCapacity)
            if n > 0 { backtrace_symbols_fd(CrashMarker.traceFrames, n, CrashMarker.traceFD) }
        }
        raise(sig)
    }

    /// 可测试核心：把 count 字节从 bytes 写进 fd，落盘位置恒为文件开头（先截断到 0 再从偏移 0
    /// 写入，而不是用 write() 跟随 fd 当前偏移量）。ftruncate/pwrite 都是 POSIX
    /// async-signal-safe 调用，可以放心用在信号处理器里；不做任何内存分配。
    ///
    /// 2026-09-24 修：原来直接 write()，落盘位置跟随 fd 的当前偏移量——一次崩溃里，同一个
    /// 信号完全可能投递给不止一个线程（尤其是内存越界这类崩溃，经常牵连多个正在跑的线程），
    /// handler 就可能被调用不止一次，每次调用都会把新内容追加在旧内容后面而不是覆盖。
    /// 唯一一条真实上报过的 client_crash 记录，extra 正是 "SIGSEGVSIGSEGV"——这个 bug 的产物。
    /// 改成恒定偏移量 0 的截断写后，不管这个函数被调用几次，落盘内容永远只是「最后一次」那一份。
    static func writeMarker(fd: Int32, _ bytes: UnsafePointer<UInt8>, _ count: Int) {
        guard fd >= 0, count > 0 else { return }
        ftruncate(fd, 0)
        _ = pwrite(fd, bytes, count, 0)
    }

    /// 普通环境下往 fd 追加一段文本（未捕获异常处理器用；不在信号处理器里）
    static func writeText(fd: Int32, _ s: String) {
        guard fd >= 0 else { return }
        var str = s
        str.withUTF8 { buf in _ = write(fd, buf.baseAddress, buf.count) }
    }

    /// 启动时调用：若存在上次崩溃标记，归档回溯、上报 clientCrash 并删除。全程正常 Swift 环境，非信号处理器内。
    /// 幂等：文件已不存在/为空时安全地什么都不做，可放心重复调用（install() 内部也会调一次，双保险）。
    static func reportPendingCrashIfAny() {
        guard let r = consumePending(markerPath: markerPath, tracePath: tracePath, sentinelPath: sentinelPath, logsDir: logsDir) else { return }
        if let top = r.top { Telemetry.track(.clientCrash(top: top)) }
    }

    struct Pending: Equatable {
        /// 发遥测的崩溃摘要（信号名-顶帧）；没走正常退出但没有信号标记时为 nil（只记本地，不上报）
        let top: String?
        /// 归档后的回溯文件
        let logFile: URL?
    }

    /// 可测试核心（路径全部可注入）：
    ///  · 有信号标记 → 归档回溯到 logsDir/<时间>-<信号>.txt（留最近 keepLogs 份），返回 top = 信号-顶帧；
    ///  · 没有信号标记、哨兵还在 → logsDir/unclean-exits.log 追加一行，top 为 nil；
    ///  · 都没有 → nil。
    /// 标记 / 回溯 / 哨兵一律清掉（幂等，可重复调用）。
    @discardableResult
    static func consumePending(markerPath: String, tracePath: String, sentinelPath: String, logsDir: URL, now: Date = Date()) -> Pending? {
        let fm = FileManager.default
        defer { unlink(markerPath); unlink(tracePath); unlink(sentinelPath) }
        let marker = consumePendingCrash(at: markerPath)
        let hadSentinel = fm.fileExists(atPath: sentinelPath)
        guard marker != nil || hadSentinel else { return nil }
        let trace = (try? String(contentsOfFile: tracePath, encoding: .utf8)) ?? ""
        try? fm.createDirectory(at: logsDir, withIntermediateDirectories: true)
        guard let signal = marker else {
            append("\(stamp(now)) unclean exit (no signal marker: force quit / killed / power loss)\n",
                   to: logsDir.appendingPathComponent("unclean-exits.log"))
            return Pending(top: nil, logFile: nil)
        }
        let file = logsDir.appendingPathComponent("\(stamp(now, forFileName: true))-\(signal).txt")
        let info = Bundle.main.infoDictionary ?? [:]
        let header = "signal: \(signal)\ntime: \(stamp(now))\napp: \(info["CFBundleShortVersionString"] ?? "") (\(info["CFBundleVersion"] ?? ""))\n"
            + "os: \(ProcessInfo.processInfo.operatingSystemVersionString)\n\n"
        try? (header + (trace.isEmpty ? "(no backtrace captured)\n" : trace)).write(to: file, atomically: true, encoding: .utf8)
        prune(logsDir, keep: keepLogs)
        return Pending(top: topSlug(signal: signal, trace: trace), logFile: file)
    }

    /// 遥测 top：`<信号>-<顶帧>`，≤ 32 个字符、只含 [A-Za-z0-9_-]。
    /// 顶帧取回溯里第一帧属于本程序（镜像名 image）且不是崩溃处理器自己的符号（去掉 Swift 混淆名的 `$s6Guiwei` 前缀）；
    /// 回溯里没有本程序的帧（崩在系统框架或 llama 里）就取第一个非处理器帧的镜像名；没有回溯就只有信号名。
    static func topSlug(signal: String, trace: String, image: String = "Guiwei") -> String {
        var frame = "", fallback = ""
        for line in trace.split(separator: "\n") {
            // backtrace_symbols_fd 的格式：序号  镜像名  地址  符号 + 偏移
            let f = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard f.count >= 4, Int(f[0]) != nil else { continue }
            let img = f[1], sym = f[3]
            if sym.contains("CrashMarker") || sym.contains("handleFatalSignal") || sym == "_sigtramp" { continue }
            if img == image { frame = sym; break }
            if fallback.isEmpty { fallback = img }
        }
        var pick = frame.isEmpty ? fallback : frame
        if pick.hasPrefix("$s") { pick.removeFirst(2) }
        let module = "\(image.count)\(image)"
        if pick.hasPrefix(module) { pick.removeFirst(module.count) }
        let cleaned = String(pick.map { ch -> Character in (ch.isASCII && (ch.isLetter || ch.isNumber)) || ch == "_" ? ch : "-" })
        let budget = 32 - signal.count - 1
        guard budget >= 4 else { return signal }
        let short = String(cleaned.prefix(budget)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return short.isEmpty ? signal : signal + "-" + short
    }

    /// 可测试核心：读取 path 处标记文件的内容并无条件删除该文件；
    /// 内容非空则返回内容，文件不存在/读不出/为空都返回 nil。
    /// 路径可注入，测试用临时文件断言读取+清除语义，不必触碰真实 Application Support 目录。
    @discardableResult
    static func consumePendingCrash(at path: String) -> String? {
        defer { try? FileManager.default.removeItem(atPath: path) }
        guard let data = FileManager.default.contents(atPath: path),
              let content = String(data: data, encoding: .utf8),
              !content.isEmpty else {
            return nil
        }
        return content
    }

    // MARK: 归档细节

    /// logsDir 里的回溯文件只留最近 keep 份（按文件名里的时间戳排序，unclean-exits.log 不算）
    static func prune(_ logsDir: URL, keep: Int) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: logsDir.path) else { return }
        let logs = names.filter { $0.hasSuffix(".txt") }.sorted()
        for old in logs.dropLast(keep) { try? fm.removeItem(at: logsDir.appendingPathComponent(old)) }
    }

    private static func append(_ line: String, to url: URL) {
        if let h = try? FileHandle(forWritingTo: url) {
            defer { try? h.close() }
            _ = try? h.seekToEnd()
            try? h.write(contentsOf: Data(line.utf8))
        } else {
            try? line.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    private static func stamp(_ d: Date, forFileName: Bool = false) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = forFileName ? "yyyyMMdd-HHmmss" : "yyyy-MM-dd HH:mm:ss"
        return f.string(from: d)
    }
}
