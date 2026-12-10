import UIKit
import UniformTypeIdentifiers

// 分享扩展：把分享来的链接/文字交给主 App（vdl://dl?text=...），由主 App 选清晰度并下载
@objc(ShareVC)
final class ShareVC: UIViewController {
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        Task { await handle() }
    }

    func handle() async {
        var parts: [String] = []
        for item in (extensionContext?.inputItems as? [NSExtensionItem]) ?? [] {
            if let t = item.attributedContentText?.string, !t.isEmpty { parts.append(t) }
            for p in item.attachments ?? [] {
                if p.hasItemConformingToTypeIdentifier(UTType.url.identifier),
                   let v = try? await p.loadItem(forTypeIdentifier: UTType.url.identifier) {
                    if let u = v as? URL { parts.append(u.absoluteString) }
                    else if let d = v as? Data, let s = String(data: d, encoding: .utf8) { parts.append(s) }
                } else if p.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
                          let v = try? await p.loadItem(forTypeIdentifier: UTType.plainText.identifier),
                          let s = v as? String {
                    parts.append(s)
                }
            }
        }
        var c = URLComponents()
        c.scheme = Bundle.main.object(forInfoDictionaryKey: "VDLScheme") as? String ?? "vdl"; c.host = "dl"
        c.queryItems = [URLQueryItem(name: "text", value: parts.joined(separator: " "))]
        if let url = c.url { openApp(url) }
        try? await Task.sleep(nanoseconds: 300_000_000)
        extensionContext?.completeRequest(returningItems: nil)
    }

    /// 扩展里拿不到 UIApplication.shared，沿响应链找到它再打开主 App
    func openApp(_ url: URL) {
        var r: UIResponder? = self
        let sel3 = NSSelectorFromString("openURL:options:completionHandler:")
        let sel1 = NSSelectorFromString("openURL:")
        while let x = r {
            if x is UIApplication {
                if x.responds(to: sel3), let imp = x.method(for: sel3) {
                    typealias F = @convention(c) (AnyObject, Selector, NSURL, NSDictionary, AnyObject?) -> Void
                    unsafeBitCast(imp, to: F.self)(x, sel3, url as NSURL, NSDictionary(), nil)
                } else if x.responds(to: sel1) {
                    _ = x.perform(sel1, with: url)
                }
                return
            }
            r = x.next
        }
    }
}
