import Foundation
import CryptoKit
import Security

// 洗澡（趣智校园）账户/余额/设备 API 与本地存储，
// 移植自余屿 Android 版 data/shower/ShowerApi.kt、ShowerStore.kt、ShowerAccounts.kt（MIT，
// 协议参考 yehu-imei/linyu）。控制请求禁止自动重试（URLSession 默认不重试）。

// MARK: - 模型

struct ShowerAuth: Codable, Equatable {
    var loginCode: String
    var userId: String
    var accountId: String
    var projectId: String
    var phone: String

    /// 每个已登录请求都携带的公共字段（与原版一致，含 phoneSystem/version 协议标识）。
    var fields: [String: String] {
        [
            "loginCode": loginCode,
            "userId": userId,
            "accountId": accountId,
            "projectId": projectId,
            "telephone": phone,
            "telPhone": phone,
            "phoneSystem": "android",
            "version": "6.5.28"
        ]
    }
}

struct ShowerDevice: Codable, Equatable, Identifiable {
    var sn: String
    var name: String
    var mac: String
    var bluetoothOnly: Bool = false
    var deviceId: Int = 0
    var bigTypeId: Int = 0
    var smallTypeId: Int = 0
    var realMac: String = ""

    var id: String { sn }
    /// 服务端接口要无冒号大写 MAC。
    var controlMac: String {
        (realMac.isEmpty ? mac : realMac)
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: "-", with: "")
            .uppercased()
    }
}

struct ShowerOrderInfo: Equatable {
    var active: Bool
    var owner: Bool
    var number: String
}

struct ShowerBalance: Equatable {
    var amount: String
    var source: String
}

struct ShowerBleRate {
    var data: Data
    var consumeDate: String
    var orderNo: String
}

struct ShowerBleUpload {
    var clData: String
}

enum ShowerServiceError: LocalizedError {
    case sessionExpired
    case message(String)

    var errorDescription: String? {
        switch self {
        case .sessionExpired: return "洗澡账户登录已失效，请重新登录"
        case .message(let text): return text
        }
    }

    var isSessionExpired: Bool {
        if case .sessionExpired = self { return true }
        return false
    }
}

// MARK: - 账户显示小工具（对照 ShowerAccounts.kt）

func showerNormalizeAccountNote(_ note: String) -> String {
    String(String(note.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .prefix(24))
}

func showerMaskedPhone(_ phone: String) -> String {
    phone.count == 11 ? "\(phone.prefix(3))****\(phone.suffix(4))" : phone
}

func showerAccountDisplayName(phone: String, note: String?) -> String {
    let normalized = showerNormalizeAccountNote(note ?? "")
    return normalized.isEmpty ? showerMaskedPhone(phone) : normalized
}

/// 未确认的控制或本人用水尚未结束时，需要保留关水所需的登录凭据。
func showerCanLogout(active: Bool, owner: Bool, unknown: Bool, pending: Bool) -> Bool {
    !(active && owner || unknown || pending)
}

func showerCanChangeAccount(busy: Bool, active: Bool, unknown: Bool, pending: Bool, hasSession: Bool) -> Bool {
    !busy && !active && !unknown && !pending && !hasSession
}

// MARK: - Keychain（本文件自带最小封装）

private enum ShowerKeychain {
    private static let service = "com.yuyu.shower"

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

// MARK: - API 客户端（对照 ShowerApi.kt）

final class ShowerService {
    private let baseUrl: String
    private let session: URLSession

    init(baseUrl: String = "https://v3-api.china-qzxy.cn") {
        self.baseUrl = baseUrl
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 25
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: configuration)
    }

    private func call(path: String, fields: [String: String], post: Bool,
                      auth: ShowerAuth? = nil, allowUsing: Bool = false,
                      acceptedCodes: Set<Int> = []) async throws -> [String: Any] {
        var all = auth?.fields ?? [:]
        for (key, value) in fields { all[key] = value }
        let trimmedBase = baseUrl.hasSuffix("/") ? String(baseUrl.dropLast()) : baseUrl
        guard var components = URLComponents(string: trimmedBase + path) else {
            throw ShowerServiceError.message("洗澡服务地址无效")
        }
        var request: URLRequest
        if post {
            guard let url = components.url else { throw ShowerServiceError.message("洗澡服务地址无效") }
            request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data(Self.formEncode(all).utf8)
        } else {
            components.queryItems = all.map { URLQueryItem(name: $0.key, value: $0.value) }
            guard let url = components.url else { throw ShowerServiceError.message("洗澡服务地址无效") }
            request = URLRequest(url: url)
        }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let auth {
            request.setValue(auth.projectId, forHTTPHeaderField: "Config-Project")
            request.setValue(
                "module_list,advertise_type,question_list,service_phone_list,banner_list_app,activity_list_app,aliCard_popup_config",
                forHTTPHeaderField: "Config-Keys")
        }
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if auth != nil, status == 401 || status == 403 {
            throw ShowerServiceError.sessionExpired
        }
        guard (200..<300).contains(status) else {
            throw ShowerServiceError.message("洗澡服务连接失败（\(status)）")
        }
        guard !data.isEmpty,
              let object = try? JSONSerialization.jsonObject(with: data),
              let json = object as? [String: Any] else {
            throw ShowerServiceError.message("服务返回为空")
        }
        if !showerBool(json["success"]) {
            let errorCode = showerInt(json["errorCode"]) ?? 0
            if (allowUsing && errorCode == 307) || acceptedCodes.contains(errorCode) {
                return json
            }
            var message = showerText(json["errorMessage"])
            if message.isEmpty { message = showerText(json["msg"]) }
            if message.isEmpty { message = "操作失败" }
            if auth != nil,
               message.contains("登录") || message.lowercased().contains("token")
                || message.contains("认证") || message.contains("过期") {
                throw ShowerServiceError.sessionExpired
            }
            throw ShowerServiceError.message(message)
        }
        return json
    }

    func sendSms(phone: String) async throws {
        _ = try await call(path: "/user/verification/code/get",
                           fields: ["telephone": phone, "secret": try Self.smsSecret(phone: phone),
                                    "typeId": "3", "platform": "1"],
                           post: false)
    }

    func login(phone: String, secret: String, sms: Bool) async throws -> ShowerAuth {
        var fields = ["telephone": phone, "phoneSystem": "android", "version": "6.5.28",
                      "type": sms ? "5" : "0"]
        if sms {
            fields["smsCode"] = secret
        } else {
            fields["password"] = Self.passwordHash(secret)
        }
        let json = try await call(path: sms ? "/user/registerAndLogin" : "/user/login",
                                  fields: fields, post: true)
        guard let data = json["data"] as? [String: Any],
              let account = data["userAccount"] as? [String: Any] else {
            throw ShowerServiceError.message("登录信息不完整，请先在趣智校园完成学校账户绑定")
        }
        let auth = ShowerAuth(
            loginCode: showerText(data["loginCode"]),
            userId: showerText(data["userId"]),
            accountId: showerText(account["accountId"]),
            projectId: showerText(account["projectId"]),
            phone: phone
        )
        let parts = [auth.loginCode, auth.userId, auth.accountId, auth.projectId]
        guard parts.allSatisfy({ !$0.isEmpty && $0 != "0" }) else {
            throw ShowerServiceError.message("登录信息不完整，请先在趣智校园完成学校账户绑定")
        }
        return auth
    }

    func validate(auth: ShowerAuth) async throws {
        _ = try await call(path: "/account/info", fields: [:], post: false, auth: auth)
    }

    func balance(auth: ShowerAuth) async throws -> ShowerBalance {
        do {
            let json = try await call(path: "/settlement/campus/userInfo", fields: [:], post: false, auth: auth)
            let data = json["data"] as? [String: Any]
            if let amount = Self.money(showerText(data?["amount"])) {
                return ShowerBalance(amount: amount, source: "一卡通余额")
            }
        } catch let error as ShowerServiceError where error.isSessionExpired {
            throw error
        } catch {
            // 校园卡未签约或暂不可用时查询真实钱包余额。
        }
        let json = try await call(path: "/account/wallet", fields: [:], post: false, auth: auth)
        let data = json["data"] as? [String: Any]
        guard let amount = Self.money(showerText(data?["money"])) else {
            throw ShowerServiceError.message("服务未返回余额，请稍后重试")
        }
        return ShowerBalance(amount: amount, source: "趣智校园钱包余额")
    }

    func device(auth: ShowerAuth, mac: String) async throws -> ShowerDevice {
        let json = try await call(path: "/device/info/mac", fields: ["macAddress": mac],
                                  post: false, auth: auth)
        guard let data = json["data"] as? [String: Any] else {
            throw ShowerServiceError.message("设备信息不完整，请重新扫码")
        }
        return try Self.parseDevice(data)
    }

    static func parseDevice(_ json: [String: Any]) throws -> ShowerDevice {
        let sn = showerText(json["snCode"])
        guard !sn.isEmpty else {
            throw ShowerServiceError.message("设备信息不完整，请重新扫码")
        }
        let name = showerText(json["deviceName"])
        return ShowerDevice(
            sn: sn,
            name: name.isEmpty ? "浴室热水器" : name,
            mac: showerText(json["macAddress"]),
            bluetoothOnly: showerBool(json["isBle"]),
            deviceId: showerInt(json["deviceId"]) ?? 0,
            bigTypeId: showerInt(json["bigTypeId"]) ?? 0,
            smallTypeId: showerInt(json["smallTypeId"]) ?? 0,
            realMac: showerText(json["realMac"])
        )
    }

    func query(auth: ShowerAuth, sn: String) async throws -> ShowerOrderInfo {
        let json = try await call(path: "/order/tcpDevice/query/rateOrder/using",
                                  fields: ["xfModel": "0", "snCode": sn],
                                  post: true, auth: auth, allowUsing: true)
        let data = json["data"] as? [String: Any]
        let number = showerText(data?["orderNo"])
        let active = (showerInt(json["errorCode"]) ?? 0) == 307 || !number.isEmpty
        // 缺少归属时不能把他人的用水订单认作本人的。
        return ShowerOrderInfo(active: active, owner: showerBool(data?["isOwner"]), number: number)
    }

    /// 云端开水（原版 UI 主走蓝牙，此接口保留移植）。
    func start(auth: ShowerAuth, sn: String) async throws {
        _ = try await call(path: "/order/tcpDevice/downRate/rateOrder",
                           fields: ["xfModel": "0", "snCode": sn], post: true, auth: auth)
    }

    func opened(auth: ShowerAuth, sn: String) async throws -> String? {
        let json = try await call(path: "/order/tcpDevice/query/downRateResult",
                                  fields: ["snCode": sn], post: true, auth: auth)
        guard let data = json["data"] as? [String: Any] else { return nil }
        let number = showerText(data["orderNo"])
        if !number.isEmpty || (showerInt(data["result"]) ?? -1) == 0 || (showerInt(data["state"]) ?? -1) == 0 {
            return number
        }
        return nil
    }

    func stop(auth: ShowerAuth, sn: String, order: String) async throws {
        _ = try await call(path: "/order/tcpDevice/closeOrder",
                           fields: ["snCode": sn, "orderNo": order], post: true, auth: auth)
    }

    func bleRate(auth: ShowerAuth, device: ShowerDevice, state: ShowerDeviceQueryState) async throws -> ShowerBleRate {
        guard device.deviceId > 0,
              device.controlMac.range(of: "^[0-9A-F]{12}$", options: .regularExpression) != nil else {
            throw ShowerServiceError.message("设备信息不完整，请重新绑定")
        }
        guard let signature = ShowerBleSignBuilder.signRateOrder(
            loginCode: auth.loginCode, telephone: auth.phone,
            deviceId: String(device.deviceId), xfModel: "0",
            randomNumber: state.randomNumber) else {
            throw ShowerServiceError.message("蓝牙请求签名失败")
        }
        let json = try await call(path: "/order/downRate/bluetooth/rateOrder", fields: [
            "deviceId": String(device.deviceId),
            "macAddress": device.controlMac,
            "macType": ShowerBleSignBuilder.macType(type: state.devType, a1: state.a1),
            "bigTypeId": String(device.bigTypeId),
            "smallTypeId": String(device.smallTypeId),
            "protocolType": state.protocolType,
            "randomNumber": state.randomNumber.lowercased(),
            "xfModel": "0",
            "signature": signature
        ], post: true, auth: auth)
        guard let data = json["data"] as? [String: Any] else {
            throw ShowerServiceError.message("服务未返回蓝牙费率")
        }
        guard let raw = ShowerBleFrame.fromHex(showerText(data["downData"])), !raw.isEmpty else {
            throw ShowerServiceError.message("服务返回的蓝牙费率无效")
        }
        var orderNo = showerText(data["orderNo"])
        if orderNo.isEmpty { orderNo = showerText(data["liquidOrderNo"]) }
        return ShowerBleRate(data: raw, consumeDate: showerText(data["consumeDate"]), orderNo: orderNo)
    }

    func bleUpload(auth: ShowerAuth, state: ShowerDeviceQueryState, payload: Data) async throws -> ShowerBleUpload {
        // SDK consumption bodies are at least 42 bytes; device errors are not billing data.
        guard payload.count >= 42, payload.first == 0x80 else {
            throw ShowerServiceError.message("设备返回的消费数据无效，请靠近设备后重试")
        }
        // 签名与上传字段统一小写，否则服务端报 170「签名错误」。
        let xfData = ShowerBleFrame.toHex(payload).lowercased()
        guard let signature = ShowerBleSignBuilder.signUpload(
            loginCode: auth.loginCode, telephone: auth.phone, xfData: xfData) else {
            throw ShowerServiceError.message("结算签名失败")
        }
        let json = try await call(path: "/order/upload/bluetooth/data", fields: [
            "protocolType": state.protocolType,
            "randomNumber": state.randomNumber.lowercased(),
            "xfData": xfData,
            "signature": signature
        ], post: true, auth: auth, acceptedCodes: [206, 209])
        guard let data = json["data"] as? [String: Any] else {
            throw ShowerServiceError.message("服务未返回结算数据")
        }
        return ShowerBleUpload(clData: showerText(data["clData"]))
    }

    func bleFail(auth: ShowerAuth, consumeDate: String) async throws {
        guard !consumeDate.isEmpty,
              let signature = ShowerBleSignBuilder.signFail(
                loginCode: auth.loginCode, telephone: auth.phone, consumeDate: consumeDate) else { return }
        _ = try await call(path: "/order/upload/bluetooth/fail",
                           fields: ["consumeDate": consumeDate, "signature": signature],
                           post: true, auth: auth)
    }

    // MARK: 签名/格式小工具（对照 ShowerApi companion）

    private static func money(_ value: String) -> String? {
        guard !value.isEmpty, let decimal = Decimal(string: value) else { return nil }
        var rounded = Decimal()
        var source = decimal
        NSDecimalRound(&rounded, &source, 2, .plain)
        return String(format: "%.2f", NSDecimalNumber(decimal: rounded).doubleValue)
    }

    private static func md5(_ value: String) -> String {
        Insecure.MD5.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func passwordHash(_ password: String) -> String {
        String(md5(password).suffix(10)).uppercased()
    }

    static func smsSecret(phone: String) throws -> String {
        guard phone.count == 11, phone.hasPrefix("1"), phone.allSatisfy(\.isNumber) else {
            throw ShowerServiceError.message("请输入正确的手机号")
        }
        return md5("\(phone.prefix(3))\(phone.suffix(4))klcx")
    }

    /// 从扫码/手动输入提取 12 位十六进制设备码（取最后一个逗号之后，去冒号转大写）。
    static func deviceCode(raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lastPart = trimmed.split(separator: ",", omittingEmptySubsequences: false).last.map(String.init) ?? trimmed
        let code = lastPart.replacingOccurrences(of: ":", with: "").uppercased()
        guard code.range(of: "^[0-9A-F]{12}$", options: .regularExpression) != nil else { return nil }
        return code
    }

    private static func formEncode(_ fields: [String: String]) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_.~")
        return fields.map { key, value in
            let encodedKey = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let encodedValue = (value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value)
                .replacingOccurrences(of: "%20", with: "+")
            return "\(encodedKey)=\(encodedValue)"
        }.joined(separator: "&")
    }
}

// MARK: - JSON 取值小工具（本文件私有）

private func showerText(_ value: Any?) -> String {
    guard let value, !(value is NSNull) else { return "" }
    let text = "\(value)".trimmingCharacters(in: .whitespacesAndNewlines)
    return text == "null" ? "" : text
}

private func showerInt(_ value: Any?) -> Int? {
    if let number = value as? NSNumber { return number.intValue }
    if let text = value as? String { return Int(text) }
    return nil
}

private func showerBool(_ value: Any?) -> Bool {
    if let bool = value as? Bool { return bool }
    if let number = value as? NSNumber { return number.intValue != 0 }
    if let text = value as? String { return text.lowercased() == "true" || text == "1" }
    return false
}

// MARK: - 本地存储（对照 ShowerStore.kt；凭据与蓝牙会话存 Keychain，其余存 UserDefaults）

final class ShowerAccountStore {
    private let defaults = UserDefaults.standard

    private func readAuth(key: String) -> ShowerAuth? {
        guard let raw = ShowerKeychain.load(key: key),
              let data = raw.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(ShowerAuth.self, from: data)
    }

    private func writeAuth(key: String, auth: ShowerAuth) {
        if let data = try? JSONEncoder().encode(auth),
           let raw = String(data: data, encoding: .utf8) {
            ShowerKeychain.save(key: key, value: raw)
        }
    }

    func auth() -> ShowerAuth? { readAuth(key: "auth") }
    func secondaryAuth() -> ShowerAuth? { readAuth(key: "secondary_auth") }
    func phone() -> String { defaults.string(forKey: "shower.phone") ?? "" }
    func secondaryPhone() -> String { defaults.string(forKey: "shower.secondaryPhone") ?? "" }

    func accounts() -> [ShowerAuth] {
        var seen = Set<String>()
        return [auth(), secondaryAuth()].compactMap { $0 }.filter { seen.insert($0.phone).inserted }
    }

    func accountNotes() -> [String: String] {
        guard let data = defaults.data(forKey: "shower.accountNotes"),
              let notes = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return notes
    }

    func saveAccountNote(phone: String, note: String) throws {
        guard accounts().contains(where: { $0.phone == phone }) else {
            throw ShowerServiceError.message("账户尚未登录")
        }
        var notes = accountNotes()
        let normalized = showerNormalizeAccountNote(note)
        if normalized.isEmpty { notes.removeValue(forKey: phone) } else { notes[phone] = normalized }
        if let data = try? JSONEncoder().encode(notes) {
            defaults.set(data, forKey: "shower.accountNotes")
        }
    }

    func controllingPhone() -> String {
        if let control = defaults.string(forKey: "shower.controlPhone") { return control }
        if let sessionPhone = bleSession()?.accountPhone, !sessionPhone.isEmpty { return sessionPhone }
        return phone()
    }

    func activePhone() -> String {
        if pending() || bleSession() != nil { return controllingPhone() }
        return defaults.string(forKey: "shower.activePhone") ?? phone()
    }

    /// 待确认的交易锁定其账户，即使该登录已过期。
    func activeAuth() -> ShowerAuth? {
        let all = accounts()
        let phone = (pending() || bleSession() != nil) ? controllingPhone() : activePhone()
        if phone.isEmpty { return all.first }
        return all.first { $0.phone == phone }
    }

    func selectAccount(phone: String) throws {
        guard accounts().contains(where: { $0.phone == phone }) else {
            throw ShowerServiceError.message("账户尚未登录")
        }
        guard !(pending() || bleSession() != nil) || controllingPhone() == phone else {
            throw ShowerServiceError.message("请先确认当前用水状态")
        }
        defaults.set(phone, forKey: "shower.activePhone")
    }

    func login(auth: ShowerAuth) throws {
        guard !(pending() || bleSession() != nil) || controllingPhone() == auth.phone else {
            throw ShowerServiceError.message("请使用当前用水账户登录")
        }
        if auth.phone == secondaryPhone(), auth.phone != phone() {
            try loginSecondary(auth: auth)
            try selectAccount(phone: auth.phone)
            return
        }
        let phoneChanged = phone() != auth.phone
        writeAuth(key: "auth", auth: auth)
        defaults.set(auth.phone, forKey: "shower.phone")
        defaults.set(auth.phone, forKey: "shower.activePhone")
        if phoneChanged {
            defaults.removeObject(forKey: "shower.devices")
            defaults.removeObject(forKey: "shower.selected")
            defaults.removeObject(forKey: "shower.pending")
            defaults.removeObject(forKey: "shower.controlPhone")
            ShowerKeychain.delete(key: "ble_session")
            ShowerKeychain.delete(key: "secondary_auth")
            defaults.removeObject(forKey: "shower.secondaryPhone")
            defaults.removeObject(forKey: "shower.accountNotes")
        }
    }

    func loginSecondary(auth: ShowerAuth) throws {
        guard auth.phone != phone() else {
            throw ShowerServiceError.message("请填写另一个手机号")
        }
        guard !(pending() || bleSession() != nil) || controllingPhone() == auth.phone else {
            throw ShowerServiceError.message("请先确认当前用水状态")
        }
        if secondaryPhone() != auth.phone {
            var notes = accountNotes()
            notes.removeValue(forKey: secondaryPhone())
            if let data = try? JSONEncoder().encode(notes) {
                defaults.set(data, forKey: "shower.accountNotes")
            }
        }
        let wasActiveSecondary = activePhone() == secondaryPhone() && secondaryPhone() != auth.phone
        writeAuth(key: "secondary_auth", auth: auth)
        defaults.set(auth.phone, forKey: "shower.secondaryPhone")
        if wasActiveSecondary {
            defaults.set(phone(), forKey: "shower.activePhone")
        }
    }

    func expireAccount(phone: String) {
        ShowerKeychain.delete(key: phone == secondaryPhone() ? "secondary_auth" : "auth")
    }

    func expire() {
        ShowerKeychain.delete(key: "auth")
        ShowerKeychain.delete(key: "secondary_auth")
        defaults.removeObject(forKey: "shower.secondaryPhone")
        defaults.removeObject(forKey: "shower.activePhone")
        defaults.removeObject(forKey: "shower.accountNotes")
    }

    func devices() -> [ShowerDevice] {
        guard let data = defaults.data(forKey: "shower.devices"),
              let devices = try? JSONDecoder().decode([ShowerDevice].self, from: data) else { return [] }
        return devices
    }

    func selected() -> String { defaults.string(forKey: "shower.selected") ?? "" }

    func saveDevices(_ devices: [ShowerDevice], selected: String) {
        if let data = try? JSONEncoder().encode(devices) {
            defaults.set(data, forKey: "shower.devices")
        }
        defaults.set(selected, forKey: "shower.selected")
    }

    // 控制请求发出前落盘；超时或应用重启后先查询，避免重复开水。
    func pending() -> Bool { defaults.bool(forKey: "shower.pending") }

    func setPending(_ value: Bool, accountPhone: String? = nil) {
        defaults.set(value, forKey: "shower.pending")
        if value, let accountPhone {
            defaults.set(accountPhone, forKey: "shower.controlPhone")
        }
        if !value, bleSession() == nil {
            defaults.removeObject(forKey: "shower.controlPhone")
        }
    }

    func bleSession() -> ShowerBleSession? {
        guard let raw = ShowerKeychain.load(key: "ble_session"),
              let data = raw.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(ShowerBleSession.self, from: data)
    }

    func setBleSession(_ session: ShowerBleSession?) {
        if let session {
            if let data = try? JSONEncoder().encode(session),
               let raw = String(data: data, encoding: .utf8) {
                ShowerKeychain.save(key: "ble_session", value: raw)
            }
            if !session.accountPhone.isEmpty {
                defaults.set(session.accountPhone, forKey: "shower.controlPhone")
            }
        } else {
            ShowerKeychain.delete(key: "ble_session")
            if !pending() {
                defaults.removeObject(forKey: "shower.controlPhone")
            }
        }
    }
}
