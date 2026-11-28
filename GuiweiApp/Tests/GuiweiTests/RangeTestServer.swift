import XCTest
import CryptoKit
@testable import Guiwei

/// 本地 Range 测试服务器（Python 标准库，随测试起停，只监听 127.0.0.1 的随机端口）。
/// 支持 Range / If-Range / ETag / 302 / 416、按字节数掐断连接、定量返回 503、慢速发送，
/// 并记录每个请求的 Range、If-Range、应答状态和实际发出的字节数，供测试断言。
/// 绝不访问真实的 ModelScope / Hugging Face。
final class RangeTestServer {
    private let process = Process()
    private let scriptURL: URL
    private(set) var port = 0

    init() throws {
        scriptURL = FileManager.default.temporaryDirectory.appendingPathComponent("fw-range-server-\(UUID().uuidString).py")
        try Self.script.write(to: scriptURL, atomically: true, encoding: .utf8)
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", scriptURL.path]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        try process.run()

        // 第一行是端口号；最多等 10 秒，读不到就当环境不具备（调用方用 XCTSkip）
        let semaphore = DispatchSemaphore(value: 0)
        var line = ""
        DispatchQueue.global().async {
            var buffer = Data()
            while true {
                let chunk = out.fileHandleForReading.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                if buffer.contains(UInt8(ascii: "\n")) { break }
            }
            line = String(decoding: buffer, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            semaphore.signal()
        }
        guard semaphore.wait(timeout: .now() + 10) == .success, let p = Int(line) else {
            stop()
            throw NSError(domain: "RangeTestServer", code: 1, userInfo: [NSLocalizedDescriptionKey: "python3 服务器没有起来：\(line)"])
        }
        port = p
    }

    deinit { stop() }

    func stop() {
        if process.isRunning { process.terminate() }
        try? FileManager.default.removeItem(at: scriptURL)
    }

    func url(_ path: String) -> String { "http://127.0.0.1:\(port)\(path)" }

    @discardableResult
    func control(_ params: [String: String]) async throws -> [String: Any] {
        var comps = URLComponents(string: url("/ctl"))!
        comps.queryItems = params.map { URLQueryItem(name: $0.key, value: $0.value) }
        let (data, _) = try await URLSession.shared.data(from: comps.url!)
        return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
    }

    /// 一次性旗：跑 ModelFetcher.run 的任务结束时置位，驱动循环据此收工。
    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.lock(); value = true; lock.unlock() }
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    }

    /// 配合服务器的 hold 模式（`hold=1` + `drop_after`）：服务器发完 drop_after 字节后，每条被掐断的连接先挂起、不断开。
    /// 这里逐条处理挂起的连接：等磁盘上的半成品长过这条连接的起点（Range 偏移，没有 Range 就是 0）——
    /// 即客户端确认真的把这条连接的字节收下并写盘了——再放行，由服务器干净掐断。
    /// 这样「掐断前客户端至少交付了一个字节」由确认保证，不再碰运气赌 CFNetwork 在 FIN 前交付了多少字节。
    /// `finished` 返回 true（引擎已经跑完）或超过 timeout 就收工。返回是否每条挂起的连接都得到了确认；
    /// 未确认的也会放行，服务器线程不会一直挂着，由调用方断言报错。
    @discardableResult
    func driveHeldConnections(timeout: TimeInterval = 20, partialBytes: () -> Int64, finished: () -> Bool) async throws -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        var allConfirmed = true
        var handled = 0     // 已放行的连接数：只处理比它新的 /file/ 请求，同一条连接不会被放行两次
        while !finished() && Date() < deadline {
            let held = try await control([:])["held"] as? Int ?? 0
            let hits = held > 0 ? try await fileHits() : []
            guard held > 0, hits.count > handled, let current = hits.last else {
                try await Task.sleep(nanoseconds: 10_000_000); continue
            }
            let origin = Int64(current.rangeStart ?? 0)
            while partialBytes() <= origin && !finished() && Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
            if partialBytes() <= origin && !finished() { allConfirmed = false }
            handled = hits.count
            try await control(["release": "1"])
        }
        return allConfirmed
    }

    struct Hit {
        let path: String
        let range: String?
        let ifRange: String?
        let acceptEncoding: String?
        let status: Int
        let sent: Int
        /// `bytes=N-` 里的 N
        var rangeStart: Int? {
            guard let range, range.hasPrefix("bytes=") else { return nil }
            return Int(range.dropFirst(6).split(separator: "-").first ?? "")
        }
    }

    func hits() async throws -> [Hit] {
        let (data, _) = try await URLSession.shared.data(from: URL(string: url("/log"))!)
        let arr = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] ?? []
        return arr.map {
            Hit(path: $0["path"] as? String ?? "", range: $0["range"] as? String, ifRange: $0["if_range"] as? String,
                acceptEncoding: $0["ae"] as? String, status: $0["status"] as? Int ?? 0, sent: $0["sent"] as? Int ?? 0)
        }
    }

    /// 只看 /file/ 的请求（302 跳转记在 /redir/ 里）
    func fileHits() async throws -> [Hit] { try await hits().filter { $0.path.hasPrefix("/file/") || $0.path.hasPrefix("/missing") } }

    /// 当前内容的 sha256 / 长度
    func info() async throws -> (sha256: String, size: Int) {
        let (data, _) = try await URLSession.shared.data(from: URL(string: url("/info"))!)
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        return (obj["sha256"] as? String ?? "", obj["size"] as? Int ?? 0)
    }

    static func sha256(of url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Python 源码

    private static let script = #"""
import hashlib, json, os, random, socket, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse, parse_qs

LOCK = threading.Lock()
STATE = {"size": 3_000_000, "seed": 1, "etag": '"v1"', "noetag": False, "last_modified": "Sat, 03 Oct 2026 00:00:00 GMT",
         "drop_after": None, "drop_times": 0, "fail503": 0, "fail503_resume": 0, "fail503_path": "", "abrupt": False,
         "slow": 0.0, "chunk": 65536, "ignore_if_range": False, "hold": False}
COND = threading.Condition()  # hold 模式：被掐断的连接发完字节后挂在这里，等 release 把 GEN 加一才断开
GEN = [0]                     # 放行代数：release 加一，只放行「此刻正挂着」的连接，不会给将来的连接留名额
HELD = [0]                    # 此刻挂着的连接数（ctl 快照里的 held）
LOG = []
CACHE = {}

def content():
    key = (STATE["seed"], STATE["size"])
    if key not in CACHE:
        CACHE.clear()
        CACHE[key] = random.Random(STATE["seed"]).randbytes(STATE["size"])
    return CACHE[key]

class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass

    def _json(self, obj, code=200):
        body = json.dumps(obj).encode()
        self.send_response(code); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)

    def do_GET(self):
        u = urlparse(self.path); q = parse_qs(u.query)
        if u.path == "/ctl":
            with LOCK:
                for k, v in q.items():
                    v = v[0]
                    if k in ("size", "seed", "drop_times", "fail503", "fail503_resume", "chunk"): STATE[k] = int(v)
                    elif k == "drop_after": STATE[k] = None if v == "none" else int(v)
                    elif k == "slow": STATE[k] = float(v)
                    elif k in ("etag", "fail503_path"): STATE[k] = v
                    elif k == "noetag": STATE[k] = v == "1"
                    elif k in ("ignore_if_range", "abrupt"): STATE[k] = v == "1"
                    elif k == "hold": STATE[k] = v == "1"
                    elif k == "release":
                        with COND: GEN[0] += 1; COND.notify_all()
                    elif k == "reset_log": LOG.clear()
                snap = {k: v for k, v in STATE.items()}
                snap["held"] = HELD[0]
            self._json(snap); return
        if u.path == "/info":
            with LOCK: data = content()
            self._json({"sha256": hashlib.sha256(data).hexdigest(), "size": len(data), "etag": STATE["etag"]}); return
        if u.path == "/log":
            with LOCK: self._json(list(LOG)); return
        if u.path.startswith("/redir/"):
            with LOCK: LOG.append({"path": u.path, "range": self.headers.get("Range"), "if_range": self.headers.get("If-Range"), "status": 302, "sent": 0})
            self.send_response(302); self.send_header("Location", "/file/" + u.path[len("/redir/"):] + "?tok=%d" % len(LOG))
            self.send_header("Content-Length", "0"); self.end_headers(); return
        if u.path.startswith("/missing"):
            with LOCK: LOG.append({"path": u.path, "range": self.headers.get("Range"), "if_range": self.headers.get("If-Range"), "status": 404, "sent": 0})
            self._json({"error": "nope"}, 404); return
        if not u.path.startswith("/file/"):
            self._json({"error": "unknown"}, 404); return

        rng = self.headers.get("Range"); ifr = self.headers.get("If-Range")
        entry = {"path": u.path, "range": rng, "if_range": ifr, "ae": self.headers.get("Accept-Encoding"), "status": 0, "sent": 0}
        with LOCK:
            LOG.append(entry)
            data = content(); st = dict(STATE)
            fail = STATE["fail503"] > 0 and u.path.startswith(STATE["fail503_path"])   # fail503_path 为空 = 所有路径
            if fail: STATE["fail503"] -= 1
            elif rng and STATE["fail503_resume"] > 0:      # 只让带 Range 的续传请求失败：第一次完整请求照常发
                fail = True; STATE["fail503_resume"] -= 1
        if fail:
            entry["status"] = 503; self._json({"error": "busy"}, 503); return

        size = len(data); start = 0; status = 200
        if rng and rng.startswith("bytes="):
            try: start = int(rng[6:].split("-")[0])
            except ValueError: start = 0
            current_validators = ([] if st["noetag"] else [st["etag"]]) + [st["last_modified"]]
            if ifr is not None and ifr not in current_validators and not st["ignore_if_range"]:
                start = 0                       # If-Range 不匹配：忽略 Range，整段 200
            elif start >= size:
                entry["status"] = 416
                self.send_response(416); self.send_header("Content-Range", "bytes */%d" % size)
                self.send_header("Content-Length", "0"); self.end_headers(); return
            else:
                status = 206
        body = data[start:]
        entry["status"] = status
        self.send_response(status)
        self.send_header("Content-Type", "application/octet-stream"); self.send_header("Accept-Ranges", "bytes")
        if not st["noetag"]: self.send_header("ETag", st["etag"])
        self.send_header("Last-Modified", st["last_modified"])
        if status == 206: self.send_header("Content-Range", "bytes %d-%d/%d" % (start, size - 1, size))
        self.send_header("Content-Length", str(len(body))); self.end_headers()

        drop_at = None
        with LOCK:
            if STATE["drop_after"] is not None and STATE["drop_times"] > 0:
                STATE["drop_times"] -= 1; drop_at = STATE["drop_after"]
        sent = 0; chunk = st["chunk"]
        try:
            while sent < len(body):
                n = min(chunk, len(body) - sent)
                if drop_at is not None: n = min(n, drop_at - sent)
                if n <= 0: break
                self.wfile.write(body[sent:sent + n]); self.wfile.flush(); sent += n; entry["sent"] = sent
                if st["slow"] > 0: time.sleep(st["slow"])
                if drop_at is not None and sent >= drop_at: break
        except (BrokenPipeError, ConnectionResetError):
            pass
        if drop_at is not None:
            if st["hold"]:   # 字节已发出：等测试确认客户端收下了再断（15 秒兜底，防测试崩了线程挂死）
                with COND:
                    gen = GEN[0]; HELD[0] += 1
                    COND.wait_for(lambda: GEN[0] > gen, timeout=15)
                    HELD[0] -= 1
            self.close_connection = True
            try:
                if st["abrupt"]:
                    # 模拟真实断网：RST，在途数据会丢
                    import struct
                    self.connection.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
                else:
                    # 干净掐断：数据全部送达后 FIN，客户端读完才发现比 Content-Length 短
                    self.connection.shutdown(socket.SHUT_WR)
                    self.connection.settimeout(2)
                    while self.connection.recv(4096): pass
            except OSError:
                pass

srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
srv.daemon_threads = True
print(srv.server_address[1], flush=True)
threading.Timer(300, lambda: os._exit(0)).start()   # 兜底：测试进程崩了也不留孤儿
srv.serve_forever()
"""#
}
