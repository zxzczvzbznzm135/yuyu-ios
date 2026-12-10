import SwiftUI
import WebKit

// 网页导入移植自 Android 原版「余屿」（MIT）:
//   ui/login/PortalImport.kt（WebView 容器 / 导航限制 / 轮询取数）
//   ui/login/PortalNavigation.kt（secureTeachingLink）
//   assets/xyc_schedule.js（下方 scheduleScript 为其原文，未改逻辑）

/// 手机门户网页导入：用户在 WKWebView 里登录门户 → 教务系统 → 个人课表，
/// 点「导入学期课表」后注入原 xyc_schedule.js 解析，回调 [Course]。
struct PortalWebImportView: View {
    var onImport: ([Course]) -> Void
    var onError: ((String) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = PortalWebModel()
    @State private var reading = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Text(hint)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                PortalWebViewRepresentable(webView: model.webView)
            }
            .navigationTitle("网页导入课表")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(model.page == PortalWebModel.portalURL ? "去登录" : "回到门户") {
                        model.load(model.page == PortalWebModel.portalURL
                                   ? PortalWebModel.loginURL : PortalWebModel.portalURL)
                    }
                    .disabled(reading)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(reading ? "正在导入…" : "导入学期课表") { startImport() }
                        .disabled(model.page != PortalWebModel.pageURL || reading)
                }
            }
        }
    }

    private var hint: String {
        if !model.message.isEmpty { return model.message }
        return model.page == PortalWebModel.pageURL
            ? "确认学期后，点击导入学期课表。"
            : "登录后打开「统一认证应用 → 教务系统 → 个人课表」。"
    }

    private func startImport() {
        reading = true
        model.message = ""
        Task { @MainActor in
            defer { reading = false }
            do {
                let courses = try await model.importCourses()
                onImport(courses)
                dismiss()
            } catch let error as PortalWebImportError {
                model.message = error.message
                onError?(error.message)
            } catch {
                let message = "未取得学期课表，请在门户重新进入教务并打开个人课表。"
                model.message = message
                onError?(message)
            }
        }
    }
}

struct PortalWebImportError: Error {
    var message: String
}

private struct PortalWebViewRepresentable: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

@MainActor
final class PortalWebModel: NSObject, ObservableObject, WKNavigationDelegate {
    static let loginURL = "https://ehallmobile.xyc.edu.cn/mobile/login"
    static let portalURL = "https://ehallmobile.xyc.edu.cn/mobile/index"
    static let pageURL = "https://zfjwxt.xyc.edu.cn/jwglxt/kbcx/xskbcxMobile_cxTimeTableIndex.html"

    @Published var page = ""
    @Published var message = ""

    let webView: WKWebView

    override init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default() // 持久化 Cookie，登录态可复用
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        let pagePreferences = WKWebpagePreferences()
        pagePreferences.allowsContentJavaScript = true
        config.defaultWebpagePreferences = pagePreferences
        webView = WKWebView(frame: .zero, configuration: config)
        super.init()
        webView.navigationDelegate = self
        load(Self.loginURL)
    }

    func load(_ urlString: String) {
        guard let url = URL(string: urlString) else { return }
        webView.load(URLRequest(url: url))
    }

    /// 注入原 xyc_schedule.js 并轮询 window.__xycCourseImport（原 PortalImport 同逻辑，30 秒超时）。
    func importCourses() async throws -> [Course] {
        let started = try await evaluate(Self.scheduleScript)
        guard (started as? Bool) == true else {
            throw PortalWebImportError(message: "未取得学期课表，请在门户重新进入教务并打开个人课表。")
        }
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline {
            try await Task.sleep(nanoseconds: 200_000_000)
            let response = try await evaluate(
                "location.origin + location.pathname === '\(Self.pageURL)' ? window.__xycCourseImport : null")
            guard let result = response as? [String: Any] else { continue }
            if (result["error"] as? Bool) == true {
                throw PortalWebImportError(message: "未取得学期课表，请在门户重新进入教务并打开个人课表。")
            }
            if let data = result["data"] as? [String: Any] {
                return try PortalScheduleParser.parse(data).courses
            }
        }
        throw PortalWebImportError(message: "课表请求超时，请重试。")
    }

    private func evaluate(_ script: String) async throws -> Any? {
        try await withCheckedThrowingContinuation { continuation in
            webView.evaluateJavaScript(script) { value, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: value)
                }
            }
        }
    }

    // MARK: - WKNavigationDelegate（原 WebViewClient）

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }
        if navigationAction.targetFrame?.isMainFrame != true || Self.isSchoolPage(url) {
            decisionHandler(.allow)
            return
        }
        if navigationAction.request.httpMethod == "GET",
           let secure = Self.secureTeachingLink(url) {
            decisionHandler(.cancel)
            webView.load(URLRequest(url: secure))
            return
        }
        message = "未能打开此链接，请返回学校门户重新选择教务系统。"
        decisionHandler(.cancel)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        page = ""
        message = ""
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        webView.evaluateJavaScript(Self.repairPortalHeight, completionHandler: nil)
        if let url = webView.url,
           var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            components.query = nil
            components.fragment = nil
            page = components.url?.absoluteString ?? ""
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) {
        if (error as NSError).code != NSURLErrorCancelled {
            message = "网页加载失败，请检查校园网络后重试。"
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if (error as NSError).code != NSURLErrorCancelled {
            message = "网页加载失败，请检查校园网络后重试。"
        }
    }

    /// 原 schoolPage：https、默认端口、无 userInfo、host 以 .xyc.edu.cn 结尾。
    static func isSchoolPage(_ url: URL) -> Bool {
        url.scheme == "https"
            && (url.port == nil || url.port == 443)
            && url.user == nil && url.password == nil
            && (url.host?.hasSuffix(".xyc.edu.cn") ?? false)
    }

    /// 原 secureTeachingLink：教务 HTTP 链接升级为 HTTPS，其余返回 nil。
    static func secureTeachingLink(_ url: URL) -> URL? {
        guard url.scheme?.lowercased() == "http",
              url.host?.lowercased() == "zfjwxt.xyc.edu.cn",
              url.user == nil, url.password == nil,
              url.port == nil || url.port == 80,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return nil }
        components.scheme = "https"
        components.port = nil
        return components.url
    }

    // Some WebViews resolve the portal's percentage heights (even 100vh) to zero.
    // Use the measured CSS-pixel viewport only when the portal document has collapsed.
    private static let repairPortalHeight = """
        (() => {
            if (location.origin !== 'https://ehallmobile.xyc.edu.cn' ||
                !location.pathname.startsWith('/mobile/')) return;
            const root = document.documentElement;
            if (!root || root.offsetHeight > 0 || root.dataset.xycHeightFix) return;
            root.dataset.xycHeightFix = '1';
            const resize = () => {
                if (window.innerHeight > 0)
                    root.style.setProperty('height', window.innerHeight + 'px', 'important');
            };
            resize();
            window.addEventListener('resize', resize);
        })()
        """

    /// 原 assets/xyc_schedule.js 原文（MIT，余屿项目）。
    /// 仅在官方课表页执行，认证请求留在 WebView 内完成。
    private static let scheduleScript = #"""
// Executed only on the official timetable page. Keep the authenticated requests in WebView.
(() => {
    if (location.origin !== "https://zfjwxt.xyc.edu.cn" ||
        location.pathname !== "/jwglxt/kbcx/xskbcxMobile_cxTimeTableIndex.html") return false;
    const val = id => document.getElementById(id)?.value;
    const xnm = val("xnm_hide"), xqm = val("xqm_hide");
    if (!/^\d{4}$/.test(xnm) || !["3", "12", "16"].includes(xqm)) return false;
    const request = async fields => {
        const response = await fetch("/jwglxt/kbcx/xskbcxMobile_cxXsgrkb.html", {
            method: "POST", credentials: "same-origin", redirect: "error", cache: "no-store",
            headers: {"X-Requested-With": "XMLHttpRequest"},
            body: new URLSearchParams({xnm, xqm, doType: "app", ...fields})
        });
        if (!response.ok) throw Error();
        return response.json();
    };
    const fetchDepartment = async (xh, bjmc, xsxx) => {
        const direct = (xsxx.JGMC || xsxx.jgmc || xsxx.XYMC || xsxx.xymc || "").trim();
        if (direct) return direct;
        const su = encodeURIComponent(xh);
        try {
            const r = await fetch(`/jwglxt/xsxxxggl/xsxxwh_cxCkDgxsxx.html?gnmkdm=N100801&su=${su}`, {
                credentials: "same-origin", cache: "no-store", headers: {"X-Requested-With": "XMLHttpRequest"}
            });
            if (r.ok) {
                const j = await r.json();
                const d = (j.jgmc || j.JGMC || j.xymc || j.XYMC || "").trim();
                if (d) return d;
            }
        } catch (_) {}
        try {
            const r = await fetch(`/jwglxt/xsxxxggl/xsgrxxwh_cxXsgrxx.html?gnmkdm=N100801&layout=default&su=${su}`, {
                credentials: "same-origin", cache: "no-store"
            });
            if (r.ok) {
                const doc = new DOMParser().parseFromString(await r.text(), "text/html");
                const d = (doc.querySelector("#col_jg_id p")?.textContent || "").trim();
                if (d) return d;
            }
        } catch (_) {}
        try {
            const r = await fetch("/jwglxt/xtgl/index_cxYhxxIndex.html?xt=jw&localeKey=zh_CN", {
                credentials: "same-origin", cache: "no-store"
            });
            if (r.ok) {
                const doc = new DOMParser().parseFromString(await r.text(), "text/html");
                const raw = (doc.querySelector(".media-body p, p.fs1")?.textContent || "").replace(/\s+/g, " ").trim();
                const cls = (bjmc || "").trim();
                const d = (cls && raw.endsWith(cls) ? raw.slice(0, raw.length - cls.length) : raw.split(" ")[0] || "").trim();
                if (d) return d;
            }
        } catch (_) {}
        return "";
    };
    const result = window.__xycCourseImport = {};
    (async () => {
        const data = await request({kblx: "2"});
        if (!Array.isArray(data.kbList) || !data.xsxx?.XH) throw Error();
        let monday = "";
        try {
            const week = await request({kblx: "1", zs: "1"});
            if (String(week.zs) === "1") monday = week.rqazcList.find(day => Number(day.xqj) === 1)?.rq || "";
        } catch (_) { /* Calendar dates are optional. */ }
        const department = await fetchDepartment(data.xsxx.XH, data.xsxx.BJMC, data.xsxx);
        result.data = {xnm, xqm, monday,
            student: {id: data.xsxx.XH, name: data.xsxx.XM, group: data.xsxx.BJMC,
                department, major: data.xsxx.ZYMC, grade: data.xsxx.NJDM_ID},
            rows: data.kbList.map(r => ({name:r.kcmc, place:r.cdmc, teacher:r.xm, campus:r.xqmc,
                day:r.xqj, sections:r.jcs, weeks:r.zcd})),
            activities:(data.sjkList || []).map(r => [r.kcmc, r.qsjsz].filter(Boolean).join(" · "))
        };
    })().catch(() => { result.error = true; });
    return true;
})()
"""#
}
