import Foundation
import Security

// 校园洗衣（智慧笑联）模块，移植自余屿 Android 版 data/laundry/（MIT）：
// XiaolianApi.kt（接口）、LaundryModels.kt、LaundryQrParser.kt、
// LaundryStore.kt（本地存储）、LaundryRepository.kt（业务串联）。
// M 地址 https://mapi.xiaolianhb.com/ ，W 地址 https://washapi.xiaolianhb.com/w/
// 全部 POST JSON；响应头令牌轮换由 actor 串行更新（对应原版 Mutex）。

// MARK: - 错误

enum LaundryServiceError: LocalizedError {
    case sessionExpired(String)
    case api(message: String, code: String)
    case authRequiredForOrder(authConfig: String)
    case message(String)

    var errorDescription: String? {
        switch self {
        case .sessionExpired(let text), .message(let text): return text
        case .api(let text, _): return text
        case .authRequiredForOrder: return "当前设备要求先完成身份认证后才能下单"
        }
    }

    var isSessionExpired: Bool {
        if case .sessionExpired = self { return true }
        return false
    }
}

// MARK: - 模型（对照 LaundryModels.kt）

/// 智慧笑联洗护设备品类：4 洗衣机、7 干衣机、11 洗鞋机。
enum LaundryDeviceType: Int, Codable, CaseIterable, Identifiable {
    case washer = 4
    case dryer = 7
    case shoeWasher = 11

    var id: Int { rawValue }
    var apiCode: Int { rawValue }
    var label: String {
        switch self {
        case .washer: return "洗衣机"
        case .dryer: return "烘干机"
        case .shoeWasher: return "洗鞋机"
        }
    }
    var modeFieldLabel: String {
        switch self {
        case .washer: return "洗衣模式"
        case .dryer: return "干衣模式"
        case .shoeWasher: return "洗鞋模式"
        }
    }
    var notifyTitlePrefix: String {
        switch self {
        case .washer: return "洗衣通知"
        case .dryer: return "烘干通知"
        case .shoeWasher: return "洗鞋通知"
        }
    }
    static func fromApiCode(_ code: Int) -> LaundryDeviceType? { LaundryDeviceType(rawValue: code) }
}

/// 设备状态：0 空闲、1 使用中、-1 离线、2 停用、3 清洁中、10 故障。
enum LaundryDeviceStatus: Int, Codable {
    case idle = 0
    case running = 1
    case offline = -1
    case disabled = 2
    case cleaning = 3
    case fault = 10
    case unknown = -99

    var label: String {
        switch self {
        case .idle: return "空闲"
        case .running: return "使用中"
        case .offline: return "离线"
        case .disabled: return "停用"
        case .cleaning: return "清洁中"
        case .fault: return "故障"
        case .unknown: return "待确认"
        }
    }
    static func fromApiCode(_ code: Int) -> LaundryDeviceStatus {
        LaundryDeviceStatus(rawValue: code) ?? .unknown
    }
}

/// 订单状态：0 待付款、1 已支付、2 进行中、3 已完成、4 系统退单、5 手动退单、
/// 6 系统取消、7 手动取消、8 扣款中、9 异常、10 待使用。
enum LaundryOrderStatus: Int, Codable {
    case pendingPay = 0
    case paid = 1
    case running = 2
    case completed = 3
    case systemRefund = 4
    case manualRefund = 5
    case systemCancelled = 6
    case manualCancelled = 7
    case deducting = 8
    case abnormal = 9
    case pendingUse = 10

    var label: String {
        switch self {
        case .pendingPay: return "待付款"
        case .paid: return "已支付"
        case .running: return "进行中"
        case .completed: return "已完成"
        case .systemRefund: return "系统退单"
        case .manualRefund: return "手动退单"
        case .systemCancelled: return "系统取消"
        case .manualCancelled: return "手动取消"
        case .deducting: return "扣款中"
        case .abnormal: return "异常"
        case .pendingUse: return "待使用"
        }
    }
    var isActive: Bool {
        [.pendingPay, .paid, .running, .deducting, .pendingUse].contains(self)
    }
    static func fromApiCode(_ code: Int) -> LaundryOrderStatus {
        LaundryOrderStatus(rawValue: code) ?? .abnormal
    }
}

enum LaundryReservation {
    static let qrScan = 0    // 现场扫码
    static let listSelect = 5 // 列表选择
}

struct LaundryTokens: Codable, Equatable {
    var accessToken: String = ""
    var refreshToken: String = ""
    var valid: Bool { !accessToken.isEmpty }
}

struct LaundryAuthState: Codable, Equatable {
    var loggedIn: Bool = false
    var nickName: String = ""
    var mobile: String = ""
    var schoolName: String = ""
    var schoolId: Int64 = 0
    var campusId: Int64 = 0
    var balanceCents: Int64 = 0
    var frozenCents: Int64 = 0

    var maskedMobile: String {
        mobile.count == 11 ? "\(mobile.prefix(3))****\(mobile.suffix(4))" : mobile
    }
}

struct LaundryBuilding: Codable, Equatable, Identifiable {
    var id: Int64
    var name: String
}

struct LaundryRoom: Codable, Equatable, Identifiable {
    var id: Int64
    var floorName: String = ""
    var roomName: String = ""
    var buildingName: String = ""
    var entName: String = ""

    var displayName: String {
        let joined = [floorName, roomName].filter { !$0.isEmpty }.joined(separator: " · ")
        return joined.isEmpty ? (id == 0 ? "全部房间" : "洗衣房 #\(id)") : joined
    }
}

struct LaundryDevicePage {
    var devices: [LaundryDevice]
    var freeNum: Int
    var deviceNum: Int
}

struct LaundryDevice: Codable, Equatable, Identifiable {
    var deviceId: String
    var deviceCode: String
    var name: String
    var type: LaundryDeviceType
    var buildingId: Int64 = 0
    var roomId: Int64 = 0
    var storeName: String = ""
    var floorName: String = ""
    var location: String = ""
    var macAddress: String = ""
    var status: LaundryDeviceStatus = .unknown
    var runStatus: Int = 0
    var remainingSeconds: Int = 0
    var expectedFinishAtMillis: Int64?
    var openOptional: Bool = false
    var inService: Bool = true
    var activeOrderId: String?
    var updatedAtMillis: Int64 = 0

    var id: String { deviceId }
    /// 仅空闲、允许列表选择且未关闭服务的设备开放列表选用，否则需现场扫码。
    var canSelectFromList: Bool { status == .idle && openOptional && inService }

    func remainingSecondsAt(nowMillis: Int64) -> Int? {
        guard let finishAt = expectedFinishAtMillis else {
            return remainingSeconds > 0 ? remainingSeconds : nil
        }
        return max(0, Int((finishAt - nowMillis) / 1000))
    }

    func effectiveStatusAt(nowMillis: Int64) -> LaundryDeviceStatus {
        guard status == .running, let finishAt = expectedFinishAtMillis else { return status }
        return finishAt <= nowMillis ? .idle : .running
    }
}

struct LaundryMode: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    var durationMinutes: Int
    var priceCents: Int = 0
    var originalPriceCents: Int = 0
    var activityId: String = ""
    var isVariableDry: Bool = false
    var minDryMinutes: Int = 0
    var maxDryMinutes: Int = 0
    var stepMinutes: Int = 10
    var unitPriceCents: Int = 0
    var isFold: Bool = false
    var isCleanSelf: Bool = false
    var description: String = ""

    func priceForDryMinutes(_ minutes: Int) -> Int {
        guard isVariableDry else { return priceCents }
        let step = max(1, stepMinutes)
        if unitPriceCents > 0 {
            let clamped = min(max(minutes, minDryMinutes), maxDryMinutes)
            return max(0, (clamped / step) * unitPriceCents)
        }
        if durationMinutes > 0, priceCents > 0 {
            return max(0, priceCents * minutes / durationMinutes)
        }
        return priceCents
    }

    func formatPrice(customMinutes: Int? = nil) -> String {
        laundryFormatCents(customMinutes.map(priceForDryMinutes) ?? priceCents)
    }
}

struct LaundryDeviceContent: Equatable {
    var deviceId: String
    var deviceName: String
    var deviceType: LaundryDeviceType
    var reservation: Int
    var modes: [LaundryMode]
    var cleanSelfModes: [LaundryMode]
    var verificationCodeStatus: Int = 0
    var needButton: Bool = false
    var location: String = ""

    var requiresPreOrderVerifyCode: Bool {
        verificationCodeStatus == 1 || verificationCodeStatus == 3
    }
}

struct LaundryQrResolveInfo {
    var deviceId: String
    var deviceType: LaundryDeviceType
    var deviceMacAddress: String = ""
    var changeSchool: Bool = false
    var appId: String = ""
    var url: String = ""
}

struct LaundryOrder: Codable, Equatable, Identifiable {
    var orderId: String
    var orderNo: String
    var status: LaundryOrderStatus
    var serviceProviderName: String = "智慧笑联"
    var deviceId: String
    var deviceCode: String
    var deviceInfo: String
    var deviceType: LaundryDeviceType
    var phoneMasked: String = ""
    var modeName: String
    var durationMinutes: Int
    var createdAtMillis: Int64
    var paidAtMillis: Int64?
    var expectedFinishAtMillis: Int64?
    var finishedAtMillis: Int64?
    var originalPriceCents: Int = 0
    var couponDiscountCents: Int = 0
    var memberDiscountCents: Int = 0
    var coinDiscountCents: Int = 0
    var actualPayCents: Int = 0
    var pendingAmountCents: Int = 0
    var paymentMethod: String = ""
    var reminderEnabled: Bool = true
    var preReminderSent: Bool = false
    var finishReminderSent: Bool = false

    var id: String { orderId }

    func remainingSecondsAt(nowMillis: Int64) -> Int? {
        guard status == .running, let finishAt = expectedFinishAtMillis else { return nil }
        return max(0, Int((finishAt - nowMillis) / 1000))
    }

    func isRunningAt(nowMillis: Int64) -> Bool {
        guard status == .running else { return false }
        guard let finishAt = expectedFinishAtMillis else { return true }
        return finishAt > nowMillis
    }
}

struct LaundryPaymentChannel: Equatable, Identifiable {
    var channel: Int
    var channelName: String
    var status: Int
    var jumpType: Int
    var id: Int { channel }
    var isAlipayAppSupported: Bool { channel == 1 && status == 1 && jumpType == 0 }
    var isWeChat: Bool { channel == 2 }
}

struct LaundryAlipayPrepared {
    var orderId: String
    var fundsId: String
    var amountFen: Int
    var reqArgs: String
}

struct LaundryCombinedOrderDetail: Equatable {
    var order: LaundryOrder
    var platformStatus: LaundryOrderStatus
    var deviceStatus: LaundryOrderStatus?
    var remainingSeconds: Int = 0
    var needButton: Bool = false
    var verificationCodeStatus: Int = 0
    var cleanSelfPhase: Int = 0
    var selfCleaningStatus: Int = 0

    /// 启动前必须核对两侧订单状态一致且为 1（已支付）。
    var bothSidesPaid: Bool { platformStatus == .paid && deviceStatus == .paid }
    /// 是否处于桶自洁进行中（等待结束后再单独确认正式洗护启动）。
    var isSelfCleaningInProgress: Bool { selfCleaningStatus == 1 || cleanSelfPhase == 1 }
    /// 是否需要付款后下发设备验证码并本地比对。
    var requiresPostPayVerifyCode: Bool {
        verificationCodeStatus == 1 || verificationCodeStatus == 2
    }
    var payableAmountFen: Int {
        pendingAmountCents > 0 ? pendingAmountCents : max(0, order.actualPayCents)
    }
    private var pendingAmountCents: Int { order.pendingAmountCents }
}

struct LaundryReminderPrefs: Codable, Equatable {
    var enabled: Bool = true
    var preNotifyMinutes: Int = 3
    var notifyOnFinish: Bool = true
}

func laundryFormatCents(_ cents: Int) -> String { laundryFormatCents(Int64(cents)) }

func laundryFormatCents(_ cents: Int64) -> String {
    let safe = max(0, cents)
    return "¥\(safe / 100).\(String(format: "%02d", safe % 100))"
}

func laundryFormatRemainingDuration(_ remainingSeconds: Int) -> String {
    let clamped = max(0, remainingSeconds)
    let minutes = clamped / 60
    let seconds = clamped % 60
    if clamped == 0 { return "即将完成" }
    if minutes >= 60 { return "\(minutes / 60)小时\(minutes % 60)分" }
    if minutes > 0 { return "\(minutes)分\(String(format: "%02d", seconds))秒" }
    return "\(seconds)秒"
}

// MARK: - 二维码解析（对照 LaundryQrParser.kt）

struct LaundryQrParseResult {
    var rawContent: String
    var url: String = ""
    var code: String
    var deviceNo: String
    var tag: String = ""
    var isUrl: Bool = false
}

enum LaundryQrParser {
    private static let adPathPattern = try! NSRegularExpression(
        pattern: #"/ad/([^/?#&\s]+)"#, options: [.caseInsensitive])
    private static let paramCodePattern = try! NSRegularExpression(
        pattern: #"(?:[?&#]|^)(?:code|deviceNo|device_no|deviceCode|device_code|did|sn|id)=([^&#\s]+)"#,
        options: [.caseInsensitive])
    private static let paramTagPattern = try! NSRegularExpression(
        pattern: #"(?:[?&#]|^)tag=([^&#\s]+)"#, options: [.caseInsensitive])

    static func parse(_ raw: String) -> LaundryQrParseResult? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let scheme = URLComponents(string: trimmed)?.scheme?.lowercased() ?? ""
        let isUrl = ["http", "https", "xiaolian", "xlxg"].contains(scheme)
        let tag = firstGroup(paramTagPattern, in: trimmed).map(decode) ?? ""

        let extractedCode: String
        if isUrl {
            let fromAd = firstGroup(adPathPattern, in: trimmed).map(decode)
            let fromQuery = (fromAd?.isEmpty ?? true)
                ? firstGroup(paramCodePattern, in: trimmed).map(decode) : nil
            var fromLastSegment: String?
            if (fromAd?.isEmpty ?? true), (fromQuery?.isEmpty ?? true),
               let path = URLComponents(string: trimmed)?.path {
                fromLastSegment = path.split(separator: "/")
                    .map { decode(String($0)) }
                    .last { !$0.isEmpty }
            }
            extractedCode = (fromAd ?? fromQuery ?? fromLastSegment ?? "")
                .trimmingCharacters(in: .whitespaces)
        } else {
            extractedCode = trimmed
        }
        guard !extractedCode.isEmpty else { return nil }
        let deviceNo: String
        if let dash = extractedCode.lastIndex(of: "-") {
            let suffix = String(extractedCode[extractedCode.index(after: dash)...])
            deviceNo = suffix.isEmpty ? extractedCode : suffix
        } else {
            deviceNo = extractedCode
        }
        return LaundryQrParseResult(
            rawContent: trimmed,
            url: isUrl ? trimmed : "",
            code: extractedCode,
            deviceNo: deviceNo,
            tag: tag,
            isUrl: isUrl
        )
    }

    private static func firstGroup(_ pattern: NSRegularExpression, in text: String) -> String? {
        let range = NSRange(text.startIndex..., in: text)
        guard let match = pattern.firstMatch(in: text, range: range),
              match.numberOfRanges > 1,
              let group = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[group])
    }

    private static func decode(_ value: String) -> String {
        value.removingPercentEncoding ?? value
    }
}

// MARK: - Keychain（本文件自带最小封装）

private enum LaundryKeychain {
    private static let service = "com.yuyu.laundry"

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

// MARK: - 本地存储（对照 LaundryStore.kt；密码绝不落盘，仅保存令牌与订单缓存）

final class LaundryStore: @unchecked Sendable {
    private let defaults = UserDefaults.standard
    static let maxOrders = 200

    func getOrCreateUniqueId() -> String {
        if let existing = defaults.string(forKey: "laundry.uniqueId"), !existing.isEmpty {
            return existing
        }
        let generated = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        defaults.set(generated, forKey: "laundry.uniqueId")
        return generated
    }

    func loadTokens() -> LaundryTokens {
        guard let raw = LaundryKeychain.load(key: "tokens"),
              let data = raw.data(using: .utf8),
              let tokens = try? JSONDecoder().decode(LaundryTokens.self, from: data) else {
            return LaundryTokens()
        }
        return tokens
    }

    func saveTokens(_ tokens: LaundryTokens) {
        if let data = try? JSONEncoder().encode(tokens),
           let raw = String(data: data, encoding: .utf8) {
            LaundryKeychain.save(key: "tokens", value: raw)
        }
    }

    func authState() -> LaundryAuthState {
        decode(LaundryAuthState.self, key: "laundry.authState") ?? LaundryAuthState()
    }

    func saveAuthState(_ state: LaundryAuthState) {
        encode(state, key: "laundry.authState")
    }

    func devices() -> [LaundryDevice] {
        decode([LaundryDevice].self, key: "laundry.devices") ?? []
    }

    func saveDevices(_ devices: [LaundryDevice]) {
        encode(devices, key: "laundry.devices")
    }

    func orders() -> [LaundryOrder] {
        guard let raw = LaundryKeychain.load(key: "orders"),
              let data = raw.data(using: .utf8),
              let orders = try? JSONDecoder().decode([LaundryOrder].self, from: data) else { return [] }
        return orders
    }

    func saveOrders(_ orders: [LaundryOrder]) {
        let capped = Array(orders.sorted { $0.createdAtMillis > $1.createdAtMillis }.prefix(Self.maxOrders))
        if let data = try? JSONEncoder().encode(capped),
           let raw = String(data: data, encoding: .utf8) {
            LaundryKeychain.save(key: "orders", value: raw)
        }
    }

    func reminderPrefs() -> LaundryReminderPrefs {
        decode(LaundryReminderPrefs.self, key: "laundry.reminderPrefs") ?? LaundryReminderPrefs()
    }

    func saveReminderPrefs(_ prefs: LaundryReminderPrefs) {
        var normalized = prefs
        normalized.preNotifyMinutes = min(max(prefs.preNotifyMinutes, 0), 15)
        encode(normalized, key: "laundry.reminderPrefs")
    }

    func selectedBuildingId(type: LaundryDeviceType) -> Int64? {
        let map = decode([String: Int64].self, key: "laundry.selectedBuildingMap") ?? [:]
        return map[String(type.apiCode)]
    }

    func saveSelectedBuildingId(type: LaundryDeviceType, buildingId: Int64) {
        var map = decode([String: Int64].self, key: "laundry.selectedBuildingMap") ?? [:]
        map[String(type.apiCode)] = buildingId
        encode(map, key: "laundry.selectedBuildingMap")
    }

    func clearSession() {
        LaundryKeychain.delete(key: "tokens")
        LaundryKeychain.delete(key: "orders")
        defaults.removeObject(forKey: "laundry.devices")
        defaults.removeObject(forKey: "laundry.selectedBuildingMap")
        saveAuthState(LaundryAuthState())
    }

    private func encode<T: Encodable>(_ value: T, key: String) {
        if let data = try? JSONEncoder().encode(value) {
            defaults.set(data, forKey: key)
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, key: String) -> T? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}

// MARK: - API + 仓库（对照 XiaolianApi.kt + LaundryRepository.kt）

struct LaundryLoginResponse {
    var tokens: LaundryTokens
    var nickName: String
    var mobile: String
    var schoolName: String
    var schoolId: Int64
    var campusId: Int64
}

struct LaundryOrderCreateRequest {
    var deviceId: String
    var deviceType: LaundryDeviceType
    var mode: LaundryMode
    var reservation: Int
    var cleanSelfMode: LaundryMode?
    var dryMinutes: Int?
}

struct LaundryCategorySnapshot {
    var type: LaundryDeviceType
    var buildings: [LaundryBuilding]
    var activeBuilding: LaundryBuilding?
    var rooms: [LaundryRoom]
    var selectedRoomId: Int64
    var devices: [LaundryDevice]
    var freeNum: Int
    var deviceNum: Int
    var page: Int
    var hasMore: Bool
}

struct LaundryQrOpenResult {
    var resolveInfo: LaundryQrResolveInfo
    var content: LaundryDeviceContent
    var parsed: LaundryQrParseResult
}

actor LaundryService {
    let store = LaundryStore()
    private let mBaseUrl: String
    private let wBaseUrl: String
    private let session: URLSession

    static let devicePageSize = 10
    static let orderPageSize = 10

    private static let appVersion = "1.5.7"
    private static let systemAndroid = "2"
    private static let appSource = "1"
    private static let codeSuccess = "00000"
    private static let codeSessionExpired = "1001"

    init(mBaseUrl: String = "https://mapi.xiaolianhb.com/",
         wBaseUrl: String = "https://washapi.xiaolianhb.com/w/") {
        self.mBaseUrl = mBaseUrl
        self.wBaseUrl = wBaseUrl
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 25
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: configuration)
    }

    private var nowMillis: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    // MARK: 1. 登录与账号

    func login(mobile: String, password: String) async throws -> LaundryAuthState {
        let response = try await apiLogin(mobile: mobile, password: password)
        let profile: LaundryAuthState
        do {
            profile = try await fetchUserProfile()
        } catch {
            profile = LaundryAuthState(
                loggedIn: true, nickName: response.nickName, mobile: response.mobile,
                schoolName: response.schoolName, schoolId: response.schoolId,
                campusId: response.campusId)
        }
        let balance = (try? await fetchBalance()) ?? (0, 0)
        var full = profile
        full.loggedIn = true
        if full.mobile.isEmpty { full.mobile = mobile }
        full.balanceCents = balance.0
        full.frozenCents = balance.1
        store.saveAuthState(full)
        _ = try? await refreshOrders(page: 1)
        return full
    }

    private func apiLogin(mobile: String, password: String) async throws -> LaundryLoginResponse {
        let body: [String: Any] = ["mobile": mobile, "password": password, "appList": [Any]()]
        let (envelope, headerTokens) = try await postRaw(
            baseUrl: mBaseUrl, path: "mp/login", businessBody: body, tokens: LaundryTokens())
        let data = envelope["data"] as? [String: Any] ?? [:]
        if data["result"] != nil, !laundryBool(data["result"], default: true) {
            throw LaundryServiceError.api(
                message: laundryMessage(envelope, fallback: "登录失败，请检查账号或密码"),
                code: laundryText(envelope["code"]))
        }
        let access = headerTokens.accessToken.isEmpty
            ? laundryText(data["accessToken"]) : headerTokens.accessToken
        let refresh = headerTokens.refreshToken.isEmpty
            ? laundryText(data["refreshToken"]) : headerTokens.refreshToken
        guard !access.isEmpty else {
            throw LaundryServiceError.api(message: "登录未返回有效凭据，请重试", code: "")
        }
        let tokens = LaundryTokens(accessToken: access, refreshToken: refresh)
        store.saveTokens(tokens)
        let user = data["user"] as? [String: Any] ?? data
        let userMobile = laundryText(user["mobile"])
        return LaundryLoginResponse(
            tokens: tokens,
            nickName: laundryText(user, keys: ["nickName", "nickname"]),
            mobile: userMobile.isEmpty ? mobile : userMobile,
            schoolName: laundryText(user["schoolName"]),
            schoolId: laundryLong(user["schoolId"]) ?? 0,
            campusId: laundryLong(user["campusId"]) ?? 0
        )
    }

    func fetchUserProfile() async throws -> LaundryAuthState {
        let data = try await postAuthed(baseUrl: mBaseUrl, path: "mp/user/one", body: [:])
        return LaundryAuthState(
            loggedIn: true,
            nickName: laundryText(data, keys: ["nickName", "nickname"]),
            mobile: laundryText(data["mobile"]),
            schoolName: laundryText(data["schoolName"]),
            schoolId: laundryLong(data["schoolId"]) ?? 0,
            campusId: laundryLong(data["campusId"]) ?? 0
        )
    }

    func fetchBalance() async throws -> (Int64, Int64) {
        let data = try await postAuthed(baseUrl: mBaseUrl,
                                        path: "mp/user/account/statement/balance", body: [:])
        return (parseMoneyToFen(data, key: "balance"),
                parseMoneyToFen(data, key: "frozenAccount"))
    }

    func refreshAccount() async throws -> LaundryAuthState {
        var profile = try await fetchUserProfile()
        let balance = (try? await fetchBalance()) ?? (0, 0)
        profile.loggedIn = true
        profile.balanceCents = balance.0
        profile.frozenCents = balance.1
        store.saveAuthState(profile)
        return profile
    }

    func logout() {
        store.clearSession()
    }

    // MARK: 2. 楼栋、洗衣房、设备与扫码

    func fetchDefaultBuilding(type: LaundryDeviceType) async throws -> LaundryBuilding? {
        let data = try await postAuthed(baseUrl: wBaseUrl, path: "stu/residence/default/washer",
                                        body: ["type": type.apiCode])
        let id = laundryLong(data["id"]) ?? 0
        guard id > 0 else { return nil }
        let name = laundryText(data, keys: ["name", "fullName"])
        return LaundryBuilding(id: id, name: name.isEmpty ? "默认楼栋" : name)
    }

    func fetchBuildings(schoolId: Int64, campusId: Int64, type: LaundryDeviceType) async throws -> [LaundryBuilding] {
        var body: [String: Any] = [
            "schoolId": schoolId, "deviceType": type.apiCode, "locationType": 2, "netType": 1
        ]
        if campusId > 0 { body["campusId"] = campusId }
        let data = try await postAuthed(baseUrl: wBaseUrl, path: "stu/residence/listBySchool", body: body)
        guard let array = data["residences"] as? [[String: Any]] else { return [] }
        return array.compactMap { object in
            let id = laundryLong(object["id"]) ?? 0
            guard id > 0 else { return nil }
            let name = laundryText(object, keys: ["fullName", "name"])
            return LaundryBuilding(id: id, name: name.isEmpty ? "楼栋 #\(id)" : name)
        }
    }

    func fetchRooms(schoolId: Int64, campusId: Int64, buildingId: Int64,
                    type: LaundryDeviceType, page: Int = 1, size: Int = 100) async throws -> [LaundryRoom] {
        var body: [String: Any] = [
            "schoolId": schoolId, "buildingId": buildingId, "type": type.apiCode,
            "page": page, "size": size
        ]
        if campusId > 0 { body["campusId"] = campusId }
        let data = try await postAuthed(baseUrl: wBaseUrl, path: "stu/device/washerRoomList", body: body)
        let buildingName = laundryText(data["buildingName"])
        let entName = laundryText(data["entName"])
        guard let array = data["list"] as? [[String: Any]] else { return [] }
        return array.compactMap { object in
            let id = laundryLong(object["id"]) ?? 0
            guard id > 0 else { return nil }
            let roomBuilding = laundryText(object["buildingName"])
            let roomEnt = laundryText(object["entName"])
            return LaundryRoom(
                id: id,
                floorName: laundryText(object["floorName"]),
                roomName: laundryText(object["roomName"]),
                buildingName: roomBuilding.isEmpty ? buildingName : roomBuilding,
                entName: roomEnt.isEmpty ? entName : roomEnt
            )
        }
    }

    func fetchDevices(type: LaundryDeviceType, buildingId: Int64, roomId: Int64 = 0,
                      buildingName: String = "", page: Int = 1, size: Int = 10) async throws -> LaundryDevicePage {
        let body: [String: Any] = [
            "deviceType": type.apiCode, "buildingId": buildingId, "id": roomId,
            "page": page, "size": size
        ]
        let data = try await postAuthed(baseUrl: wBaseUrl, path: "stu/device/getDevices", body: body)
        let now = nowMillis
        let array = data["devices"] as? [[String: Any]] ?? []
        let devices: [LaundryDevice] = array.compactMap { object in
            let id = laundryText(object["id"])
            guard !id.isEmpty else { return nil }
            let status = LaundryDeviceStatus.fromApiCode(laundryInt(object["status"]) ?? -99)
            let remainSec = parseRemainingSeconds(object)
            let location = laundryText(object["location"])
            var name = laundryText(object, keys: ["deviceName", "name"])
            if name.isEmpty { name = location.isEmpty ? "\(type.label) #\(id)" : location }
            let deviceCode = laundryText(object, keys: ["deviceNo", "code"])
            return LaundryDevice(
                deviceId: id,
                deviceCode: deviceCode.isEmpty ? id : deviceCode,
                name: name,
                type: type,
                buildingId: buildingId,
                roomId: roomId,
                storeName: buildingName,
                floorName: laundryText(object["floorName"]),
                location: location,
                macAddress: laundryText(object["macAddress"]),
                status: status,
                runStatus: laundryInt(object["runStatus"]) ?? 0,
                remainingSeconds: remainSec,
                expectedFinishAtMillis: status == .running && remainSec > 0
                    ? now + Int64(remainSec) * 1000 : nil,
                openOptional: laundryBool(object["openOptional"], default: false),
                inService: laundryBool(object["inService"], default: true),
                updatedAtMillis: now
            )
        }
        return LaundryDevicePage(
            devices: devices,
            freeNum: laundryInt(data["freeNum"]) ?? devices.filter { $0.status == .idle }.count,
            deviceNum: laundryInt(data["deviceNum"]) ?? devices.count
        )
    }

    func resolveQrDevice(parsed: LaundryQrParseResult) async throws -> LaundryQrResolveInfo {
        var body: [String: Any] = ["code": parsed.code, "deviceNo": parsed.deviceNo]
        if parsed.isUrl, !parsed.url.isEmpty { body["url"] = parsed.url }
        if !parsed.tag.isEmpty { body["tag"] = parsed.tag }
        let data = try await postAuthed(baseUrl: mBaseUrl, path: "mp/mpass/getAppIdByDeviceNo", body: body)
        let deviceId = laundryText(data, keys: ["deviceId", "id"])
        guard !deviceId.isEmpty else {
            throw LaundryServiceError.api(message: "未解析到有效设备信息", code: "")
        }
        let typeCode = laundryInt(data["deviceType"]) ?? 4
        guard let type = LaundryDeviceType.fromApiCode(typeCode) else {
            throw LaundryServiceError.api(message: "暂不支持该设备类型（\(typeCode)）", code: "")
        }
        return LaundryQrResolveInfo(
            deviceId: deviceId,
            deviceType: type,
            deviceMacAddress: laundryText(data, keys: ["deviceMacAddress", "macAddress"]),
            changeSchool: laundryBool(data["changeSchool"], default: false),
            appId: laundryText(data["appId"]),
            url: laundryText(data["url"])
        )
    }

    func fetchDeviceContent(deviceId: String, deviceType: LaundryDeviceType,
                            reservation: Int) async throws -> LaundryDeviceContent {
        let body: [String: Any] = ["id": laundryIdValue(deviceId), "reservation": reservation]
        let data = try await postAuthed(baseUrl: wBaseUrl, path: "stu/device/deviceContent", body: body)
        var modes: [LaundryMode] = []
        modes += parseModesArray(data["washModes"] as? [[String: Any]],
                                 isFold: false, isVariableDry: false, isCleanSelf: false)
        modes += parseModesArray(data["washFoldMode"] as? [[String: Any]],
                                 isFold: true, isVariableDry: false, isCleanSelf: false)
        modes += parseModesArray(data["dryVariableModes"] as? [[String: Any]],
                                 isFold: false, isVariableDry: true, isCleanSelf: false)
        var cleanSelfModes: [LaundryMode] = []
        if let array = data["cleanSelfMode"] as? [[String: Any]] {
            cleanSelfModes += parseModesArray(array, isFold: false, isVariableDry: false, isCleanSelf: true)
        }
        if let object = data["cleanSelfMode"] as? [String: Any],
           let mode = parseSingleMode(object, isFold: false, isVariableDry: false, isCleanSelf: true) {
            cleanSelfModes.append(mode)
        }
        var seen = Set<String>()
        let distinctModes = modes.filter { seen.insert("\($0.id)_\($0.isVariableDry)").inserted }
        var name = laundryText(data, keys: ["deviceName", "name"])
        if name.isEmpty { name = "\(deviceType.label) #\(deviceId)" }
        return LaundryDeviceContent(
            deviceId: deviceId,
            deviceName: name,
            deviceType: deviceType,
            reservation: reservation,
            modes: distinctModes,
            cleanSelfModes: cleanSelfModes,
            verificationCodeStatus: laundryInt(data["verificationCodeStatus"]) ?? 0,
            needButton: laundryBool(data["needButton"], default: false),
            location: laundryText(data["location"])
        )
    }

    // MARK: 3. 下单、验证码、订单与启动

    func requestPreOrderVerifyCode(deviceId: String) async throws -> String {
        let data = try await postAuthed(baseUrl: wBaseUrl, path: "stu/device/setVerifyCodeBeforeOrder",
                                        body: ["deviceId": laundryIdValue(deviceId)])
        let code = laundryText(data["code"])
        guard !code.isEmpty else {
            throw LaundryServiceError.api(message: "未获取到设备验证码", code: "")
        }
        return code
    }

    func generateOrder(_ request: LaundryOrderCreateRequest) async throws -> String {
        var body: [String: Any] = [
            "deviceId": laundryIdValue(request.deviceId),
            "washMode": laundryIdValue(request.mode.id),
            "reservation": request.reservation,
            "ddModes": [Any](),
            "ddActivityIds": [Any](),
            "discountList": [Any]()
        ]
        if !request.mode.activityId.isEmpty {
            body["activityId"] = laundryIdValue(request.mode.activityId)
        }
        if let clean = request.cleanSelfMode {
            body["cleanSelfModeId"] = laundryIdValue(clean.id)
            if !clean.activityId.isEmpty {
                body["cleanSelfModeActivityId"] = laundryIdValue(clean.activityId)
            }
        }
        // 干衣专用字段：洗衣、洗鞋绝不传。
        if request.deviceType == .dryer {
            let dryMinutes = max(1, request.dryMinutes ?? request.mode.durationMinutes)
            body["dryTime"] = dryMinutes
            if request.mode.isVariableDry {
                body["price"] = request.mode.priceForDryMinutes(dryMinutes)
            }
        }
        let data = try await postAuthed(baseUrl: wBaseUrl, path: "stu/order/generateOrder", body: body)
        let orderId = laundryText(data, keys: ["orderId", "id"])
        if orderId.isEmpty, let authConfig = data["authConfig"], !(authConfig is NSNull),
           !"\(authConfig)".isEmpty {
            throw LaundryServiceError.authRequiredForOrder(authConfig: "\(authConfig)")
        }
        guard !orderId.isEmpty else {
            throw LaundryServiceError.api(message: "创建订单失败，未返回订单号", code: "")
        }
        return orderId
    }

    func fetchOrderList(page: Int = 1, size: Int = 10) async throws -> [LaundryOrder] {
        let data = try await postAuthed(baseUrl: mBaseUrl, path: "mp/user/order/list",
                                        body: ["page": page, "size": size])
        guard let array = data["orderList"] as? [[String: Any]] else { return [] }
        let now = nowMillis
        return array.compactMap { object in
            guard let type = LaundryDeviceType.fromApiCode(laundryInt(object["deviceType"]) ?? -1) else {
                return nil
            }
            return parseOrderObject(object, deviceType: type, nowMillis: now)
        }
    }

    func fetchPlatformOrderDetail(orderId: String) async throws -> LaundryOrder {
        let data = try await postAuthed(baseUrl: mBaseUrl, path: "mp/user/order/detail",
                                        body: ["orderId": laundryIdValue(orderId)])
        let detail = data["userOrderDetail"] as? [String: Any] ?? data
        let type = LaundryDeviceType.fromApiCode(laundryInt(detail["deviceType"]) ?? 4) ?? .washer
        return parseOrderObject(detail, deviceType: type, nowMillis: nowMillis, fallbackOrderId: orderId)
    }

    func fetchDeviceOrderDetail(orderId: String) async throws -> [String: Any] {
        let idValue = laundryIdValue(orderId)
        return try await postAuthed(baseUrl: wBaseUrl, path: "stu/order/details",
                                    body: ["orderId": idValue, "id": idValue])
    }

    func fetchCombinedOrderDetail(orderId: String) async throws -> LaundryCombinedOrderDetail {
        let platformOrder = try await fetchPlatformOrderDetail(orderId: orderId)
        let deviceJson = try? await fetchDeviceOrderDetail(orderId: orderId)
        let deviceStatus = deviceJson.flatMap { json -> LaundryOrderStatus? in
            guard json["status"] != nil else { return nil }
            return LaundryOrderStatus.fromApiCode(laundryInt(json["status"]) ?? -1)
        }
        let remainSec = deviceJson.map(parseRemainingSeconds) ?? 0
        let now = nowMillis
        let mergedStatus = deviceStatus == .running ? .running : platformOrder.status
        var mergedOrder = platformOrder
        mergedOrder.status = mergedStatus
        if mergedStatus == .running, remainSec > 0 {
            mergedOrder.expectedFinishAtMillis = now + Int64(remainSec) * 1000
        }
        return LaundryCombinedOrderDetail(
            order: mergedOrder,
            platformStatus: platformOrder.status,
            deviceStatus: deviceStatus,
            remainingSeconds: remainSec,
            needButton: laundryBool(deviceJson?["needButton"], default: false),
            verificationCodeStatus: laundryInt(deviceJson?["verificationCodeStatus"]) ?? 0,
            cleanSelfPhase: laundryInt(deviceJson?["cleanSelfPhase"]) ?? 0,
            selfCleaningStatus: laundryInt(deviceJson?["selfCleaningStatus"]) ?? 0
        )
    }

    func cancelPendingOrderApi(orderId: String) async throws -> Bool {
        let data = try await postAuthed(baseUrl: mBaseUrl, path: "mp/user/order/manual/cancel",
                                        body: ["orderId": laundryIdValue(orderId)])
        return laundryBool(data["result"], default: true)
    }

    func requestPostPayVerifyCode(orderId: String) async throws -> String {
        let data = try await postAuthed(baseUrl: wBaseUrl, path: "stu/device/setVerificationCode",
                                        body: ["orderId": laundryIdValue(orderId)])
        let code = laundryText(data["code"])
        guard !code.isEmpty else {
            throw LaundryServiceError.api(message: "未获取到设备验证码", code: "")
        }
        return code
    }

    func openDeviceApi(orderId: String) async throws {
        _ = try await postAuthed(baseUrl: wBaseUrl, path: "stu/device/openDevice",
                                 body: ["orderId": laundryIdValue(orderId)])
    }

    // MARK: 4. 支付

    func fetchPaymentChannels(orderId: String) async throws -> [LaundryPaymentChannel] {
        let data = try await postAuthed(baseUrl: mBaseUrl, path: "mp/recharge/type/list",
                                        body: ["orderId": laundryIdValue(orderId)])
        guard let array = data["rechargeList"] as? [[String: Any]] else { return [] }
        return array.map { object in
            let name = laundryText(object["channelName"])
            return LaundryPaymentChannel(
                channel: laundryInt(object["channel"]) ?? -1,
                channelName: name.isEmpty ? "支付渠道" : name,
                status: laundryInt(object["status"]) ?? 0,
                jumpType: laundryInt(object["jumpType"]) ?? -1
            )
        }
    }

    func createAlipayFundsOrder(orderId: String, amountFen: Int) async throws -> String {
        let body: [String: Any] = [
            "amount": String(amountFen),
            "thirdAccountType": 1,
            "tradeOrderId": orderId,
            "paySource": 1,
            "envType": 1,
            "bonusId": "",
            "storeValueId": "",
            "storeValueAmount": 0,
            "type": ""
        ]
        let data = try await postAuthed(baseUrl: mBaseUrl, path: "mp/funds/recharge", body: body)
        let direct = laundryText(data["fundsId"])
        if !direct.isEmpty { return direct }
        if let list = data["fundsIds"] as? [Any], let first = list.first {
            let text = laundryText(first)
            if !text.isEmpty { return text }
        }
        throw LaundryServiceError.api(message: "创建支付宝资金单失败", code: "")
    }

    func fetchAlipayReqArgs(fundsId: String) async throws -> String {
        let data = try await postAuthed(baseUrl: mBaseUrl, path: "mp/aliPay/app/pay/req/args",
                                        body: ["fundsId": laundryIdValue(fundsId)])
        let reqArgs = laundryText(data["reqArgs"])
        guard !reqArgs.isEmpty else {
            throw LaundryServiceError.api(message: "获取支付宝支付参数失败", code: "")
        }
        return reqArgs
    }

    func parseAlipayRespResult(fundsId: String, resultStatus: String,
                               memo: String, result: String) async throws {
        _ = try await postAuthed(baseUrl: mBaseUrl, path: "mp/aliPay/app/pay/resp/result/parse",
                                 body: [
                                    "fundsId": laundryIdValue(fundsId),
                                    "resultStatus": resultStatus,
                                    "memo": memo,
                                    "result": result
                                 ])
    }

    func balancePay(orderId: String, amountFen: Int) async throws -> String {
        let data = try await postAuthed(baseUrl: mBaseUrl, path: "mp/user/order/balancePay",
                                        body: ["orderId": laundryIdValue(orderId),
                                               "amountFen": amountFen,
                                               "storeValueAmount": 0])
        let result = laundryText(data["orderResult"])
        if !result.isEmpty, result.lowercased() != "success" {
            throw LaundryServiceError.api(message: "余额支付状态：\(result)", code: "")
        }
        return result.isEmpty ? "SUCCESS" : result
    }

    func balancePayZero(orderId: String) async throws -> String {
        let data = try await postAuthed(baseUrl: mBaseUrl, path: "mp/user/order/balancePayZero",
                                        body: ["orderId": laundryIdValue(orderId),
                                               "payChannel": 0,
                                               "storeValueAmount": 0])
        let result = laundryText(data["orderResult"])
        if !result.isEmpty, result.lowercased() != "success" {
            throw LaundryServiceError.api(message: "零元订单确认状态：\(result)", code: "")
        }
        return result.isEmpty ? "SUCCESS" : result
    }

    /// 核对支付宝签名订单字符串 reqArgs 中的 total_amount（元）与预期应付（分）严格一致。
    static func verifyAlipayReqArgsAmount(reqArgs: String, expectedAmountFen: Int) -> Bool {
        guard !reqArgs.isEmpty, expectedAmountFen >= 0 else { return false }
        var pairs: [String: String] = [:]
        for part in reqArgs.split(separator: "&") {
            guard let equal = part.firstIndex(of: "="), equal != part.startIndex else { continue }
            let key = String(part[..<equal])
            let value = String(part[part.index(after: equal)...])
            pairs[key] = value.removingPercentEncoding ?? value
        }
        var totalAmountYuan: String?
        if let biz = pairs["biz_content"],
           let data = biz.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let text = laundryText(object["total_amount"])
            if !text.isEmpty { totalAmountYuan = text }
        }
        if totalAmountYuan == nil {
            totalAmountYuan = pairs["total_amount"]?.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        }
        guard let totalAmountYuan,
              let decimal = Decimal(string: totalAmountYuan.trimmingCharacters(in: .whitespaces)) else {
            return false
        }
        let fen = NSDecimalNumber(decimal: decimal * 100)
        return fen.intValue == expectedAmountFen
            && NSDecimalNumber(decimal: decimal * 100).doubleValue == Double(expectedAmountFen)
    }

    // MARK: 仓库层串联（对照 LaundryRepository.kt）

    func loadCategorySnapshot(type: LaundryDeviceType, overrideBuildingId: Int64? = nil,
                              roomId: Int64 = 0) async throws -> LaundryCategorySnapshot {
        var auth = store.authState()
        if auth.schoolId <= 0 {
            auth = try await refreshAccount()
        }
        let defaultBuilding = try? await fetchDefaultBuilding(type: type)
        let schoolBuildings: [LaundryBuilding]
        if auth.schoolId > 0 {
            schoolBuildings = (try? await fetchBuildings(
                schoolId: auth.schoolId, campusId: auth.campusId, type: type)) ?? []
        } else {
            schoolBuildings = []
        }
        var buildings: [LaundryBuilding] = []
        if let defaultBuilding, !schoolBuildings.contains(where: { $0.id == defaultBuilding.id }) {
            buildings.append(defaultBuilding)
        }
        buildings += schoolBuildings

        let savedId = overrideBuildingId ?? store.selectedBuildingId(type: type) ?? defaultBuilding?.id
        let activeBuilding = buildings.first { $0.id == savedId } ?? defaultBuilding ?? buildings.first
        if let activeBuilding {
            store.saveSelectedBuildingId(type: type, buildingId: activeBuilding.id)
        }
        let rooms: [LaundryRoom]
        if let activeBuilding, auth.schoolId > 0 {
            rooms = (try? await fetchRooms(schoolId: auth.schoolId, campusId: auth.campusId,
                                           buildingId: activeBuilding.id, type: type)) ?? []
        } else {
            rooms = []
        }
        let pageResult: LaundryDevicePage
        if let activeBuilding {
            pageResult = try await fetchDevices(
                type: type, buildingId: activeBuilding.id, roomId: roomId,
                buildingName: activeBuilding.name, page: 1, size: Self.devicePageSize)
        } else {
            pageResult = LaundryDevicePage(devices: [], freeNum: 0, deviceNum: 0)
        }
        replaceCachedCategoryDevices(type: type, fresh: pageResult.devices)
        return LaundryCategorySnapshot(
            type: type,
            buildings: buildings,
            activeBuilding: activeBuilding,
            rooms: rooms,
            selectedRoomId: roomId,
            devices: pageResult.devices,
            freeNum: pageResult.freeNum,
            deviceNum: pageResult.deviceNum,
            page: 1,
            hasMore: pageResult.devices.count >= Self.devicePageSize
                && pageResult.devices.count < pageResult.deviceNum
        )
    }

    func loadDevicesPage(type: LaundryDeviceType, buildingId: Int64, buildingName: String,
                         roomId: Int64, page: Int) async throws -> LaundryDevicePage {
        let result = try await fetchDevices(
            type: type, buildingId: buildingId, roomId: roomId,
            buildingName: buildingName, page: page, size: Self.devicePageSize)
        if page == 1 {
            replaceCachedCategoryDevices(type: type, fresh: result.devices)
        }
        return result
    }

    func resolveQrAndLoadContent(rawQr: String) async throws -> LaundryQrOpenResult {
        guard let parsed = LaundryQrParser.parse(rawQr) else {
            throw LaundryServiceError.message("无法识别该设备二维码")
        }
        let info = try await resolveQrDevice(parsed: parsed)
        let content = try await fetchDeviceContent(
            deviceId: info.deviceId, deviceType: info.deviceType,
            reservation: LaundryReservation.qrScan)
        return LaundryQrOpenResult(resolveInfo: info, content: content, parsed: parsed)
    }

    func createOrder(_ request: LaundryOrderCreateRequest) async throws -> LaundryCombinedOrderDetail {
        let orderId = try await generateOrder(request)
        let detail = try await loadCombinedOrderDetail(orderId: orderId)
        _ = try? await refreshOrders(page: 1)
        return detail
    }

    func payZero(orderId: String) async throws -> LaundryCombinedOrderDetail {
        _ = try await balancePayZero(orderId: orderId)
        _ = try? await refreshAccount()
        return try await loadCombinedOrderDetail(orderId: orderId)
    }

    func payWithBalance(orderId: String, amountFen: Int) async throws -> LaundryCombinedOrderDetail {
        _ = try await balancePay(orderId: orderId, amountFen: amountFen)
        _ = try? await refreshAccount()
        return try await loadCombinedOrderDetail(orderId: orderId)
    }

    func prepareAlipay(orderId: String, amountFen: Int) async throws -> LaundryAlipayPrepared {
        let fundsId = try await createAlipayFundsOrder(orderId: orderId, amountFen: amountFen)
        let reqArgs = try await fetchAlipayReqArgs(fundsId: fundsId)
        guard Self.verifyAlipayReqArgsAmount(reqArgs: reqArgs, expectedAmountFen: amountFen) else {
            throw LaundryServiceError.api(message: "支付宝签名金额与应付金额不一致，已取消本次拉起", code: "")
        }
        return LaundryAlipayPrepared(orderId: orderId, fundsId: fundsId,
                                     amountFen: amountFen, reqArgs: reqArgs)
    }

    func finishAlipayAndQueryOrder(orderId: String, fundsId: String, resultStatus: String,
                                   memo: String, result: String) async throws -> LaundryCombinedOrderDetail {
        _ = try? await parseAlipayRespResult(fundsId: fundsId, resultStatus: resultStatus,
                                             memo: memo, result: result)
        _ = try? await refreshAccount()
        let detail = try await loadCombinedOrderDetail(orderId: orderId)
        _ = try? await refreshOrders(page: 1)
        return detail
    }

    func cancelPendingOrder(orderId: String) async throws -> LaundryCombinedOrderDetail {
        let current = try await fetchCombinedOrderDetail(orderId: orderId)
        guard current.platformStatus == .pendingPay else {
            throw LaundryServiceError.api(message: "仅待付款订单支持手动取消", code: "")
        }
        guard try await cancelPendingOrderApi(orderId: orderId) else {
            throw LaundryServiceError.api(message: "取消订单未成功，请刷新后核对", code: "")
        }
        let updated = try await loadCombinedOrderDetail(orderId: orderId)
        _ = try? await refreshOrders(page: 1)
        return updated
    }

    func openDevice(orderId: String) async throws -> LaundryCombinedOrderDetail {
        let before = try await fetchCombinedOrderDetail(orderId: orderId)
        guard before.bothSidesPaid else {
            throw LaundryServiceError.api(
                message: "两侧订单状态未同步为已支付（平台：\(before.platformStatus.label)，设备：\(before.deviceStatus?.label ?? "未知")），请稍后刷新查单",
                code: "")
        }
        guard !before.isSelfCleaningInProgress else {
            throw LaundryServiceError.api(
                message: "设备正在进行桶自洁，请待自洁完成后再确认启动正式洗护", code: "")
        }
        try await openDeviceApi(orderId: orderId)
        let after = try await loadCombinedOrderDetail(orderId: orderId)
        _ = try? await refreshOrders(page: 1)
        return after
    }

    func loadCombinedOrderDetail(orderId: String) async throws -> LaundryCombinedOrderDetail {
        var detail = try await fetchCombinedOrderDetail(orderId: orderId)
        let merged = Self.upsertOrderPreservingReminder(existing: store.orders(), incoming: detail.order)
        store.saveOrders(merged)
        if let stored = merged.first(where: { $0.orderId == orderId }) {
            detail.order = stored
        }
        return detail
    }

    @discardableResult
    func refreshOrders(page: Int = 1, append: Bool = false) async throws -> [LaundryOrder] {
        let remote = try await fetchOrderList(page: page, size: Self.orderPageSize)
        let existing = store.orders()
        let merged = Self.mergeOrdersPreservingReminders(
            local: existing, remote: append ? existing + remote : remote)
        store.saveOrders(merged)
        return remote
    }

    func toggleOrderReminder(orderId: String, enabled: Bool) {
        let updated = store.orders().map { order -> LaundryOrder in
            var copy = order
            if copy.orderId == orderId { copy.reminderEnabled = enabled }
            return copy
        }
        store.saveOrders(updated)
    }

    func updateReminderPrefs(_ prefs: LaundryReminderPrefs) {
        store.saveReminderPrefs(prefs)
    }

    private func replaceCachedCategoryDevices(type: LaundryDeviceType, fresh: [LaundryDevice]) {
        let others = store.devices().filter { $0.type != type }
        store.saveDevices(fresh + others)
    }

    static func upsertOrderPreservingReminder(existing: [LaundryOrder],
                                              incoming: LaundryOrder) -> [LaundryOrder] {
        var preserved = incoming
        if let previous = existing.first(where: {
            $0.orderId == incoming.orderId || $0.orderNo == incoming.orderNo
        }) {
            preserved.reminderEnabled = previous.reminderEnabled
            preserved.preReminderSent = previous.preReminderSent
            preserved.finishReminderSent = previous.finishReminderSent
        }
        let others = existing.filter {
            $0.orderId != preserved.orderId && $0.orderNo != preserved.orderNo
        }
        return ([preserved] + others).sorted { $0.createdAtMillis > $1.createdAtMillis }
    }

    static func mergeOrdersPreservingReminders(local: [LaundryOrder],
                                               remote: [LaundryOrder]) -> [LaundryOrder] {
        let localById = Dictionary(local.map { ($0.orderId, $0) }, uniquingKeysWith: { first, _ in first })
        var dedup: [String: LaundryOrder] = [:]
        var order: [String] = []
        for remoteOrder in remote {
            var merged = remoteOrder
            if let previous = localById[remoteOrder.orderId] {
                merged.reminderEnabled = previous.reminderEnabled
                merged.preReminderSent = previous.preReminderSent
                merged.finishReminderSent = previous.finishReminderSent
            }
            if dedup[remoteOrder.orderId] == nil { order.append(remoteOrder.orderId) }
            dedup[remoteOrder.orderId] = merged
        }
        return order.compactMap { dedup[$0] }.sorted { $0.createdAtMillis > $1.createdAtMillis }
    }

    // MARK: 底层 HTTP 与令牌串行轮换（actor 保证串行，对应原版 tokenMutex）

    private func postAuthed(baseUrl: String, path: String, body: [String: Any]) async throws -> [String: Any] {
        let currentTokens = store.loadTokens()
        guard currentTokens.valid else {
            throw LaundryServiceError.sessionExpired("请先登录智慧笑联账号")
        }
        let (envelope, headerTokens) = try await postRaw(
            baseUrl: baseUrl, path: path, businessBody: body, tokens: currentTokens)
        if !headerTokens.accessToken.isEmpty || !headerTokens.refreshToken.isEmpty {
            let rotated = LaundryTokens(
                accessToken: headerTokens.accessToken.isEmpty
                    ? currentTokens.accessToken : headerTokens.accessToken,
                refreshToken: headerTokens.refreshToken.isEmpty
                    ? currentTokens.refreshToken : headerTokens.refreshToken
            )
            if rotated != currentTokens {
                store.saveTokens(rotated)
            }
        }
        return envelope["data"] as? [String: Any] ?? [:]
    }

    private func postRaw(baseUrl: String, path: String, businessBody: [String: Any],
                         tokens: LaundryTokens) async throws -> ([String: Any], LaundryTokens) {
        // 公共字段与原版一致；systemVersion/brand/model 在 iOS 上填本机信息。
        var payload: [String: Any] = [
            "appVersion": Self.appVersion,
            "system": Self.systemAndroid,
            "appSource": Self.appSource,
            "systemVersion": ProcessInfo.processInfo.operatingSystemVersionString,
            "brand": "Apple",
            "model": "iPhone",
            "uniqueId": store.getOrCreateUniqueId(),
            "lon": "",
            "lat": ""
        ]
        for (key, value) in businessBody { payload[key] = value }

        let trimmedBase = baseUrl.hasSuffix("/") ? String(baseUrl.dropLast()) : baseUrl
        let trimmedPath = path.hasPrefix("/") ? String(path.dropFirst()) : path
        guard let url = URL(string: trimmedBase + "/" + trimmedPath) else {
            throw LaundryServiceError.message("洗衣服务地址无效")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json;charset=UTF-8", forHTTPHeaderField: "Content-Type")
        if !tokens.accessToken.isEmpty {
            request.setValue(tokens.accessToken, forHTTPHeaderField: "accessToken")
        }
        if !tokens.refreshToken.isEmpty {
            request.setValue(tokens.refreshToken, forHTTPHeaderField: "refreshToken")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await session.data(for: request)
        let http = response as? HTTPURLResponse
        let rotatedHeaders = LaundryTokens(
            accessToken: (http?.value(forHTTPHeaderField: "accessToken") ?? "")
                .trimmingCharacters(in: .whitespaces),
            refreshToken: (http?.value(forHTTPHeaderField: "refreshToken") ?? "")
                .trimmingCharacters(in: .whitespaces)
        )
        let status = http?.statusCode ?? 0
        if status == 401 {
            store.clearSession()
            throw LaundryServiceError.sessionExpired("登录状态已失效，请重新登录")
        }
        guard (200..<300).contains(status) else {
            throw LaundryServiceError.message("洗衣服务暂时不可用（HTTP \(status)）")
        }
        guard !data.isEmpty else {
            throw LaundryServiceError.message("服务返回为空")
        }
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let json = object as? [String: Any] else {
            throw LaundryServiceError.message("服务返回格式异常")
        }
        let code = laundryText(json["code"])
        if code == Self.codeSessionExpired {
            store.clearSession()
            throw LaundryServiceError.sessionExpired(laundryMessage(json, fallback: "登录已失效，请重新登录"))
        }
        guard code == Self.codeSuccess else {
            throw LaundryServiceError.api(message: laundryMessage(json, fallback: "请求失败（\(code)）"),
                                          code: code)
        }
        if json["result"] != nil, !laundryBool(json["result"], default: true) {
            throw LaundryServiceError.api(message: laundryMessage(json, fallback: "请求未成功"), code: code)
        }
        return (json, rotatedHeaders)
    }

    // MARK: JSON 字段解析工具

    private func parseModesArray(_ array: [[String: Any]]?, isFold: Bool,
                                 isVariableDry: Bool, isCleanSelf: Bool) -> [LaundryMode] {
        (array ?? []).compactMap {
            parseSingleMode($0, isFold: isFold, isVariableDry: isVariableDry, isCleanSelf: isCleanSelf)
        }
    }

    private func parseSingleMode(_ object: [String: Any], isFold: Bool,
                                 isVariableDry: Bool, isCleanSelf: Bool) -> LaundryMode? {
        let id = laundryText(object, keys: ["id", "modeId", "washModeId", "cleanSelfModeId"])
        let name = laundryText(object, keys: ["name", "modeName", "title"])
        guard !id.isEmpty || !name.isEmpty else { return nil }
        let duration = max(1, laundryInt(object["time"])
            ?? laundryInt(object["duration"])
            ?? laundryInt(object["dryTime"])
            ?? laundryInt(object["runTime"])
            ?? 30)
        let price = laundryInt(object["price"])
            ?? laundryInt(object["realPrice"])
            ?? laundryInt(object["activityPrice"])
            ?? 0
        let original = max(price, laundryInt(object["originalPrice"]) ?? price)
        let minTime = max(1, laundryInt(object["minTime"]) ?? laundryInt(object["minDryTime"]) ?? duration)
        let maxTime = max(minTime, laundryInt(object["maxTime"]) ?? laundryInt(object["maxDryTime"]) ?? duration)
        let step = max(1, laundryInt(object["stepTime"]) ?? laundryInt(object["timeStep"]) ?? 10)
        let unitPrice = laundryInt(object["unitPrice"]) ?? laundryInt(object["stepPrice"]) ?? 0
        return LaundryMode(
            id: id.isEmpty ? name : id,
            name: name.isEmpty ? "洗护模式" : name,
            durationMinutes: duration,
            priceCents: price,
            originalPriceCents: original,
            activityId: laundryText(object["activityId"]),
            isVariableDry: isVariableDry,
            minDryMinutes: minTime,
            maxDryMinutes: maxTime,
            stepMinutes: step,
            unitPriceCents: unitPrice,
            isFold: isFold,
            isCleanSelf: isCleanSelf,
            description: laundryText(object, keys: ["desc", "description", "remark"])
        )
    }

    private func parseOrderObject(_ object: [String: Any], deviceType: LaundryDeviceType,
                                  nowMillis: Int64, fallbackOrderId: String = "") -> LaundryOrder {
        var orderId = laundryText(object, keys: ["id", "orderId"])
        if orderId.isEmpty { orderId = fallbackOrderId }
        var orderNo = laundryText(object, keys: ["orderNo", "orderNumber"])
        if orderNo.isEmpty { orderNo = orderId }
        let status = LaundryOrderStatus.fromApiCode(laundryInt(object["status"]) ?? -1)
        let remainSec = parseRemainingSeconds(object)
        let createdAt = parseTimestampMillis(object, keys: ["createTime", "consumeTime", "orderTime"]) ?? nowMillis
        let paidAt = parseTimestampMillis(object, keys: ["payTime", "paidTime"])
        let finishedAt = parseTimestampMillis(object, keys: ["finishTime", "endTime"])
        let allConsume = laundryInt(object["allConsume"])
            ?? laundryInt(object["realPay"])
            ?? laundryInt(object["actualPay"])
            ?? laundryInt(object["price"])
            ?? 0
        let pendingAmount = laundryInt(object["pendingAmount"])
            ?? (status == .pendingPay ? allConsume : 0)
        let originalPrice = max(allConsume,
                                laundryInt(object["price"]) ?? laundryInt(object["orderAmount"]) ?? allConsume)
        let coupon = laundryInt(object["bonusAmount"])
            ?? laundryInt(object["couponAmount"])
            ?? laundryInt(object["discountAmount"])
            ?? 0
        let durationMin = max(1, laundryInt(object["duration"])
            ?? laundryInt(object["washTime"])
            ?? laundryInt(object["dryTime"])
            ?? 35)
        var deviceInfo = [laundryText(object, keys: ["location", "deviceLocation"]),
                          laundryText(object["deviceName"])]
            .filter { !$0.isEmpty }
        deviceInfo = Array(NSOrderedSet(array: deviceInfo)) as? [String] ?? deviceInfo
        var deviceInfoText = deviceInfo.joined(separator: " · ")
        if deviceInfoText.isEmpty {
            deviceInfoText = "\(deviceType.label) #\(laundryText(object, keys: ["deviceId", "deviceNo"]))"
        }
        var modeName = laundryText(object, keys: ["modeName", "washModeName", "mode"])
        if modeName.isEmpty { modeName = deviceType.modeFieldLabel }
        let deviceCode = laundryText(object, keys: ["deviceNo", "deviceCode"])
        return LaundryOrder(
            orderId: orderId,
            orderNo: orderNo,
            status: status,
            serviceProviderName: {
                let name = laundryText(object, keys: ["entName", "serviceProvider", "supplierName"])
                return name.isEmpty ? "智慧笑联" : name
            }(),
            deviceId: laundryText(object["deviceId"]),
            deviceCode: deviceCode.isEmpty ? laundryText(object["deviceId"]) : deviceCode,
            deviceInfo: deviceInfoText,
            deviceType: deviceType,
            phoneMasked: laundryText(object, keys: ["mobile", "phone"]),
            modeName: modeName,
            durationMinutes: durationMin,
            createdAtMillis: createdAt,
            paidAtMillis: paidAt,
            expectedFinishAtMillis: status == .running && remainSec > 0
                ? nowMillis + Int64(remainSec) * 1000 : nil,
            finishedAtMillis: finishedAt,
            originalPriceCents: originalPrice,
            couponDiscountCents: coupon,
            actualPayCents: allConsume,
            pendingAmountCents: pendingAmount,
            paymentMethod: laundryText(object, keys: ["payChannelName", "payTypeName"])
        )
    }

    private func parseRemainingSeconds(_ object: [String: Any]) -> Int {
        let raw = laundryInt(object["remainingTime"]) ?? laundryInt(object["remainTime"]) ?? 0
        guard raw > 0 else { return 0 }
        // 部分接口 remainingTime 单位为分钟，部分为秒；显式秒字段优先。
        if let seconds = laundryInt(object["remainingSeconds"]), seconds >= 0 {
            return seconds
        }
        return raw <= 240 ? raw * 60 : raw
    }

    private func parseMoneyToFen(_ object: [String: Any], key: String) -> Int64 {
        guard let raw = object[key], !(raw is NSNull) else { return 0 }
        if let number = raw as? NSNumber {
            let text = number.stringValue
            if text.contains(".") {
                return NSDecimalNumber(decimal: (Decimal(string: text) ?? 0) * 100).int64Value
            }
            return number.int64Value
        }
        if let text = raw as? String {
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { return 0 }
            if trimmed.contains(".") {
                return NSDecimalNumber(decimal: (Decimal(string: trimmed) ?? 0) * 100).int64Value
            }
            return Int64(trimmed) ?? 0
        }
        return 0
    }

    private func parseTimestampMillis(_ object: [String: Any], keys: [String]) -> Int64? {
        for key in keys {
            guard let raw = object[key], !(raw is NSNull) else { continue }
            if let number = raw as? NSNumber {
                let value = number.int64Value
                if value > 0 {
                    return value < 10_000_000_000 ? value * 1000 : value
                }
                continue
            }
            guard let text = raw as? String else { continue }
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            if let value = Int64(trimmed), value > 0 {
                return value < 10_000_000_000 ? value * 1000 : value
            }
            for pattern in ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm", "yyyy/MM/dd HH:mm:ss"] {
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "zh_CN")
                formatter.dateFormat = pattern
                if let date = formatter.date(from: trimmed) {
                    let millis = Int64(date.timeIntervalSince1970 * 1000)
                    if millis > 0 { return millis }
                }
            }
        }
        return nil
    }
}

// MARK: - JSON 取值小工具（本文件私有）

private func laundryText(_ value: Any?) -> String {
    guard let value, !(value is NSNull) else { return "" }
    let text = "\(value)".trimmingCharacters(in: .whitespacesAndNewlines)
    return text == "null" ? "" : text
}

private func laundryText(_ object: [String: Any], keys: [String]) -> String {
    for key in keys {
        let text = laundryText(object[key])
        if !text.isEmpty { return text }
    }
    return ""
}

private func laundryInt(_ value: Any?) -> Int? {
    if let number = value as? NSNumber { return number.intValue }
    if let text = value as? String { return Int(text) }
    return nil
}

private func laundryLong(_ value: Any?) -> Int64? {
    if let number = value as? NSNumber { return number.int64Value }
    if let text = value as? String { return Int64(text) }
    return nil
}

private func laundryBool(_ value: Any?, default defaultValue: Bool) -> Bool {
    guard let value, !(value is NSNull) else { return defaultValue }
    if let bool = value as? Bool { return bool }
    if let number = value as? NSNumber { return number.intValue != 0 }
    if let text = value as? String { return text.lowercased() == "true" || text == "1" }
    return defaultValue
}

private func laundryMessage(_ object: [String: Any], fallback: String) -> String {
    let text = laundryText(object, keys: ["message", "msg", "errorMsg", "errorMessage"])
    return text.isEmpty ? fallback : text
}

/// 数字型 ID 以数字发送，非数字保持字符串（与原版 toLongOrNull 行为一致）。
private func laundryIdValue(_ id: String) -> Any {
    if let number = Int64(id) { return number }
    return id
}
