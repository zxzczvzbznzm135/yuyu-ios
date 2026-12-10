import CommonCrypto
import Foundation

// 教务同步移植自 Android 原版「余屿」（MIT）:
//   data/XycPortalClient.kt（门户登录 / 单点跳转 / 正方课表 JSON）
//   data/PortalSchedule.kt（raw JSON → 课程解析）
// 接口 URL、参数、错误文案均逐项对照原代码，未臆造。

/// 门户登录/跳转/取课表过程中可展示给用户的失败原因（原 PortalSyncException）。
enum PortalSyncError: LocalizedError {
    case text(String, needsWebImport: Bool)
    case network

    static func message(_ text: String, needsWebImport: Bool = false) -> PortalSyncError {
        .text(text, needsWebImport: needsWebImport)
    }

    var errorDescription: String? {
        switch self {
        case .text(let text, _): return text
        case .network: return "网络连接失败，请检查网络后重试"
        }
    }

    /// true 表示纯 HTTP 路径走不通，应改走 PortalWebImportView 网页导入。
    var needsWebImport: Bool {
        if case .text(_, let flag) = self { return flag }
        return false
    }
}

struct PortalStudentInfo: Equatable {
    var name = ""
    var studentId = ""
    var className = ""
    var department = ""
    var major = ""
    var grade = ""
}

/// 一次课表同步的完整结果（原 CachedSchedule + monday 的 iOS 等价物）。
struct PortalImportResult {
    var courses: [Course]
    var student: PortalStudentInfo
    var year: Int
    /// 1 / 2 / 3（正方 xqm 3 / 12 / 16 映射而来，与原 PortalSchedule 一致）。
    var term: Int
    /// 第一周周一（服务端 rqazcList 给出时才有）。
    var monday: Date?
    /// 无固定节次的实践活动（原 sjkList）。
    var activities: [String]
}

/// 新余学院手机门户（ehallmobile）登录参数加密：与门户前端 reEncrypt 一致的
/// 3DES-ECB + PKCS5Padding + 十六进制密文（原 PortalCipher）。
enum PortalCipher {
    // 门户前端公开的固定 key-of-key（原代码常量，非用户密钥）。
    private static let keyOfKey = "dc651e062a92599aa1230153"
    private static let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")

    static func randomKey() -> String {
        String((0..<24).map { _ in alphabet[Int(arc4random_uniform(UInt32(alphabet.count)))] })
    }

    static func encrypt(_ text: String, key: String) -> String {
        let keyBytes = Array(key.utf8)
        let input = Array(text.utf8)
        var output = [UInt8](repeating: 0, count: input.count + kCCBlockSize3DES)
        var moved = 0
        let status = CCCrypt(
            CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithm3DES),
            CCOptions(kCCOptionECBMode | kCCOptionPKCS7Padding),
            keyBytes, kCCKeySize3DES, nil,
            input, input.count, &output, output.count, &moved
        )
        guard status == kCCSuccess else { return "" }
        return output.prefix(moved).map { String(format: "%02x", $0) }.joined()
    }

    /// 返回门户登录表单所需的 loginName / passWord / key 三个字段。
    static func loginFields(account: String, password: String, key: String = randomKey()) -> [String: String] {
        [
            "loginName": encrypt(account, key: key),
            "passWord": encrypt(password, key: key),
            "key": encrypt(key, key: keyOfKey),
        ]
    }
}

/// 禁止 URLSession 自动跟随重定向，跳转由 followToTeaching 手工处理（原 OkHttp followRedirects(false)）。
private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// 纯 HTTP 的门户课表同步（原 XycPortalClient）：
/// 1. 手机门户 /api/v4/api/login（账号 + 密码，3DES 加密）拿到 token；
/// 2. /app/getApplication 找到「教务系统」应用，按门户前端规则拼 ticket 打开；
/// 3. 跟随跳转进入正方移动端，复用会话请求课表 JSON。
/// Cookie 走 HTTPCookieStorage.shared 持久化（原版为单次同步的内存 CookieJar，
/// iOS 改持久化以便复用会话；token 等仍只在内存持有）。
final class PortalClient {
    static let userAgent = "Mozilla/5.0 (Linux; Android 14; Mobile) AppleWebKit/537.36 (KHTML, like Gecko) "
        + "Chrome/120.0.0.0 Mobile Safari/537.36"
    static let timetablePath = "/jwglxt/kbcx/xskbcxMobile_cxTimeTableIndex.html"
    static let schedulePath = "/jwglxt/kbcx/xskbcxMobile_cxXsgrkb.html"
    static let studentJSONPath = "/jwglxt/xsxxxggl/xsxxwh_cxCkDgxsxx.html"
    static let studentHTMLPath = "/jwglxt/xsxxxggl/xsgrxxwh_cxXsgrxx.html"
    static let userCardPath = "/jwglxt/xtgl/index_cxYhxxIndex.html"
    private static let schoolDomain = "xyc.edu.cn"
    private static let maxHops = 12

    private let portalBase: URL
    private let teachingBase: URL
    private let session: URLSession
    private var token = ""
    private var portalDepartment = ""

    init(portalBase: URL = URL(string: "https://ehallmobile.xyc.edu.cn")!,
         teachingBase: URL = URL(string: "https://zfjwxt.xyc.edu.cn")!) {
        self.portalBase = portalBase
        self.teachingBase = teachingBase
        let config = URLSessionConfiguration.default
        config.httpCookieStorage = .shared
        config.httpCookieAcceptPolicy = .always
        config.httpShouldSetCookies = true
        config.timeoutIntervalForRequest = 30
        session = URLSession(configuration: config, delegate: NoRedirectDelegate(), delegateQueue: nil)
    }

    private var portalOrigin: String { Self.origin(of: portalBase) }
    private var teachingOrigin: String { Self.origin(of: teachingBase) }

    private static func origin(of url: URL) -> String {
        let port = url.port
        let isDefault = (url.scheme == "https" && (port == nil || port == 443))
            || (url.scheme == "http" && (port == nil || port == 80))
        if isDefault || port == nil { return "\(url.scheme ?? "https")://\(url.host ?? "")" }
        return "\(url.scheme ?? "https")://\(url.host ?? ""):\(port!)"
    }

    /// appendingPathComponent 对带前导 / 的路径行为不一，统一去掉前导斜杠再拼接。
    static func appending(_ path: String, to base: URL) -> URL {
        base.appendingPathComponent(String(path.drop(while: { $0 == "/" })))
    }

    // MARK: - 凭据（只存 Keychain）

    static func saveCredentials(account: String, password: String) {
        KeychainStore.save(account, for: KeychainStore.Key.portalAccount)
        KeychainStore.save(password, for: KeychainStore.Key.portalPassword)
    }

    static func savedCredentials() -> (account: String, password: String)? {
        guard let account = KeychainStore.load(for: KeychainStore.Key.portalAccount), !account.isEmpty,
              let password = KeychainStore.load(for: KeychainStore.Key.portalPassword), !password.isEmpty
        else { return nil }
        return (account, password)
    }

    static func clearCredentials() {
        KeychainStore.delete(for: KeychainStore.Key.portalAccount)
        KeychainStore.delete(for: KeychainStore.Key.portalPassword)
    }

    // MARK: - 登录与同步

    /// 登录门户，成功后返回 token。
    @discardableResult
    func login(account: String, password: String) async throws -> String {
        let user = account.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !user.isEmpty, !password.isEmpty else {
            throw PortalSyncError.message("请输入门户账号和密码")
        }
        // 门户登录页挂载时先领取访客凭证；需要图形验证码时只能走网页。
        let guest = try await postJSON(apiURL("guest/bootstrap"), form: [:])
        if Self.optString(guest, "code") == "20010" {
            throw PortalSyncError.message("门户要求图形验证码，请使用网页导入", needsWebImport: true)
        }
        let guestTicket = Self.optString(Self.optDict(guest, "data"), "ticket")

        var form = PortalCipher.loginFields(account: user, password: password)
        form["userDevice"] = user + String(Int64(Date().timeIntervalSince1970 * 1000))
        form["loginType"] = "2"
        let headers = guestTicket.isEmpty ? [:] : ["X-Guest-Ticket": guestTicket]
        let result = try await postJSON(apiURL("login"), form: form, extraHeaders: headers)
        switch Self.optString(result, "code") {
        case "200":
            break
        case "1111":
            throw PortalSyncError.message("门户要求短信验证（非常用设备），请使用网页导入", needsWebImport: true)
        case "402":
            throw PortalSyncError.message("门户维护中：" + Self.optString(result, "message"))
        default:
            let message = Self.optString(result, "message")
            throw PortalSyncError.message(message.isEmpty ? "门户登录失败" : message)
        }
        let data = Self.optDict(result, "data")
        token = Self.optString(data, "token")
        guard !token.isEmpty else { throw PortalSyncError.message("门户未返回登录凭证") }
        // 门户前端把这些值写进 ehallmobile 的 Cookie，后续跳转可能依赖它们。
        putCookie(name: "token", value: token)
        for name in ["CASTGC", "JSESSIONID"] {
            let value = Self.optString(data, name)
            if !value.isEmpty { putCookie(name: name, value: value) }
        }
        portalDepartment = Self.extractPortalDepartment(Self.optDict(data, "casUserInfo"))
        return token
    }

    /// 在门户应用列表中找到教务系统并完成单点登录，返回最终落地的教务页面 HTML。
    func openTeaching() async throws -> String {
        guard !token.isEmpty else { throw PortalSyncError.message("门户登录已过期，请重试") }
        var components = URLComponents(url: apiURL("app/getApplication"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "Authorization", value: token)]
        var request = URLRequest(url: components.url!)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(token, forHTTPHeaderField: "Authorization")
        request.setValue(portalOrigin, forHTTPHeaderField: "Origin")
        request.setValue("\(portalOrigin)/mobile/third", forHTTPHeaderField: "Referer")
        request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
        let (body, _) = try await execute(request)
        guard let json = Self.jsonObject(body) else {
            throw PortalSyncError.message("门户应用列表读取失败")
        }
        if Self.optString(json, "code") == "401" {
            throw PortalSyncError.message("门户登录已过期，请重试")
        }
        let apps = Self.optArray(json, "data")
        guard let app = Self.pickTeachingApp(apps) else {
            throw PortalSyncError.message("门户中未找到教务系统应用", needsWebImport: true)
        }
        guard let start = Self.launchURL(app: app, token: token) else {
            throw PortalSyncError.message("教务系统入口类型暂不支持，请使用网页导入", needsWebImport: true)
        }
        return try await followToTeaching(start)
    }

    /// 读取一个学期的课表；xqm 为正方学期码（3 / 12 / 16），为空时用课表页默认学期。
    func fetchSchedule(landingHTML: String, xnm: Int? = nil, xqm: Int? = nil) async throws -> PortalImportResult {
        var html = landingHTML
        if Self.hiddenValue(html, id: "xnm_hide") == nil {
            let (data, _) = try await execute(teachingGet(Self.timetablePath))
            html = String(data: data, encoding: .utf8) ?? ""
        }
        guard let year = xnm ?? Self.hiddenValue(html, id: "xnm_hide").flatMap(Int.init) else {
            throw PortalSyncError.message("未能读取当前学年，请使用网页导入", needsWebImport: true)
        }
        guard let term = xqm ?? Self.hiddenValue(html, id: "xqm_hide").flatMap(Int.init) else {
            throw PortalSyncError.message("未能读取当前学期，请使用网页导入", needsWebImport: true)
        }
        guard [3, 12, 16].contains(term) else { throw PortalSyncError.message("学期参数异常") }

        let data = try await scheduleRequest(year: year, term: term, extra: ["kblx": "2"])
        guard let student = Self.optDict(data, "xsxx") else {
            throw PortalSyncError.message("课表数据缺少学生信息")
        }
        guard data["kbList"] is [Any] else { throw PortalSyncError.message("课表数据格式异常") }
        let list = Self.optArray(data, "kbList")
        var monday = ""
        if let week = try? await scheduleRequest(year: year, term: term, extra: ["kblx": "1", "zs": "1"]),
           Self.optString(week, "zs", default: "1") == "1" {
            monday = Self.optArray(week, "rqazcList")
                .compactMap { $0 as? [String: Any] }
                .first { Self.optInt($0, "xqj") == 1 }
                .map { Self.optString($0, "rq") } ?? ""
        }
        let department = await fetchDepartment(student: student)
        let raw = try Self.toRaw(year: year, term: term, monday: monday, student: student,
                                 list: list, other: Self.optArray(data, "sjkList"),
                                 department: department)
        return try PortalScheduleParser.parse(raw)
    }

    /// 登录 → 进教务 → 取课表，一步到位。
    func sync(account: String, password: String, xnm: Int? = nil, xqm: Int? = nil) async throws -> PortalImportResult {
        try await login(account: account, password: password)
        let landing = try await openTeaching()
        return try await fetchSchedule(landingHTML: landing, xnm: xnm, xqm: xqm)
    }

    /// 同上，只返回课程列表。
    func fetchCourses(account: String, password: String) async throws -> [Course] {
        try await sync(account: account, password: password).courses
    }

    /// 用 Keychain 里保存的门户凭据同步；没保存过则抛错提示先登录。
    func syncWithSavedCredentials() async throws -> PortalImportResult {
        guard let credentials = Self.savedCredentials() else {
            throw PortalSyncError.message("请输入门户账号和密码")
        }
        return try await sync(account: credentials.account, password: credentials.password)
    }

    // MARK: - 学院补齐（原 fetchDepartment，失败静默回退）

    private func fetchDepartment(student: [String: Any]) async -> String {
        if let direct = Self.firstNonBlank(student, ["JGMC", "jgmc", "XYMC", "xymc"]) { return direct }
        let xh = Self.optString(student, "XH").trimmingCharacters(in: .whitespaces)
        let bjmc = Self.optString(student, "BJMC").trimmingCharacters(in: .whitespaces)
        let referer = Self.appending(Self.timetablePath, to: teachingBase).absoluteString

        // 1. 正方单个学生信息 JSON 接口
        if let url = teachingURL(Self.studentJSONPath,
                                 query: [("gnmkdm", "N100801")] + (xh.isEmpty ? [] : [("su", xh)])),
           let text = try? await getText(url, referer: referer, ajax: true),
           let json = Self.jsonObject(Data(text.utf8)),
           let dept = Self.firstNonBlank(json, ["jgmc", "JGMC", "xymc", "XYMC"]) {
            return dept
        }
        // 2. 正方学生个人信息查询 HTML 页（#col_jg_id > p）
        if let url = teachingURL(Self.studentHTMLPath,
                                 query: [("gnmkdm", "N100801"), ("layout", "default")]
                                    + (xh.isEmpty ? [] : [("su", xh)])),
           let html = try? await getText(url, referer: referer, ajax: false),
           let dept = Self.parseDepartmentFromProfileHTML(html) {
            return dept
        }
        // 3. 正方首页个人信息卡片（index_cxYhxxIndex.html）
        if let url = teachingURL(Self.userCardPath, query: [("xt", "jw"), ("localeKey", "zh_CN")]),
           let html = try? await getText(url, referer: referer, ajax: false),
           let dept = Self.parseDepartmentFromUserCard(html, className: bjmc) {
            return dept
        }
        return portalDepartment
    }

    private func getText(_ url: URL, referer: String, ajax: Bool) async throws -> String {
        var request = URLRequest(url: url)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(referer, forHTTPHeaderField: "Referer")
        if ajax { request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With") }
        let (data, response) = try await execute(request)
        guard (200..<300).contains(response.statusCode) else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    // MARK: - 内部请求

    private func scheduleRequest(year: Int, term: Int, extra: [String: String]) async throws -> [String: Any] {
        var form = ["xnm": String(year), "xqm": String(term), "doType": "app"]
        for (k, v) in extra { form[k] = v }
        var request = URLRequest(url: Self.appending(Self.schedulePath, to: teachingBase))
        request.httpMethod = "POST"
        request.httpBody = Self.formBody(form)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(teachingOrigin, forHTTPHeaderField: "Origin")
        request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
        request.setValue(Self.appending(Self.timetablePath, to: teachingBase).absoluteString,
                         forHTTPHeaderField: "Referer")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let (body, response) = try await execute(request)
        if (300...399).contains(response.statusCode) {
            throw PortalSyncError.message("教务会话已失效，请重试")
        }
        guard let json = Self.jsonObject(body) else {
            throw PortalSyncError.message("教务未返回课表数据")
        }
        return json
    }

    private enum Hop {
        case next(URL)
        case landed(String)
    }

    private func followToTeaching(_ start: URL) async throws -> String {
        var url = secure(start)
        var referer = "\(portalOrigin)/mobile/third"
        for _ in 0..<Self.maxHops {
            var request = URLRequest(url: url)
            request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
            request.setValue(referer, forHTTPHeaderField: "Referer")
            let (body, response) = try await execute(request)
            let hop: Hop
            if (300...399).contains(response.statusCode) {
                guard let location = response.value(forHTTPHeaderField: "Location") else {
                    throw PortalSyncError.message("教务跳转缺少目标地址")
                }
                guard let target = URL(string: location, relativeTo: url)?.absoluteURL else {
                    throw PortalSyncError.message("教务跳转地址无效")
                }
                hop = .next(secure(target))
            } else {
                let html = String(data: body, encoding: .utf8) ?? ""
                guard (200..<300).contains(response.statusCode) else {
                    throw PortalSyncError.message("教务系统访问失败（HTTP \(response.statusCode)）")
                }
                if isTeachingPage(url), !url.path.lowercased().contains("login") {
                    hop = .landed(html)
                } else if let redirect = Self.scriptRedirect(html),
                          let target = URL(string: redirect, relativeTo: url)?.absoluteURL {
                    hop = .next(secure(target))
                } else {
                    throw PortalSyncError.message("未能自动进入教务系统，请使用网页导入", needsWebImport: true)
                }
            }
            switch hop {
            case .landed(let html):
                return html
            case .next(let next):
                let host = next.host ?? ""
                // 原版用 endsWith("xyc.edu.cn")；这里收紧为本域或子域，避免 evilxyc.edu.cn 混入。
                let isSchool = host == Self.schoolDomain || host.hasSuffix("." + Self.schoolDomain)
                if !isSchool, host != portalBase.host, host != teachingBase.host {
                    throw PortalSyncError.message("跳转到了非学校地址，已停止")
                }
                referer = url.absoluteString
                url = next
            }
        }
        throw PortalSyncError.message("教务跳转次数过多，请使用网页导入", needsWebImport: true)
    }

    private func isTeachingPage(_ url: URL) -> Bool {
        url.host == teachingBase.host && url.path.hasPrefix("/jwglxt/")
    }

    /// 门户发布的教务链接是 HTTP，学校同时提供 HTTPS；与 WebView 导入一致地升级。
    private func secure(_ url: URL) -> URL {
        guard url.scheme == "http", url.host == teachingBase.host, teachingBase.scheme == "https",
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return url }
        components.scheme = "https"
        components.port = teachingBase.port
        return components.url ?? url
    }

    private func teachingGet(_ path: String) -> URLRequest {
        var request = URLRequest(url: Self.appending(path, to: teachingBase))
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        return request
    }

    private func teachingURL(_ path: String, query: [(String, String)]) -> URL? {
        var components = URLComponents(url: Self.appending(path, to: teachingBase),
                                       resolvingAgainstBaseURL: false)
        components?.queryItems = query.map { URLQueryItem(name: $0.0, value: $0.1) }
        return components?.url
    }

    private func apiURL(_ path: String) -> URL {
        Self.appending("/api/v4/api/\(path)", to: portalBase)
    }

    private func postJSON(_ url: URL, form: [String: String],
                          extraHeaders: [String: String] = [:]) async throws -> [String: Any] {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = Self.formBody(form)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(portalOrigin, forHTTPHeaderField: "Origin")
        request.setValue("\(portalOrigin)/mobile/login", forHTTPHeaderField: "Referer")
        request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        for (k, v) in extraHeaders { request.setValue(v, forHTTPHeaderField: k) }
        let (body, response) = try await execute(request)
        guard let json = Self.jsonObject(body) else {
            throw PortalSyncError.message("门户响应异常（HTTP \(response.statusCode)）")
        }
        return json
    }

    private func execute(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw PortalSyncError.network }
            return (data, http)
        } catch let error as PortalSyncError {
            throw error
        } catch {
            throw PortalSyncError.network
        }
    }

    /// 已有服务端下发的同名 Cookie 时以服务端为准（原 MemoryCookieJar.put）。
    private func putCookie(name: String, value: String) {
        let storage = HTTPCookieStorage.shared
        if storage.cookies(for: portalBase)?.contains(where: { $0.name == name }) == true { return }
        guard let host = portalBase.host,
              let cookie = HTTPCookie(properties: [
                  .name: name, .value: value, .domain: host, .path: "/",
              ]) else { return }
        storage.setCookie(cookie)
    }

    // MARK: - 纯函数（对照原 companion object）

    /// 应用列表中选「教务系统」：优先移动端可用、名称最贴近的条目。
    static func pickTeachingApp(_ apps: [Any]) -> [String: Any]? {
        apps.compactMap { $0 as? [String: Any] }
            .filter { !optString($0, "href").isEmpty && optString($0, "name").contains("教务") }
            .filter { optInt($0, "hrefType", default: 1) != 4 }
            .sorted { a, b in
                func rank(_ app: [String: Any]) -> (Int, Int, Int) {
                    let mobile = ["1", "3"].contains(optString(app, "isMobile")) ? 0 : 1
                    let exact = optString(app, "name").trimmingCharacters(in: .whitespaces) == "教务系统" ? 0 : 1
                    let href = optString(app, "href").lowercased()
                    let teaching = (href.contains("zfjwxt") || href.contains("jwglxt")) ? 0 : 1
                    return (mobile, exact, teaching)
                }
                return rank(a) < rank(b)
            }
            .first
    }

    /// 与门户前端 openThirdPage 相同：hrefType 5 直接打开，3/4 为特殊类型，其余附加 ticket=token。
    static func launchURL(app: [String: Any], token: String) -> URL? {
        let href = optString(app, "href").trimmingCharacters(in: .whitespaces)
        guard let url = URL(string: href), url.scheme == "http" || url.scheme == "https",
              url.host != nil else { return nil }
        switch optInt(app, "hrefType", default: 1) {
        case 5:
            return url
        case 3, 4:
            return nil
        default:
            var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            var items = components?.queryItems ?? []
            items.append(URLQueryItem(name: "ticket", value: token))
            components?.queryItems = items
            return components?.url
        }
    }

    static func hiddenValue(_ html: String, id: String) -> String? {
        guard let tag = firstMatch(#"<input\b[^>]*\bid\s*=\s*["']"# + id + #"["'][^>]*>"#,
                                   in: html, options: [.caseInsensitive])?.group(0) else { return nil }
        return firstMatch(#"\bvalue\s*=\s*["']([^"']*)["']"#, in: tag, options: [.caseInsensitive])?.group(1)
    }

    /// 识别 SSO 中间页常见的 meta refresh / location 跳转。
    static func scriptRedirect(_ html: String) -> String? {
        if let m = firstMatch(#"<meta[^>]+http-equiv\s*=\s*["']?refresh["']?[^>]*content\s*=\s*["'][^"']*url\s*=\s*([^"'>]+)"#,
                              in: html, options: [.caseInsensitive]) {
            return m.group(1)?.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "&amp;", with: "&")
        }
        if let m = firstMatch(#"(?:window\.|top\.|self\.)?location(?:\.href)?\s*=\s*["']([^"']+)["']"#, in: html) {
            return m.group(1)?.replacingOccurrences(of: "&amp;", with: "&")
        }
        if let m = firstMatch(#"location\.replace\(\s*["']([^"']+)["']\s*\)"#, in: html) {
            return m.group(1)?.replacingOccurrences(of: "&amp;", with: "&")
        }
        return nil
    }

    static func firstNonBlank(_ json: [String: Any]?, _ keys: [String]) -> String? {
        guard let json else { return nil }
        for key in keys {
            let value = optString(json, key).trimmingCharacters(in: .whitespaces)
            if !value.isEmpty, value != "null" { return value }
        }
        return nil
    }

    static func extractPortalDepartment(_ casUserInfo: [String: Any]?) -> String {
        if let dept = firstNonBlank(casUserInfo, ["officeName", "deptName", "departmentName", "orgName"]) {
            return dept
        }
        return firstNonBlank(optDict(casUserInfo, "office"), ["name"]) ?? ""
    }

    /// 解析正方个人信息页（xsgrxxwh_cxXsgrxx.html）中的 #col_jg_id 或「学院：」静态段落。
    static func parseDepartmentFromProfileHTML(_ html: String) -> String? {
        if let raw = firstMatch(#"id\s*=\s*["']col_jg_id["'][\s\S]{0,800}?<p\b[^>]*>([\s\S]*?)</p>"#,
                                in: html, options: [.caseInsensitive])?.group(1) {
            let text = cleanHTMLText(raw)
            if !text.isEmpty { return text }
        }
        if let raw = firstMatch(#"(?:学院|院系)[：:\s]*</label>[\s\S]{0,400}?<p\b[^>]*>([\s\S]*?)</p>"#,
                                in: html, options: [.caseInsensitive])?.group(1) {
            let text = cleanHTMLText(raw)
            if !text.isEmpty { return text }
        }
        return nil
    }

    /// 解析正方首页用户卡片（index_cxYhxxIndex.html）中的「学院 班级」文本。
    static func parseDepartmentFromUserCard(_ html: String, className: String = "") -> String? {
        let rawGroup = firstMatch(#"class\s*=\s*["'][^"']*media-body[^"']*["'][^>]*>[\s\S]{0,600}?<p\b[^>]*>([\s\S]*?)</p>"#,
                                  in: html, options: [.caseInsensitive])?.group(1)
            ?? firstMatch(#"<p\b[^>]*class\s*=\s*["'][^"']*fs1[^"']*["'][^>]*>([\s\S]*?)</p>"#,
                          in: html, options: [.caseInsensitive])?.group(1)
        guard let rawGroup else { return nil }
        let raw = cleanHTMLText(rawGroup)
        if raw.isEmpty { return nil }
        let cls = className.trimmingCharacters(in: .whitespaces)
        if !cls.isEmpty, raw.hasSuffix(cls) {
            let dept = String(raw.dropLast(cls.count)).trimmingCharacters(in: .whitespaces)
            return dept.isEmpty ? nil : dept
        }
        let first = raw.split(separator: " ").first.map(String.init) ?? ""
        return (first.contains("学院") || first.contains("系") || first.contains("学部")) ? first : nil
    }

    /// 正方课表 JSON → 与 xyc_schedule.js 相同结构的 raw（原 toRaw）。
    static func toRaw(year: Int, term: Int, monday: String, student: [String: Any],
                      list: [Any], other: [Any], department: String = "") throws -> [String: Any] {
        let id = optString(student, "XH")
        guard !id.isEmpty else { throw PortalSyncError.message("课表数据缺少学号") }
        let dept = department.isEmpty
            ? (firstNonBlank(student, ["JGMC", "jgmc", "XYMC", "xymc"]) ?? "")
            : department
        let rows: [[String: Any]] = list.compactMap { $0 as? [String: Any] }.map { r in
            [
                "name": optString(r, "kcmc"), "place": optString(r, "cdmc"),
                "teacher": optString(r, "xm"), "campus": optString(r, "xqmc"),
                "day": optString(r, "xqj"), "sections": optString(r, "jcs"),
                "weeks": optString(r, "zcd"),
            ]
        }
        let activities: [String] = other.compactMap { $0 as? [String: Any] }.map { r in
            [optString(r, "kcmc"), optString(r, "qsjsz")]
                .filter { !$0.isEmpty }.joined(separator: " · ")
        }
        return [
            "xnm": String(year), "xqm": String(term), "monday": monday,
            "student": [
                "id": id, "name": optString(student, "XM"), "group": optString(student, "BJMC"),
                "department": dept, "major": optString(student, "ZYMC"),
                "grade": optString(student, "NJDM_ID"),
            ],
            "rows": rows, "activities": activities,
        ]
    }

    // MARK: - JSON / 表单小工具（org.json optString 等价）

    static func jsonObject(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func optString(_ json: [String: Any]?, _ key: String, default fallback: String = "") -> String {
        guard let value = json?[key], !(value is NSNull) else { return fallback }
        if let string = value as? String { return string }
        if let number = value as? NSNumber { return number.stringValue }
        return String(describing: value)
    }

    static func optInt(_ json: [String: Any]?, _ key: String, default fallback: Int = 0) -> Int {
        guard let value = json?[key], !(value is NSNull) else { return fallback }
        if let number = value as? NSNumber { return number.intValue }
        return Int(optString(json, key)) ?? fallback
    }

    static func optDict(_ json: [String: Any]?, _ key: String) -> [String: Any]? {
        json?[key] as? [String: Any]
    }

    static func optArray(_ json: [String: Any]?, _ key: String) -> [Any] {
        json?[key] as? [Any] ?? []
    }

    static func formBody(_ form: [String: String]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let body = form.sorted { $0.key < $1.key }.map { key, value in
            "\(key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key)="
                + "\(value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value)"
        }.joined(separator: "&")
        return Data(body.utf8)
    }

    private static func cleanHTMLText(_ raw: String) -> String {
        var text = raw.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&#160;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
        text = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - raw JSON 解析（原 PortalSchedule.parse）

enum PortalScheduleParser {
    private struct GroupKey: Hashable {
        var name: String
        var place: String
        var teacher: String
        var campus: String
        var day: Int
        var start: Int
        var end: Int
    }

    static func parse(_ raw: [String: Any]) throws -> PortalImportResult {
        let year = PortalClient.optInt(raw, "xnm", default: -1)
        guard (2000...2100).contains(year) else {
            throw PortalSyncError.message("课表数据格式异常")
        }
        guard let term = [3: 1, 12: 2, 16: 3][PortalClient.optInt(raw, "xqm", default: -1)] else {
            throw PortalSyncError.message("学期参数异常")
        }
        guard let who = PortalClient.optDict(raw, "student") else {
            throw PortalSyncError.message("课表数据缺少学生信息")
        }
        let id = PortalClient.optString(who, "id").trimmingCharacters(in: .whitespaces)
        guard !id.isEmpty else { throw PortalSyncError.message("课表数据缺少学号") }
        let student = PortalStudentInfo(
            name: PortalClient.optString(who, "name"),
            studentId: id,
            className: PortalClient.optString(who, "group"),
            department: PortalClient.optString(who, "department"),
            major: PortalClient.optString(who, "major"),
            grade: PortalClient.optString(who, "grade")
        )

        var order: [GroupKey] = []
        var grouped: [GroupKey: Set<Int>] = [:]
        for case let row as [String: Any] in PortalClient.optArray(raw, "rows") {
            let name = PortalClient.optString(row, "name")
            let day = PortalClient.optInt(row, "day", default: -1)
            guard !name.trimmingCharacters(in: .whitespaces).isEmpty, (1...7).contains(day) else {
                throw PortalSyncError.message("课表数据格式异常")
            }
            var weeks = Set<Int>()
            for part in parts(PortalClient.optString(row, "weeks")) {
                guard let match = firstMatch(#"^第?(\d+)(?:-(\d+))?周?(?:\(([单双])\))?$"#,
                                             in: part),
                      let startText = match.group(1), let start = Int(startText) else {
                    throw PortalSyncError.message("课表数据格式异常")
                }
                let end = match.group(2).flatMap(Int.init) ?? start
                guard (1...30).contains(start), (start...30).contains(end) else {
                    throw PortalSyncError.message("课表数据格式异常")
                }
                for week in start...end {
                    if match.group(3) == "单", week % 2 == 0 { continue }
                    if match.group(3) == "双", week % 2 == 1 { continue }
                    weeks.insert(week)
                }
            }
            guard !weeks.isEmpty else { throw PortalSyncError.message("课表数据格式异常") }
            for part in parts(PortalClient.optString(row, "sections")) {
                guard let match = firstMatch(#"^(\d+)(?:-(\d+))?$"# , in: part),
                      let startText = match.group(1), let start = Int(startText) else {
                    throw PortalSyncError.message("课表数据格式异常")
                }
                let end = match.group(2).flatMap(Int.init) ?? start
                guard (1...12).contains(start), (start...12).contains(end) else {
                    throw PortalSyncError.message("课表数据格式异常")
                }
                let key = GroupKey(name: name, place: PortalClient.optString(row, "place"),
                                   teacher: PortalClient.optString(row, "teacher"),
                                   campus: PortalClient.optString(row, "campus"),
                                   day: day, start: start, end: end)
                if grouped[key] == nil { order.append(key) }
                grouped[key, default: []].formUnion(weeks)
            }
        }

        // 原版 CourseBlock 持有任意周次集合；iOS Course 只有 startWeek/endWeek/单双周，
        // 故把周次集合拆成等价的连续段 / 单双周段（语义不变，可能拆成多条）。
        var courses: [Course] = []
        for key in order {
            for segment in weekSegments(grouped[key] ?? []) {
                courses.append(Course(
                    name: key.name, place: key.place, teacher: key.teacher,
                    dayOfWeek: key.day, startPeriod: key.start, endPeriod: key.end,
                    startWeek: segment.start, endWeek: segment.end,
                    oddOnly: segment.oddOnly, evenOnly: segment.evenOnly
                ))
            }
        }
        courses.sort { ($0.dayOfWeek, $0.startPeriod, $0.name) < ($1.dayOfWeek, $1.startPeriod, $1.name) }

        let activities = PortalClient.optArray(raw, "activities")
            .compactMap { $0 as? String }
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard !courses.isEmpty || !activities.isEmpty else {
            throw PortalSyncError.message("该学期暂无课程，保留已有课表")
        }

        var monday: Date?
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        formatter.dateFormat = "yyyy-MM-dd"
        if let date = formatter.date(from: PortalClient.optString(raw, "monday")) {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
            let weekday = calendar.component(.weekday, from: date) // 2 = 周一
            let dateYear = calendar.component(.year, from: date)
            if weekday == 2, (year...(year + 1)).contains(dateYear) { monday = date }
        }
        return PortalImportResult(courses: courses, student: student, year: year,
                                  term: term, monday: monday, activities: activities)
    }

    private static func parts(_ text: String) -> [String] {
        text.replacingOccurrences(of: "（", with: "(")
            .replacingOccurrences(of: "）", with: ")")
            .replacingOccurrences(of: " ", with: "")
            .components(separatedBy: CharacterSet(charactersIn: ",，、"))
    }

    private struct WeekSegment {
        var start: Int
        var end: Int
        var oddOnly = false
        var evenOnly = false
    }

    private static func weekSegments(_ weeks: Set<Int>) -> [WeekSegment] {
        var remaining = weeks.sorted()
        var segments: [WeekSegment] = []
        while let first = remaining.first {
            // 连续段：first, first+1, ...
            var contiguous = [first]
            while remaining.contains(contiguous.last! + 1) { contiguous.append(contiguous.last! + 1) }
            // 单/双周段：first, first+2, ...
            var parity = [first]
            while remaining.contains(parity.last! + 2) { parity.append(parity.last! + 2) }
            if parity.count > contiguous.count {
                segments.append(WeekSegment(start: first, end: parity.last!,
                                            oddOnly: first % 2 == 1, evenOnly: first % 2 == 0))
                remaining.removeAll { parity.contains($0) }
            } else {
                segments.append(WeekSegment(start: first, end: contiguous.last!))
                remaining.removeAll { contiguous.contains($0) }
            }
        }
        return segments
    }
}

// MARK: - 正则小工具

struct RegexMatch {
    let result: NSTextCheckingResult
    let text: String

    func group(_ index: Int) -> String? {
        guard index < result.numberOfRanges else { return nil }
        let range = result.range(at: index)
        guard range.location != NSNotFound, let swiftRange = Range(range, in: text) else { return nil }
        return String(text[swiftRange])
    }
}

func firstMatch(_ pattern: String, in text: String,
                options: NSRegularExpression.Options = []) -> RegexMatch? {
    guard let regex = try? NSRegularExpression(pattern: pattern, options: options),
          let result = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
    else { return nil }
    return RegexMatch(result: result, text: text)
}

func allMatches(_ pattern: String, in text: String,
                options: NSRegularExpression.Options = []) -> [RegexMatch] {
    guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return [] }
    return regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        .map { RegexMatch(result: $0, text: text) }
}
