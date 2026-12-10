import Foundation

// 移植自 Android 原项目（MIT）data/parcel/NotificationParser.kt，正则与规则逐条对照。
// iOS 差异：iOS 无通知监听、也拿不到短信，入口改为「用户粘贴取件短信/通知文本解析」
// + 手动添加（见 ParcelView）。原 parseNotification 的 packageName 参数（按通知来源
// 包名推断驿站/承运商）在 iOS 无对应物，已去掉相应分支；其余拦截与提取规则不变。

/// 物流轨迹 / 取件文案解析结果（对照原 ParsedParcel）。
struct ParsedParcel: Equatable {
    var pickupCode: String?
    var station: String?
    var trackingNo: String?
    var trackingTail: String?
    var carrier: String?
    var status: ParcelStatus
    var latestTrace: String?

    init(
        pickupCode: String? = nil,
        station: String? = nil,
        trackingNo: String? = nil,
        trackingTail: String? = nil,
        carrier: String? = nil,
        status: ParcelStatus? = nil,
        latestTrace: String? = nil
    ) {
        self.pickupCode = pickupCode
        self.station = station
        self.trackingNo = trackingNo
        self.trackingTail = trackingTail
        self.carrier = carrier
        self.status = status ?? (pickupCode != nil ? .pendingPickup : .inTransit)
        self.latestTrace = latestTrace
    }

    /// 转为可入库的包裹记录。粘贴解析在 iOS 记为 manual 来源，
    /// 因此在合并时取件码/驿站享有与原「通知/驿站源」相同的最高优先级。
    func toRecord(source: ParcelSource = .manual, now: Date = Date()) -> ParcelRecord {
        ParcelRecord(
            trackingNo: trackingNo,
            trackingTail: trackingTail,
            pickupCode: pickupCode,
            station: station,
            carrier: carrier,
            status: status,
            sources: [source],
            latestTrace: latestTrace,
            updatedAt: now,
            pickupSource : (pickupCode != nil || station != nil) ? source : nil
        )
    }
}

/// 校园快递取件文案规则解析引擎。
/// 覆盖菜鸟驿站、丰巢、兔喜生活、妈妈驿站、多多驿站、京东、顺丰等；
/// 严格过滤纯数字验证码、银行账单、金额、手机号与营业时间等误报。
enum ParcelParser {
    private static let maxTextLength = 1000

    // 明确的验证码 / 账号安全验证短信特征（命中且无取件码时直接拦截）
    private static let otpNoisePattern =
    #"(?:(?:登录|注册|绑定|解绑|找回|修改|重置|动态|安全|身份|手机|短信|支付|交易)\s*(?:验证码|校验码|动态码|随机码|口令))|"#
    + #"(?:(?:验证码|校验码|动态码|随机码)[^，。！？,!；;\n]{0,24}(?:请勿|切勿|勿向|分钟内|秒内|有效|本人操作))|"#
    + #"(?:(?:请勿|切勿)[^，。！？,!；;\n]{0,12}(?:验证码|校验码|动态码))"#

    // 银行 / 支付 / 账单 / 营销噪音（无明确取件标签时直接拦截）
    private static let financialNoisePattern =
    #"储蓄卡|信用卡|借记卡|银行|账户余额|可用余额|支出|收入|消费人民币|转账|还款|账单|花呗|白条|中奖|退订回"#

    private static let expressContextPattern =
    #"快递|快件|包裹|运单|单号|驿站|快递柜|丰巢|智能柜|自提柜|自提点|代收点|快递超市|"#
    + #"菜鸟|兔喜|妈妈驿站|多多买菜|多多驿站|顺丰|京东快递|京东物流|圆通|中通|申通|韵达|极兔|邮政|EMS|德邦|丹鸟|派送|签收"#

    private static let urlPattern = #"https?://\S+"#
    private static let timeRangePattern = #"\b\d{1,2}:\d{2}(?:\s*[-~至到]\s*\d{1,2}:\d{2})?\b"#
    private static let phoneNumberPattern =
    #"(?<!\d)(?:(?:\+?86[-\s]?)?1[3-9]\d{9}|0\d{2,3}-\d{7,8}|400-?\d{3}-?\d{4}|95\d{3,4})(?!\d)"#
    private static let amountPattern = #"\d+(?:\.\d{1,2})?\s*(?:元|块|RMB|rmb)"#

    // 带标准快递前缀的运单号（高置信度）
    private static let prefixedTrackingPattern =
    #"(?<![A-Za-z0-9])((?:SF|YT|ZT|ZTO|STO|YD|JT|JDVA|JDV|JDX|JD|DPK|EMS|KY)\s*\d{9,15}|E[A-Z]\d{9}CN)(?![A-Za-z0-9])"#

    // 显式标注「运单号/快递单号/单号」的单号（含 12~15 位纯数字运单）
    private static let labeledTrackingPattern =
    #"(?:运单号|快递单号|快件单号|包裹单号|单号)\s*(?:为|是)?[：:\s#【\[（(]*([A-Za-z]{0,4}\d{10,16})(?![A-Za-z0-9])"#

    // 快递公司上下文紧邻的 12~15 位纯数字单号（排除 11 位手机号）
    private static let contextNumericTrackingPattern =
    #"(?:包裹|快件|快递|圆通|中通|申通|韵达|极兔|邮政|德邦)[\s:：()（）\[\]]*(\d{12,15})(?!\d)"#

    // 运单后 4 位尾号（避免命中银行卡尾号，要求快递上下文）
    private static let tailAfterLabelPattern =
    #"(?:运单|快递|快件|包裹|单号)?\s*(?:尾号|后四位|后4位)\s*(?:为|是)?[：:\s（(【\[]*([A-Za-z0-9]{4})(?![A-Za-z0-9])"#

    // 显式标注「取件码/提货码/自提码/取货码/开箱码」
    private static let explicitPickupCodePattern =
    #"(?:取件|提货|自提|取货|开箱)(?:码|密码)\s*(?:为|是)?[：:\s【\[「（(]*"#
    + #"([A-Za-z0-9]{1,5}(?:-[A-Za-z0-9]{1,6}){1,3}|[A-Za-z]\d{2,8}|\d{4,8}[A-Za-z]?)"#
    + #"(?![A-Za-z0-9])"#

    // 「请凭 12-3-4567 前往...取件」或「凭A1-3092到...取」
    private static let credentialPickupCodePattern =
    #"凭\s*(?:取件码|提货码|自提码|取货码|开箱码)?[：:\s【\[「]*"#
    + #"([A-Za-z0-9]{1,5}(?:-[A-Za-z0-9]{1,6}){1,3}|[A-Za-z]\d{2,8}|\d{4,8})"#
    + #"(?=[\s】\]」)*(]*(?:前往|到|至|移步|取|领|开柜|开箱|自提))"#

    // 典型三段式驿站货架码（如 12-3-4567、A2-3-1048），仅在已命中驿站名时兜底提取
    private static let shelfThreeSegPattern =
    #"(?<![A-Za-z0-9:-])([A-Za-z0-9]{1,3}-\d{1,3}-\d{3,5})(?![A-Za-z0-9:-])"#

    // 方位动词 + 具体门店/楼栋驿站名
    private static let locationStationPattern =
    #"(?:已到达|已到|已存入|存入|已放入|放入|已投递至|投递至|送达至|送至|到达|前往|移步至|移步|位于|地址[：:]|到|至)\s*[【\[]?"#
    + #"([^，。！？,!\s；;（）()【】\[\]]{0,16}?"#
    + #"(?:菜鸟驿站|丰巢(?:智能)?(?:快递)?柜|丰巢自提柜|丰巢|兔喜(?:生活|快递超市|驿站)|"#
    + #"圆通妈妈驿站|妈妈驿站|多多买菜(?:代收点|驿站)?|拼多多驿站|多多驿站|"#
    + #"京东(?:快递)?(?:自提柜|快递柜|自提点|营业部|派)|顺丰(?:服务点|驿站|快递柜|自提柜)|"#
    + #"近邻宝(?:快递柜)?|快宝驿站|小兵驿站|智能(?:快递)?柜|快递柜|自提柜|快递超市|代收点|驿站))[】\]]?"#

    // 方括号内的具体驿站名
    private static let bracketStationPattern =
    #"[【\[]([^【】\[\]\s]{2,18}?(?:菜鸟驿站|丰巢(?:智能)?(?:快递)?柜|丰巢|兔喜(?:生活|快递超市|驿站)?|"#
    + #"妈妈驿站|多多买菜|多多驿站|拼多多驿站|京东(?:快递)?(?:自提柜|快递柜|自提点|派)?|"#
    + #"顺丰(?:服务点|驿站)|近邻宝|快宝驿站|小兵驿站|驿站|快递柜|自提柜))[】\]]"#

    private static let explicitPickupLabelPattern = #"(?:取件|提货|自提|取货|开箱)(?:码|密码)"#

    /// 解析用户粘贴的取件短信 / 通知文本（严格要求快递/驿站上下文，
    /// 杜绝聊天、验证码或账单误触发）。解析不出返回 nil。
    static func parse(text: String, title: String? = nil) -> ParsedParcel? {
        let rawBody = text.trimmingCharacters(in:.whitespacesAndNewlines)
        let rawTitle = title?.trimmingCharacters(in:.whitespacesAndNewlines) ?? ""
        guard !rawBody.isEmpty || !rawTitle.isEmpty else { return nil}

        let combined = (!rawTitle.isEmpty && !rawBody.hasPrefix(rawTitle))
        ? "\(rawTitle) \(rawBody)"
        : rawBody
        guard combined.count <= maxTextLength else { return nil}

        // 1. 纯数字 / 纯金额 / 纯手机号快速拦截（形如 12-3-4567 的纯货架码
        // 也需要至少搭配驿站/取件上下文才可判定为包裹）
        let compactNoSpace = combined.filter {!$0.isWhitespace}
        if compactNoSpace.allSatisfy({ $0.isNumber || $0 == "." || $0 == "-" || $0 == "+"}) {
            return nil
        }

        // 2. 拦截登录/安全/支付验证码短信
        let hasExplicitPickupLabel = contains(explicitPickupLabelPattern, in: combined)
        if contains(otpNoisePattern, in: combined), !hasExplicitPickupLabel {
            return nil
        }

        // 3. 拦截银行动账、消费账单与营销短信
        let hasExpressContext = contains(expressContextPattern, in: combined)
        if contains(financialNoisePattern, in: combined), !hasExplicitPickupLabel {
            return nil
        }

        // 4. 剥离 URL、时间段与金额，防止干扰单号/取件码正则
        var sanitized = replacing(urlPattern, in: combined, with: " ", caseInsensitive: true)
        sanitized = replacing(timeRangePattern, in: sanitized, with: " ")
        sanitized = replacing(amountPattern, in: sanitized, with: " ")

        // 先提取完整运单号（在剥离手机号之前先排除 11 位手机号干扰）
        let trackingNo = extractTrackingNo(sanitized: sanitized, hasExpressContext: hasExpressContext)

        // 再剥离手机号与已识别出的完整运单号，避免尾段被误抽成取件码
        var sanitizedForPickup = sanitized
        if let trackingNo {
            sanitizedForPickup = sanitizedForPickup.replacingOccurrences(
                of: trackingNo, with: " ", options:.caseInsensitive
            )
        }
        sanitizedForPickup = replacing(phoneNumberPattern, in: sanitizedForPickup, with: " ")

        let station = extractStation(sanitized: sanitized)
        let pickupCode = extractPickupCode(
            sanitized: sanitizedForPickup,
            hasStation: station != nil,
            trackingNo: trackingNo
        )

        // 若无快递上下文、取件标签或驿站特征，直接判为非快递文本
        guard hasExpressContext || hasExplicitPickupLabel || station != nil else { return nil}

        let carrier = extractCarrier(sanitized: sanitized, trackingNo: trackingNo, station: station)

        // 最终有效性校验：必须至少提取到「取件码」或「完整运单号」之一
        guard pickupCode != nil || trackingNo != nil else { return nil}

        let trackingTail: String?
        if let trackingNo {
            trackingTail = ParcelNormalizer.extractTrackingTail(trackingNo: trackingNo)
        } else {
            trackingTail = extractTrackingTail(sanitized: sanitizedForPickup, pickupCode: pickupCode)
        }

        // 仅有取件码时，需同时具备驿站、快递公司或明确取件语境之一
        if pickupCode != nil, trackingNo == nil, station == nil, carrier == nil, !hasExplicitPickupLabel {
            return nil
        }

        let status = resolveStatus(text: combined, pickupCode: pickupCode)
        let finalStation = station ?? inferFallbackStation(combined: combined, carrier: carrier, pickupCode: pickupCode)

        return ParsedParcel(
            pickupCode: pickupCode,
            station: finalStation,
            trackingNo: trackingNo,
            trackingTail: trackingTail,
            carrier: carrier,
            status: status,
            latestTrace : rawBody.isEmpty ? nil : rawBody
        )
    }

    // MARK: - 提取子规则

    private static func extractTrackingNo(sanitized: String, hasExpressContext: Bool) -> String? {
        // 1. 标准字母前缀运单号（SF / YT / ZT / JD / JT / STO / YD / EMS / DPK）
        if hasExpressContext,
        let matched = firstGroup(prefixedTrackingPattern, in: sanitized, caseInsensitive: true),
        let norm = ParcelNormalizer.normalizeTrackingNo(matched) {
            return norm
        }
        // 2. 显式标注「运单号 / 单号」
        if let matched = firstGroup(labeledTrackingPattern, in: sanitized),
        !isLikelyMobilePhone(matched),
        let norm = ParcelNormalizer.normalizeTrackingNo(matched) {
            return norm
        }
        // 3. 快递公司名称紧邻的 12~15 位纯数字单号
        if hasExpressContext,
        let matched = firstGroup(contextNumericTrackingPattern, in: sanitized),
        !isLikelyMobilePhone(matched) {
            return ParcelNormalizer.normalizeTrackingNo(matched)
        }
        return nil
    }

    private static func extractPickupCode(sanitized: String, hasStation: Bool, trackingNo: String?) -> String? {
        for pattern in [explicitPickupCodePattern, credentialPickupCodePattern] {
            if let raw = firstGroup(pattern, in: sanitized) {
                let code = ParcelNormalizer.normalizePickupCode(raw)
                if isValidPickupCodeCandidate(code, trackingNo: trackingNo) { return code}
            }
        }
        if hasStation, let raw = firstGroup(shelfThreeSegPattern, in: sanitized) {
            let code = ParcelNormalizer.normalizePickupCode(raw)
            if isValidPickupCodeCandidate(code, trackingNo: trackingNo) { return code}
        }
        return nil
    }

    private static func isValidPickupCodeCandidate(_ code: String?, trackingNo: String?) -> Bool {
        guard let code, !code.isEmpty else { return false}
        guard code.contains(where: { $0.isNumber}) else { return false}
        if let trackingNo, code.caseInsensitiveCompare(trackingNo) == .orderedSame { return false}
        // 拦截 11 位手机号或超长纯数字串（快递柜纯数字取件码最长 8 位）
        if code.allSatisfy({ $0.isNumber}), code.count < 4 || code.count > 8 { return false}
        return true
    }

    private static func extractStation(sanitized: String) -> String? {
        var candidates: [String] = []
        // 1. 方位词后的具体门店/楼栋驿站名（如「已到南区商业街菜鸟驿站」）
        for raw in allGroups(locationStationPattern, in: sanitized) {
            if let cleaned = cleanStationCandidate(raw) { candidates.append(cleaned)}
        }
        // 2. 括号中的驿站名（如「」）
        for raw in allGroups(bracketStationPattern, in: sanitized) {
            if let cleaned = cleanStationCandidate(raw) { candidates.append(cleaned)}
        }
        if !candidates.isEmpty {
            // 优先选择信息量更丰富（带校区/楼栋前缀）的具体驿站名
            return candidates.max { scoreStationSpecificity($0) < scoreStationSpecificity($1)}
        }
        // 3. 关键字兜底
        switch true {
        case sanitized.contains("菜鸟驿站"): return "菜鸟驿站"
        case sanitized.contains("丰巢"): return "丰巢快递柜"
        case sanitized.contains("兔喜快递超市"): return "兔喜快递超市"
        case sanitized.contains("兔喜"): return "兔喜生活"
        case sanitized.contains("妈妈驿站"): return "妈妈驿站"
        case sanitized.contains("多多买菜") || sanitized.contains("多多驿站") || sanitized.contains("拼多多驿站"):
            return "多多驿站"
        case sanitized.contains("京东自提柜") || sanitized.contains("京东快递柜"): return "京东自提柜"
        case sanitized.contains("京东派") || sanitized.contains("京东自提"): return "京东快递自提点"
        case sanitized.contains("顺丰服务点") || sanitized.contains("顺丰驿站"): return "顺丰服务点"
        case sanitized.contains("近邻宝"): return "近邻宝快递柜"
        case sanitized.contains("快宝驿站"): return "快宝驿站"
        default: return nil
        }
    }

    private static func inferFallbackStation(combined: String, carrier: String?, pickupCode: String?) -> String? {
        guard pickupCode != nil else { return nil}
        switch true {
        case combined.contains("菜鸟"): return "菜鸟驿站"
        case combined.contains("拼多多"): return "多多驿站"
        case carrier == "京东快递": return "京东快递自提点"
        case carrier == "顺丰速运": return "顺丰服务点"
        default: return nil
        }
    }

    private static func cleanStationCandidate(_ raw: String) -> String? {
        var cleaned = raw.trimmingCharacters(in:.whitespaces)
        .trimmingCharacters(in: CharacterSet(charactersIn: "【】[]()（）：:,，。"))
        for prefix in ["您的包裹", "您的快件", "您的快递", "你的包裹", "你的快件", "包裹", "快件", "快递"] {
            if cleaned.hasPrefix(prefix), cleaned.count > prefix.count + 1 {
                cleaned = String(cleaned.dropFirst(prefix.count))
            }
        }
        // 内部仍含动作词时截取动作词之后的部分
        let verbPattern = #"(?:已到达|已到|已存入|存入|已放入|放入|到达|前往)"#
        if let regex = try? NSRegularExpression(pattern: verbPattern) {
            let range = NSRange(cleaned.startIndex..., in: cleaned)
            if let last = regex.matches(in: cleaned, range: range).last,
            let verbRange = Range(last.range, in: cleaned),
            verbRange.upperBound < cleaned.endIndex {
                cleaned = String(cleaned[verbRange.upperBound...])
            }
        }
        return (2...24).contains(cleaned.count) ? cleaned : nil
    }

    private static func scoreStationSpecificity(_ station: String) -> Int {
        let genericBrands: Set<String> = [
            "菜鸟驿站", "菜鸟", "丰巢", "丰巢快递柜", "丰巢智能柜",
            "兔喜", "兔喜生活", "兔喜驿站", "兔喜快递超市",
            "妈妈驿站", "圆通妈妈驿站", "多多买菜", "多多驿站", "拼多多驿站",
            "京东快递", "京东自提柜", "顺丰服务点", "驿站", "快递柜", "自提柜", "代收点",
        ]
        return genericBrands.contains(station) ? station.count : station.count + 20
    }

    private static func extractTrackingTail(sanitized: String, pickupCode: String?) -> String? {
        for raw in allGroups(tailAfterLabelPattern, in: sanitized) {
            let candidate = raw.uppercased()
            if pickupCode == nil || pickupCode!.caseInsensitiveCompare(candidate) != .orderedSame {
                return candidate
            }
        }
        return nil
    }

    private static func extractCarrier(sanitized: String, trackingNo: String?, station: String?) -> String? {
        // 1. 正文显式快递品牌（顺丰快件存入丰巢柜，快递公司仍为顺丰速运）
        if let carrier = ParcelCarrierRegistry.matchFromText(sanitized) { return carrier}
        // 2. 运单号标准前缀推断
        if let trackingNo, let carrier = ParcelCarrierRegistry.matchFromTrackingPrefix(trackingNo) {
            return carrier
        }
        // 3. 专属京东标识（原包名推断分支在 iOS 无对应物，已去掉）
        if sanitized.contains("【京东】"), station?.contains("京东") == true {
            return "京东快递"
        }
        return nil
    }

    private static func resolveStatus(text: String, pickupCode: String?) -> ParcelStatus {
        if contains(#"已取件|已取出|已签收|签收成功"#, in: text), pickupCode == nil {
            return.pickedUp
        }
        if pickupCode != nil || contains(#"待取件|请及时取件|尽快取件|凭.*?取"#, in: text) {
            return.pendingPickup
        }
        return.inTransit
    }

    private static func isLikelyMobilePhone(_ digits: String) -> Bool {
        guard digits.count == 11, digits.hasPrefix("1") else { return false}
        let second = digits[digits.index(after: digits.startIndex)]
        return ("3"..."9").contains(second)
    }

    // MARK: - NSRegularExpression 辅助

    private static func regex(_ pattern: String, caseInsensitive: Bool = false) -> NSRegularExpression? {
        try? NSRegularExpression(pattern : pattern, options : caseInsensitive ? [.caseInsensitive] : [])
    }

    private static func contains(_ pattern: String, in text: String) -> Bool {
        guard let regex = regex(pattern) else { return false}
        return regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static func replacing(
        _ pattern: String,
        in text: String,
        with template: String,
        caseInsensitive: Bool = false
    ) -> String {
        guard let regex = regex(pattern, caseInsensitive: caseInsensitive) else { return text}
        return regex.stringByReplacingMatches(
            in: text,
            range: NSRange(text.startIndex..., in: text),
            withTemplate: template
        )
    }

    private static func firstGroup(
        _ pattern: String,
        in text: String,
        caseInsensitive: Bool = false
    ) -> String? {
        allGroups(pattern, in: text, caseInsensitive: caseInsensitive).first
    }

    private static func allGroups(
        _ pattern: String,
        in text: String,
        caseInsensitive: Bool = false
    ) -> [String] {
        guard let regex = regex(pattern, caseInsensitive: caseInsensitive) else { return []}
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            guard match.numberOfRanges > 1,
            let groupRange = Range(match.range(at: 1), in: text) else { return nil}
            return String(text[groupRange])
        }
    }
}
