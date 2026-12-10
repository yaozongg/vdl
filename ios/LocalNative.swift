import Foundation
import CryptoKit

/// 手机本机下载（国内版）：不带 Python，用 Swift 直接解析 抖音 / 小红书 / B站。
/// 其他平台、或这里解析失败时，App 会自动交给 Mac。
enum Local {
    static let edition = "抖音 / 小红书 / B站 原生解析"
    static let mobileUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
    static let desktopUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

    struct Variant {
        let label: String          // 原画 1080p / 720p …
        let video: [URL]           // 主地址 + 备用地址
        let audio: [URL]           // B站视频和音频分开；其他平台为空
        let size: Double
        let headers: [String: String]
    }
    struct Item { let title: String; let variants: [Variant] }

    private static let lock = NSLock()
    private static var cache: [String: Item] = [:]

    static func warmUp() {}

    // MARK: 网络

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ s: URLSession, task: URLSessionTask, willPerformHTTPRedirection r: HTTPURLResponse,
                        newRequest: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    }
    private static let noRedirect = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
    private static let session = URLSession(configuration: .ephemeral)

    private static func get(_ url: String, _ headers: [String: String] = [:], method: String = "GET", body: Data? = nil,
                            follow: Bool = true) async throws -> (Data, HTTPURLResponse) {
        guard let u = URL(string: url) else { throw Msg("链接格式不对") }
        var r = URLRequest(url: u, timeoutInterval: 20)
        r.httpMethod = method; r.httpBody = body
        r.setValue(desktopUA, forHTTPHeaderField: "User-Agent")
        for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        let (d, resp) = try await (follow ? session : noRedirect).data(for: r)
        return (d, resp as! HTTPURLResponse)
    }

    private static func json(_ d: Data) -> [String: Any] { (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] ?? [:] }

    private static func match(_ s: String, _ p: String, _ g: Int = 1) -> String? {
        guard let re = try? NSRegularExpression(pattern: p, options: [.dotMatchesLineSeparators]),
              let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
              let r = Range(m.range(at: g), in: s) else { return nil }
        return String(s[r])
    }

    // MARK: 链接处理（与 Mac / 安卓版一致）

    private static let finalHosts = ["xiaohongshu.com", "douyin.com", "iesdouyin.com", "bilibili.com"]
    private static let shortHosts = ["v.douyin.com", "xhslink.com", "b23.tv", "bili2233.cn"]

    static func resolve(_ start: String) async -> String {
        var url = start
        for _ in 0..<6 {
            let h = URL(string: url)?.host ?? ""
            if finalHosts.contains(where: { h.hasSuffix($0) }) && !shortHosts.contains(where: { h.hasSuffix($0) }) { return url }
            guard let (_, r) = try? await get(url, follow: false), [301, 302, 303, 307, 308].contains(r.statusCode),
                  let loc = r.value(forHTTPHeaderField: "Location"),
                  let next = URL(string: loc, relativeTo: URL(string: url)) else { return url }
            url = next.absoluteString
        }
        return url
    }

    static func normalize(_ u: String) -> String {
        var url = u.replacingOccurrences(of: #"(bilibili\.com)/(?:zh-Hans|zh-Hant|en|ja)/"#, with: "$1/", options: .regularExpression)
        if let id = match(url, #"^https?://www\.xiaohongshu\.com/discovery/item/([0-9a-f]+)"#) {
            url = url.replacingOccurrences(of: "/discovery/item/" + id, with: "/explore/" + id)
        }
        if let id = match(url, #"(?:iesdouyin|douyin)\.com/(?:share/)?(?:video|note|slides)/(\d+)"#)
            ?? match(url, #"douyin\.com/.*[?&](?:modal_id|vid)=(\d+)"#) {
            url = "https://www.douyin.com/video/" + id
        }
        return url
    }

    // MARK: 抖音：手机分享页 + 匿名 ttwid（无水印地址）

    private static func douyin(_ url: String) async throws -> Item {
        guard let vid = match(url, #"/video/(\d+)"#) else { throw Msg("抖音链接格式不对") }
        let reg = #"{"region":"cn","aid":1768,"needFid":false,"service":"www.ixigua.com","migrate_info":{"ticket":"","source":"node"},"cbUrlProtocol":"https","union":true}"#
        for _ in 0..<2 {
            let (_, tr) = try await get("https://ttwid.bytedance.com/ttwid/union/register/", ["Content-Type": "application/json"],
                                        method: "POST", body: Data(reg.utf8))
            let ttwid = match(tr.value(forHTTPHeaderField: "Set-Cookie") ?? "", #"ttwid=([^;]+)"#) ?? ""
            let (d, _) = try await get("https://www.iesdouyin.com/share/video/\(vid)/", ["User-Agent": mobileUA, "Cookie": "ttwid=" + ttwid])
            let html = String(decoding: d, as: UTF8.self)
            guard let js = match(html, #"window\._ROUTER_DATA\s*=\s*(\{.*?\})\s*</script>"#),
                  let loader = json(Data(js.utf8))["loaderData"] as? [String: Any] else { continue }
            for v in loader.values {
                guard let items = ((v as? [String: Any])?["videoInfoRes"] as? [String: Any])?["item_list"] as? [[String: Any]],
                      let item = items.first else { continue }
                if let imgs = item["images"] as? [Any], !imgs.isEmpty { throw Msg("这是抖音图集，不是视频") }
                let video = item["video"] as? [String: Any] ?? [:]
                guard let uri = (video["play_addr"] as? [String: Any])?["uri"] as? String else { continue }
                let title = (item["desc"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "douyin"
                func variant(_ label: String, _ ratios: [String]) -> Variant {
                    Variant(label: label, video: ratios.compactMap { URL(string: "https://aweme.snssdk.com/aweme/v1/play/?video_id=\(uri)&ratio=\($0)&line=0") },
                            audio: [], size: 0, headers: ["User-Agent": mobileUA])
                }
                return Item(title: title, variants: [variant("原画 1080p", ["1080p", "720p"]), variant("720p", ["720p", "540p"]),
                                                  variant("480p", ["540p", "360p"])])
            }
        }
        throw Msg("抖音解析失败（作品可能已删除或设为私密）")
    }

    // MARK: 小红书：作品页里的 __INITIAL_STATE__

    private static func xiaohongshu(_ url: String) async throws -> Item {
        guard let id = match(url, #"/explore/([0-9a-f]+)"#) else { throw Msg("小红书链接格式不对") }
        let (d, r) = try await get(url, ["Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
                                         "Accept-Language": "zh-CN,zh;q=0.9", "Sec-Fetch-Mode": "navigate"])
        if r.url?.path.contains("login") == true { throw Msg("小红书要求登录才能查看，改用 Mac 下载") }
        let html = String(decoding: d, as: UTF8.self)
        guard var js = match(html, #"window\.__INITIAL_STATE__\s*=\s*(\{.*?\})\s*</script>"#) else { throw Msg("小红书页面解析失败") }
        js = js.replacingOccurrences(of: #"\bundefined\b"#, with: "null", options: .regularExpression)
        let st = json(Data(js.utf8))
        guard let note = (((st["note"] as? [String: Any])?["noteDetailMap"] as? [String: Any])?[id] as? [String: Any])?["note"] as? [String: Any]
        else { throw Msg("小红书笔记不存在或需要登录") }
        guard let stream = ((note["video"] as? [String: Any])?["media"] as? [String: Any])?["stream"] as? [String: Any]
        else { throw Msg("这条笔记没有视频（可能是图文笔记）") }
        let title = [note["title"] as? String, note["desc"] as? String].compactMap { $0 }.first { !$0.isEmpty } ?? "xiaohongshu"
        // 每个分辨率选一个：优先 H.264（兼容性最好），其次 H.265
        var best: [Int: Variant] = [:]
        for codec in ["h265", "av1", "h264"] {   // 后面的覆盖前面的 → H.264 优先
            for s in stream[codec] as? [[String: Any]] ?? [] {
                let w = s["width"] as? Int ?? 0, h = s["height"] as? Int ?? 0
                let side = min(w, h) > 0 ? min(w, h) : max(w, h)
                let urls = ([s["masterUrl"] as? String].compactMap { $0 } + (s["backupUrls"] as? [String] ?? [])).compactMap(URL.init)
                guard !urls.isEmpty, codec != "av1" else { continue }
                best[side] = Variant(label: "\(side)p", video: urls, audio: [], size: Double(s["size"] as? Int ?? 0),
                                     headers: ["Referer": "https://www.xiaohongshu.com/"])
            }
        }
        return Item(title: title, variants: best.keys.sorted(by: >).map { best[$0]! })
    }

    // MARK: B站：公开 API（未登录可用的清晰度）

    private static let mixinTab = [46, 47, 18, 2, 53, 8, 23, 32, 15, 50, 10, 31, 58, 3, 45, 35, 27, 43, 5, 49, 33, 9, 42, 19, 29, 28,
                                   14, 39, 12, 38, 41, 13, 37, 48, 7, 16, 24, 55, 40, 61, 26, 17, 0, 1, 60, 51, 30, 4, 22, 25, 54, 21,
                                   56, 59, 6, 63, 57, 62, 11, 36, 20, 34, 44, 52]

    /// B站网页播放器给请求加的 wbi 签名
    private static func signWbi(_ params: [String: String]) async throws -> String {
        let (d, _) = try await get("https://api.bilibili.com/x/web-interface/nav", ["Referer": "https://www.bilibili.com/"])
        let img = (json(d)["data"] as? [String: Any])?["wbi_img"] as? [String: Any] ?? [:]
        let lookup = ["img_url", "sub_url"].map { k -> String in
            let f = ((img[k] as? String) ?? "").split(separator: "/").last ?? ""
            return String(f.split(separator: ".").first ?? "")
        }.joined()
        let chars = Array(lookup)
        guard chars.count >= 64 else { throw Msg("B站签名获取失败") }
        let key = String(String(mixinTab.map { chars[$0] }).prefix(32))
        var p = params
        p["wts"] = String(Int(Date().timeIntervalSince1970))
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_.~"))
        let query = p.keys.sorted().map { k in
            let v = p[k]!.filter { !"!'()*".contains($0) }
            return k + "=" + (v.addingPercentEncoding(withAllowedCharacters: allowed) ?? v)
        }.joined(separator: "&")
        let md5 = Insecure.MD5.hash(data: Data((query + key).utf8)).map { String(format: "%02x", $0) }.joined()
        return query + "&w_rid=" + md5
    }

    private static func bilibili(_ url: String) async throws -> Item {
        guard let bvid = match(url, #"(BV[0-9A-Za-z]{10})"#) else { throw Msg("B站链接格式不对（需要 BV 号）") }
        let page = Int(match(url, #"[?&]p=(\d+)"#) ?? "1") ?? 1
        let ref = ["Referer": "https://www.bilibili.com/"]
        let (vd, _) = try await get("https://api.bilibili.com/x/web-interface/view?bvid=" + bvid, ref)
        let view = json(vd)
        guard let data = view["data"] as? [String: Any] else { throw Msg("B站：" + ((view["message"] as? String) ?? "视频不存在")) }
        let pages = data["pages"] as? [[String: Any]] ?? []
        guard let cid = (pages.indices.contains(page - 1) ? pages[page - 1]["cid"] : data["cid"]) as? Int else { throw Msg("B站：找不到分P") }
        let dur = Double((pages.indices.contains(page - 1) ? pages[page - 1]["duration"] : data["duration"]) as? Int ?? 0)
        let title = data["title"] as? String ?? bvid
        let q = try await signWbi(["bvid": bvid, "cid": String(cid), "fnval": "4048", "try_look": "1"])
        let (pd, _) = try await get("https://api.bilibili.com/x/player/wbi/playurl?" + q, ref)
        let play = json(pd)
        guard let dash = (play["data"] as? [String: Any])?["dash"] as? [String: Any] else {
            throw Msg("B站：" + ((play["message"] as? String) ?? "获取播放地址失败"))
        }
        func urls(_ s: [String: Any]) -> [URL] {
            ([s["baseUrl"] as? String ?? s["base_url"] as? String].compactMap { $0 }
                + (s["backupUrl"] as? [String] ?? s["backup_url"] as? [String] ?? [])).compactMap(URL.init)
        }
        let audio = (dash["audio"] as? [[String: Any]] ?? []).max { ($0["bandwidth"] as? Int ?? 0) < ($1["bandwidth"] as? Int ?? 0) }
        let abw = Double(audio?["bandwidth"] as? Int ?? 0)
        var best: [Int: [String: Any]] = [:]
        for v in dash["video"] as? [[String: Any]] ?? [] where (v["codecs"] as? String ?? "").hasPrefix("avc") {
            let w = v["width"] as? Int ?? 0, h = v["height"] as? Int ?? 0
            let side = min(w, h)
            if (best[side]?["bandwidth"] as? Int ?? -1) < (v["bandwidth"] as? Int ?? 0) { best[side] = v }
        }
        guard !best.isEmpty else { throw Msg("B站：没有 H.264 格式，改用 Mac 下载") }
        let headers = ref.merging(["User-Agent": desktopUA]) { a, _ in a }
        let variants = best.keys.sorted(by: >).map { side -> Variant in
            let v = best[side]!
            return Variant(label: "\(side)p", video: urls(v), audio: audio.map(urls) ?? [],
                           size: (Double(v["bandwidth"] as? Int ?? 0) + abw) / 8 * dur, headers: headers)
        }
        return Item(title: title, variants: variants)
    }

    // MARK: 对外接口（和完整版 LocalPy.swift 一样）

    static func options(_ text: String) async throws -> (String, [String]) {
        guard let link = extractLink(text) else { throw Msg("没有找到链接，请先复制分享链接") }
        let url = normalize(await resolve(link))
        let host = URL(string: url)?.host ?? ""
        let item: Item
        if url.hasPrefix("https://www.douyin.com/video/") { item = try await douyin(url) }
        else if host.hasSuffix("xiaohongshu.com") { item = try await xiaohongshu(url) }
        else if host.hasSuffix("bilibili.com") { item = try await bilibili(url) }
        else { throw Msg("这个版本在手机上只能下抖音、小红书、B站") }
        guard !item.variants.isEmpty else { throw Msg("没有解析到可下载的视频") }
        lock.withLock { cache[url] = item }
        let labels = item.variants.enumerated().map { i, v -> String in
            let l = i == 0 && !v.label.hasPrefix("原画") ? "原画 " + v.label : v.label
            return v.size > 0 ? l + " · 约 \(max(1, Int((v.size / 1e6).rounded())))MB" : l
        }
        return (url, labels)
    }

    static func download(_ url: String, _ label: String, progress: @escaping (String) -> Void) async throws -> (String, URL) {
        let cached = lock.withLock { cache[url] }
        let item: Item
        if let cached { item = cached } else { _ = try await options(url); item = lock.withLock { cache[url]! } }
        let key = label.components(separatedBy: " ·").first!.replacingOccurrences(of: "原画 ", with: "")
        guard let v = item.variants.first(where: { $0.label.replacingOccurrences(of: "原画 ", with: "") == key }) ?? item.variants.first
        else { throw Msg("找不到这个清晰度") }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dl-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        do {
            let vf = dir.appendingPathComponent(v.audio.isEmpty ? "video.mp4" : "part0.mp4")
            try await fetch(v.video, v.headers, to: vf) { p in progress("\(Int(p * (v.audio.isEmpty ? 99 : 90)))%") }
            guard !v.audio.isEmpty else { return (item.title, vf) }
            let af = dir.appendingPathComponent("part1.m4a")
            try await fetch(v.audio, v.headers, to: af) { p in progress("\(90 + Int(p * 9))%") }
            progress("合并音视频")
            let out = dir.appendingPathComponent("video.mp4")
            try await mergeAV([vf, af], to: out)
            try? FileManager.default.removeItem(at: vf); try? FileManager.default.removeItem(at: af)
            return (item.title, out)
        } catch {
            try? FileManager.default.removeItem(at: dir)
            throw error
        }
    }

    /// 依次尝试主地址和备用地址
    private static func fetch(_ urls: [URL], _ headers: [String: String], to dest: URL, progress: @escaping (Double) -> Void) async throws {
        var last: Error = Msg("没有下载地址")
        for u in urls {
            do { try await Fetcher(progress).run(u, headers, to: dest); return } catch { last = error }
        }
        throw last
    }
}

/// 带进度的文件下载
private final class Fetcher: NSObject, URLSessionDownloadDelegate {
    private var cont: CheckedContinuation<Void, Error>?
    private var dest: URL!
    private let progress: (Double) -> Void
    private var session: URLSession!

    init(_ progress: @escaping (Double) -> Void) {
        self.progress = progress
        super.init()
        session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
    }

    func run(_ url: URL, _ headers: [String: String], to dest: URL) async throws {
        self.dest = dest
        var r = URLRequest(url: url, timeoutInterval: 30)
        for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        defer { session.finishTasksAndInvalidate() }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            cont = c
            session.downloadTask(with: r).resume()
        }
    }

    func urlSession(_ s: URLSession, downloadTask t: URLSessionDownloadTask, didWriteData _: Int64,
                    totalBytesWritten w: Int64, totalBytesExpectedToWrite total: Int64) {
        if total > 0 { progress(Double(w) / Double(total)) }
    }

    func urlSession(_ s: URLSession, downloadTask t: URLSessionDownloadTask, didFinishDownloadingTo loc: URL) {
        let resp = t.response as? HTTPURLResponse
        let type = resp?.value(forHTTPHeaderField: "Content-Type") ?? ""
        guard let code = resp?.statusCode, (200..<300).contains(code), !type.contains("text/html"), !type.contains("json") else {
            cont?.resume(throwing: Msg("下载失败（HTTP \(resp?.statusCode ?? 0)）")); cont = nil; return
        }
        do {
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.moveItem(at: loc, to: dest)
            cont?.resume()
        } catch {
            cont?.resume(throwing: error)
        }
        cont = nil
    }

    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { cont?.resume(throwing: error); cont = nil }
    }
}
