import Foundation
import AVFoundation

/// 手机本机下载（完整版）：App 里内置 Python 3.13 + yt-dlp，和 Mac 上用同一套解析逻辑。
/// iOS 上没有 ffmpeg：视频、音频分开下载，再用系统 AVFoundation 无损合并。
enum Local {
    static let edition = "内置 yt-dlp"
    private static let queue = DispatchQueue(label: "vdl.python", qos: .userInitiated, attributes: .concurrent)
    private static let lock = NSLock()
    private static var ready = false

    /// 这一版程序的标识：换新版本时重新尝试内置引擎
    private static var buildID: String {
        let a = try? FileManager.default.attributesOfItem(atPath: Bundle.main.executablePath!)
        return "\((a?[.size] as? Int) ?? 0)-\((a?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
    }

    private static func setup() throws {
        lock.lock(); defer { lock.unlock() }
        if ready { return }
        let d = UserDefaults.standard
        // 上次启动 Python 时闪退过：这一版不再尝试，直接交给 Mac，保证 App 能用
        if d.string(forKey: "pyStarting") == buildID {
            throw Msg("内置下载引擎上次启动时崩溃，已停用（改用 Mac 下载）")
        }
        let res = Bundle.main.resourcePath!
        let fw = (Bundle.main.privateFrameworksPath ?? res + "/Frameworks") + "/Python.framework/Python"
        guard dlopen(fw, RTLD_NOW) != nil else {
            throw Msg("内置 Python 加载失败：" + (dlerror().map { String(cString: $0) } ?? "未知原因"))
        }
        guard vdl_py_available() != 0 else { throw Msg("内置 Python 不可用") }
        d.set(buildID, forKey: "pyStarting"); d.synchronize()
        setenv("SSL_CERT_FILE", res + "/app_packages/certifi/cacert.pem", 1)
        setenv("VDL_DIR", NSTemporaryDirectory() + "vdl", 1)
        let r = vdl_py_init(Bundle.main.executablePath!, res + "/python", res + "/app:" + res + "/app_packages")
        // 再试一次 import，确认 yt-dlp 能用
        if r == 0, let p = vdl_py_call("version", "") { vdl_py_free(p) }
        d.removeObject(forKey: "pyStarting")
        guard r == 0 else { throw Msg("内置 Python 启动失败（\(r)）：" + String(cString: vdl_py_last_error())) }
        ready = true
    }

    private static func call(_ f: String, _ arg: String) async throws -> [String: Any] {
        try await withCheckedThrowingContinuation { c in
            queue.async {
                do { try setup() } catch { c.resume(throwing: error); return }
                guard let p = vdl_py_call(f, arg) else { c.resume(throwing: Msg("Python 没有返回结果")); return }
                let s = String(cString: p)
                vdl_py_free(p)
                let j = (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any] ?? ["error": "返回格式错误：" + s.prefix(200)]
                if let e = j["error"] as? String { c.resume(throwing: Msg(e)) } else { c.resume(returning: j) }
            }
        }
    }

    /// 启动 App 时不加载 Python（第一次解析链接时才加载），避免影响启动
    static func warmUp() {}

    /// 解析链接 → 清晰度菜单（压缩不在手机上做，交给 Mac）
    static func options(_ text: String) async throws -> Offer {
        let j = try await call("options", text)
        let opts = (j["options"] as? [String] ?? []).filter { !$0.hasPrefix("压缩") }
        guard let url = j["url"] as? String, !opts.isEmpty else { throw Msg("没有解析到可下载的视频") }
        return Offer(url: url, options: opts, audio: j["audio"] as? String)
    }

    /// 暂停：通知 Python 那边停下（直接下载的部分由 Task 取消停下）
    static func cancel(_ id: UUID) {
        Task { _ = try? await call("cancel", id.uuidString) }
    }

    private static func json(_ o: [String: Any]) -> String {
        String(decoding: (try? JSONSerialization.data(withJSONObject: o)) ?? Data(), as: UTF8.self)
    }

    /// 下载（同一个 id 再调用 = 断点续传），返回 (标题, 成品文件)
    static func download(_ url: String, _ label: String, audio: Bool, id: UUID,
                         progress: @escaping (String) -> Void) async throws -> (String, URL) {
        let dir = jobDir(id)
        let arg: [String: Any] = ["url": url, "label": label, "audio": audio, "dir": dir.path, "id": id.uuidString]
        let p = try await call("plan", json(arg))
        try Task.checkCancellation()
        let title = p["title"] as? String ?? "video"
        if p["direct"] as? Bool == true, let parts = p["parts"] as? [[String: Any]] {
            // 普通 HTTP 地址：Swift 下载，支持暂停和断点续传
            let plan = Plan(title: title,
                            parts: parts.map { ($0["urls"] as? [String] ?? []).compactMap(URL.init) },
                            exts: parts.map { $0["ext"] as? String ?? "mp4" },
                            headers: p["headers"] as? [String: String] ?? [:])
            return (title, try await runPlan(plan, dir: dir, progress: progress))
        }
        // 分片格式（m3u8 等）：交给 yt-dlp
        let poll = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 700_000_000)
                if let s = (try? await call("progress", id.uuidString))?["progress"] as? String, !s.isEmpty { progress(s) }
            }
        }
        defer { poll.cancel() }
        let r: [String: Any]
        do { r = try await call("download", json(arg)) } catch {
            if Task.isCancelled || (error as? Msg)?.text == "已暂停" { throw CancellationError() }
            throw error
        }
        poll.cancel()
        let files = (r["files"] as? [String] ?? []).map { URL(fileURLWithPath: $0) }
        guard !files.isEmpty else { throw Msg("下载失败：没有生成文件") }
        if files.count == 1 { return (title, files[0]) }
        progress("合并音视频")
        let out = dir.appendingPathComponent("video.mp4")
        try? FileManager.default.removeItem(at: out)
        try await mergeAV(files, to: out)
        for f in files { try? FileManager.default.removeItem(at: f) }
        return (title, out)
    }
}
