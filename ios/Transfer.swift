import Foundation

/// 两个版本共用：解析结果、可暂停/断点续传的下载器

/// 解析结果：清晰度菜单（高到低，带预估大小）＋「仅音频」选项（nil = 不支持）
struct Offer {
    let url: String
    let options: [String]
    let audio: String?
}

/// 直接下载的计划：每一段（视频 / 音频）有若干备用地址
struct Plan {
    let title: String
    let parts: [[URL]]
    let exts: [String]
    let headers: [String: String]
}

/// 每个任务一个目录，没下完的部分留在这里，继续时接着下
func jobDir(_ id: UUID) -> URL {
    let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("dl/" + id.uuidString)
    try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    return d
}

/// 「720p · 约 40MB」→ 720
func heightOf(_ label: String) -> Int {
    guard let r = label.range(of: #"(\d+)p"#, options: .regularExpression) else { return 0 }
    return Int(label[r].dropLast()) ?? 0
}

/// 按计划下载（可续传），两段时合并成 mp4，返回成品文件
func runPlan(_ p: Plan, dir: URL, progress: @escaping (String) -> Void) async throws -> URL {
    var files: [URL] = []
    let n = p.parts.count
    for (i, urls) in p.parts.enumerated() {
        let f = dir.appendingPathComponent("part\(i).\(p.exts[i])")
        if !FileManager.default.fileExists(atPath: f.path) {
            try await fetchResumable(urls, p.headers, to: f, srcFile: dir.appendingPathComponent("src\(i)")) { frac in
                let done = n > 1 ? (i == 0 ? frac * 90 : 90 + frac * 9) : frac * 99
                progress("\(Int(done))%")
            }
        }
        files.append(f)
    }
    if n == 1 { return files[0] }
    try Task.checkCancellation()
    progress("合并音视频")
    let out = dir.appendingPathComponent("video.mp4")
    try? FileManager.default.removeItem(at: out)
    try await mergeAV(files, to: out)
    for f in files { try? FileManager.default.removeItem(at: f) }
    return out
}

/// 依次尝试备用地址；续传时必须用上次那个地址（不同地址的文件不一样）
private func fetchResumable(_ urls: [URL], _ headers: [String: String], to dest: URL, srcFile: URL,
                            progress: @escaping (Double) -> Void) async throws {
    let saved = (try? String(contentsOf: srcFile, encoding: .utf8)).flatMap(Int.init)
    let order = saved.map { s in [s] + urls.indices.filter { $0 != s } } ?? Array(urls.indices)
    var last: Error = Msg("没有下载地址")
    for (k, i) in order.enumerated() {
        if k > 0 || saved != i { try? FileManager.default.removeItem(at: dest.appendingPathExtension("part")) }
        try? String(i).write(to: srcFile, atomically: true, encoding: .utf8)
        do { try await Fetcher(progress).run(urls[i], headers, to: dest); return } catch {
            if Task.isCancelled { throw CancellationError() }
            last = error
        }
    }
    throw last
}

/// 带进度、可取消、断点续传（Range）的下载
final class Fetcher: NSObject, URLSessionDataDelegate {
    private var cont: CheckedContinuation<Void, Error>?
    private let progress: (Double) -> Void
    private var session: URLSession!
    private var task: URLSessionDataTask?
    private var fh: FileHandle?
    private var got: Int64 = 0, total: Int64 = 0
    private var failure: Error?
    private var complete = false
    private let lock = NSLock()

    init(_ progress: @escaping (Double) -> Void) {
        self.progress = progress
        super.init()
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 30
        session = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
    }

    func run(_ url: URL, _ headers: [String: String], to dest: URL) async throws {
        let fm = FileManager.default
        let part = dest.appendingPathExtension("part")
        if !fm.fileExists(atPath: part.path) { fm.createFile(atPath: part.path, contents: nil) }
        let have = ((try? fm.attributesOfItem(atPath: part.path))?[.size] as? Int64) ?? 0
        var r = URLRequest(url: url)
        for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        if have > 0 { r.setValue("bytes=\(have)-", forHTTPHeaderField: "Range") }
        fh = try FileHandle(forWritingTo: part)
        got = have
        defer { try? fh?.close(); session.invalidateAndCancel() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                lock.withLock {
                    cont = c
                    task = session.dataTask(with: r)
                    task!.resume()
                }
                if Task.isCancelled { lock.withLock { task?.cancel() } }
            }
        } onCancel: {
            lock.withLock { task?.cancel() }
        }
        try? fh?.close(); fh = nil
        try? fm.removeItem(at: dest)
        try fm.moveItem(at: part, to: dest)
    }

    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let h = response as? HTTPURLResponse
        let code = h?.statusCode ?? 0
        let type = h?.value(forHTTPHeaderField: "Content-Type") ?? ""
        if code == 416 { complete = true; completionHandler(.cancel); return }   // 上次已经下完
        guard (200..<300).contains(code), !type.contains("text/html"), !type.contains("json") else {
            failure = Msg("下载失败（HTTP \(code)）"); completionHandler(.cancel); return
        }
        if code == 200 { try? fh?.truncate(atOffset: 0); got = 0 } else { _ = try? fh?.seekToEnd() }
        total = got + max(0, response.expectedContentLength)
        completionHandler(.allow)
    }

    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        do { try fh?.write(contentsOf: data) } catch { failure = error; dataTask.cancel(); return }
        got += Int64(data.count)
        if total > 0 { progress(min(1, Double(got) / Double(total))) }
    }

    func urlSession(_ s: URLSession, task t: URLSessionTask, didCompleteWithError error: Error?) {
        let c = lock.withLock { () -> CheckedContinuation<Void, Error>? in let x = cont; cont = nil; return x }
        if complete { c?.resume(); return }
        if let failure { c?.resume(throwing: failure); return }
        if let e = error as? URLError, e.code == .cancelled { c?.resume(throwing: CancellationError()); return }
        if let error { c?.resume(throwing: error) } else { c?.resume() }
    }
}
