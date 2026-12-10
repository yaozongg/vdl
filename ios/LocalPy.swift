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

    /// 解析链接 → (规范化后的链接, 清晰度菜单)。压缩不在手机上做，交给 Mac
    static func options(_ text: String) async throws -> (String, [String]) {
        let j = try await call("options", text)
        let opts = (j["options"] as? [String] ?? []).filter { !$0.hasPrefix("压缩") }
        guard let url = j["url"] as? String, !opts.isEmpty else { throw Msg("没有解析到可下载的视频") }
        return (url, opts)
    }

    /// 下载到临时目录并合并成 mp4，返回 (标题, 文件)
    static func download(_ url: String, _ label: String, progress: @escaping (String) -> Void) async throws -> (String, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dl-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let arg = String(decoding: try JSONSerialization.data(withJSONObject: ["url": url, "label": label, "dir": dir.path]), as: UTF8.self)
        let poll = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 700_000_000)
                if let p = (try? await call("progress", ""))?["progress"] as? String, !p.isEmpty { progress(p) }
            }
        }
        defer { poll.cancel() }
        let r: [String: Any]
        do { r = try await call("download", arg) } catch {
            try? FileManager.default.removeItem(at: dir); throw error
        }
        poll.cancel()
        let files = (r["files"] as? [String] ?? []).map { URL(fileURLWithPath: $0) }
        let title = r["title"] as? String ?? "video"
        guard !files.isEmpty else { throw Msg("下载失败：没有生成文件") }
        if files.count == 1, ["mp4", "mov", "m4v"].contains(files[0].pathExtension.lowercased()) {
            return (title, files[0])
        }
        progress("合并音视频")
        let out = dir.appendingPathComponent("video.mp4")
        try await merge(files, to: out)
        for f in files { try? FileManager.default.removeItem(at: f) }
        return (title, out)
    }

    static func merge(_ files: [URL], to out: URL) async throws { try await mergeAV(files, to: out) }
}
