import SwiftUI
import AppKit
import UniformTypeIdentifiers

// 视频下载：Dock 小工具。调用 ~/vdl-server/vdl 完成下载。
let vdlPath = NSHomeDirectory() + "/vdl-server/vdl"

enum JobState: Equatable { case running, done(String), failed(String) }

let qualities: [(String, String)] = [("原画", "best"), ("1080p", "1080"), ("720p", "720"), ("480p", "480"), ("压缩", "small")]

func qualityName(_ q: String) -> String { qualities.first { $0.1 == q }?.0 ?? q }

func fileSize(_ path: String) -> String {
    let n = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int64) ?? 0
    return ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
}

struct Job: Identifiable {
    let id = UUID()
    let link: String
    let quality: String
    var state: JobState = .running
}

func extractLink(_ text: String) -> String? {
    guard let r = text.range(of: #"https?://[^\s，。！？、；：“”‘’（）【】《》]+"#, options: .regularExpression)
    else { return nil }
    return String(text[r])
}

func shortLink(_ s: String) -> String {
    guard let u = URL(string: extractLink(s) ?? s), let host = u.host else { return s }
    let names = ["douyin": "抖音", "xiaohongshu": "小红书", "xhslink": "小红书", "bilibili": "B站", "b23.tv": "B站",
                 "youtube": "YouTube", "youtu.be": "YouTube", "x.com": "X", "twitter": "X",
                 "instagram": "Instagram", "tiktok": "TikTok"]
    for (k, v) in names where host.contains(k) { return v }
    return host
}

@MainActor
final class Model: ObservableObject {
    @Published var text = ""
    @Published var jobs: [Job] = []
    @Published var serverOK: Bool? = nil
    @Published var quality = UserDefaults.standard.string(forKey: "quality") ?? "best" {
        didSet { UserDefaults.standard.set(quality, forKey: "quality") }
    }
    private var lastClipboard = ""

    func pullClipboard() {
        let s = NSPasteboard.general.string(forType: .string) ?? ""
        if s != lastClipboard, extractLink(s) != nil {
            lastClipboard = s
            text = s.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    func checkServer() {
        Task.detached {
            let ok = Model.run(["--check"]).status == 0
            await MainActor.run { self.serverOK = ok }
        }
    }

    func start(_ input: String? = nil) {
        let t = (input ?? text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard extractLink(t) != nil else { return }
        let job = Job(link: t, quality: quality)
        let q = quality
        jobs.insert(job, at: 0)
        if input == nil { text = "" }
        Task.detached {
            let r = Model.run(["-q", q, t])
            let line = r.out.split(separator: "\n").last.map(String.init) ?? ""
            await MainActor.run {
                guard let i = self.jobs.firstIndex(where: { $0.id == job.id }) else { return }
                if r.status == 0, line.hasPrefix("已保存：") {
                    self.jobs[i].state = .done(String(line.dropFirst(4)))
                } else {
                    self.jobs[i].state = .failed(line.isEmpty ? "下载失败" : line)
                }
            }
        }
    }

    nonisolated static func run(_ args: [String]) -> (status: Int32, out: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = [vdlPath] + args
        var env = ProcessInfo.processInfo.environment
        env["VDL_QUIET"] = "1"
        env["PATH"] = "/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return (1, "无法运行下载脚本") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}

struct JobRow: View {
    let job: Job
    var body: some View {
        HStack(spacing: 10) {
            switch job.state {
            case .running:
                ProgressView().controlSize(.small).frame(width: 18)
            case .done:
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).frame(width: 18)
            case .failed:
                Image(systemName: "xmark.circle.fill").foregroundStyle(.red).frame(width: 18)
            }
            VStack(alignment: .leading, spacing: 2) {
                switch job.state {
                case .running:
                    Text("\(shortLink(job.link)) · \(qualityName(job.quality)) · 正在下载…").font(.callout)
                case .done(let path):
                    Text((path as NSString).lastPathComponent).font(.callout).lineLimit(1).truncationMode(.middle)
                    Text("\(shortLink(job.link)) · \(qualityName(job.quality)) · \(fileSize(path))")
                        .font(.caption).foregroundStyle(.secondary)
                case .failed(let msg):
                    Text("\(shortLink(job.link)) · \(msg)").font(.callout).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            Spacer()
            if case .done(let path) = job.state {
                Button {
                    NSWorkspace.shared.open(URL(fileURLWithPath: path))
                } label: { Image(systemName: "play.fill") }.buttonStyle(.borderless).help("播放")
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                } label: { Image(systemName: "folder") }.buttonStyle(.borderless).help("在访达中显示")
            }
        }
        .padding(.vertical, 4)
    }
}

struct ContentView: View {
    @StateObject var m = Model()
    @State private var dropping = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                TextField("粘贴视频链接或分享文字", text: $m.text)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { m.start() }
                Button("下载") { m.start() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(extractLink(m.text) == nil)
            }
            HStack {
                Picker("清晰度", selection: $m.quality) {
                    ForEach(qualities, id: \.1) { Text($0.0).tag($0.1) }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 360)
                Spacer()
            }
            Text("抖音 · 小红书 · B站 · YouTube · X · Instagram · TikTok　｜　「压缩」约 4MB/分钟，适合发微信")
                .font(.caption).foregroundStyle(.secondary)

            Group {
                if m.jobs.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "arrow.down.circle").font(.system(size: 34)).foregroundStyle(.tertiary)
                        Text("复制链接后打开本 App 会自动填好，也可以把链接拖进来")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(m.jobs) { JobRow(job: $0) }
                        .listStyle(.inset)
                }
            }
            .frame(minHeight: 160)
            .overlay(RoundedRectangle(cornerRadius: 8)
                .stroke(dropping ? Color.accentColor : .clear, lineWidth: 2))
            .onDrop(of: [.url, .plainText], isTargeted: $dropping) { providers in
                for p in providers {
                    _ = p.loadObject(ofClass: NSString.self) { s, _ in
                        if let s = s as? String { Task { @MainActor in m.start(s) } }
                    }
                }
                return true
            }

            HStack {
                Circle().fill(m.serverOK == nil ? .gray : (m.serverOK! ? .green : .red)).frame(width: 8, height: 8)
                Text(m.serverOK == nil ? "检查服务…" : (m.serverOK! ? "下载服务正常" : "下载服务未运行"))
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                if !m.jobs.isEmpty {
                    Button("清空列表") { m.jobs.removeAll { $0.state != .running } }.buttonStyle(.link).font(.caption)
                }
                Button("打开下载文件夹") {
                    NSWorkspace.shared.open(FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0])
                }.buttonStyle(.link).font(.caption)
            }
        }
        .padding(16)
        .frame(minWidth: 460, minHeight: 320)
        .onAppear { m.pullClipboard(); m.checkServer() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            m.pullClipboard(); m.checkServer()
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main
struct VideoDownloaderApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    var body: some Scene {
        WindowGroup("视频下载") { ContentView() }
            .windowResizability(.contentMinSize)
    }
}
