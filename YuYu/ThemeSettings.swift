import Foundation
import SwiftUI

// MARK: - 外观主题
//
// 对照原 Android 项目 ui/theme/Theme.kt `ThemeMode`（system/light/dark，
// 标签「跟随系统 / 浅色 / 深色」）与 SettingsStore.themeMode 持久化。
// iOS 用 @AppStorage 存同一组 rawValue，根视图套 `.preferredColorScheme(theme.colorScheme)`。

enum AppThemeMode: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var label: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }

    var icon: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max.fill"
        case .dark: return "moon.fill"
        }
    }

    /// nil = 跟随系统。
    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    static let storageKey = "yuyu.themeMode"
}

/// 外观选择 UI（设置页接线用）。选择即写入 @AppStorage，根视图监听同一 key 生效。
struct ThemeSettingsView: View {
    @AppStorage(AppThemeMode.storageKey) private var themeMode: AppThemeMode = .system

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("外观")
                .font(.headline)
            HStack(spacing: 8) {
                ForEach(AppThemeMode.allCases) { mode in
                    Button {
                        themeMode = mode
                    } label: {
                        VStack(spacing: 6) {
                            Image(systemName: mode.icon)
                                .font(.title3)
                            Text(mode.label)
                                .font(.caption.weight(.semibold))
                        }
                        .foregroundStyle(themeMode == mode
                                         ? Color.white : Color.primary.opacity(0.75))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background {
                            if themeMode == mode {
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .fill(Color.teal.gradient)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .glassCard(cornerRadius: 16, interactive: true)
                }
            }
        }
    }
}

extension View {
    /// 在根视图上调用：按 @AppStorage 的外观偏好套用配色方案。
    /// 用法：ContentView().applyAppTheme()（需在能读 @AppStorage 的视图里，
    /// 故这里做成 ViewModifier，内部自带 @AppStorage）。
    func applyAppTheme() -> some View {
        modifier(AppThemeModifier())
    }
}

struct AppThemeModifier: ViewModifier {
    @AppStorage(AppThemeMode.storageKey) private var themeMode: AppThemeMode = .system

    func body(content: Content) -> some View {
        content.preferredColorScheme(themeMode.colorScheme)
    }
}

// MARK: - 检查更新（GitHub Releases）
//
// 对照原 Android 项目 data/update/UpdateChecker.kt + MainViewModel.checkUpdate：
// - 读 /repos/{owner}/{repo}/releases/latest（自动排除 draft/prerelease）。
// - 版本号去 v 前缀、截断后缀，逐段数字比较，解析失败宁可不报。
// - 手动检查回显结果（已是最新/失败），自动检查静默失败、12 小时频控、
//   「这个版本不再提示」后同版本不再弹。
// 差异：原项目优先给 APK 直链；iOS 无侧载包，弹窗跳转 Release 页面（html_url）。

enum UpdateConfig {
    /// 原 Android 仓库（任务指定查询）。
    static let upstreamOwner = "043520lxy-cmd"
    static let upstreamRepo = "YUYU"

    /// 本 iOS 仓库占位：发布 iOS 版后改成实际 owner/repo，并把 useOwnRepo 置 true。
    static let ownOwner = "TODO-owner"
    static let ownRepo = "TODO-yuyu-ios"
    static let useOwnRepo = false

    static var owner: String { useOwnRepo ? ownOwner : upstreamOwner }
    static var repo: String { useOwnRepo ? ownRepo : upstreamRepo }

    static var latestReleaseAPIURL: URL {
        URL(string: "https://api.github.com/repos/\(owner)/\(repo)/releases/latest")!
    }

    static var releasesPageURL: URL {
        URL(string: "https://github.com/\(owner)/\(repo)/releases")!
    }

    /// 当前版本：读 Bundle 的 CFBundleShortVersionString，读不到退回 0.0.0。
    static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
    }
}

struct UpdateInfo: Identifiable, Equatable {
    var id: String { version }
    /// 去掉前缀 v 的版本号，如 1.2.0
    let version: String
    let title: String
    /// Release 说明正文（Markdown 原文）
    let notes: String
    /// 浏览器可打开的发布页
    let pageURL: URL
    /// 是否比当前安装的版本新
    let isNewer: Bool
}

enum UpdateCheckError: LocalizedError {
    case rateLimited
    case noRelease
    case server(Int)
    case unrecognizedVersion

    var errorDescription: String? {
        switch self {
        case .rateLimited: return "请求太频繁，稍后再试"
        case .noRelease: return "还没有发布过版本"
        case .server(let code): return "服务器返回 \(code)"
        case .unrecognizedVersion: return "版本号无法识别"
        }
    }
}

enum UpdateChecker {
    /// "v1.2.0" / "1.2.0-beta" -> "1.2.0"
    static func normalizeVersion(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("v") || text.hasPrefix("V") { text.removeFirst() }
        let head = text.prefix { $0.isNumber || $0 == "." }
        return String(head).trimmingCharacters(in: CharacterSet(charactersIn: "."))
    }

    /// 语义化比较：逐段比数字，缺的段按 0 算；解析不出来退回 false。
    static func isNewer(candidate: String, current: String) -> Bool {
        let candidateParts = candidate.split(separator: ".").map { Int($0) }
        let currentParts = current.split(separator: ".").map { Int($0) }
        guard !candidateParts.contains(nil), !currentParts.contains(nil) else { return false }
        let a = candidateParts.compactMap { $0 }
        let b = currentParts.compactMap { $0 }
        for index in 0..<max(a.count, b.count) {
            let x = index < a.count ? a[index] : 0
            let y = index < b.count ? b[index] : 0
            if x != y { return x > y }
        }
        return false
    }

    private struct ReleaseResponse: Decodable {
        let tagName: String?
        let name: String?
        let body: String?
        let htmlURL: String?

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case name
            case body
            case htmlURL = "html_url"
        }
    }

    static func check(currentVersion: String = UpdateConfig.currentVersion) async throws -> UpdateInfo {
        var request = URLRequest(url: UpdateConfig.latestReleaseAPIURL)
        request.timeoutInterval = 15
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("yuyu-ios/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            switch http.statusCode {
            case 403, 429: throw UpdateCheckError.rateLimited
            case 404: throw UpdateCheckError.noRelease
            default: throw UpdateCheckError.server(http.statusCode)
            }
        }

        let release = try JSONDecoder().decode(ReleaseResponse.self, from: data)
        let tag = (release.tagName?.isEmpty == false ? release.tagName : release.name) ?? ""
        let version = normalizeVersion(tag)
        guard !version.isEmpty else { throw UpdateCheckError.unrecognizedVersion }

        let title = (release.name?.isEmpty == false ? release.name : nil) ?? "余屿 \(version)"
        let pageURL = release.htmlURL.flatMap(URL.init(string:)) ?? UpdateConfig.releasesPageURL
        return UpdateInfo(
            version: version,
            title: title,
            notes: (release.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            pageURL: pageURL,
            isNewer: isNewer(candidate: version, current: normalizeVersion(currentVersion))
        )
    }
}

// MARK: 更新检查状态（对照 MainViewModel.checkUpdate / autoCheckUpdate）

@MainActor
final class UpdateCheckStore: ObservableObject {
    static let skippedVersionKey = "yuyu.skippedUpdateVersion"
    static let lastCheckAtKey = "yuyu.lastUpdateCheckAt"

    @Published private(set) var isChecking = false
    /// 手动检查的结果回显（已是最新 / 失败原因）；自动检查不写。
    @Published var hint: String?
    /// 有新版本且未被跳过时非 nil，UI 据此弹窗。
    @Published var availableUpdate: UpdateInfo?

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var currentVersion: String { UpdateConfig.currentVersion }

    /// - Parameter manual: 手动点「检查更新」时结果要回显；自动检查只在后台默默失败。
    func check(manual: Bool) async {
        guard !isChecking else { return }
        isChecking = true
        if manual { hint = nil }
        defer { isChecking = false }

        do {
            let found = try await UpdateChecker.check()
            defaults.set(Date().timeIntervalSince1970, forKey: Self.lastCheckAtKey)
            if !found.isNewer {
                availableUpdate = nil
                if manual { hint = "已是最新版本 \(currentVersion)" }
            } else if found.version == defaults.string(forKey: Self.skippedVersionKey) {
                availableUpdate = nil
                if manual { hint = "发现新版本 \(found.version)（已设为不再提示）" }
            } else {
                hint = nil
                availableUpdate = found
            }
        } catch {
            // 失败也记频控时间，避免断网时每次冷启动都打 GitHub
            defaults.set(Date().timeIntervalSince1970, forKey: Self.lastCheckAtKey)
            if manual {
                hint = (error as? LocalizedError)?.errorDescription
                    ?? "检查更新失败，请检查网络后重试"
            }
        }
    }

    /// 冷启动自动检查：距上次超过 12 小时才查。主代理在 App 启动时调用。
    func autoCheckIfNeeded() async {
        let last = defaults.double(forKey: Self.lastCheckAtKey)
        if last > 0, Date().timeIntervalSince1970 - last < 12 * 3600 { return }
        await check(manual: false)
    }

    /// 「以后再说」：不记住任何东西，下次仍会提示。
    func dismissPrompt() {
        availableUpdate = nil
    }

    /// 「这个版本不再提示」。
    func skipVersion(_ version: String) {
        defaults.set(version, forKey: Self.skippedVersionKey)
        availableUpdate = nil
    }
}

// MARK: 更新检查 UI（设置页接线用）

/// 「检查更新」一行 + 结果回显 + 新版本弹窗（跳转 Release 页）。
struct UpdateCheckView: View {
    @StateObject private var store = UpdateCheckStore()
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("检查更新")
                        .font(.headline)
                    Text("当前版本 \(store.currentVersion)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    Task { await store.check(manual: true) }
                } label: {
                    if store.isChecking {
                        ProgressView()
                            .padding(.horizontal, 14)
                            .padding(.vertical, 6)
                    } else {
                        Text("检查")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 6)
                    }
                }
                .buttonStyle(.plain)
                .glassCapsule()
                .disabled(store.isChecking)
            }
            if let hint = store.hint {
                Text(hint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .glassCard(cornerRadius: 16)
        .alert(item: $store.availableUpdate) { update in
            Alert(
                title: Text("发现新版本 \(update.version)"),
                message: Text(update.notes.isEmpty ? update.title : update.notes),
                primaryButton: .default(Text("前往下载")) {
                    openURL(update.pageURL)
                    store.dismissPrompt()
                },
                secondaryButton: .cancel(Text("以后再说")) {
                    store.dismissPrompt()
                }
            )
        }
    }
}

/// 供根视图挂的自动检查 + 弹窗修饰器（冷启动 12 小时频控）。
/// 用法：ContentView().autoUpdateCheck()
struct AutoUpdateCheckModifier: ViewModifier {
    @StateObject private var store = UpdateCheckStore()
    @Environment(\.openURL) private var openURL

    func body(content: Content) -> some View {
        content
            .task { await store.autoCheckIfNeeded() }
            .alert(item: $store.availableUpdate) { update in
                Alert(
                    title: Text("发现新版本 \(update.version)"),
                    message: Text(update.notes.isEmpty ? update.title : update.notes),
                    primaryButton: .default(Text("前往下载")) {
                        openURL(update.pageURL)
                        store.dismissPrompt()
                    },
                    secondaryButton: .destructive(Text("此版本不再提示")) {
                        store.skipVersion(update.version)
                    }
                )
            }
    }
}

extension View {
    func autoUpdateCheck() -> some View {
        modifier(AutoUpdateCheckModifier())
    }
}
