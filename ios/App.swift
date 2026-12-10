import SwiftUI
import UIKit
import Photos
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
        case waiting(String)      // Mac 正在下载（附进度）
        case transferring(Double) // 传到手机
        case saved
        case failed(String)
    }
    var id = UUID()
    var link: String
    var quality: String
    var title: String = ""
    var platform: String
    var state: State = .waiting("")
    var date = Date()
    var engine: String?   // 本机 / Mac
}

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
    @Published var optionsFor = ""
    @Published var loading = false
    @Published var error: String?
    @Published var jobs: [Job] = []
    @Published var online: Bool?
    @Published var optionsFrom = ""     // 当前清晰度菜单来自 本机 / Mac
    @Published var localFirst = UserDefaults.standard.object(forKey: "localFirst") as? Bool ?? true {
        didSet { UserDefaults.standard.set(localFirst, forKey: "localFirst") }
    }
    private var localURL = ""
    private var lastPaste = -1

    init() {
        if let d = UserDefaults.standard.data(forKey: "history"),
           let j = try? JSONDecoder().decode([Job].self, from: d) {
            jobs = j
        }
        Local.warmUp()
    }

    func persist() {
        let done = jobs.filter { if case .saved = $0.state { return true }; if case .failed = $0.state { return true }; return false }
        if let d = try? JSONEncoder().encode(Array(done.prefix(50))) {
            UserDefaults.standard.set(d, forKey: "history")
        }
    }

    func checkServer() async {
        online = await API.discover() != nil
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

    func loadOptions() async {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard extractLink(text) != nil else {
            error = text.isEmpty ? nil : "没有找到链接，请粘贴分享链接或分享文字"
            options = []
            return
        }
        loading = true; error = nil; options = []
        defer { loading = false }
        var errs: [String] = []
        for engine in localFirst ? ["本机", "Mac"] : ["Mac", "本机"] {
            do {
                if engine == "本机" {
                    let (u, o) = try await Local.options(text)
                    localURL = u; options = o
                    Task { await addMacCompress() }
                } else {
                    let r = try await API.text("/options", [("url", text)], timeout: 90)
                    online = true
                    if r.hasPrefix("错误") { throw Msg(r.replacingOccurrences(of: "错误：", with: "")) }
                    options = r.split(separator: "\n").map(String.init)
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
        online = true
        if optionsFrom == "本机", !options.isEmpty, !options.contains(where: { $0.hasPrefix("压缩") }) {
            options.append("压缩 540p（Mac 压缩，适合微信）")
        }
    }

    /// 不经过 Mac：交给快捷指令「视频下载-本机」，由 a-Shell 在手机上下载
    func runLocal() {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? optionsFor : input
        var c = URLComponents(string: "shortcuts://run-shortcut")!
        c.queryItems = [URLQueryItem(name: "name", value: "视频下载-本机"),
                        URLQueryItem(name: "input", value: "text"),
                        URLQueryItem(name: "text", value: text)]
        if let u = c.url { UIApplication.shared.open(u) }
    }

    func start(_ quality: String) {
        let text = optionsFor
        let useLocal = optionsFrom == "本机" && !quality.hasPrefix("压缩")
        var job = Job(link: text, quality: quality, platform: platformName(text))
        job.engine = useLocal ? "本机" : "Mac"
        jobs.insert(job, at: 0)
        options = []; input = ""
        let id = job.id
        let url = localURL
        let bg = UIApplication.shared.beginBackgroundTask(withName: "vdl")
        Task {
            defer { UIApplication.shared.endBackgroundTask(bg) }
            if useLocal {
                do {
                    let (title, file) = try await Local.download(url, quality) { p in
                        Task { @MainActor in self.update(id) { $0.state = .waiting(p) } }
                    }
                    update(id) { $0.title = title; $0.state = .waiting("存入相册") }
                    try await saveToPhotos(file)
                    try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
                    update(id) { $0.state = .saved }
                    notify("✅ 已保存到相册", title)
                    persist(); return
                } catch {
                    let m = friendly(error)
                    guard await API.discover() != nil else {
                        update(id) { $0.state = .failed("本机下载失败：" + m) }
                        notify("下载失败", m); persist(); return
                    }
                    update(id) { $0.engine = "Mac"; $0.state = .waiting("本机失败，改用 Mac") }
                }
            }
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
                try await saveToPhotos(file)
                try? FileManager.default.removeItem(at: file)
                update(id) { $0.state = .saved }
                notify("✅ 已保存到相册", title)
            } catch {
                let m = friendly(error)
                update(id) { $0.state = .failed(m) }
                notify("下载失败", m)
            }
            persist()
        }
    }

    func update(_ id: UUID, _ f: (inout Job) -> Void) {
        if let i = jobs.firstIndex(where: { $0.id == id }) { f(&jobs[i]) }
    }

    func saveToPhotos(_ file: URL) async throws {
        let st = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard st == .authorized || st == .limited else {
            throw Msg("没有相册权限：请到 设置 → 视频下载 → 照片 里选「仅添加照片」")
        }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetCreationRequest.creationRequestForAssetFromVideo(atFileURL: file)
        }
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
                            Button("清空") { m.input = ""; m.options = []; m.error = nil }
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
                if !m.options.isEmpty {
                    Section(m.optionsFrom == "本机" ? "选择清晰度（手机本机下载）" : "选择清晰度（Mac 下载）") {
                        ForEach(m.options, id: \.self) { o in
                            Button { m.start(o) } label: {
                                HStack {
                                    Image(systemName: o.hasPrefix("压缩") ? "rectangle.compress.vertical" : "film")
                                        .foregroundColor(.accentColor).frame(width: 26)
                                    Text(o).foregroundColor(.primary)
                                    Spacer()
                                    Image(systemName: "arrow.down.circle.fill").foregroundColor(.accentColor)
                                }
                            }
                        }
                    }
                }
                if !m.jobs.isEmpty {
                    Section {
                        ForEach(m.jobs) { JobRow(job: $0) }
                    } header: {
                        HStack {
                            Text("下载记录")
                            Spacer()
                            Button("清空") { m.clearHistory() }.font(.caption)
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("视频下载")
            .refreshable { await m.checkServer() }
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    HStack(spacing: 5) {
                        Circle().fill(m.online == nil ? Color.gray : m.online! ? Color.green : Color.red)
                            .frame(width: 8, height: 8)
                        Text(m.online == nil ? "检查中" : m.online! ? "Mac 已连接" : "Mac 未连接")
                            .font(.caption).foregroundColor(.secondary)
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape") }
                }
            }
            .sheet(isPresented: $showSettings) { SettingsView() }
        }
        .navigationViewStyle(.stack)
    }
}

struct JobRow: View {
    let job: Job

    var body: some View {
        HStack(spacing: 12) {
            icon.frame(width: 28)
            VStack(alignment: .leading, spacing: 3) {
                Text(job.title.isEmpty ? job.platform + " 视频" : job.title).lineLimit(1)
                Text(detail).font(.caption).foregroundColor(isFailed ? .red : .secondary).lineLimit(3)
            }
        }
        .padding(.vertical, 2)
    }

    var isFailed: Bool { if case .failed = job.state { return true }; return false }

    @ViewBuilder var icon: some View {
        switch job.state {
        case .waiting: ProgressView()
        case .transferring(let p): ProgressView(value: p).progressViewStyle(.circular)
        case .saved: Image(systemName: "checkmark.circle.fill").foregroundColor(.green).font(.title3)
        case .failed: Image(systemName: "xmark.circle.fill").foregroundColor(.red).font(.title3)
        }
    }

    var detail: String {
        let head = [job.platform, job.quality.components(separatedBy: " ·").first ?? job.quality, job.engine ?? ""]
            .filter { !$0.isEmpty }.joined(separator: " · ")
        switch job.state {
        case .waiting(let p): return head + " · 下载中 " + p
        case .transferring(let p): return head + " · 传到手机 \(Int(p * 100))%"
        case .saved: return head + " · 已存入相册"
        case .failed(let e): return e
        }
    }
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
