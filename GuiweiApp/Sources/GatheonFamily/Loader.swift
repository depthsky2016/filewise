// 按原样拷自 40-内部工具/gatheon-growth-kit/Family/Sources/GatheonFamily/Loader.swift（真源在 monorepo 私有仓库，本产品开源，故不用路径依赖）。
// 同步日期 2026-11-29（growth-kit 提交 523859d）。改动一律先改真源再重新拷，不在此处改。
import Foundation

/// 取表：每天至多取一次（失败也算一次，当天不再重试）；取不到用上次缓存，没有缓存用随包带的一份。
public final class FamilyRegistryLoader: @unchecked Sendable {
    public typealias Fetch = @Sendable (URL) async throws -> Data

    public static let defaultURL = URL(string: "https://gatheon.com/family/v1.json")!
    public static let minInterval: TimeInterval = 24 * 3600

    private let url: URL
    private let directory: URL
    private let bundled: Data?
    private let fetch: Fetch
    private let now: @Sendable () -> Date
    private let lock = NSLock()

    /// - Parameters:
    ///   - directory: 缓存目录（存 registry.json 与 attempt.txt）
    ///   - bundled: 随包带的兜底表原始 JSON
    public init(directory: URL, bundled: Data?, url: URL = FamilyRegistryLoader.defaultURL,
                now: @escaping @Sendable () -> Date = { Date() }, fetch: @escaping Fetch = FamilyRegistryLoader.urlSessionFetch) {
        self.directory = directory; self.bundled = bundled; self.url = url; self.now = now; self.fetch = fetch
    }

    public static let urlSessionFetch: Fetch = { url in
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        req.httpShouldHandleCookies = false     // 公开静态文件，不带任何标识
        req.setValue(nil, forHTTPHeaderField: "Authorization")
        let (data, resp) = try await URLSession(configuration: .ephemeral).data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }

    private var cacheFile: URL { directory.appendingPathComponent("registry.json") }
    private var attemptFile: URL { directory.appendingPathComponent("attempt.txt") }

    /// 立即可用的表：缓存 → 随包。同步、不联网。
    public func current() -> FamilyRegistry? {
        lock.lock(); defer { lock.unlock() }
        if let d = try? Data(contentsOf: cacheFile), let r = try? FamilyRegistry.decode(d) { return r }
        if let b = bundled, let r = try? FamilyRegistry.decode(b) { return r }
        return nil
    }

    /// 距上次尝试不足一天则不取。返回是否真的发起了请求。
    @discardableResult
    public func refreshIfNeeded() async -> Bool {
        guard shouldAttempt() else { return false }
        markAttempt()
        do {
            let data = try await fetch(url)
            let r = try FamilyRegistry.decode(data)                  // 解析不过就不覆盖缓存
            guard r.version == 1, !r.products.isEmpty else { return true }
            lock.lock(); defer { lock.unlock() }
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? data.write(to: cacheFile, options: .atomic)
        } catch {}
        return true
    }

    func shouldAttempt() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let s = try? String(contentsOf: attemptFile, encoding: .utf8), let t = TimeInterval(s.trimmingCharacters(in: .whitespacesAndNewlines)) else { return true }
        return now().timeIntervalSince1970 - t >= Self.minInterval
    }

    private func markAttempt() {
        lock.lock(); defer { lock.unlock() }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? String(now().timeIntervalSince1970).write(to: attemptFile, atomically: true, encoding: .utf8)
    }
}
