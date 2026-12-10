import Foundation

// 移植自 Android 原项目（MIT）data/parcel/ParcelModels.kt。
// iOS 差异：updatedAt/markedAt 由毫秒时间戳改为 Date；账号凭据不在 iOS 版保存
// （电商登录只在 WKWebView 内完成，会话由系统 WebsiteDataStore 持有），故不移植
// ParcelAccount 的加密手机号字段与后台定时刷新 ParcelRefreshTime。

/// 包裹三态流转状态机：inTransit -> pendingPickup -> pickedUp。
enum ParcelStatus: String, Codable, CaseIterable {
    case inTransit
    case pendingPickup
    case pickedUp

    var stage: Int {
        switch self {
        case .inTransit: return 0
        case .pendingPickup: return 1
        case .pickedUp: return 2
        }
    }

    var label: String {
        switch self {
        case .inTransit: return "运输中"
        case .pendingPickup: return "待取件"
        case .pickedUp: return "已取件"
        }
    }
}

/// 细分物流阶段（用于展示及状态推进判断）。
enum DeliveryStage: String, Codable {
    case unshipped
    case shipped
    case inTransit
    case delivering
    case arrivedStation
    case signed

    var rank: Int {
        switch self {
        case .unshipped: return 0
        case .shipped: return 1
        case .inTransit: return 2
        case .delivering: return 3
        case .arrivedStation: return 4
        case .signed: return 5
        }
    }

    var label: String {
        switch self {
        case .unshipped: return "未发货"
        case .shipped: return "已发货"
        case .inTransit: return "运输中"
        case .delivering: return "派送中"
        case .arrivedStation: return "待取件"
        case .signed: return "已签收"
        }
    }
}

/// 包裹数据来源。notification/clipboard/xiaomi 在 iOS 无对应自动来源
/// （无通知监听、无小米智能助理），仅为与原模型对齐保留枚举值；
/// iOS 实际产生的是 manual（粘贴解析与手动添加均记为 manual，见 ParcelParser）。
enum ParcelSource: String, Codable, CaseIterable {
    case notification
    case clipboard
    case xiaomi
    case taobao
    case jd
    case pdd
    case manual

    var label: String {
        switch self {
        case .notification: return "通知"
        case .clipboard: return "剪贴板"
        case .xiaomi: return "小米快递"
        case .taobao: return "淘宝"
        case .jd: return "京东"
        case .pdd: return "拼多多"
        case .manual: return "手动"
        }
    }
}

/// 统一包裹记录模型。所有字段仅在设备本地持久化，不上传任何服务器。
struct ParcelRecord: Identifiable, Codable, Equatable {
    var id: String = UUID().uuidString
    var trackingNo: String?
    var trackingTail: String?
    var pickupCode: String?
    var station: String?
    var title: String?
    var carrier: String?
    var status: ParcelStatus = .inTransit
    var sources: Set<ParcelSource> = []
    var latestTrace: String?
    var etaText: String?
    var updatedAt: Date = Date()
    var manualPickedUp: Bool = false
    /// 记录当前 title 所属来源，用于维持「用户备注 > 电商商品名 > 快递默认文案」优先级。
    var titleSource: ParcelSource?
    /// 记录当前 pickupCode / station 所属来源，用于维持「通知/驿站源 > 电商源」优先级。
    var pickupSource: ParcelSource?
    var deliveryStage: DeliveryStage?
    /// 电商平台商品封面缩略图 URL（仅本地缓存展示）。
    var imageURL: String?
    /// 确定性电商平台订单标识（如 tb_order_<id>），用于跨源去重。
    var platformOrderId: String?

    /// 列表展示标题：商品名/备注优先，否则驿站名，再否则承运商 + 尾号。
    var displayTitle: String {
        if let title, !title.isEmpty { return title}
        if let station, !station.isEmpty { return station}
        if let carrier, let trackingTail { return "\(carrier) · 尾号\(trackingTail)"}
        if let carrier { return carrier}
        if let trackingTail { return "包裹 · 尾号\(trackingTail)"}
        return "包裹"
    }
}

/// 手动已取件锁定标记：防止重复导入旧数据时把已取包裹回滚为待取件。
struct ManualPickupMark: Codable, Equatable {
    var recordId: String
    var trackingNo: String?
    var normalizedStation: String?
    var pickupCode: String?
    var markedAt: Date = Date()
    var platformOrderId: String?
}

enum SyncOutcome: String, Codable {
    case success
    case partial
    case needLogin
    case failure
}

/// 集中身份码支持的平台（与原 IdentityPlatform 一致，顺序即默认展示顺序）。
/// 网页 URL 取自原 ui/parcel/IdentityCodeSheet.kt 的常量，
/// 登录页 URL 取自原 data/parcel/WebSessionProviders.kt 的 EcommerceSessionPlatform。
enum IdentityPlatform: String, Codable, CaseIterable, Identifiable {
    case pdd
    case taobao
    case jd
    case cainiao

    var id: String { rawValue}

    var label: String {
        switch self {
        case .pdd: return "拼多多取件码"
        case .taobao: return "淘宝身份码"
        case .jd: return "京东快递"
        case .cainiao: return "菜鸟裹裹"
        }
    }

    var shortLabel: String {
        switch self {
        case .pdd: return "拼多多"
        case .taobao: return "淘宝"
        case .jd: return "京东"
        case .cainiao: return "菜鸟"
        }
    }

    var systemImage: String {
        switch self {
        case .pdd: return "bag"
        case .taobao: return "cart"
        case .jd: return "shippingbox"
        case .cainiao: return "qrcode"
        }
    }

    /// 身份码/取件码网页（原 IdentityCodeSheet 常量）。
    var identityURL: URL {
        switch self {
        case .pdd:
            return URL(string: "https://mobile.yangkeduo.com/mdkd/identificationCode")!
        case .taobao:
            return URL(string: "https://market.m.taobao.com/app/cn-yz/multi-activity/authCode.html")!
        case .jd:
            return URL(string: "https://convenient-h5.jd.com/identityCode?channel=xueshengjirukou")!
        case .cainiao:
            return URL(string: "https://market.m.taobao.com/app/cn-yz/multi-activity/authCode.html?bizEntry=ALIPAY_GUOGUO")!
        }
    }

    /// 待取包裹/订单网页（原 IdentityCodeSheet 常量；淘宝/菜鸟无独立待取页，用登录后首页）。
    var packagesURL: URL {
        switch self {
        case .pdd:
            return URL(string: "https://mobile.yangkeduo.com/mdkd/package")!
        case .jd:
            return URL(string: "https://o.m.jd.com/list?orderType=waitReceipt&orderListType=waitReceipt")!
        case .taobao, .cainiao:
            return URL(string: "https://main.m.taobao.com/mytaobao/index.html")!
        }
    }

    /// 登录页（原 WebSessionProviders 的 loginUrl；菜鸟与淘宝共用淘宝会话）。
    var loginURL: URL {
        switch self {
        case .pdd:
            return URL(string: "https://mobile.yangkeduo.com/personal.html")!
        case .jd:
            return URL(string: "https://home.m.jd.com/myJd/newhome.action")!
        case .taobao, .cainiao:
            return URL(string: "https://main.m.taobao.com/mytaobao/index.html")!
        }
    }
}

/// 身份码面板偏好设置（对照原 IdentityCodePrefs，保留排序/显隐字段）。
struct IdentityCodePrefs: Codable, Equatable {
    var orderedIds: [String] = IdentityPlatform.allCases.map(\.id)
    var hiddenIds: Set<String> = []
    var autoBrighten: Bool = true

    func orderedPlatforms() -> [IdentityPlatform] {
        var seen = Set<IdentityPlatform>()
        var saved: [IdentityPlatform] = []
        for id in orderedIds {
            if let platform = IdentityPlatform(rawValue: id), seen.insert(platform).inserted {
                saved.append(platform)
            }
        }
        let missing = IdentityPlatform.allCases.filter {!seen.contains($0)}
        return saved + missing
    }

    func visiblePlatforms() -> [IdentityPlatform] {
        let visible = orderedPlatforms().filter {!hiddenIds.contains($0.id)}
        return visible.isEmpty ? [.pdd] : visible
    }
}

// MARK: - 标准化（对照原 ParcelNormalizer / ParcelCarrierRegistry）

enum ParcelNormalizer {
    private static let jdSubParcelSuffixRegex = try! NSRegularExpression(
        pattern: #"^(JD[A-Z0-9]{8,20})-(?:\d+-?){1,3}$"#
    )

    private static func removingWhitespace(_ text: String) -> String {
        text.filter {!$0.isWhitespace}
    }

    /// 标准化运单号：去空白、转大写、剥离京东子母件分包后缀（如 -1-1）；空/过短返回 nil。
    static func normalizeTrackingNo(_ raw: String?) -> String? {
        guard let raw, !raw.trimmingCharacters(in:.whitespaces).isEmpty else { return nil}
        var cleaned = removingWhitespace(raw).uppercased()
        cleaned = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: "-:：#,，.。"))
        let range = NSRange(cleaned.startIndex..., in: cleaned)
        if let match = jdSubParcelSuffixRegex.firstMatch(in: cleaned, range: range),
        let groupRange = Range(match.range(at: 1), in: cleaned) {
            cleaned = String(cleaned[groupRange])
        }
        guard cleaned.count >= 6, cleaned.contains(where: { $0.isNumber}) else { return nil}
        return cleaned
    }

    /// 提取运单后 4 位尾号（优先从完整运单号截取，否则使用显式提供的尾号）。
    static func extractTrackingTail(trackingNo: String?, explicitTail: String? = nil) -> String? {
        if let normNo = normalizeTrackingNo(trackingNo), normNo.count >= 4 {
            return String(normNo.suffix(4))
        }
        guard let explicitTail, !explicitTail.trimmingCharacters(in:.whitespaces).isEmpty else { return nil}
        let cleanedTail = removingWhitespace(explicitTail).uppercased()
        let tail = String(cleanedTail.suffix(4))
        guard tail.count == 4, tail.allSatisfy({ $0.isLetter || $0.isNumber}) else { return nil}
        return tail
    }

    /// 标准化取件码：去空格、统一大写、统一连字符。
    static func normalizePickupCode(_ raw: String?) -> String? {
        guard let raw, !raw.trimmingCharacters(in:.whitespaces).isEmpty else { return nil}
        let cleaned = removingWhitespace(raw)
        .replacingOccurrences(of: "—", with: "-")
        .replacingOccurrences(of: "－", with: "-")
        .replacingOccurrences(of: "~", with: "-")
        .uppercased()
        return cleaned.isEmpty ? nil : cleaned
    }

    /// 标准化驿站名：去空白、统一括号、应用别名映射、统一品牌后缀写法，
    /// 但保留校区/楼栋前缀（「南区菜鸟驿站」与「北区菜鸟驿站」不混同）。
    static func normalizeStation(_ raw: String?, aliases: [String: String] = [:]) -> String? {
        guard let raw, !raw.trimmingCharacters(in:.whitespaces).isEmpty else { return nil}
        let fullwidthParens: [Character: Character] = ["（": "(", "）": ")", "【": "[", "】": "]"]
        var compact = ""
        for ch in raw where !ch.isWhitespace {
            compact.append(fullwidthParens[ch] ?? ch)
        }
        compact = compact.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard !compact.isEmpty else { return nil}
        if let mapped = aliases[compact], !mapped.trimmingCharacters(in:.whitespaces).isEmpty {
            return canonicalizeStationBrand(removingWhitespace(mapped))
        }
        return canonicalizeStationBrand(compact)
    }

    private static func canonicalizeStationBrand(_ name: String) -> String {
        let rules: [(pattern: String, replacement: String)] = [
            (#"(?:丰巢智能快递柜|丰巢智能柜|丰巢快递柜|丰巢自提柜|丰巢柜|丰巢)$"#, "丰巢快递柜"),
            (#"(?:菜鸟驿站|菜鸟)$"#, "菜鸟驿站"),
            (#"(?:兔喜快递超市|兔喜生活|兔喜驿站|兔喜)$"#, "兔喜生活"),
            (#"(?:圆通妈妈驿站|妈妈驿站)$"#, "妈妈驿站"),
            (#"(?:多多买菜代收点|多多买菜驿站|多多买菜|拼多多驿站|多多驿站)$"#, "多多驿站"),
            (#"(?:京东快递自提柜|京东快递柜|京东自提柜)$"#, "京东自提柜"),
            (#"(?:京东快递自提点|京东快递营业部|京东自提点|京东派)$"#, "京东快递自提点"),
            (#"(?:顺丰自助柜|顺丰快递柜|顺丰服务点|顺丰驿站)$"#, "顺丰服务点"),
        ]
        for rule in rules {
            guard let regex = try? NSRegularExpression(pattern: rule.pattern) else { continue}
            let range = NSRange(name.startIndex..., in: name)
            if regex.firstMatch(in: name, range: range) != nil {
                return regex.stringByReplacingMatches(in: name, range: range, withTemplate: rule.replacement)
            }
        }
        return name
    }

    /// 标准化商品封面图 URL：补全协议相对链接与京东 jfs/ 相对路径，仅保留 HTTP(S)。
    static func normalizeImageURL(_ raw: String?) -> String? {
        guard let raw else { return nil}
        let trimmed = raw.trimmingCharacters(in:.whitespaces)
        guard !trimmed.isEmpty else { return nil}
        let lower = trimmed.lowercased()
        let resolved: String
        if lower.hasPrefix("https://") {
            resolved = trimmed
        } else if lower.hasPrefix("http://") {
            resolved = "https://" + trimmed.dropFirst(7)
        } else if trimmed.hasPrefix("//") {
            resolved = "https:" + trimmed
        } else if trimmed.hasPrefix("jfs/") {
            resolved = "https://img10.360buyimg.com/n2/" + trimmed
        } else if trimmed.hasPrefix("/jfs/") {
            resolved = "https://img10.360buyimg.com/n2" + trimmed
        } else {
            return nil
        }
        guard (12...1024).contains(resolved.count),
        !resolved.contains(where: { $0.isWhitespace}) else { return nil}
        return resolved
    }

    /// 标准化快递公司名称，便于跨源比对。
    static func normalizeCarrier(_ raw: String?) -> String? {
        guard let raw, !raw.trimmingCharacters(in:.whitespaces).isEmpty else { return nil}
        let text = removingWhitespace(raw)
        return ParcelCarrierRegistry.normalizeName(text) ?? text
    }
}

enum ParcelCarrierRegistry {
    private struct Spec {
        let canonicalName: String
        var normalizeKeywords: [String] = []
        var shortCodes: [String] = []
        var textKeywords: [String]?
        var textIgnoreCaseKeywords: [String] = []
        var trackingPrefixes: [String] = []

        var effectiveTextKeywords: [String] { textKeywords ?? normalizeKeywords}
    }

    private static let specs: [Spec] = [
        Spec(canonicalName: "顺丰速运", normalizeKeywords: ["顺丰"], shortCodes: ["SF"], trackingPrefixes: ["SF"]),
        Spec(
            canonicalName: "京东快递",
            normalizeKeywords: ["京东"],
            shortCodes: ["JD"],
            textKeywords: ["京东快递", "京东快件", "京东物流"],
            trackingPrefixes: ["JD"]
        ),
        Spec(canonicalName: "圆通速递", normalizeKeywords: ["圆通"], shortCodes: ["YT"], trackingPrefixes: ["YT"]),
        Spec(canonicalName: "中通快递", normalizeKeywords: ["中通"], shortCodes: ["ZT", "ZTO"], trackingPrefixes: ["ZT"]),
        Spec(canonicalName: "申通快递", normalizeKeywords: ["申通"], shortCodes: ["STO"], trackingPrefixes: ["STO"]),
        Spec(canonicalName: "韵达快递", normalizeKeywords: ["韵达"], shortCodes: ["YD"], trackingPrefixes: ["YD"]),
        Spec(canonicalName: "极兔速递", normalizeKeywords: ["极兔"], shortCodes: ["JT"], trackingPrefixes: ["JT"]),
        Spec(
            canonicalName: "邮政快递",
            normalizeKeywords: ["邮政"],
            shortCodes: ["EMS"],
            textKeywords: ["邮政"],
            textIgnoreCaseKeywords: ["EMS"],
            trackingPrefixes: ["EMS"]
        ),
        Spec(canonicalName: "德邦快递", normalizeKeywords: ["德邦"], shortCodes: ["DPK"], trackingPrefixes: ["DPK"]),
        Spec(canonicalName: "丹鸟物流", normalizeKeywords: ["丹鸟"]),
        Spec(canonicalName: "跨越速运", trackingPrefixes: ["KY"]),
    ]

    static func normalizeName(_ compactText: String) -> String? {
        specs.first { spec in
            spec.normalizeKeywords.contains { compactText.contains($0)}
            || spec.shortCodes.contains { compactText.caseInsensitiveCompare($0) == .orderedSame}
        }?.canonicalName
    }

    static func matchFromText(_ sanitized: String) -> String? {
        specs.first { spec in
            spec.effectiveTextKeywords.contains { sanitized.contains($0)}
            || spec.textIgnoreCaseKeywords.contains {
                sanitized.range(of: $0, options:.caseInsensitive) != nil
            }
        }?.canonicalName
    }

    static func matchFromTrackingPrefix(_ trackingNo: String) -> String? {
        if let spec = specs.first(where: { spec in
                spec.trackingPrefixes.contains { trackingNo.hasPrefix($0)}
        }) {
            return spec.canonicalName
        }
        if trackingNo.hasPrefix("E"), trackingNo.hasSuffix("CN") { return "邮政快递"}
        return nil
    }
}

/// 收货地址行不是物流轨迹（对照原 isAddressHintLine）。
func isAddressHintLine(_ text: String?) -> Bool {
    let clean = text?.trimmingCharacters(in:.whitespaces) ?? ""
    return clean.hasPrefix("收货地址") || clean.hasPrefix("送货地址") || clean.hasPrefix("配送地址")
}
