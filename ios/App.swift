import SwiftUI
import UIKit
import Photos
import AVKit
import Network
import UserNotifications

// MARK: - 和 Mac 上下载服务通信

enum API {
    /// 候选地址：设置里填了就只用它；否则同时试 家里局域网 IP（在外经 WireGuard）、局域网主机名、Tailscale（备用），谁先通用谁
    static var candidates: [String] {
        let h = (UserDefaults.standard.string(forKey: "host") ?? "").trimmingCharacters(in: .whitespaces)
        return h.isEmpty ? Config.hosts : [h]
    }
    static var active: String?
    static var host: String { active ?? candidates.first ?? "" }

    /// 同时 ping 所有候选地址，用最先响应的那个
    @discardableResult
    static func discover() async -> String? {
        let found = await withTaskGroup(of: String?.self) { g -> String? in
            for h in candidates {
                g.addTask {
                    var req = URLRequest(url: URL(string: "http://\(h):8765/ping?token=\(token)")!)
                    req.timeoutInterval = 5
                    guard let (d, _) = try? await URLSession.shared.data(for: req),
                          String(decoding: d, as: UTF8.self) == "ok" else { return nil }
                    return h
                }
            }
            for await r in g { if let r { g.cancelAll(); return r } }
            return nil
        }
        active = found
        return found
    }
    static var token: String {
        let t = UserDefaults.standard.string(forKey: "token") ?? ""
        return t.isEmpty ? Config.token : t
    }

    static func url(_ path: String, _ q: [(String, String)] = []) -> URL {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let items = [("token", token)] + q
        let query = items.map { "\($0.0)=\($0.1.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }
            .joined(separator: "&")
        return URL(string: "http://\(host):8765\(path)?\(query)")!
    }

    static func text(_ path: String, _ q: [(String, String)] = [], timeout: TimeInterval = 60) async throws -> String {
        if candidates.isEmpty || token.isEmpty {
            throw Msg("请先点右上角 ⚙️ 设置，填写 Mac 的地址和令牌（Mac 上 ~/vdl-server/token.txt 的内容）")
        }
        if active == nil, await discover() == nil {
            throw Msg("连不上 Mac：在家请连家里 Wi-Fi；出门请打开 WireGuard（或 Tailscale）；并确认 Mac 没睡眠")
        }
        do {
            return try await request(path, q, timeout: timeout)
        } catch let e as NSError where e.domain == NSURLErrorDomain {
            // 网络变了（比如离开家），换个地址再试一次
            guard await discover() != nil else { throw e }
            return try await request(path, q, timeout: timeout)
        }
    }

    static func request(_ path: String, _ q: [(String, String)], timeout: TimeInterval) async throws -> String {
        var req = URLRequest(url: url(path, q))
        req.timeoutInterval = timeout
        let (data, resp) = try await URLSession.shared.data(for: req)
        let s = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if let h = resp as? HTTPURLResponse, h.statusCode != 200 {
            throw Msg(s.isEmpty ? "服务器返回 \(h.statusCode)" : s)
        }
        return s
    }
}

struct Msg: LocalizedError {
    let text: String
    init(_ t: String) { text = t }
    var errorDescription: String? { text }
}

func friendly(_ e: Error) -> String {
    if let m = e as? Msg { return m.text }
    let ns = e as NSError
    if ns.domain == NSURLErrorDomain {
        switch ns.code {
        case NSURLErrorTimedOut, NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost,
             NSURLErrorNotConnectedToInternet, NSURLErrorCannotFindHost:
            return "连不上 Mac：在家请连家里 Wi-Fi；出门请打开 WireGuard（或 Tailscale）；并确认 Mac 没睡眠"
        default: break
        }
    }
    return e.localizedDescription
}

/// 带进度的文件下载（URLSession 代理方式，iOS 15 可用）
final class FileDownloader: NSObject, URLSessionDownloadDelegate {
    private var cont: CheckedContinuation<(URL, String), Error>?
    private let progress: (Double) -> Void
    private var session: URLSession!

    init(progress: @escaping (Double) -> Void) {
        self.progress = progress
        super.init()
        session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
    }

    /// 返回 (本地文件, 视频标题)
    func fetch(_ url: URL) async throws -> (URL, String) {
        defer { session.finishTasksAndInvalidate() }
        return try await withCheckedThrowingContinuation { c in
            cont = c
            session.downloadTask(with: url).resume()
        }
    }

    func urlSession(_ s: URLSession, downloadTask t: URLSessionDownloadTask, didWriteData _: Int64,
                    totalBytesWritten w: Int64, totalBytesExpectedToWrite total: Int64) {
        if total > 0 { progress(Double(w) / Double(total)) }
    }

    func urlSession(_ s: URLSession, downloadTask t: URLSessionDownloadTask, didFinishDownloadingTo loc: URL) {
        let resp = t.response as? HTTPURLResponse
        guard resp?.statusCode == 200,
              (resp?.value(forHTTPHeaderField: "Content-Type") ?? "").contains("video") else {
            let body = (try? String(contentsOf: loc, encoding: .utf8)) ?? "文件下载失败"
            cont?.resume(throwing: Msg(body)); cont = nil; return
        }
        var title = "video"
        if let cd = resp?.value(forHTTPHeaderField: "Content-Disposition"),
           let r = cd.range(of: "filename*=UTF-8''") {
            title = String(cd[r.upperBound...]).removingPercentEncoding ?? title
            if title.hasSuffix(".mp4") { title.removeLast(4) }
        }
        // 系统会删掉临时文件，先挪到自己的目录（文件名必须以 .mp4 结尾，相册才认）
        let safe = String(title.prefix(60)).replacingOccurrences(of: "/", with: "_")
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent(String(UUID().uuidString.prefix(6)) + "_" + safe + ".mp4")
        do {
            try FileManager.default.moveItem(at: loc, to: dest)
            cont?.resume(returning: (dest, title))
        } catch {
            cont?.resume(throwing: error)
        }
        cont = nil
    }

    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { cont?.resume(throwing: error); cont = nil }
    }
}

// MARK: - 数据

struct Job: Identifiable, Codable, Equatable {
    enum State: Codable, Equatable {
        case waiting(String)      // 下载中（附进度）
        case transferring(Double) // 从 Mac 传到手机
        case saved
        case failed(String)
        case paused(String)
    }
    var id = UUID()
    var link: String
    var quality: String
    var title: String = ""
    var platform: String
    var state: State = .waiting("")
    var date = Date()
    var engine: String?   // 本机 / Mac
    var url: String?      // 本机下载用的解析后链接（暂停后继续要用）
    var audio: Bool?      // 仅音频
    var asset: String?    // 相册里的视频（PHAsset 标识）
    var file: String?     // 仅音频：存在 文件 App 里的文件名
    var note: String?     // 本机失败转 Mac 时的原因

    var active: Bool { switch state { case .waiting, .transferring: return true; default: return false } }
    var paused: Bool { if case .paused = state { return true }; return false }
    var saved: Bool { state == .saved }
    var isLocal: Bool { engine != "Mac" }
    var isAudio: Bool { audio == true }
    var name: String { title.isEmpty ? platform + (isAudio ? " 音频" : " 视频") : title }
}

/// 仅音频存在 App 的「文稿」目录（文件 App → 我的 iPhone → 视频下载 → 音频）
let audioDir: URL = {
    let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("音频")
    try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    return d
}()

func safeName(_ t: String) -> String {
    let s = String(t.prefix(60)).components(separatedBy: CharacterSet(charactersIn: "/\\:*?\"<>|\n\r\t#")).joined(separator: "_")
        .trimmingCharacters(in: .whitespaces)
    return s.isEmpty ? "video" : s
}

/// 要分享 / 播放的文件
struct SharedFile: Identifiable { let id = UUID(); let url: URL; let play: Bool }

func platformName(_ s: String) -> String {
    let l = s.lowercased()
    let map: [(String, String)] = [("douyin", "抖音"), ("xhslink", "小红书"), ("xiaohongshu", "小红书"),
                                   ("bilibili", "B站"), ("b23.tv", "B站"), ("bili2233", "B站"),
                                   ("youtu", "YouTube"), ("x.com", "X"), ("twitter", "X"),
                                   ("instagram", "Instagram"), ("tiktok", "TikTok")]
    return map.first { l.contains($0.0) }?.1 ?? "视频"
}

func extractLink(_ s: String) -> String? {
    guard let r = s.range(of: #"https?://[^\s，。、"'“”）)】]+"#, options: .regularExpression) else { return nil }
    return String(s[r])
}

@MainActor
final class Model: ObservableObject {
    @Published var input = ""
    @Published var options: [String] = []
    @Published var audioOption: String?     // 「仅音频」，nil = 不支持
    @Published var selQuality = ""
    @Published var selAudio = false
    @Published var optionsFor = ""
    @Published var loading = false
    @Published var error: String?
    @Published var jobs: [Job] = []
    @Published var online: Bool?
    @Published var toast: String?
    @Published var shared: SharedFile?
    @Published var optionsFrom = ""     // 当前清晰度菜单来自 本机 / Mac
    @Published var localFirst = UserDefaults.standard.object(forKey: "localFirst") as? Bool ?? true {
        didSet { UserDefaults.standard.set(localFirst, forKey: "localFirst") }
    }
    private var localURL = ""
    private var lastPaste = -1
    private var tasks: [UUID: Task<Void, Never>] = [:]

    init() {
        if let d = UserDefaults.standard.data(forKey: "history"),
           let j = try? JSONDecoder().decode([Job].self, from: d) {
            jobs = j
        }
        Local.warmUp()
        watchNetwork()
    }

    /// 下载中的本机任务存成「已暂停」，App 被关掉后还能继续
    func persist() {
        let list = jobs.prefix(80).map { j -> Job in
            var j = j
            switch j.state {
            case .waiting(let p): j.state = j.isLocal && j.url != nil ? .paused(p) : .failed("下载被中断（App 被关闭）")
            case .transferring: j.state = .failed("下载被中断（App 被关闭）")
            default: break
            }
            return j
        }
        if let d = try? JSONEncoder().encode(list) {
            UserDefaults.standard.set(d, forKey: "history")
        }
    }

    func checkServer() async {
        online = await API.discover() != nil
        macHost = API.active
    }

    // MARK: 顶部状态：手机现在连的是什么网络、Mac 经什么路线能用

    @Published var netUp = true
    @Published var wifi = false
    @Published var cell = false
    @Published var vpn = false
    @Published var macHost: String?
    private let monitor = NWPathMonitor()

    func watchNetwork() {
        monitor.pathUpdateHandler = { p in
            let vpn = Model.vpnOn()
            Task { @MainActor in
                let changed = (self.netUp, self.wifi, self.cell, self.vpn) != (p.status == .satisfied, p.usesInterfaceType(.wifi),
                                                                                p.usesInterfaceType(.cellular), vpn)
                self.netUp = p.status == .satisfied
                self.wifi = p.usesInterfaceType(.wifi)
                self.cell = p.usesInterfaceType(.cellular) && !self.wifi
                self.vpn = vpn
                if changed { API.active = nil; self.online = nil; await self.checkServer() }
            }
        }
        monitor.start(queue: .global())
    }

    /// 系统里有 VPN 隧道（WireGuard / Tailscale 都是 utun）
    nonisolated static func vpnOn() -> Bool {
        guard let s = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any],
              let scoped = s["__SCOPED__"] as? [String: Any] else { return false }
        return scoped.keys.contains { $0.hasPrefix("utun") || $0.hasPrefix("ipsec") || $0.hasPrefix("ppp") || $0.hasPrefix("tap") || $0.hasPrefix("tun") }
    }

    var netText: String {
        guard netUp else { return "没有网络" }
        let v = vpn ? " + VPN" : ""
        if wifi { return "Wi-Fi" + v + " · 本机直连" }
        if cell { return "移动数据" + v + " · 本机直连（耗流量）" }
        return "已联网" + v
    }

    var macText: String {
        switch online {
        case nil: return "Mac 备用：检查中"
        case false?: return "Mac 备用：未连接"
        case true?:
            let route = macHost?.hasPrefix("100.") == true ? "Tailscale" : (vpn && !wifi ? "VPN" : "局域网")
            return "Mac 备用：" + route
        }
    }

    /// 回到前台时：剪贴板有新链接就自动填入并解析
    func pasteIfNew() {
        let pb = UIPasteboard.general
        guard pb.changeCount != lastPaste else { return }
        lastPaste = pb.changeCount
        guard pb.hasStrings || pb.hasURLs else { return }
        let s = pb.url?.absoluteString ?? pb.string ?? ""
        guard let link = extractLink(s), link != extractLink(input) else { return }
        input = s
        Task { await loadOptions() }
    }

    func paste() {
        input = UIPasteboard.general.url?.absoluteString ?? UIPasteboard.general.string ?? ""
        lastPaste = UIPasteboard.general.changeCount
        Task { await loadOptions() }
    }

    func clearOptions() { options = []; audioOption = nil; selAudio = false }

    /// 默认选 720p 及以下里最清楚的一档，不默认原画
    private func setOptions(_ list: [String]) {
        options = list
        guard !list.contains(selQuality) else { return }
        let plain = list.filter { !$0.hasPrefix("压缩") }
        selQuality = plain.filter { !$0.hasPrefix("原画") && (1...720).contains(heightOf($0)) }.max { heightOf($0) < heightOf($1) }
            ?? plain.last ?? list.first ?? ""
    }

    func loadOptions() async {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard extractLink(text) != nil else {
            error = text.isEmpty ? nil : "没有找到链接，请粘贴分享链接或分享文字"
            clearOptions()
            return
        }
        loading = true; error = nil; clearOptions(); selQuality = ""
        defer { loading = false }
        var errs: [String] = []
        for engine in localFirst ? ["本机", "Mac"] : ["Mac", "本机"] {
            do {
                if engine == "本机" {
                    let o = try await Local.options(text)
                    localURL = o.url
                    setOptions(o.options)
                    audioOption = o.audio
                    Task { await addMacCompress() }
                } else {
                    let r = try await API.text("/options", [("url", text)], timeout: 90)
                    online = true; macHost = API.active
                    if r.hasPrefix("错误") { throw Msg(r.replacingOccurrences(of: "错误：", with: "")) }
                    setOptions(r.split(separator: "\n").map(String.init))
                }
                optionsFor = text; optionsFrom = engine
                return
            } catch {
                errs.append("\(engine)：" + friendly(error))
            }
        }
        self.error = errs.joined(separator: "\n")
    }

    /// 本机菜单后面追加「压缩」：压缩交给 Mac 的硬件编码
    private func addMacCompress() async {
        guard await API.discover() != nil else { online = false; return }
        online = true; macHost = API.active
        if optionsFrom == "本机", !options.isEmpty, !options.contains(where: { $0.hasPrefix("压缩") }) {
            options.append("压缩 540p（Mac 压缩，适合微信）")
        }
    }

    func start() {
        let audio = selAudio && audioOption != nil
        let quality = audio ? audioOption! : selQuality
        guard !quality.isEmpty else { return }
        let text = optionsFor
        let useLocal = optionsFrom == "本机" && !quality.hasPrefix("压缩")
        var job = Job(link: text, quality: quality, platform: platformName(text))
        job.engine = useLocal ? "本机" : "Mac"
        job.url = useLocal ? localURL : nil
        job.audio = audio ? true : nil
        jobs.insert(job, at: 0)
        clearOptions(); input = ""
        if useLocal { runLocal(job.id) } else {
            let id = job.id
            tasks[id] = Task { await macDownload(id, text, quality); tasks[id] = nil; persist() }
        }
        persist()
    }

    private func runLocal(_ id: UUID) {
        guard let j = jobs.first(where: { $0.id == id }), let url = j.url else { return }
        let bg = UIApplication.shared.beginBackgroundTask(withName: "vdl")
        tasks[id] = Task {
            defer { UIApplication.shared.endBackgroundTask(bg) }
            do {
                let (title, file) = try await Local.download(url, j.quality, audio: j.isAudio, id: id) { p in
                    Task { @MainActor in self.update(id) { if case .waiting = $0.state { $0.state = .waiting(p) } } }
                }
                try Task.checkCancellation()
                update(id) { $0.title = title; $0.state = .waiting("存入相册") }
                if j.isAudio {
                    var dest = audioDir.appendingPathComponent(safeName(title) + "." + file.pathExtension)
                    if FileManager.default.fileExists(atPath: dest.path) {
                        dest = audioDir.appendingPathComponent(safeName(title) + "-" + id.uuidString.prefix(4) + "." + file.pathExtension)
                    }
                    try FileManager.default.moveItem(at: file, to: dest)
                    update(id) { $0.file = dest.lastPathComponent }
                } else {
                    let asset = try await saveToPhotos(file)
                    update(id) { $0.asset = asset }
                }
                try? FileManager.default.removeItem(at: jobDir(id))
                update(id) { $0.state = .saved }
                notify("✅ 已保存", title)
            } catch {
                if Task.isCancelled || error is CancellationError { return }   // 暂停 / 删除：状态已改好
                let m = friendly(error)
                let macOK = j.isAudio ? false : (await API.discover()) != nil
                if !macOK {
                    update(id) { $0.state = .failed("本机下载失败：" + m) }
                    notify("下载失败", m)
                } else {
                    update(id) { $0.engine = "Mac"; $0.note = "本机失败转 Mac：" + m; $0.state = .waiting("本机失败，改用 Mac") }
                    await macDownload(id, j.link, j.quality)
                }
            }
            tasks[id] = nil
            persist()
        }
    }

    private func macDownload(_ id: UUID, _ text: String, _ quality: String) async {
        do {
            let jid = try await API.text("/start", [("q", quality), ("url", text)])
            var st = "pending"
            while st.hasPrefix("pending") {
                try await Task.sleep(nanoseconds: 1_500_000_000)
                st = try await API.text("/status", [("id", jid)], timeout: 20)
                update(id) { $0.state = .waiting(String(st.dropFirst(7))) }
            }
            guard st == "ready" else {
                throw Msg(st.hasPrefix("error:") ? String(st.dropFirst(6)) : st)
            }
            update(id) { $0.state = .transferring(0) }
            let dl = FileDownloader { p in Task { @MainActor in self.update(id) { $0.state = .transferring(p) } } }
            let (file, title) = try await dl.fetch(API.url("/file", [("id", jid)]))
            update(id) { $0.title = title }
            let asset = try await saveToPhotos(file)
            try? FileManager.default.removeItem(at: file)
            update(id) { $0.asset = asset; $0.state = .saved }
            notify("✅ 已保存到相册", title)
        } catch {
            if Task.isCancelled { return }
            let m = friendly(error)
            update(id) { $0.state = .failed(m) }
            notify("下载失败", m)
        }
    }

    // MARK: 暂停 / 继续 / 删除 / 发送

    func pause(_ id: UUID) {
        guard let j = jobs.first(where: { $0.id == id }), j.active else { return }
        guard j.isLocal, j.url != nil else { toast = "Mac 下载的任务不能暂停"; return }
        tasks[id]?.cancel(); tasks[id] = nil
        Local.cancel(id)
        update(id) { if case .waiting(let p) = $0.state { $0.state = .paused(p) } else { $0.state = .paused("") } }
        persist()
    }

    func resume(_ id: UUID) {
        guard let j = jobs.first(where: { $0.id == id }) else { return }
        if j.isLocal, j.url != nil {
            update(id) { if case .paused(let p) = $0.state { $0.state = .waiting(p) } else { $0.state = .waiting("") } }
            runLocal(id)
        } else {   // Mac 任务失败后重试：重新解析
            input = j.link
            Task { await loadOptions() }
        }
    }

    func toggle(_ id: UUID) {
        guard let j = jobs.first(where: { $0.id == id }) else { return }
        if j.active { pause(id) } else if j.paused { resume(id) }
    }

    /// 只删记录（和没下完的临时文件），相册里的视频保留
    func remove(_ id: UUID) {
        tasks[id]?.cancel(); tasks[id] = nil
        Local.cancel(id)
        try? FileManager.default.removeItem(at: jobDir(id))
        jobs.removeAll { $0.id == id }
        persist()
    }

    private func photoAccess() async throws {
        let st = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard st == .authorized || st == .limited else {
            throw Msg("需要相册权限：设置 → \(Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") ?? "视频下载") → 照片 → 所有照片")
        }
    }

    private func asset(_ j: Job) async throws -> PHAsset {
        guard let id = j.asset else { throw Msg("这是旧版本的记录，找不到对应的相册视频，请到相册里操作") }
        try await photoAccess()
        guard let a = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else {
            throw Msg("相册里找不到这个视频（可能已被删除）")
        }
        return a
    }

    /// 删除视频：相册会弹系统确认框
    func deleteVideo(_ id: UUID) async {
        guard let j = jobs.first(where: { $0.id == id }) else { return }
        if j.isAudio {
            if let f = j.file { try? FileManager.default.removeItem(at: audioDir.appendingPathComponent(f)) }
            remove(id); toast = "已删除"; return
        }
        do {
            let a = try await asset(j)
            try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.deleteAssets([a] as NSArray) }
            remove(id); toast = "已删除"
        } catch let e as Msg {
            toast = e.text
        } catch {
            // 用户在系统确认框里点了「不允许」
        }
    }

    /// 准备要发送 / 播放的文件（相册视频先导出到临时目录）
    func file(_ j: Job) async throws -> URL {
        if j.isAudio {
            guard let f = j.file, FileManager.default.fileExists(atPath: audioDir.appendingPathComponent(f).path)
            else { throw Msg("找不到这个音频文件（可能已被删除）") }
            return audioDir.appendingPathComponent(f)
        }
        let a = try await asset(j)
        let res = PHAssetResource.assetResources(for: a)
        guard let r = res.first(where: { $0.type == .video }) ?? res.first else { throw Msg("读取视频失败") }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("share")
        try? FileManager.default.removeItem(at: dir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let out = dir.appendingPathComponent(safeName(j.name) + ".mp4")
        let opt = PHAssetResourceRequestOptions()
        opt.isNetworkAccessAllowed = true
        try await PHAssetResourceManager.default().writeData(for: r, toFile: out, options: opt)
        return out
    }

    func share(_ id: UUID, play: Bool = false) {
        guard let j = jobs.first(where: { $0.id == id }) else { return }
        Task {
            do { shared = SharedFile(url: try await file(j), play: play) } catch { toast = friendly(error) }
        }
    }

    func update(_ id: UUID, _ f: (inout Job) -> Void) {
        if let i = jobs.firstIndex(where: { $0.id == id }) { f(&jobs[i]) }
    }

    /// 存入相册，返回相册里的标识（之后发送、删除要用）
    func saveToPhotos(_ file: URL) async throws -> String? {
        let st = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard st == .authorized || st == .limited else {
            throw Msg("没有相册权限：请到 设置 → 视频下载 → 照片 里选「仅添加照片」")
        }
        final class Box: @unchecked Sendable { var id: String? }
        let box = Box()
        try await PHPhotoLibrary.shared().performChanges {
            box.id = PHAssetCreationRequest.creationRequestForAssetFromVideo(atFileURL: file)?.placeholderForCreatedAsset?.localIdentifier
        }
        return box.id
    }

    func notify(_ title: String, _ body: String) {
        guard UIApplication.shared.applicationState != .active else { return }
        let c = UNMutableNotificationContent()
        c.title = title; c.body = body
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }

    func clearHistory() {
        jobs.removeAll { if case .saved = $0.state { return true }; if case .failed = $0.state { return true }; return false }
        persist()
    }
}

// MARK: - 界面

@main
struct VDLApp: App {
    @StateObject var model = Model()
    @Environment(\.scenePhase) var phase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(model)
                .onOpenURL { url in  // 分享扩展传过来：vdl://dl?text=...
                    let t = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                        .queryItems?.first { $0.name == "text" }?.value ?? ""
                    model.input = t
                    Task { await model.loadOptions() }
                }
                .onChange(of: phase) { p in
                    if p == .active {
                        model.pasteIfNew()
                        Task { await model.checkServer() }
                    }
                }
                .task {
                    _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
                }
        }
    }
}

struct ContentView: View {
    @EnvironmentObject var m: Model
    @State var showSettings = false

    var body: some View {
        NavigationView {
            List {
                Section {
                    TextField("粘贴分享链接或分享文字", text: $m.input)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                        .submitLabel(.go)
                        .onSubmit { Task { await m.loadOptions() } }
                    HStack {
                        Button { m.paste() } label: { Label("粘贴", systemImage: "doc.on.clipboard") }
                            .buttonStyle(.bordered)
                        Spacer()
                        if !m.input.isEmpty {
                            Button("清空") { m.input = ""; m.clearOptions(); m.error = nil }
                                .buttonStyle(.borderless).foregroundColor(.secondary)
                        }
                        Button { Task { await m.loadOptions() } } label: { Label("解析", systemImage: "magnifyingglass") }
                            .buttonStyle(.borderedProminent)
                            .disabled(m.input.isEmpty || m.loading)
                    }
                } footer: {
                    Text("在抖音、小红书、B站等 App 里点「分享 → 视频下载」，或复制链接后打开本 App 自动识别")
                }

                if m.loading {
                    Section { HStack { ProgressView(); Text("正在解析…").foregroundColor(.secondary) } }
                }
                if let e = m.error {
                    Section {
                        Label(e, systemImage: "exclamationmark.triangle.fill").foregroundColor(.orange)
                    }
                }
                if !m.options.isEmpty { OptionsSection() }
                if !m.jobs.isEmpty {
                    Section {
                        ForEach(m.jobs) { JobRow(job: $0) }
                    } header: {
                        HStack {
                            Text("下载记录")
                            Spacer()
                            Button("清空记录") { m.clearHistory() }.font(.caption)
                        }
                    } footer: {
                        Text("点按：暂停/继续/播放　长按或左右滑：更多")
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("视频下载")
            .refreshable { await m.checkServer() }
            .toolbar {
                ToolbarItem(placement: .principal) {
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 5) {
                            Circle().fill(m.netUp ? Color.green : Color.red).frame(width: 7, height: 7)
                            Text(m.netText).font(.caption2).foregroundColor(.secondary)
                        }
                        HStack(spacing: 5) {
                            Circle().fill(m.online == nil ? Color.gray : m.online! ? Color.green : Color.orange).frame(width: 7, height: 7)
                            Text(m.macText).font(.caption2).foregroundColor(.secondary)
                        }
                    }.lineLimit(1).minimumScaleFactor(0.7)
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape") }
                }
            }
            .sheet(isPresented: $showSettings) { SettingsView() }
            .sheet(item: $m.shared) { f in
                if f.play { VideoPlayer(player: AVPlayer(url: f.url)).ignoresSafeArea() } else { ShareSheet(url: f.url) }
            }
        }
        .navigationViewStyle(.stack)
        .overlay(alignment: .bottom) {
            if let t = m.toast {
                Text(t).font(.callout).padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule()).padding(.bottom, 30).padding(.horizontal, 20)
                    .transition(.opacity)
                    .task(id: t) { try? await Task.sleep(nanoseconds: 2_500_000_000); if m.toast == t { m.toast = nil } }
            }
        }
    }
}

/// 解析完成后：选格式和清晰度，默认 720p（不默认原画），确认后才下载
struct OptionsSection: View {
    @EnvironmentObject var m: Model

    var body: some View {
        Section {
            if m.audioOption != nil {
                Picker("格式", selection: $m.selAudio) {
                    Text("视频 MP4").tag(false)
                    Text("仅音频").tag(true)
                }.pickerStyle(.segmented)
            }
            if m.selAudio, let a = m.audioOption {
                Label(a, systemImage: "music.note").foregroundColor(.primary)
            } else {
                ForEach(m.options, id: \.self) { o in
                    Button { m.selQuality = o } label: {
                        HStack {
                            Image(systemName: o == m.selQuality ? "largecircle.fill.circle" : "circle")
                                .foregroundColor(.accentColor).frame(width: 26)
                            Text(o).foregroundColor(.primary)
                            Spacer()
                            if o.hasPrefix("压缩") { Image(systemName: "rectangle.compress.vertical").foregroundColor(.secondary) }
                        }
                    }
                }
            }
            let chosen = m.selAudio ? (m.audioOption ?? "") : m.selQuality
            Button { m.start() } label: {
                Label("下载 " + (chosen.components(separatedBy: "（").first ?? chosen), systemImage: "arrow.down.circle.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(chosen.isEmpty)
        } header: {
            Text(m.optionsFrom == "本机" ? "下载选项（手机本机下载）" : "下载选项（Mac 下载）")
        } footer: {
            Text("清晰度越高文件越大。仅音频保存在「文件」App → 我的 iPhone → \(Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") ?? "视频下载")")
        }
    }
}

struct JobRow: View {
    @EnvironmentObject var m: Model
    let job: Job
    @State var confirmDelete = false
    @State var moments = false

    var body: some View {
        HStack(spacing: 12) {
            icon.frame(width: 28)
            VStack(alignment: .leading, spacing: 3) {
                Text(job.name).lineLimit(1)
                Text(detail).font(.caption).foregroundColor(isFailed ? .red : job.paused ? .accentColor : .secondary).lineLimit(3)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onTapGesture {
            if job.active || job.paused { m.toggle(job.id) }
            else if job.saved { if job.isAudio { m.share(job.id) } else { m.share(job.id, play: true) } }
        }
        .contextMenu { menu }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) { confirmDelete = true } label: { Label("删除", systemImage: "trash") }
            if job.saved { Button { m.share(job.id) } label: { Label("发送", systemImage: "square.and.arrow.up") }.tint(.blue) }
            if job.saved { Button { m.remove(job.id); m.toast = "已删除记录" } label: { Label("删记录", systemImage: "list.bullet.indent") }.tint(.gray) }
        }
        .swipeActions(edge: .leading) {
            if job.active { Button { m.pause(job.id) } label: { Label("暂停", systemImage: "pause.fill") }.tint(.orange) }
            if job.paused { Button { m.resume(job.id) } label: { Label("继续", systemImage: "play.fill") }.tint(.green) }
            if job.saved { Button { m.share(job.id) } label: { Label("发送", systemImage: "square.and.arrow.up") }.tint(.blue) }
        }
        .confirmationDialog(job.saved ? "删除「\(job.name)」？" : "删除这个任务？", isPresented: $confirmDelete, titleVisibility: .visible) {
            if job.saved {
                Button(job.isAudio ? "删除音频" : "删除视频", role: .destructive) { Task { await m.deleteVideo(job.id) } }
                Button("删除记录") { m.remove(job.id); m.toast = "已删除记录" }
            } else {
                Button(job.active || job.paused ? "删除任务" : "删除记录", role: .destructive) { m.remove(job.id) }
            }
        }
        .alert("发到朋友圈", isPresented: $moments) {
            Button("打开微信") { UIApplication.shared.open(URL(string: "weixin://")!) }
            Button("取消", role: .cancel) {}
        } message: {
            Text("微信不允许别的 App 直接把视频发到朋友圈。视频已在相册里：打开微信 → 发现 → 朋友圈 → 右上角相机 → 从相册选择。\n\n发给微信好友、QQ、钉钉等，请用「发送」。")
        }
    }

    @ViewBuilder var menu: some View {
        if job.active { Button { m.pause(job.id) } label: { Label("暂停下载", systemImage: "pause.fill") } }
        if job.paused { Button { m.resume(job.id) } label: { Label("继续下载", systemImage: "play.fill") } }
        if isFailed { Button { m.resume(job.id) } label: { Label("重新下载", systemImage: "arrow.clockwise") } }
        if job.saved {
            if !job.isAudio { Button { m.share(job.id, play: true) } label: { Label("播放", systemImage: "play.circle") } }
            Button { m.share(job.id) } label: { Label("发送", systemImage: "square.and.arrow.up") }
            if !job.isAudio { Button { moments = true } label: { Label("发到朋友圈", systemImage: "person.2.circle") } }
        }
        if job.saved {
            Button { m.remove(job.id); m.toast = "已删除记录" } label: {
                Label("删除记录", systemImage: "list.bullet.indent")
            }
        }
        Button(role: .destructive) { confirmDelete = true } label: {
            Label(job.saved ? (job.isAudio ? "删除音频" : "删除视频") : "删除", systemImage: "trash")
        }
    }

    var isFailed: Bool { if case .failed = job.state { return true }; return false }

    @ViewBuilder var icon: some View {
        switch job.state {
        case .waiting(let p):
            if let v = Double(p.replacingOccurrences(of: "%", with: "")) {
                ZStack {
                    ProgressView(value: v / 100).progressViewStyle(.circular)
                    if job.isLocal { Image(systemName: "pause.fill").font(.system(size: 8)).foregroundColor(.accentColor) }
                }
            } else { ProgressView() }
        case .transferring(let p): ProgressView(value: p).progressViewStyle(.circular)
        case .paused: Image(systemName: "play.circle.fill").foregroundColor(.accentColor).font(.title3)
        case .saved: Image(systemName: "checkmark.circle.fill").foregroundColor(.green).font(.title3)
        case .failed: Image(systemName: "xmark.circle.fill").foregroundColor(.red).font(.title3)
        }
    }

    var detail: String {
        let q = (job.quality.components(separatedBy: " ·").first ?? job.quality).components(separatedBy: "（").first ?? ""
        let head = [job.platform, q, job.engine ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
        let note = job.note.map { "\n" + $0 } ?? ""
        switch job.state {
        case .waiting(let p): return head + " · 下载中 " + p + note
        case .transferring(let p): return head + " · 传到手机 \(Int(p * 100))%" + note
        case .paused(let p): return head + " · 已暂停 " + p + ""
        case .saved: return head + (job.isAudio ? " · 已存到「文件」" : " · 已存入相册") + note
        case .failed(let e): return e
        }
    }
}

/// 系统分享面板：微信、QQ、钉钉等会出现在这里
struct ShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

struct SettingsView: View {
    @Environment(\.dismiss) var dismiss
    @EnvironmentObject var m: Model
    @AppStorage("host") var host = ""
    @AppStorage("token") var token = ""
    @State var result = ""

    var body: some View {
        NavigationView {
            Form {
                Section {
                    TextField("自动", text: $host).keyboardType(.numbersAndPunctuation)
                        .textInputAutocapitalization(.never).disableAutocorrection(true)
                } header: { Text("Mac 地址") } footer: { Text((Config.hosts.isEmpty ? "填 Mac 的局域网 IP 或 Tailscale IP，例如 192.168.1.10" : "留空 = 自动在这些地址里找：\(Config.hosts.joined(separator: "、"))") + "\n当前使用：\(API.active ?? "未连接")") }
                Section {
                    SecureField(Config.token.isEmpty ? "Mac 上 ~/vdl-server/token.txt 的内容" : "留空使用内置令牌", text: $token)
                } header: { Text("令牌") }
                Section {
                    Button("测试连接") {
                        result = "连接中…"
                        Task {
                            if let h = await API.discover() { result = "✅ 已连接 \(h)" }
                            else { result = "❌ 连不上：确认 Mac 没睡眠；出门时打开 WireGuard 或 Tailscale" }
                            await m.checkServer()
                        }
                    }
                    if !result.isEmpty { Text(result).font(.callout) }
                }
                Section {
                    Toggle("优先在手机本机下载", isOn: $m.localFirst)
                } footer: {
                    Text("本机下载（\(Local.edition)）不经过 Mac，出门不用开 VPN。失败、或选「压缩」时自动交给 Mac。")
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("完成") { dismiss() } }
        }
    }
}
