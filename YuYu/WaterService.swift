import Foundation
import CryptoKit
import Security

// 喝水（慧生活798）模块，移植自余屿 Android 版 data/water/（MIT）。
// 接口协议 adapted from nocookies111/life-798 (MIT)，见原项目 THIRD_PARTY_NOTICES.md。
// 原项目未公开的 water.properties 配置（API_GATEWAY / API_CID）在此留用户配置入口，
// 存 UserDefaults，不硬编码任何真实网关或渠道号。

// MARK: - 模型

struct WaterDevice: Identifiable, Codable, Equatable {
    let id: String
    var name: String
}

/// 设备状态：link 为链路状态（0 表示离线），gene 为业务状态（99 空闲、98 禁用，其余视为使用中）。
struct WaterDeviceStatus: Equatable {
    let link: Int
    let gene: Int
    var offline: Bool { link == 0 }
    var disabled: Bool { gene == 98 }
    var available: Bool { link != 0 && gene == 99 }
}

enum WaterServiceError: LocalizedError {
    case sessionExpired(String)
    /// 服务端业务码错误；与网络异常区分，便于决定是否切换支付方式。
    case api(code: Int, message: String)
    case message(String)

    var errorDescription: String? {
        switch self {
        case .sessionExpired(let text), .message(let text): return text
        case .api(_, let text): return text
        }
    }

    var isSessionExpired: Bool {
        if case .sessionExpired = self { return true }
        return false
    }

    var apiCode: Int? {
        if case .api(let code, _) = self { return code }
        return nil
    }
}

// MARK: - 用户配置（对应原项目 water.properties）

struct WaterConfig: Equatable {
    var gateway: String = ""
    var cid: String = ""

    /// 与原版一致：网关须为 https 且 cid 非空才算已配置（cid 本身不随请求发送，
    /// 原版仅用它判断服务是否开放）。
    var configured: Bool { gateway.hasPrefix("https://") && !cid.trimmingCharacters(in: .whitespaces).isEmpty }

    private static let gatewayKey = "water.apiGateway"
    private static let cidKey = "water.apiCid"

    static func load() -> WaterConfig {
        WaterConfig(
            gateway: UserDefaults.standard.string(forKey: gatewayKey) ?? "",
            cid: UserDefaults.standard.string(forKey: cidKey) ?? ""
        )
    }

    func save() {
        UserDefaults.standard.set(gateway.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Self.gatewayKey)
        UserDefaults.standard.set(cid.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Self.cidKey)
    }
}

// MARK: - Keychain（本文件自带最小封装，避免跨文件依赖）

private enum WaterKeychain {
    private static let service = "com.yuyu.water"

    static func save(key: String, value: String) {
        delete(key: key)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        SecItemAdd(query as CFDictionary, nil)
    }

    static func load(key: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete(key: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]
        SecItemDelete(query as CFDictionary)
    }
}

// MARK: - API 客户端（对照 WaterApi.kt）

final class WaterService {
    private var config: WaterConfig
    private let session: URLSession

    init(config: WaterConfig = .load()) {
        self.config = config
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 25
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: configuration)
    }

    func reloadConfig() { config = .load() }
    var configured: Bool { config.configured }

    // 服务端按「渠道 + 版本 + 签名」识别客户端：App 渠道用 ApplicationType 1,1，
    // 与 VersionCode 3.1.9 严格配对；版本号改错会连带让签到等签名接口失败。
    private static let versionCode = "3.1.9"
    private static let userAgent = "Android_ilife798_\(versionCode)"
    /// App 渠道（ApplicationType 1,1）的登录签名盐（协议常量，来自原项目源码）。
    private static let signSalt = "AbCdEfGhIjKlMnOpQrStUvWxYz12345"

    private func makeRequest(path: String, token: String = "", body: [String: Any]? = nil, app: Bool = true) throws -> URLRequest {
        let gateway = config.gateway.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !gateway.isEmpty, !config.cid.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw WaterServiceError.message("喝水服务暂未配置，请在配置入口填写 API 网关与 CID")
        }
        let trimmedGateway = gateway.hasSuffix("/") ? String(gateway.dropLast()) : gateway
        guard let url = URL(string: trimmedGateway + path) else {
            throw WaterServiceError.message("喝水服务网关地址无效，请检查配置")
        }
        var request = URLRequest(url: url)
        request.setValue(app ? "1,1" : "1,5", forHTTPHeaderField: "ApplicationType")
        request.setValue(Self.versionCode, forHTTPHeaderField: "VersionCode")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("zh-Hans-CN;q=1", forHTTPHeaderField: "Accept-Language")
        if !token.isEmpty { request.setValue(token, forHTTPHeaderField: "Authorization") }
        if let body {
            request.httpMethod = "POST"
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        return request
    }

    private func json(path: String, token: String = "", body: [String: Any]? = nil, app: Bool = true) async throws -> [String: Any] {
        let request = try makeRequest(path: path, token: token, body: body, app: app)
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 { throw WaterServiceError.sessionExpired("喝水登录已过期，请重新登录") }
        guard (200..<300).contains(status) else {
            throw WaterServiceError.message("服务暂时不可用（\(status)）")
        }
        guard !data.isEmpty,
              let object = try? JSONSerialization.jsonObject(with: data),
              let result = object as? [String: Any] else {
            throw WaterServiceError.message("服务返回为空")
        }
        let code = waterInt(result["code"]) ?? Int.min
        if code == -99 { throw WaterServiceError.sessionExpired("喝水登录已过期，请重新登录") }
        if code == -21 { throw WaterServiceError.sessionExpired("设备登录未被接受，请重新登录") }
        if code != 0 {
            let message: String
            switch code {
            case -88: message = "请先在慧生活798完成代扣签约"
            case -87: message = "代扣签约已过期，请在慧生活798重新签约"
            case -52: message = "账户欠费，请充值后使用"
            case -20: message = "请先在慧生活798绑定一卡通账户"
            case -19: message = "设备准备中，请稍后再试"
            case -82: message = "请先在慧生活798完成支付"
            default:
                let msg = waterText(result["msg"])
                message = msg.isEmpty ? "请求失败（\(code)）" : msg
            }
            throw WaterServiceError.api(code: code, message: message)
        }
        return result
    }

    func captcha(key: String) async throws -> Data {
        let millis = Int64(Date().timeIntervalSince1970 * 1000)
        let request = try makeRequest(path: "/captcha/?s=\(Self.encode(key))&r=\(millis)")
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw WaterServiceError.message("图形验证码获取失败")
        }
        guard !data.isEmpty else { throw WaterServiceError.message("图形验证码为空") }
        return data
    }

    func sendSms(phone: String, graph: String, key: String) async throws {
        _ = try await json(path: "/acc/login/code", body: ["un": phone, "authCode": graph, "s": key])
    }

    /// 登录需要查询参数 sign = md5("authCode=<短信码>&un=<手机号>" + 盐)；
    /// body 只带 authCode 与 un。带上 cid/openCode 或漏掉 sign 都会被判「请升级最新版应用」。
    func login(phone: String, code: String) async throws -> String {
        let sign = Self.md5("authCode=\(code)&un=\(phone)\(Self.signSalt)")
        let result = try await json(path: "/acc/login?sign=\(sign)", body: ["authCode": code, "un": phone])
        let data = result["data"] as? [String: Any]
        let al = data?["al"] as? [String: Any]
        let token = waterText(al?["token"])
        guard !token.isEmpty else {
            throw WaterServiceError.message("登录未返回有效凭据，请重试")
        }
        return token
    }

    func devices(token: String) async throws -> [WaterDevice] {
        // 凭据失效时设备首页仍返回 code=0，但 data 内没有 account；不识别会误显示为「没有设备」。
        let result = try await json(path: "/ui/app/master", token: token)
        guard let data = result["data"] as? [String: Any], data["account"] != nil, !(data["account"] is NSNull) else {
            throw WaterServiceError.sessionExpired("喝水登录已过期，请重新登录")
        }
        guard let items = data["favos"] as? [[String: Any]] else { return [] }
        var seen = Set<String>()
        var devices: [WaterDevice] = []
        for item in items {
            let id = waterText(item["id"])
            guard !id.isEmpty, seen.insert(id).inserted else { continue }
            let name = waterText(item["name"])
            devices.append(WaterDevice(id: id, name: name.isEmpty ? "饮水设备" : name))
        }
        return devices
    }

    func bind(token: String, id: String) async throws {
        _ = try await json(path: "/dev/favo?did=\(Self.encode(id))&remove=0", token: token)
    }

    /// 二维码里的编号可能是扫码流水号，先用服务端换成真实设备 ID；解析不到时保持原编号。
    func resolveQrDevice(token: String, id: String) async -> String {
        do {
            let result = try await json(path: "/qr/use?id=\(Self.encode(id))", token: token)
            let data = result["data"] as? [String: Any]
            let dev = data?["dev"] as? [String: Any]
            let resolved = waterText(dev?["id"])
            return resolved.isEmpty ? id : resolved
        } catch {
            return id
        }
    }

    func status(token: String, id: String) async throws -> WaterDeviceStatus {
        let result = try await json(path: "/ui/app/dev/status?did=\(Self.encode(id))&more=false", token: token)
        let data = result["data"] as? [String: Any]
        guard let device = data?["device"] as? [String: Any] else {
            throw WaterServiceError.message("设备状态读取失败")
        }
        let gene = device["gene"] as? [String: Any]
        return WaterDeviceStatus(
            link: waterInt(device["status"]) ?? 1,
            gene: gene.flatMap { waterInt($0["status"]) } ?? 0
        )
    }

    /// ptype 91 为钱包支付，21 为支付宝免密支付；参数与官方客户端保持一致。
    func start(token: String, id: String, ptype: Int = 91) async throws {
        _ = try await json(path: "/dev/start?did=\(Self.encode(id))&upgrade=true&ptype=\(ptype)&args=&rcp=false&cnt=1", token: token)
    }

    /// 对齐 Java URLEncoder.encode(UTF-8)：保留字母数字与 . - * _，空格转 +。
    private static func encode(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: ".-*_")
        return value.addingPercentEncoding(withAllowedCharacters: allowed)?
            .replacingOccurrences(of: "%20", with: "+") ?? value
    }

    private static func md5(_ value: String) -> String {
        Insecure.MD5.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - JSON 取值小工具（本文件私有）

private func waterText(_ value: Any?) -> String {
    guard let value, !(value is NSNull) else { return "" }
    let text = "\(value)".trimmingCharacters(in: .whitespacesAndNewlines)
    return text == "null" ? "" : text
}

private func waterInt(_ value: Any?) -> Int? {
    if let number = value as? NSNumber { return number.intValue }
    if let text = value as? String { return Int(text) }
    return nil
}

// MARK: - 设备编号解析（对照 DeviceIdParser.kt）

enum WaterDeviceIdParser {
    private static let deviceKeyPattern = try! NSRegularExpression(
        pattern: #"(?:[?&#;,\s{]|^)["']?(?:did|deviceId|device_id|id)["']?\s*(?:=|:)\s*["']?([^&#/,}\s"']+)"#,
        options: [.caseInsensitive]
    )
    private static let explicitPathMarkers: Set<String> = ["device", "devices", "did", "bind", "binding", "q", "qr"]

    static func normalize(_ raw: String) -> String {
        let input = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if input.isEmpty { return "" }
        let decoded = decode(input)
        var fromKey: String?
        let range = NSRange(decoded.startIndex..., in: decoded)
        if let match = deviceKeyPattern.firstMatch(in: decoded, range: range),
           match.numberOfRanges > 1,
           let group = Range(match.range(at: 1), in: decoded) {
            fromKey = String(decoded[group])
        }
        let fromPath = fromKey == nil ? extractFromUrlPath(decoded) : nil
        var result = (fromKey ?? fromPath ?? decoded).trimmingCharacters(in: .whitespacesAndNewlines)
        if result.hasPrefix("\"") && result.hasSuffix("\"") && result.count >= 2 {
            result = String(result.dropFirst().dropLast())
        }
        if result.hasPrefix("'") && result.hasSuffix("'") && result.count >= 2 {
            result = String(result.dropFirst().dropLast())
        }
        if result.hasPrefix("did:") { result = String(result.dropFirst(4)) }
        if result.hasPrefix("DID:") { result = String(result.dropFirst(4)) }
        return String(result.prefix(160))
    }

    private static func extractFromUrlPath(_ value: String) -> String? {
        guard let components = URLComponents(string: value),
              let scheme = components.scheme?.lowercased(),
              ["http", "https", "ilife"].contains(scheme) else { return nil }
        let segments = components.path.split(separator: "/")
            .map { decode(String($0)).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        if segments.isEmpty { return nil }
        let host = components.host?.lowercased() ?? ""
        if host == "hnkzy.com" || host.hasSuffix(".hnkzy.com") {
            if let strong = segments.reversed().first(where: isStrongDeviceId) { return strong }
        }
        if let markerIndex = segments.lastIndex(where: { explicitPathMarkers.contains($0.lowercased()) }) {
            if let found = segments.dropFirst(markerIndex + 1).reversed().first(where: isFlexibleDeviceId) {
                return found
            }
        }
        return segments.last.flatMap { isStrongDeviceId($0) ? $0 : nil }
    }

    private static func isStrongDeviceId(_ value: String) -> Bool {
        value.count >= 8 && value.count <= 32 && value.allSatisfy(\.isNumber)
    }

    private static func isFlexibleDeviceId(_ value: String) -> Bool {
        guard value.count >= 6, value.count <= 64,
              let first = value.first, first.isLetter || first.isNumber,
              value.contains(where: \.isNumber) else { return false }
        return value.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
    }

    private static func decode(_ value: String) -> String {
        value.removingPercentEncoding ?? value
    }
}

// MARK: - 本地存储（对照 WaterStore.kt；token 存 Keychain，其余存 UserDefaults）

final class WaterAccountStore {
    private let defaults = UserDefaults.standard
    private let tokenKey = "token"

    func token() -> String { WaterKeychain.load(key: tokenKey) ?? "" }

    func saveLogin(token: String, phone: String) {
        if phone != self.phone() {
            defaults.removeObject(forKey: "water.devices")
            defaults.removeObject(forKey: "water.selected")
        }
        WaterKeychain.save(key: tokenKey, value: token)
        defaults.set(phone, forKey: "water.phone")
    }

    func markControlAttempt() {
        defaults.set(Date().timeIntervalSince1970 * 1000, forKey: "water.lastControlAttempt")
    }

    /// 启动后 10 秒冷却，防止超时或连点重复启动（与原版一致）。
    func controlCooldownRemaining() -> TimeInterval {
        let last = defaults.double(forKey: "water.lastControlAttempt")
        let elapsed = Date().timeIntervalSince1970 * 1000 - last
        return min(max(10_000 - elapsed, 0), 10_000) / 1000
    }

    func phone() -> String { defaults.string(forKey: "water.phone") ?? "" }
    func expire() { WaterKeychain.delete(key: tokenKey) }
    func selectedId() -> String { defaults.string(forKey: "water.selected") ?? "" }

    func saveDevices(_ devices: [WaterDevice], selected: String) {
        if let data = try? JSONEncoder().encode(devices) {
            defaults.set(data, forKey: "water.devices")
        }
        defaults.set(selected, forKey: "water.selected")
    }

    func devices() -> [WaterDevice] {
        guard let data = defaults.data(forKey: "water.devices"),
              let devices = try? JSONDecoder().decode([WaterDevice].self, from: data) else { return [] }
        return devices
    }
}
