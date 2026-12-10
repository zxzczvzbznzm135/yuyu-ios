import Foundation

// 移植自 Android 原项目（MIT）data/parcel/ParcelMerger.kt（合并去重核心规则）
// 与 ParcelStore.kt（本地持久化）。
// iOS 差异：
// - 持久化为 Documents/parcels.json 单文件（原为 DataStore + Keystore 加密；
// iOS 文件位于 App 沙盒并受系统 Data Protection 保护，未再做应用层加密）。
// - 不移植小米/电商后台自动同步及其专属的跨源轨迹对账
// （reconcileTracklessEcommerceWithXiaomi）与账号/凭据存储；
// 三层匹配、字段优先级、手动已取锁定均保留。

/// 三层去重与字段融合引擎（对照原 ParcelMerger）：
/// 1. 一级匹配：标准化 trackingNo 完全一致；同平台订单号 platformOrderId 一致。
/// 2. 二级匹配：一侧有完整运单号、另一侧仅有后 4 位尾号，14 天窗口内同尾号融合。
/// 3. 三级匹配：双方均无完整单号，按「标准化驿站名 + 取件码 + 7 天窗口」判定同一包裹。
enum ParcelMerger {
    static let tier2Window: TimeInterval = 14 * 24 * 3600
    static let tier3Window: TimeInterval = 7 * 24 * 3600

    private static let ecommerceSources: Set<ParcelSource> = [.taobao, .jd, .pdd]
    private static let stationSources: Set<ParcelSource> = [.notification, .clipboard, .manual]

    private static let genericTitles: Set<String> = [
        "快递", "快件", "包裹", "快递包裹", "我的包裹", "待取件", "待取包裹",
        "普快", "特快", "标快", "标准快递", "电商标快", "陆运件", "生鲜件",
        "顺丰速运", "顺丰快件", "京东快递", "京东快件", "圆通速递", "圆通快件", "圆通包裹",
        "中通快递", "中通包裹", "申通快递", "申通包裹", "韵达快递", "韵达包裹",
        "极兔速递", "极兔包裹", "邮政快递", "德邦快递", "菜鸟驿站", "丰巢快递柜",
    ]

    private static let genericTraceLabels: Set<String> = [
        "等待收货", "待收货", "运输中", "派送中", "派件中", "配送中", "已发货", "待发货",
        "等待发货", "正在出库", "等待出库", "配货中", "待取件", "包裹正在等待揽收",
        "卖家已发货", "您的订单已提交", "您的订单已完成支付", "买家已付款",
    ]

    /// 将一批新记录合并至现有列表，返回去重融合后的列表（按更新时间倒序）。
    static func mergeAll(
        existing: [ParcelRecord],
        incoming: [ParcelRecord],
        stationAliases: [String: String] = [:],
        manualPickups: [ManualPickupMark] = []
    ) -> [ParcelRecord] {
        let aliases = buildNormalizedAliasMap(stationAliases)
        var working: [ParcelRecord] = []
        for record in existing {
            upsert(into: &working, record, aliases: aliases, manualPickups: manualPickups)
        }
        for record in incoming {
            upsert(into: &working, record, aliases: aliases, manualPickups: manualPickups)
        }
        return working.sorted {
            $0.updatedAt != $1.updatedAt ? $0.updatedAt > $1.updatedAt : $0.id < $1.id
        }
    }

    /// 合并单条记录，返回更新后的列表与合并结果项。
    static func mergeOne(
        existing: [ParcelRecord],
        incoming: ParcelRecord,
        stationAliases: [String: String] = [:],
        manualPickups: [ManualPickupMark] = []
    ) -> (records: [ParcelRecord], merged: ParcelRecord) {
        let aliases = buildNormalizedAliasMap(stationAliases)
        var working: [ParcelRecord] = []
        for record in existing {
            upsert(into: &working, record, aliases: aliases, manualPickups: manualPickups)
        }
        let merged = upsert(into: &working, incoming, aliases: aliases, manualPickups: manualPickups)
        let sorted = working.sorted {
            $0.updatedAt != $1.updatedAt ? $0.updatedAt > $1.updatedAt : $0.id < $1.id
        }
        return (sorted, merged)
    }

    @discardableResult
    private static func upsert(
        into working: inout [ParcelRecord],
        _ rawIncoming: ParcelRecord,
        aliases: [String: String],
        manualPickups: [ManualPickupMark]
    ) -> ParcelRecord {
        let incoming = applyManualMarks(
            normalizeRecord(rawIncoming, aliases: aliases),
            aliases: aliases,
            manualPickups: manualPickups
        )
        guard let matchIdx = findMatchIndex(candidates: working, incoming: incoming, aliases: aliases) else {
            working.append(incoming)
            return incoming
        }
        let existingHadTracking = working[matchIdx].trackingNo != nil
        var currentIdx = matchIdx
        var fused = applyManualMarks(
            fuse(existing: working[currentIdx], incoming: incoming, aliases: aliases),
            aliases: aliases,
            manualPickups: manualPickups
        )
        working[currentIdx] = fused

        // 占位记录刚升级出完整运单号时，再吸收同尾号的驿站通知/短信记录（二级匹配）
        if !existingHadTracking, fused.trackingNo != nil {
            let others = working.enumerated().filter { $0.offset != currentIdx}
            if let tier2Pos = findTier2MatchIndex(
                candidates: others.map(\.element), incoming: fused, aliases: aliases
            ) {
                let realIdx = others[tier2Pos].offset
                let removed = working.remove(at: realIdx)
                if realIdx < currentIdx { currentIdx -= 1}
                fused = applyManualMarks(
                    fuse(existing: working[currentIdx], incoming: removed, aliases: aliases),
                    aliases: aliases,
                    manualPickups: manualPickups
                )
                working[currentIdx] = fused
            }
        }
        return fused
    }

    // MARK: - 匹配

    static func isDeterministicPlatformOrderId(_ id: String) -> Bool {
        id.hasPrefix("tb_order_") || id.hasPrefix("jd_order_") || id.hasPrefix("pdd_order_")
    }

    static func effectivePlatformOrderId(_ record: ParcelRecord) -> String? {
        if let orderId = record.platformOrderId?.trimmingCharacters(in:.whitespaces),
        !orderId.isEmpty {
            return orderId
        }
        return isDeterministicPlatformOrderId(record.id) ? record.id : nil
    }

    /// 京东纯数字订单号（jd_order_<数字> -> <数字>），用于订单号充当运单号时去重。
    static func rawJdOrderId(fromOrderKey orderKey: String?) -> String? {
        guard let orderKey, orderKey.hasPrefix("jd_order_") else { return nil}
        let raw = String(orderKey.dropFirst("jd_order_".count))
        .trimmingCharacters(in:.whitespaces)
        guard raw.count >= 10, raw.allSatisfy({ $0.isNumber}) else { return nil}
        return raw
    }

    private static func findMatchIndex(
        candidates: [ParcelRecord],
        incoming: ParcelRecord,
        aliases: [String: String]
    ) -> Int? {
        // 1. 一级匹配：trackingNo 非空且完全一致
        if let trackingNo = incoming.trackingNo,
        let idx = candidates.firstIndex(where: { $0.trackingNo == trackingNo}) {
            return idx
        }
        // 1b. 同平台确定性订单号匹配
        let incomingOrderId = effectivePlatformOrderId(incoming)
        let incomingRawJdOrderId = rawJdOrderId(fromOrderKey: incomingOrderId)
        if let incomingOrderId,
        let idx = candidates.firstIndex(where: { candidate in
                effectivePlatformOrderId(candidate) == incomingOrderId
                && (candidate.trackingNo == nil
                    || incoming.trackingNo == nil
                    || candidate.trackingNo == incoming.trackingNo
                    || candidate.trackingNo == incomingRawJdOrderId
                    || incoming.trackingNo == incomingRawJdOrderId)
        }) {
            return idx
        }
        // 1c. 京东订单号 ↔ 纯数字运单号精准映射
        if let incomingRawJdOrderId,
        let idx = candidates.firstIndex(where: { $0.trackingNo == incomingRawJdOrderId}) {
            return idx
        }
        if let trackingNo = incoming.trackingNo, trackingNo.count >= 10,
        trackingNo.allSatisfy({ $0.isNumber}),
        let idx = candidates.firstIndex(where: {
                rawJdOrderId(fromOrderKey: effectivePlatformOrderId($0)) == trackingNo
        }) {
            return idx
        }
        // 2. 二级匹配：尾号跨源融合
        if let idx = findTier2MatchIndex(candidates: candidates, incoming: incoming, aliases: aliases) {
            return idx
        }
        // 3. 三级匹配：驿站 + 取件码 + 7 天窗口
        if incoming.trackingNo == nil, let station = incoming.station, let pickupCode = incoming.pickupCode,
        let incomingStationNorm = ParcelNormalizer.normalizeStation(station, aliases: aliases) {
            return candidates.firstIndex { candidate in
                candidate.trackingNo == nil
                && !hasConflictingTail(candidate.trackingTail, incoming.trackingTail)
                && candidate.pickupCode == pickupCode
                && ParcelNormalizer.normalizeStation(candidate.station, aliases: aliases) == incomingStationNorm
                && abs(incoming.updatedAt.timeIntervalSince(candidate.updatedAt)) <= tier3Window
            }
        }
        return nil
    }

    private static func findTier2MatchIndex(
        candidates: [ParcelRecord],
        incoming: ParcelRecord,
        aliases: [String: String]
    ) -> Int? {
        guard let incomingTail = incoming.trackingTail else { return nil}
        var bestIndex: Int?
        var bestCarrierMatch = false
        var bestTimeDiff = TimeInterval.greatestFiniteMagnitude

        for (index, candidate) in candidates.enumerated() {
            // 双方都有完整运单号且一级未命中 → 不同运单，绝不跨单合并
            if candidate.trackingNo != nil, incoming.trackingNo != nil { continue}
            // 双方都无完整运单号 → 交由三级匹配
            if candidate.trackingNo == nil, incoming.trackingNo == nil { continue}
            guard candidate.trackingTail == incomingTail else { continue}
            let timeDiff = abs(incoming.updatedAt.timeIntervalSince(candidate.updatedAt))
            guard timeDiff <= tier2Window else { continue}
            // 快递公司明确冲突时不合并
            if let a = candidate.carrier, let b = incoming.carrier, a != b { continue}
            // 双方驿站与取件码都明确不同时不合并
            if let a = candidate.pickupCode, let b = incoming.pickupCode, a != b {
                let candStation = ParcelNormalizer.normalizeStation(candidate.station, aliases: aliases)
                let incStation = ParcelNormalizer.normalizeStation(incoming.station, aliases: aliases)
                if let candStation, let incStation, candStation != incStation { continue}
            }
            // 仅融合活跃包裹；已取件的仅当重放相同取件码时吸附防重复
            let candidateActive = candidate.status != .pickedUp && !candidate.manualPickedUp
            let samePickupReplay = candidate.pickupCode != nil && candidate.pickupCode == incoming.pickupCode
            guard candidateActive || samePickupReplay else { continue}

            let carrierMatched = candidate.carrier != nil && candidate.carrier == incoming.carrier
            let isBetter = bestIndex == nil
            || (carrierMatched && !bestCarrierMatch)
            || (carrierMatched == bestCarrierMatch && timeDiff < bestTimeDiff)
            if isBetter {
                bestIndex = index
                bestCarrierMatch = carrierMatched
                bestTimeDiff = timeDiff
            }
        }
        return bestIndex
    }

    // MARK: - 字段融合

    private static func fuse(
        existing: ParcelRecord,
        incoming: ParcelRecord,
        aliases: [String: String]
    ) -> ParcelRecord {
        let mergedPlatformOrderId = effectivePlatformOrderId(existing) ?? effectivePlatformOrderId(incoming)
        let mergedTrackingNo = selectPreferredTrackingNo(
            existing: existing.trackingNo,
            incoming: incoming.trackingNo,
            mergedPlatformOrderId: mergedPlatformOrderId
        )
        let mergedTail = ParcelNormalizer.extractTrackingTail(
            trackingNo: mergedTrackingNo,
            explicitTail: incoming.trackingTail ?? existing.trackingTail
        )

        // title 优先级：用户备注 > 电商商品名 > 快递/通知默认文案
        let (mergedTitle, mergedTitleSource) = selectPreferredTitle(existing: existing, incoming: incoming)
        // pickupCode / station 优先级：通知/驿站源 > 电商/聚合源
        let (mergedPickupCode, pickupWinner) = selectPreferredStationField(
            existingValue: existing.pickupCode, existingSource: existing.pickupSource,
            existingUpdatedAt: existing.updatedAt,
            incomingValue: incoming.pickupCode, incomingSource: incoming.pickupSource,
            incomingUpdatedAt: incoming.updatedAt
        )
        let (mergedStation, stationWinner) = selectPreferredStation(
            existing: existing, incoming: incoming, aliases: aliases
        )

        // carrier / trace / eta：优先更靠后的物流进度，同进度再按更新时间取新
        func progressKey(_ record: ParcelRecord) -> Int {
            record.status.stage * 100
            + (record.deliveryStage?.rank ?? -1) * 10
            + (record.trackingNo != nil ? 1 : 0)
        }
        let preferIncoming = progressKey(incoming) != progressKey(existing)
        ? progressKey(incoming) > progressKey(existing)
        : incoming.updatedAt >= existing.updatedAt
        let newerFirst = incoming.updatedAt >= existing.updatedAt

        // status：手动已取永久锁定；否则单向推进
        let mergedManualPickedUp = existing.manualPickedUp || incoming.manualPickedUp
        let mergedStatus: ParcelStatus
        if mergedManualPickedUp {
            mergedStatus = .pickedUp
        } else {
            let maxStatus = incoming.status.stage >= existing.status.stage ? incoming.status : existing.status
            mergedStatus = (maxStatus == .inTransit && mergedPickupCode != nil) ? .pendingPickup : maxStatus
        }

        return ParcelRecord(
            id: existing.id,
            trackingNo: mergedTrackingNo,
            trackingTail: mergedTail,
            pickupCode: mergedPickupCode,
            station: mergedStation,
            title: mergedTitle,
            carrier : preferIncoming ? (incoming.carrier ?? existing.carrier)
            : (existing.carrier ?? incoming.carrier),
            status: mergedStatus,
            sources: existing.sources.union(incoming.sources),
            latestTrace: selectPreferredTrace(
                existing: existing.latestTrace, incoming: incoming.latestTrace,
                preferIncoming: preferIncoming
            ),
            etaText : preferIncoming ? (incoming.etaText ?? existing.etaText)
            : (existing.etaText ?? incoming.etaText),
            updatedAt: max(existing.updatedAt, incoming.updatedAt),
            manualPickedUp: mergedManualPickedUp,
            titleSource: mergedTitleSource,
            pickupSource: pickupWinner ?? stationWinner,
            deliveryStage: selectMergedDeliveryStage(
                existing: existing.deliveryStage, incoming: incoming.deliveryStage,
                mergedStatus: mergedStatus
            ),
            imageURL : newerFirst ? (incoming.imageURL ?? existing.imageURL)
            : (existing.imageURL ?? incoming.imageURL),
            platformOrderId: mergedPlatformOrderId
        )
    }

    private static func selectPreferredTrackingNo(
        existing: String?,
        incoming: String?,
        mergedPlatformOrderId: String?
    ) -> String? {
        guard let existing else { return incoming}
        guard let incoming else { return existing}
        if existing == incoming { return existing}
        // 优先真实运单号，覆写借用的纯数字京东订单号
        if let rawJdOrderId = rawJdOrderId(fromOrderKey: mergedPlatformOrderId) {
            if existing == rawJdOrderId { return incoming}
            if incoming == rawJdOrderId { return existing}
        }
        return existing
    }

    private static func selectPreferredTrace(
        existing: String?,
        incoming: String?,
        preferIncoming: Bool
    ) -> String? {
        let cleanExisting = existing.flatMap { isAddressHintLine($0) ? nil : $0}
        let cleanIncoming = incoming.flatMap { isAddressHintLine($0) ? nil : $0}
        guard let cleanExisting else { return cleanIncoming}
        guard let cleanIncoming else { return cleanExisting}
        let existingLow = genericTraceLabels.contains(cleanExisting.trimmingCharacters(in:.whitespaces))
        let incomingLow = genericTraceLabels.contains(cleanIncoming.trimmingCharacters(in:.whitespaces))
        if existingLow, !incomingLow { return cleanIncoming}
        if !existingLow, incomingLow { return cleanExisting}
        return preferIncoming ? cleanIncoming : cleanExisting
    }

    private static func selectMergedDeliveryStage(
        existing: DeliveryStage?,
        incoming: DeliveryStage?,
        mergedStatus: ParcelStatus
    ) -> DeliveryStage? {
        if mergedStatus == .pickedUp { return.signed}
        if mergedStatus == .pendingPickup { return.arrivedStation}
        guard let existing else { return incoming}
        guard let incoming else { return existing}
        return incoming.rank >= existing.rank ? incoming : existing
    }

    private static func selectPreferredTitle(
        existing: ParcelRecord,
        incoming: ParcelRecord
    ) -> (String?, ParcelSource?) {
        let left = existing.title.flatMap { $0.trimmingCharacters(in : .whitespaces).isEmpty ? nil : $0}
        let right = incoming.title.flatMap { $0.trimmingCharacters(in : .whitespaces).isEmpty ? nil : $0}
        if left == nil, right == nil { return (nil, nil)}
        let leftSource = existing.titleSource ?? inferTitleSource(existing.sources)
        let rightSource = incoming.titleSource ?? inferTitleSource(incoming.sources)
        guard let left else { return (right, rightSource)}
        guard let right else { return (left, leftSource)}
        let leftRank = titleRank(title: left, source: leftSource, carrier: existing.carrier, station: existing.station)
        let rightRank = titleRank(title: right, source: rightSource, carrier: incoming.carrier, station: incoming.station)
        if rightRank > leftRank { return (right, rightSource)}
        if leftRank > rightRank { return (left, leftSource)}
        return incoming.updatedAt >= existing.updatedAt ? (right, rightSource) : (left, leftSource)
    }

    private static func titleRank(
        title: String,
        source: ParcelSource?,
        carrier: String?,
        station: String?
    ) -> Int {
        if source == .manual { return 3}
        let compact = title.trimmingCharacters(in:.whitespaces)
        let isGeneric = genericTitles.contains(compact)
        || (carrier != nil && compact.caseInsensitiveCompare(carrier!) == .orderedSame)
        || (station != nil && compact.caseInsensitiveCompare(station!) == .orderedSame)
        if let source, ecommerceSources.contains(source) { return isGeneric ? 1 : 2}
        return isGeneric ? 0 : 1
    }

    private static func selectPreferredStationField(
        existingValue: String?,
        existingSource: ParcelSource?,
        existingUpdatedAt: Date,
        incomingValue: String?,
        incomingSource: ParcelSource?,
        incomingUpdatedAt: Date
    ) -> (String?, ParcelSource?) {
        let left = existingValue.flatMap { $0.trimmingCharacters(in : .whitespaces).isEmpty ? nil : $0}
        let right = incomingValue.flatMap { $0.trimmingCharacters(in : .whitespaces).isEmpty ? nil : $0}
        if left == nil, right == nil { return (nil, nil)}
        guard let left else { return (right, incomingSource)}
        guard let right else { return (left, existingSource)}
        let leftRank = pickupSourceRank(existingSource)
        let rightRank = pickupSourceRank(incomingSource)
        if rightRank > leftRank { return (right, incomingSource)}
        if leftRank > rightRank { return (left, existingSource)}
        return incomingUpdatedAt >= existingUpdatedAt ? (right, incomingSource) : (left, existingSource)
    }

    private static func selectPreferredStation(
        existing: ParcelRecord,
        incoming: ParcelRecord,
        aliases: [String: String]
    ) -> (String?, ParcelSource?) {
        let left = existing.station.flatMap { $0.trimmingCharacters(in : .whitespaces).isEmpty ? nil : $0}
        let right = incoming.station.flatMap { $0.trimmingCharacters(in : .whitespaces).isEmpty ? nil : $0}
        if left == nil, right == nil { return (nil, nil)}
        guard let left else { return (resolveAliasDisplay(right!, aliases: aliases), incoming.pickupSource)}
        guard let right else { return (resolveAliasDisplay(left, aliases: aliases), existing.pickupSource)}

        let leftResolved = resolveAliasDisplay(left, aliases: aliases)
        let rightResolved = resolveAliasDisplay(right, aliases: aliases)
        let leftRank = pickupSourceRank(existing.pickupSource)
        let rightRank = pickupSourceRank(incoming.pickupSource)

        // 同优先级且同一品牌驿站时，保留更具体的校区/楼栋门店名
        if leftRank == rightRank {
            let leftNorm = ParcelNormalizer.normalizeStation(leftResolved, aliases: aliases) ?? ""
            let rightNorm = ParcelNormalizer.normalizeStation(rightResolved, aliases: aliases) ?? ""
            if rightNorm.hasSuffix(leftNorm), rightNorm.count > leftNorm.count {
                return (rightResolved, incoming.pickupSource)
            }
            if leftNorm.hasSuffix(rightNorm), leftNorm.count > rightNorm.count {
                return (leftResolved, existing.pickupSource)
            }
        }
        if rightRank > leftRank { return (rightResolved, incoming.pickupSource)}
        if leftRank > rightRank { return (leftResolved, existing.pickupSource)}
        return incoming.updatedAt >= existing.updatedAt
        ? (rightResolved, incoming.pickupSource)
        : (leftResolved, existing.pickupSource)
    }

    private static func pickupSourceRank(_ source: ParcelSource?) -> Int {
        guard let source else { return 0}
        return stationSources.contains(source) ? 2 : 1
    }

    private static func inferTitleSource(_ sources: Set<ParcelSource>) -> ParcelSource? {
        for source in [ParcelSource.manual, .taobao, .jd, .pdd, .xiaomi, .notification, .clipboard]
        where sources.contains(source) {
            return source
        }
        return nil
    }

    private static func inferPickupSource(_ sources: Set<ParcelSource>) -> ParcelSource? {
        for source in [ParcelSource.manual, .notification, .clipboard, .taobao, .jd, .pdd, .xiaomi]
        where sources.contains(source) {
            return source
        }
        return nil
    }

    // MARK: - 标准化与手动标记

    private static func normalizeRecord(_ record: ParcelRecord, aliases: [String: String]) -> ParcelRecord {
        var normalized = record
        normalized.trackingNo = ParcelNormalizer.normalizeTrackingNo(record.trackingNo)
        normalized.trackingTail = ParcelNormalizer.extractTrackingTail(
            trackingNo: normalized.trackingNo, explicitTail: record.trackingTail
        )
        normalized.pickupCode = ParcelNormalizer.normalizePickupCode(record.pickupCode)
        normalized.station = record.station
        .map { $0.trimmingCharacters(in:.whitespaces)}
        .flatMap { $0.isEmpty ? nil : resolveAliasDisplay($0, aliases : aliases)}
        normalized.title = record.title
        .map { $0.trimmingCharacters(in:.whitespaces)}
        .flatMap { $0.isEmpty ? nil : $0}
        normalized.carrier = ParcelNormalizer.normalizeCarrier(record.carrier)
        normalized.latestTrace = record.latestTrace
        .map { $0.trimmingCharacters(in:.whitespaces)}
        .flatMap { $0.isEmpty || isAddressHintLine($0) ? nil : $0}
        normalized.etaText = record.etaText
        .map { $0.trimmingCharacters(in:.whitespaces)}
        .flatMap { $0.isEmpty ? nil : $0}
        normalized.imageURL = ParcelNormalizer.normalizeImageURL(record.imageURL)
        normalized.titleSource = normalized.title != nil
        ? (record.titleSource ?? inferTitleSource(record.sources))
        : nil
        normalized.pickupSource = (normalized.pickupCode != nil || normalized.station != nil)
        ? (record.pickupSource ?? inferPickupSource(record.sources))
        : nil
        if record.manualPickedUp {
            normalized.status = .pickedUp
        } else if record.status == .inTransit, normalized.pickupCode != nil {
            normalized.status = .pendingPickup
        }
        normalized.platformOrderId = effectivePlatformOrderId(record)
        return normalized
    }

    static func matchesManualPickup(
        _ record: ParcelRecord,
        aliases: [String: String],
        manualPickups: [ManualPickupMark]
    ) -> Bool {
        guard !manualPickups.isEmpty else { return false}
        let normTrackingNo = ParcelNormalizer.normalizeTrackingNo(record.trackingNo)
        let normStation = ParcelNormalizer.normalizeStation(record.station, aliases: aliases)
        let normPickup = ParcelNormalizer.normalizePickupCode(record.pickupCode)
        let recordOrderId = effectivePlatformOrderId(record)
        let recordRawJdOrderId = rawJdOrderId(fromOrderKey: recordOrderId)
        return manualPickups.contains { mark in
            let markNormTracking = ParcelNormalizer.normalizeTrackingNo(mark.trackingNo)
            let markRawJdOrderId = rawJdOrderId(fromOrderKey: mark.platformOrderId ?? mark.recordId)
            let idOrOrderMatch = mark.recordId == record.id
            || (recordOrderId != nil && (mark.recordId == recordOrderId || mark.platformOrderId == recordOrderId))
            let trackingMatch = (markNormTracking != nil && markNormTracking == normTrackingNo)
            || (markRawJdOrderId != nil && markRawJdOrderId == normTrackingNo)
            || (recordRawJdOrderId != nil && markNormTracking == recordRawJdOrderId)
            let stationPickupMatch = normTrackingNo == nil
            && mark.normalizedStation != nil
            && mark.pickupCode != nil
            && normPickup != nil
            && normStation == mark.normalizedStation
            && normPickup == ParcelNormalizer.normalizePickupCode(mark.pickupCode)
            && abs(record.updatedAt.timeIntervalSince(mark.markedAt)) <= tier3Window
            return idOrOrderMatch || trackingMatch || stationPickupMatch
        }
    }

    private static func applyManualMarks(
        _ record: ParcelRecord,
        aliases: [String: String],
        manualPickups: [ManualPickupMark]
    ) -> ParcelRecord {
        if record.manualPickedUp, record.status == .pickedUp { return record}
        guard matchesManualPickup(record, aliases: aliases, manualPickups: manualPickups) else {
            return record
        }
        var marked = record
        marked.status = .pickedUp
        marked.manualPickedUp = true
        return marked
    }

    private static func hasConflictingTail(_ left: String?, _ right: String?) -> Bool {
        left != nil && right != nil && left != right
    }

    private static func normalizeStationAliasKey(_ raw: String) -> String {
        raw.filter {!$0.isWhitespace}
        .replacingOccurrences(of: "（", with: "(")
        .replacingOccurrences(of: "）", with: ")")
        .trimmingCharacters(in: CharacterSet(charactersIn: "[]【】"))
    }

    private static func buildNormalizedAliasMap(_ rawAliases: [String: String]) -> [String: String] {
        var result: [String: String] = [:]
        for (key, value) in rawAliases {
            let cleanKey = normalizeStationAliasKey(key)
            let cleanValue = value.trimmingCharacters(in:.whitespaces)
            if !cleanKey.isEmpty, !cleanValue.isEmpty {
                result[cleanKey] = cleanValue
            }
        }
        return result
    }

    private static func resolveAliasDisplay(_ station: String, aliases: [String: String]) -> String {
        aliases[normalizeStationAliasKey(station)] ?? station
    }
}

// MARK: - 本地持久化 Store

/// 包裹本地仓库：JSON 文件持久化（Documents/parcels.json），
/// 写入时经 ParcelMerger 合并去重；手动已取标记单独保留防回滚。
@MainActor
final class ParcelStore: ObservableObject {
    @Published private(set) var records: [ParcelRecord] = []
    @Published private(set) var manualPickups: [ManualPickupMark] = []
    @Published private(set) var stationAliases: [String: String] = [:]

    /// 与原 ParcelStore 一致：手动标记最多保留的条数上限由原实现常量控制，
    /// 与原 ParcelStore.MAX_MANUAL_MARKS=500 一致。
    private static let maxManualMarks = 500

    private struct PersistedState: Codable {
        var records: [ParcelRecord] = []
        var manualPickups: [ManualPickupMark] = []
        var stationAliases: [String: String] = [:]
    }

    private var fileURL: URL {
        let dir = FileManager.default.urls(for:.documentDirectory, in:.userDomainMask)[0]
        return dir.appendingPathComponent("parcels.json")
    }

    init() {
        load()
    }

    var pendingPickup: [ParcelRecord] { records.filter { $0.status == .pendingPickup}}
    var inTransit: [ParcelRecord] { records.filter { $0.status == .inTransit}}
    var pickedUp: [ParcelRecord] { records.filter { $0.status == .pickedUp}}

    /// 合并一条新记录（粘贴解析 / 手动添加共用），返回合并后的记录。
    @discardableResult
    func add(_ record: ParcelRecord) -> ParcelRecord {
        let result = ParcelMerger.mergeOne(
            existing: records,
            incoming: record,
            stationAliases: stationAliases,
            manualPickups: manualPickups
        )
        records = result.records
        save()
        return result.merged
    }

    @discardableResult
    func addParsed(_ parsed: ParsedParcel) -> ParcelRecord {
        add(parsed.toRecord())
    }

    /// 手动添加包裹；字段均可空，但至少应有取件码或运单号（由 UI 校验）。
    @discardableResult
    func addManual(
        title: String?,
        pickupCode: String?,
        station: String?,
        trackingNo: String?,
        carrier: String?
    ) -> ParcelRecord {
        let hasPickup = !(pickupCode?.trimmingCharacters(in:.whitespaces).isEmpty ?? true)
        return add(ParcelRecord(
                trackingNo: trackingNo,
                pickupCode: pickupCode,
                station: station,
                title: title,
                carrier: carrier,
                status : hasPickup ? .pendingPickup : .inTransit,
                sources: [.manual],
                titleSource : title == nil ? nil : .manual,
                pickupSource:.manual
        ))
    }

    /// 标记已取件并写入手动锁定标记，防止重复导入旧文本时回滚为待取。
    func markPickedUp(_ record: ParcelRecord) {
        let mark = ManualPickupMark(
            recordId: record.id,
            trackingNo: record.trackingNo,
            normalizedStation: ParcelNormalizer.normalizeStation(record.station, aliases: stationAliases),
            pickupCode: record.pickupCode,
            platformOrderId: ParcelMerger.effectivePlatformOrderId(record)
        )
        manualPickups = Array(([mark] + manualPickups).prefix(Self.maxManualMarks))
        records = ParcelMerger.mergeAll(
            existing: records,
            incoming: [],
            stationAliases: stationAliases,
            manualPickups: manualPickups
        )
        save()
    }

    /// 撤销已取标记（移除对应手动标记并把状态退回待取/运输中）。
    func unmarkPickedUp(_ record: ParcelRecord) {
        manualPickups.removeAll { $0.recordId == record.id}
        guard let index = records.firstIndex(where: { $0.id == record.id}) else {
            save()
            return
        }
        records[index].manualPickedUp = false
        records[index].status = records[index].pickupCode != nil ? .pendingPickup : .inTransit
        records[index].deliveryStage = records[index].pickupCode != nil ? .arrivedStation : nil
        records[index].updatedAt = Date()
        save()
    }

    func delete(_ record: ParcelRecord) {
        records.removeAll { $0.id == record.id}
        manualPickups.removeAll { $0.recordId == record.id}
        save()
    }

    func clearPickedUp() {
        let removedIds = Set(pickedUp.map(\.id))
        records.removeAll { removedIds.contains($0.id)}
        manualPickups.removeAll { removedIds.contains($0.recordId)}
        save()
    }

    func setStationAlias(rawStation: String, canonicalStation: String) {
        let key = rawStation.trimmingCharacters(in:.whitespaces)
        let target = canonicalStation.trimmingCharacters(in:.whitespaces)
        guard !key.isEmpty else { return}
        if target.isEmpty {
            stationAliases.removeValue(forKey: key)
        } else {
            stationAliases[key] = target
        }
        records = ParcelMerger.mergeAll(
            existing: records,
            incoming: [],
            stationAliases: stationAliases,
            manualPickups: manualPickups
        )
        save()
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
        let decoded = try? JSONDecoder().decode(PersistedState.self, from: data) else {
            return
        }
        manualPickups = decoded.manualPickups
        stationAliases = decoded.stationAliases
        records = ParcelMerger.mergeAll(
            existing: decoded.records,
            incoming: [],
            stationAliases: stationAliases,
            manualPickups: manualPickups
        )
    }

    private func save() {
        let state = PersistedState(
            records: records,
            manualPickups: manualPickups,
            stationAliases: stationAliases
        )
        guard let data = try? JSONEncoder().encode(state) else { return}
        try? data.write(to: fileURL, options: [.atomic, .completeFileProtection])
    }
}
