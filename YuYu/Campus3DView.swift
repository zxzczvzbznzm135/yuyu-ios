import SwiftUI
import WebKit

// 3D 校园：WKWebView 加载 Bundle 内 campus3d/index.html（Three.js 场景，
// app.js 以相对路径 ../xinyu_campus.geojson 拉取校园数据）。
// 资源需按原目录结构带入工程：
//   campus3d/index.html、campus3d/app.js、
//   campus3d/vendor/three.module.min.js、campus3d/vendor/OrbitControls.js、
//   xinyu_campus.geojson（与 campus3d 目录同级）
// iOS 差异：Android 原版用 appassets.androidplatform.net 虚拟 https 域名托管
// assets；iOS 改用 WKURLSchemeHandler 以 yuyu-campus://bundle/ 托管 Bundle 文件，
// 使 ES module import 与 fetch 相对路径行为与原版一致（file:// 下会被 CORS 拦截）。

struct Campus3DView: View {
    private var indexURL: URL? {
        Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "campus3d")
        ?? Bundle.main.resourceURL?.appendingPathComponent("campus3d/index.html")
    }

    private var resourceAvailable: Bool {
        guard let indexURL else { return false }
        return FileManager.default.fileExists(atPath: indexURL.path)
    }

    var body: some View {
        if resourceAvailable {
            Campus3DWebView()
            .ignoresSafeArea(edges: .bottom)
        } else {
            placeholder
        }
    }

    private var placeholder: some View {
        VStack(spacing: 10) {
            Image(systemName: "cube.transparent")
            .font(.largeTitle)
            .foregroundStyle(.secondary)
            Text("3D 校园资源缺失")
            .font(.headline)
            Text("未在 App Bundle 中找到 campus3d/index.html。\n请确认 campus3d 目录（index.html、app.js、vendor/）与 xinyu_campus.geojson 已按原结构加入工程 Resources。")
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
        }
        .padding(24)
        .glassCard()
        .padding(.horizontal, 24)
    }
}

private struct Campus3DWebView: UIViewRepresentable {
    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(
            context.coordinator.schemeHandler,
            forURLScheme: CampusBundleSchemeHandler.scheme
        )
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.isOpaque = false
        webView.scrollView.isScrollEnabled = false
        if let url = URL(string: "\(CampusBundleSchemeHandler.scheme)://bundle/campus3d/index.html") {
            webView.load(URLRequest(url: url))
        }
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}

    final class Coordinator {
        let schemeHandler = CampusBundleSchemeHandler()
    }
}

/// 把 yuyu-campus://bundle/<相对路径> 映射到 Bundle 资源目录下的文件，
/// 仅允许读取 Bundle 内文件（拒绝 .. 路径穿越）。
final class CampusBundleSchemeHandler: NSObject, WKURLSchemeHandler {
    static let scheme = "yuyu-campus"

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url,
        let resourceRoot = Bundle.main.resourceURL else {
            urlSchemeTask.didFailWithError(URLError(.badURL))
            return
        }
        let relativePath = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let fileURL = resourceRoot.appendingPathComponent(relativePath).standardizedFileURL
        // 路径穿越防护：目标必须仍在 Bundle 资源目录内
        guard fileURL.path.hasPrefix(resourceRoot.standardizedFileURL.path),
        let data = try? Data(contentsOf: fileURL) else {
            urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let response = URLResponse(
            url: url,
            mimeType: Self.mimeType(for: fileURL.pathExtension),
            expectedContentLength: data.count,
            textEncodingName: "utf-8"
        )
        urlSchemeTask.didReceive(response)
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}

    private static func mimeType(for pathExtension: String) -> String {
        switch pathExtension.lowercased() {
        case "html", "htm": return "text/html"
        case "js", "mjs": return "text/javascript"
        case "json", "geojson": return "application/json"
        case "css": return "text/css"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "svg": return "image/svg+xml"
        default: return "application/octet-stream"
        }
    }
}
