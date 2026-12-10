import Charts
import Foundation
import SwiftUI

// MARK: - 课表洞察统计
//
// 对照原 Android 项目 ui/stats/StatsCalculator.kt（口径逐项移植）与 StatsScreen.kt 的卡片：
// 学期进度追踪 / 学费换算 / 时段分布画像 / 课程类型画像 / 周度密度 /
// 作息健康指数 / 课程坐牢指数 / 空闲时间块分析。
//
// iOS 现有 Course 模型没有的字段及处理：
// - 类型 / 学分 / 硬核标记（原 CourseMeta）：按课名推断类型，学分默认=周节数，
//   可在「调整课程类型标签」里手动改，存 CourseMetaStore。
// - 专业名 / 班级 / 学院（原 StudentInfo）：无教务同步数据，学费卡里手动填专业名
//   走 MajorFee 匹配，未填/未匹配用手动学费（默认 6000，同原 SettingsStore）。
// - 事务占用 BusyBlock：本地手动添加，存 BusyBlockStore。
// - 原统计不排除隐藏课程（StatsScreen 直接用 schedule.courses），这里保持一致。

// MARK: 课程类型与标签（对照 data/model/CourseMeta.kt）

enum CourseType: String, Codable, CaseIterable, Identifiable {
    case major = "major" // 专业课
    case pub = "pub"     // 公共课
    case ele = "ele"     // 选修课
    case exp = "exp"     // 实验课

    var id: String { rawValue }

    var label: String {
        switch self {
        case .major: return "专业课"
        case .pub: return "公共课"
        case .ele: return "选修课"
        case .exp: return "实验课"
        }
    }

    /// 按课名推断默认类型（教务不提供分类），规则与原 CourseType.infer 一致。
    static func infer(name: String) -> CourseType {
        func matches(_ pattern: String) -> Bool {
            name.range(of: pattern, options: .regularExpression) != nil
        }
        if matches("实验|实训|上机") { return .exp }
        if matches("体育|军事|形势与政策|劳动|安全教育|心理健康|职业生涯|就业指导|美育|军事理论") { return .pub }
        if matches("选修|通识|美育鉴赏|艺术鉴赏") { return .ele }
        if matches("思想政治|马克思主义|毛泽东|习近平|思想道德|近现代史|大学英语|英语") { return .pub }
        return .major
    }
}

struct CourseMeta: Codable, Equatable {
    var type: CourseType = .major
    var credits: Double = 0
    var isHard: Bool = false
}

/// 每门课的本地标签持久化（课名 → CourseMeta，对照原 SettingsStore.courseMeta）。
@MainActor
final class CourseMetaStore: ObservableObject {
    static let defaultsKey = "yuyu.courseMeta"
    @Published private(set) var metaByName: [String: CourseMeta] = [:]
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.defaultsKey),
           let decoded = try? JSONDecoder().decode([String: CourseMeta].self, from: data) {
            metaByName = decoded
        }
    }

    func meta(for courseName: String) -> CourseMeta? { metaByName[courseName] }

    func setMeta(_ meta: CourseMeta, for courseName: String) {
        metaByName[courseName] = meta
        if let data = try? JSONEncoder().encode(metaByName) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
    }
}

/// 空闲分析的每周重复事务占用（对照原 BusyBlock，分钟数为当日 0 点起）。
struct BusyBlock: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var title: String
    var dayOfWeek: Int // 1=周一 .. 7=周日
    var startMin: Int
    var endMin: Int
}

@MainActor
final class BusyBlockStore: ObservableObject {
    static let defaultsKey = "yuyu.busyBlocks"
    @Published private(set) var blocks: [BusyBlock] = []
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.defaultsKey),
           let decoded = try? JSONDecoder().decode([BusyBlock].self, from: data) {
            blocks = decoded
        }
    }

    func add(_ block: BusyBlock) {
        blocks.append(block)
        save()
    }

    func remove(_ block: BusyBlock) {
        blocks.removeAll { $0.id == block.id }
        save()
    }

    private func save() {
        if blocks.isEmpty {
            defaults.removeObject(forKey: Self.defaultsKey)
        } else if let data = try? JSONEncoder().encode(blocks) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
    }
}

// MARK: 专业年学费参考（对照 StatsCalculator.MajorFee，表与最长匹配规则原样）

enum MajorFee {
    private static let table: [(fee: Int, names: [String])] = [
        (3740, ["学前教育", "小学教育"]),
        (3795, ["茶学"]),
        (4194, ["哲学"]),
        (4196, ["商务英语"]),
        (4200, ["法学", "汉语言文学", "汉语国际教育", "新闻学", "少数民族预科班"]),
        (4563, ["供应链管理"]),
        (4578, ["新能源"]),
        (4590, ["数学与应用数学", "微电子", "人工智能", "计算机科学与技术", "软件工程", "物联网", "数字媒体技术", "数据科学与大数据", "中药学"]),
        (4593, ["机械电子工程"]),
        (4594, ["机械设计制造", "材料成型", "电子信息工程", "通信工程", "光电信息", "机器人工程", "制药工程", "资源循环"]),
        (4596, ["食品科学与工程"]),
        (4597, ["国际经济与贸易", "电子商务"]),
        (4600, ["工商管理", "财务管理", "行政管理", "旅游管理", "金融科技", "数字经济"]),
    ]

    /// 最长关键词匹配：专业名 / 班级名 / 学院名任一包含即可。
    static func lookup(_ texts: String?...) -> (major: String, fee: Int)? {
        var best: (major: String, fee: Int)?
        var bestLength = 0
        for entry in table {
            for name in entry.names {
                for case let text? in texts where !text.isEmpty {
                    if text.contains(name), name.count > bestLength {
                        best = (name, entry.fee)
                        bestLength = name.count
                    }
                }
            }
        }
        return best
    }
}

// MARK: 统计计算器（对照 StatsCalculator）

enum CourseStatsCalculator {
    struct Bundle {
        let hasData: Bool
        let week: Int
        let weekCourses: [Course]
        let morningLessons: Int
        let afternoonLessons: Int
        let eveningLessons: Int
        let earlyCount: Int
        let earlyPercent: Int
        let earlyLevel: String
        let lateCount: Int
        let latePercent: Int
        let lateLevel: String
        let maxConsecutive: Int
        let consecutiveCount: Int
        let gapCount: Int
        let gapMinutes: Int
        let dailyLessons: [Int] // 周一~周日
        let deathDay: Int?      // 0=周一
        let happyDay: Int?
        let oddLessons: Int
        let evenLessons: Int
        let breakMinutes: Int

        var totalLessons: Int { morningLessons + afternoonLessons + eveningLessons }
        var distinctCourseCount: Int { Set(weekCourses.map(\.name)).count }
    }

    private static func lessons(_ course: Course) -> Int { course.lessonCount }

    private static func periodStartMin(_ periods: [PeriodTime], _ period: Int) -> Int {
        guard periods.indices.contains(period - 1) else { return 0 }
        return PresetPeriodTime.minutes(of: periods[period - 1].start) ?? 0
    }

    private static func periodEndMin(_ periods: [PeriodTime], _ period: Int) -> Int {
        guard periods.indices.contains(period - 1) else { return 0 }
        return PresetPeriodTime.minutes(of: periods[period - 1].end) ?? 0
    }

    /// 时段按开始节次的钟点划分：<12 上午，12-18 下午，≥18 晚间。
    private static func slot(of course: Course, periods: [PeriodTime]) -> Int {
        let start = periodStartMin(periods, course.startPeriod)
        if start < 12 * 60 { return 0 }
        if start < 18 * 60 { return 1 }
        return 2
    }

    static func compute(courses: [Course], week: Int, termWeeks: Int,
                        periods: [PeriodTime]) -> Bundle {
        let weekCourses = courses.filter { $0.occurs(inWeek: week) }
        guard !weekCourses.isEmpty else {
            return Bundle(
                hasData: false, week: week, weekCourses: [],
                morningLessons: 0, afternoonLessons: 0, eveningLessons: 0,
                earlyCount: 0, earlyPercent: 0, earlyLevel: "无早八",
                lateCount: 0, latePercent: 0, lateLevel: "无晚课",
                maxConsecutive: 0, consecutiveCount: 0,
                gapCount: 0, gapMinutes: 0,
                dailyLessons: Array(repeating: 0, count: 7),
                deathDay: nil, happyDay: nil,
                oddLessons: 0, evenLessons: 0, breakMinutes: 0
            )
        }

        var morning = 0, afternoon = 0, evening = 0
        var early = 0, late = 0, totalLessons = 0
        for course in weekCourses {
            let count = lessons(course)
            totalLessons += count
            switch slot(of: course, periods: periods) {
            case 0: morning += count
            case 1: afternoon += count
            default: evening += count
            }
            if course.startPeriod == 1 { early += 1 }
            if periodStartMin(periods, course.startPeriod) >= 18 * 60 { late += 1 }
        }
        func percent(_ part: Int) -> Int {
            totalLessons == 0 ? 0 : (part * 100 + totalLessons / 2) / totalLessons
        }
        let earlyPercent = percent(early)
        let earlyLevel = earlyPercent >= 40 ? "重度受害者"
            : earlyPercent >= 20 ? "中度受害者" : "轻度受害者"
        let latePercent = percent(late)
        let lateLevel = latePercent >= 25 ? "昼夜颠倒型"
            : latePercent >= 10 ? "资深夜猫型"
            : latePercent > 0 ? "偶尔熬夜型" : "从不熬夜"

        // 连堂：单日同课程区间合并后的连续长度
        var maxConsecutive = 0, consecutiveCount = 0
        let byDayAndName = Dictionary(grouping: weekCourses) { "\($0.dayOfWeek)|\($0.name)" }
        for list in byDayAndName.values {
            var currentStart = 0, currentEnd = -1
            for course in list.sorted(by: { $0.startPeriod < $1.startPeriod }) {
                if currentEnd > 0, course.startPeriod > currentEnd {
                    let length = currentEnd - currentStart + 1
                    if length >= 2 { consecutiveCount += 1 }
                    maxConsecutive = max(maxConsecutive, length)
                    currentStart = course.startPeriod
                } else if currentEnd == -1 {
                    currentStart = course.startPeriod
                }
                currentEnd = max(currentEnd, course.endPeriod)
            }
            let length = currentEnd - currentStart + 1
            if length >= 2 { consecutiveCount += 1 }
            maxConsecutive = max(maxConsecutive, length)
        }

        // 尴尬空档：同一天相邻两课间隔恰好 1 节
        var gapCount = 0, gapMinutes = 0
        var breakMinutes = 0
        for list in Dictionary(grouping: weekCourses, by: \.dayOfWeek).values {
            let sorted = list.sorted { $0.startPeriod < $1.startPeriod }
            for index in 0..<(sorted.count - 1) {
                let gap = sorted[index + 1].startPeriod - sorted[index].endPeriod - 1
                if gap == 1 {
                    gapCount += 1
                    let gapPeriod = sorted[index].endPeriod + 1
                    gapMinutes += periodEndMin(periods, gapPeriod)
                        - periodStartMin(periods, gapPeriod)
                }
                let breakLength = periodStartMin(periods, sorted[index + 1].startPeriod)
                    - periodEndMin(periods, sorted[index].endPeriod)
                if breakLength > 0 { breakMinutes += breakLength }
            }
        }

        let daily = (1...7).map { day in
            weekCourses.filter { $0.dayOfWeek == day }.reduce(0) { $0 + lessons($1) }
        }
        let deathDay = daily.indices.filter { daily[$0] > 0 }
            .max { daily[$0] < daily[$1] }
        let happyDay = daily.contains { $0 > 0 }
            ? daily.indices.filter { daily[$0] > 0 }.min { daily[$0] < daily[$1] }
            : nil

        var odd = 0, even = 0
        if termWeeks >= 1 {
            for weekIndex in 1...termWeeks {
                let count = courses.filter { $0.occurs(inWeek: weekIndex) }
                    .reduce(0) { $0 + lessons($1) }
                if weekIndex % 2 == 1 { odd += count } else { even += count }
            }
        }

        return Bundle(
            hasData: true, week: week, weekCourses: weekCourses,
            morningLessons: morning, afternoonLessons: afternoon, eveningLessons: evening,
            earlyCount: early, earlyPercent: earlyPercent, earlyLevel: earlyLevel,
            lateCount: late, latePercent: latePercent, lateLevel: lateLevel,
            maxConsecutive: maxConsecutive, consecutiveCount: consecutiveCount,
            gapCount: gapCount, gapMinutes: gapMinutes,
            dailyLessons: daily, deathDay: deathDay, happyDay: happyDay,
            oddLessons: odd, evenLessons: even, breakMinutes: breakMinutes
        )
    }

    // MARK: 学期进度追踪

    struct SemesterProgress {
        let totalLessons: Int
        let doneLessons: Int
        let remainLessons: Int
        let percent: Int
        let daysEquivalent: Int
        let weeksToExam: Int
        let remainBeforeExam: Int
    }

    static func semesterProgress(courses: [Course], currentWeek: Int,
                                 termWeeks: Int) -> SemesterProgress {
        let weeks = max(termWeeks, 1)
        let weekly = (1...weeks).map { week in
            courses.filter { $0.occurs(inWeek: week) }.reduce(0) { $0 + lessons($1) }
        }
        let total = weekly.reduce(0, +)
        let current = min(max(currentWeek, 1), weeks)
        let done = weekly.prefix(current).reduce(0, +)
        let remain = max(total - done, 0)
        let percent = total == 0 ? 0 : (done * 100 + total / 2) / total
        return SemesterProgress(
            totalLessons: total,
            doneLessons: done,
            remainLessons: remain,
            percent: min(max(percent, 0), 100),
            daysEquivalent: Int((Double(done) / 8 + 0.5).rounded(.down)),
            weeksToExam: max(weeks - current, 0),
            remainBeforeExam: weekly.dropFirst(current).reduce(0, +)
        )
    }

    // MARK: 课程类型画像

    struct TypeStat: Identifiable {
        var id: String { type.rawValue }
        let type: CourseType
        let lessons: Int
        let credits: Double
    }

    struct TypePortrait {
        let items: [TypeStat]
        let totalLessons: Int
        let totalCredits: Double
        let majorLessons: Int
        let softLessons: Int
        let creditsGold: Double
    }

    /// 按课名聚合：类型/学分（未设置学分时默认=每周节数）。
    static func typePortrait(courses: [Course],
                             overrides: [String: CourseMeta] = [:]) -> TypePortrait {
        struct Aggregate {
            var lessonsPerWeek: Int
            var weeks: Int
            var type: CourseType
            var credits: Double
        }
        var byName: [String: Aggregate] = [:]
        var nameOrder: [String] = []
        for course in courses {
            let meta = overrides[course.name]
            let perWeek = lessons(course)
            if let current = byName[course.name] {
                byName[course.name] = Aggregate(
                    lessonsPerWeek: current.lessonsPerWeek + perWeek,
                    weeks: max(current.weeks, course.weekSet.count),
                    type: meta?.type ?? current.type,
                    credits: (meta?.credits ?? 0) > 0
                        ? (meta?.credits ?? 0) : current.credits + Double(perWeek)
                )
            } else {
                nameOrder.append(course.name)
                byName[course.name] = Aggregate(
                    lessonsPerWeek: perWeek,
                    weeks: course.weekSet.count,
                    type: meta?.type ?? CourseType.infer(name: course.name),
                    credits: (meta?.credits ?? 0) > 0
                        ? (meta?.credits ?? 0) : Double(perWeek)
                )
            }
        }

        var items: [TypeStat] = []
        var totalLessons = 0, major = 0, soft = 0
        var totalCredits = 0.0
        for name in nameOrder {
            guard let aggregate = byName[name] else { continue }
            let total = aggregate.lessonsPerWeek * aggregate.weeks
            if let index = items.firstIndex(where: { $0.type == aggregate.type }) {
                items[index] = TypeStat(
                    type: aggregate.type,
                    lessons: items[index].lessons + total,
                    credits: items[index].credits + aggregate.credits
                )
            } else {
                items.append(TypeStat(type: aggregate.type, lessons: total,
                                      credits: aggregate.credits))
            }
            totalLessons += total
            totalCredits += aggregate.credits
            if aggregate.type == .major { major += total } else { soft += total }
        }
        return TypePortrait(
            items: items.sorted { $0.lessons > $1.lessons },
            totalLessons: totalLessons,
            totalCredits: totalCredits,
            majorLessons: major,
            softLessons: soft,
            creditsGold: totalCredits > 0 ? Double(totalLessons) / totalCredits : 0
        )
    }

    // MARK: 作息健康指数

    struct HealthIndex {
        let breakfastMissRate: Int
        let earlyDays: Int
        let weekDays: Int
        let breakfastTag: String
        let latestEndText: String
        let latestDay: Int?
        let nightRisk: String
        let nightRiskLevel: Int
        let earliestStartText: String
        let breathHalfDays: Int
        let totalHalfDays: Int
        let score: Int
        let level: String
        let advice: String
    }

    private static func clockText(_ minutes: Int) -> String {
        String(format: "%02d:%02d", minutes / 60, minutes % 60)
    }

    static func durationText(_ minutes: Int) -> String {
        if minutes <= 0 { return "0 分钟" }
        if minutes < 60 { return "\(minutes) 分钟" }
        let hours = minutes / 60, rest = minutes % 60
        return rest == 0 ? "\(hours) 小时" : "\(hours) 小时 \(rest) 分"
    }

    /// 早餐缺失率 + 熬夜风险 + 喘息半天 → 0-100（权重 35/35/30，与原实现一致）。
    static func healthIndex(courses: [Course], week: Int, periods: [PeriodTime],
                            weekDays: Int = 7) -> HealthIndex {
        let weekCourses = courses.filter { $0.occurs(inWeek: week) }
        let days = min(max(weekDays, 1), 7)
        let totalHalf = days * 2
        guard !weekCourses.isEmpty else {
            return HealthIndex(
                breakfastMissRate: 0, earlyDays: 0, weekDays: days,
                breakfastTag: "早餐自由", latestEndText: "--:--", latestDay: nil,
                nightRisk: "无风险", nightRiskLevel: 0, earliestStartText: "--:--",
                breathHalfDays: totalHalf, totalHalfDays: totalHalf,
                score: 100, level: "假期模式",
                advice: "本周没课，睡到自然醒就是最好的养生。"
            )
        }

        let earlyLimit = 8 * 60 + 30
        let earlyDaySet = Set(weekCourses
            .filter { $0.dayOfWeek <= days && periodStartMin(periods, $0.startPeriod) < earlyLimit }
            .map(\.dayOfWeek))
        let earlyDays = earlyDaySet.count
        let missRate = (earlyDays * 100 + days / 2) / days
        let breakfastTag = missRate <= 20 ? "早餐达人"
            : missRate <= 50 ? "偶尔赶时间" : "早餐绝缘体"

        var latestEnd = -1, latestDay: Int?, earliestStart = Int.max
        for course in weekCourses where course.dayOfWeek <= days {
            let end = periodEndMin(periods, course.endPeriod)
            if end > latestEnd {
                latestEnd = end
                latestDay = course.dayOfWeek - 1
            }
            earliestStart = min(earliestStart, periodStartMin(periods, course.startPeriod))
        }
        if earliestStart == Int.max { earliestStart = -1 }

        let nightRiskLevel = latestEnd < 20 * 60 ? 0 : latestEnd < 21 * 60 ? 1 : 2
        let nightRisk = ["低风险", "中风险", "高风险"][nightRiskLevel]

        var breath = 0
        for day in 1...days {
            let dayCourses = weekCourses.filter { $0.dayOfWeek == day }
            if !dayCourses.contains(where: { periodStartMin(periods, $0.startPeriod) < 12 * 60 }) {
                breath += 1
            }
            if !dayCourses.contains(where: {
                (12 * 60..<(18 * 60)).contains(periodStartMin(periods, $0.startPeriod))
            }) {
                breath += 1
            }
        }

        let breakfastScore: Double
        if missRate <= 20 {
            breakfastScore = 35
        } else if missRate <= 50 {
            breakfastScore = 35 - Double(missRate - 20) * 17 / 30
        } else {
            breakfastScore = max(18 - Double(min(missRate - 50, 50)) * 18 / 50, 0)
        }
        let nightScore: Double
        switch nightRiskLevel {
        case 0: nightScore = 35
        case 1: nightScore = 26
        default:
            nightScore = max(18 - Double(min(max(latestEnd - 21 * 60, 0), 120)) * 10 / 120, 6)
        }
        let breathScore = min(Double(breath) * 60 / Double(totalHalf), 30)
        let score = min(max(Int(breakfastScore + nightScore + breathScore), 0), 100)
        let level = score >= 82 ? "作息标兵"
            : score >= 66 ? "还算养生"
            : score >= 50 ? "勉强活着"
            : score >= 34 ? "亚健康预警" : "修仙预备役"

        let weakest: String
        if breakfastScore / 35 <= nightScore / 35, breakfastScore / 35 <= breathScore / 30 {
            weakest = "早餐"
        } else if nightScore / 35 <= breathScore / 30 {
            weakest = "晚课收得太晚"
        } else {
            weakest = "几乎没有喘息的半天"
        }
        let advice: String
        if nightRiskLevel == 2, missRate > 50 {
            advice = "又早起又晚归，身体不是这么造的。晚上那节课下课后别再刷手机，明早那顿饭真别省。"
        } else if nightRiskLevel == 2 {
            advice = "最晚要熬到 \(clockText(latestEnd)) 才下课，回寝室早点躺下，把觉补回来比什么都强。"
        } else if missRate > 50 {
            advice = "一周 \(earlyDays) 天早八（最早 \(clockText(earliestStart))），前一晚把早餐备好，边走边啃也比空着强。"
        } else if breath <= days / 2 {
            advice = "半天几乎排满，一周只有 \(breath) 个半天能喘气。找个小半天出去透口气，别把自己焊在教室里。"
        } else if score >= 82 {
            advice = "堪称养生范本：早饭吃得上、\(clockText(latestEnd)) 就能收工、还有 \(breath) 个半天自由支配。"
        } else {
            advice = "整体还行，主要短板是「\(weakest)」，稍微挪一挪就更舒服了。"
        }

        return HealthIndex(
            breakfastMissRate: missRate, earlyDays: earlyDays, weekDays: days,
            breakfastTag: breakfastTag,
            latestEndText: latestEnd >= 0 ? clockText(latestEnd) : "--:--",
            latestDay: latestDay,
            nightRisk: nightRisk, nightRiskLevel: nightRiskLevel,
            earliestStartText: earliestStart >= 0 ? clockText(earliestStart) : "--:--",
            breathHalfDays: breath, totalHalfDays: totalHalf,
            score: score, level: level, advice: advice
        )
    }

    // MARK: 课程坐牢指数

    enum DayFlag: Int {
        case free = 0, busy = 1, am = 2, pm = 3, full = 4
        var label: String {
            switch self {
            case .free: return "无课"
            case .busy: return "有课"
            case .am: return "上午坐牢"
            case .pm: return "下午坐牢"
            case .full: return "全天坐牢"
            }
        }
    }

    struct PrisonIndex {
        let chain4Count: Int
        let maxContinuousMinutes: Int
        let maxContinuousText: String
        let maxContinuousDay: Int?
        let maxContinuousPeriods: Int
        let amPrisonDays: Int
        let pmPrisonDays: Int
        let fullPrisonDays: Int
        let dayFlags: [DayFlag]
        let score: Int
        let level: String
        let roast: String
    }

    static func prisonIndex(courses: [Course], week: Int, periods: [PeriodTime],
                            weekDays: Int = 7) -> PrisonIndex {
        let weekCourses = courses.filter { $0.occurs(inWeek: week) }
        let days = min(max(weekDays, 1), 7)
        guard !weekCourses.isEmpty else {
            return PrisonIndex(
                chain4Count: 0, maxContinuousMinutes: 0, maxContinuousText: "0 分钟",
                maxContinuousDay: nil, maxContinuousPeriods: 0,
                amPrisonDays: 0, pmPrisonDays: 0, fullPrisonDays: 0,
                dayFlags: Array(repeating: .free, count: days),
                score: 0, level: "自由人",
                roast: "本周没课，铁窗也关不住你，尽情享受放风时光。"
            )
        }

        // 午休窗口由作息表反推
        let amEnds = periods
            .filter { (PresetPeriodTime.minutes(of: $0.start) ?? 0) < 12 * 60 }
            .map { PresetPeriodTime.minutes(of: $0.end) ?? 0 }
        let pmStarts = periods
            .filter { (12 * 60..<(18 * 60)).contains(PresetPeriodTime.minutes(of: $0.start) ?? 0) }
            .map { PresetPeriodTime.minutes(of: $0.start) ?? 0 }
        let lunchStart = amEnds.max() ?? 12 * 60
        let lunchEnd = pmStarts.min() ?? 14 * 60
        let hasLunch = lunchEnd - lunchStart >= 30

        var chain4 = 0, maxMinutes = 0, maxPeriods = 0
        var maxDay: Int?, amDays = 0, pmDays = 0, fullDays = 0
        var flags: [DayFlag] = []

        for day in 1...days {
            let list = weekCourses.filter { $0.dayOfWeek == day }
                .sorted { $0.startPeriod < $1.startPeriod }
            guard let first = list.first else {
                flags.append(.free)
                continue
            }
            var segments: [(start: Int, end: Int)] = []
            var segmentStart = first.startPeriod, segmentEnd = first.endPeriod
            for course in list.dropFirst() {
                if course.startPeriod <= segmentEnd + 1 {
                    segmentEnd = max(segmentEnd, course.endPeriod)
                } else {
                    segments.append((segmentStart, segmentEnd))
                    segmentStart = course.startPeriod
                    segmentEnd = course.endPeriod
                }
            }
            segments.append((segmentStart, segmentEnd))

            var dayMaxMinutes = 0, dayMaxPeriods = 0
            for segment in segments {
                let count = segment.end - segment.start + 1
                if count >= 4 { chain4 += 1 }
                let start = periodStartMin(periods, segment.start)
                let end = periodEndMin(periods, segment.end)
                var duration = max(end - start, 0)
                if hasLunch {
                    let overlap = min(end, lunchEnd) - max(start, lunchStart)
                    if overlap > 0 { duration -= overlap }
                }
                if duration > dayMaxMinutes {
                    dayMaxMinutes = duration
                    dayMaxPeriods = count
                }
            }
            if dayMaxMinutes > maxMinutes {
                maxMinutes = dayMaxMinutes
                maxPeriods = dayMaxPeriods
                maxDay = day - 1
            }

            func longestRun(from: Int, to: Int) -> Int {
                var best = 0
                for segment in segments {
                    var run = 0
                    for period in segment.start...segment.end {
                        if (from..<to).contains(periodStartMin(periods, period)) {
                            run += 1
                            best = max(best, run)
                        } else {
                            run = 0
                        }
                    }
                }
                return best
            }
            let amLock = longestRun(from: 0, to: 12 * 60) >= 4
            let pmLock = longestRun(from: 12 * 60, to: 18 * 60) >= 4
            if amLock { amDays += 1 }
            if pmLock { pmDays += 1 }
            if amLock, pmLock { fullDays += 1 }
            flags.append(amLock && pmLock ? .full : amLock ? .am : pmLock ? .pm : .busy)
        }

        let chainScore = min(Double(chain4) * 100 / 6, 100)
        let durationScore = min(max((Double(maxMinutes) - 90) / 150 * 100, 0), 100)
        let dayScore = min(Double(amDays + pmDays) * 100 / 6, 100)
        let score = min(max(Int(chainScore * 0.40 + durationScore * 0.35 + dayScore * 0.25), 0), 100)
        let level = score >= 85 ? "终身监禁"
            : score >= 70 ? "重刑犯"
            : score >= 52 ? "有期徒刑"
            : score >= 32 ? "取保候审"
            : score >= 15 ? "缓刑观察" : "自由人"

        let dayMarks = ["一", "二", "三", "四", "五", "六", "日"]
        let dayText = maxDay.map { "周\(dayMarks[$0])" } ?? "本周"
        let roast: String
        if score >= 85 {
            roast = "这已经不是上课，是服刑。\(dayText) 连着 \(maxPeriods) 节不让走，建议直接在教室搭个铺。"
        } else if score >= 70 {
            roast = "\(dayText) 一天坐穿 \(maxPeriods) 节（\(durationText(maxMinutes))），铁窗泪提前流干了。"
        } else if fullDays > 0 {
            roast = "有 \(fullDays) 天被上午下午两头封死，记得提前囤好干粮和水，放风时间另算。"
        } else if score >= 52 {
            roast = "上午下午轮着坐，一周 \(chain4) 段连堂，屁股和椅子之间已经产生感情了。"
        } else if amDays > 0, pmDays == 0 {
            roast = "\(amDays) 天上午直接焊死在座位上，好在下午还能放放风。"
        } else if pmDays > 0, amDays == 0 {
            roast = "\(pmDays) 天下午连轴转，上午倒是可以睡个懒觉，血赚。"
        } else if score >= 15 {
            roast = "一周就 \(chain4) 段连堂，这叫劳逸结合，谈不上坐牢。"
        } else {
            roast = "几乎没有连堂，你自由得像风，教室的门根本关不住你。"
        }

        return PrisonIndex(
            chain4Count: chain4,
            maxContinuousMinutes: maxMinutes,
            maxContinuousText: durationText(maxMinutes),
            maxContinuousDay: maxDay,
            maxContinuousPeriods: maxPeriods,
            amPrisonDays: amDays, pmPrisonDays: pmDays, fullPrisonDays: fullDays,
            dayFlags: flags, score: score, level: level, roast: roast
        )
    }

    // MARK: 空闲时间块分析

    enum FreeCategory: Int {
        case fragment = 0 // ≤30 分钟
        case short = 1    // 30 分钟 – 2 小时
        case big = 2      // 2 小时以上
        var label: String {
            switch self {
            case .fragment: return "碎片化"
            case .short: return "短空闲"
            case .big: return "完整大段"
            }
        }
    }

    struct FreeBlock: Identifiable {
        var id: String { "\(dayOfWeek)-\(startMin)-\(endMin)" }
        let dayOfWeek: Int
        let startMin: Int
        let endMin: Int
        let category: FreeCategory
        let tag: String?
        var minutes: Int { endMin - startMin }
        var rangeText: String { "\(clockText(startMin))–\(clockText(endMin))" }
    }

    struct FreeBlockAnalysis {
        let dayWindowStart: Int
        let dayWindowEnd: Int
        let blocks: [FreeBlock]
        let totalFreeMinutes: Int
        let avgFreeMinutes: Int
        let bigCount: Int
        let bigMinutes: Int
        let shortCount: Int
        let shortMinutes: Int
        let fragCount: Int
        let fragMinutes: Int
    }

    static func freeBlockAnalysis(courses: [Course], week: Int, periods: [PeriodTime],
                                  weekDays: Int,
                                  busyBlocks: [BusyBlock] = []) -> FreeBlockAnalysis {
        let empty = FreeBlockAnalysis(
            dayWindowStart: 0, dayWindowEnd: 0, blocks: [], totalFreeMinutes: 0,
            avgFreeMinutes: 0, bigCount: 0, bigMinutes: 0, shortCount: 0,
            shortMinutes: 0, fragCount: 0, fragMinutes: 0
        )
        guard !periods.isEmpty else { return empty }
        let windowStart = periods.map { PresetPeriodTime.minutes(of: $0.start) ?? 0 }.min() ?? 0
        let windowEnd = periods.map { PresetPeriodTime.minutes(of: $0.end) ?? 0 }.max() ?? 0
        guard windowEnd > windowStart else { return empty }

        let days = min(max(weekDays, 1), 7)
        let weekCourses = courses.filter { $0.occurs(inWeek: week) }

        func makeBlock(day: Int, start: Int, end: Int) -> FreeBlock {
            let minutes = end - start
            let category: FreeCategory = minutes > 120 ? .big : minutes > 30 ? .short : .fragment
            let tag: String?
            if start < 14 * 60, end > 12 * 60 {
                tag = "适合午休"
            } else if category == .big, end <= 12 * 60 {
                tag = "适合自习"
            } else if category == .big, start >= 12 * 60 {
                tag = "适合外出"
            } else {
                tag = nil
            }
            return FreeBlock(dayOfWeek: day, startMin: start, endMin: end,
                             category: category, tag: tag)
        }

        var blocks: [FreeBlock] = []
        for day in 1...days {
            var intervals: [(Int, Int)] = weekCourses
                .filter { $0.dayOfWeek == day }
                .map { (periodStartMin(periods, $0.startPeriod),
                        periodEndMin(periods, $0.endPeriod)) }
            intervals += busyBlocks.filter { $0.dayOfWeek == day }
                .map { ($0.startMin, $0.endMin) }
            let sorted = intervals
                .map { (max($0.0, windowStart), min($0.1, windowEnd)) }
                .filter { $0.1 > $0.0 }
                .sorted { $0.0 < $1.0 }
            var merged: [(Int, Int)] = []
            for interval in sorted {
                if let last = merged.last, interval.0 <= last.1 {
                    merged[merged.count - 1] = (last.0, max(last.1, interval.1))
                } else {
                    merged.append(interval)
                }
            }
            var cursor = windowStart
            for interval in merged {
                if interval.0 > cursor {
                    blocks.append(makeBlock(day: day, start: cursor, end: interval.0))
                }
                cursor = max(cursor, interval.1)
                if cursor >= windowEnd { break }
            }
            if cursor < windowEnd {
                blocks.append(makeBlock(day: day, start: cursor, end: windowEnd))
            }
        }

        func totals(_ category: FreeCategory) -> (count: Int, minutes: Int) {
            let matched = blocks.filter { $0.category == category }
            return (matched.count, matched.reduce(0) { $0 + $1.minutes })
        }
        let big = totals(.big), short = totals(.short), fragment = totals(.fragment)
        let total = blocks.reduce(0) { $0 + $1.minutes }
        return FreeBlockAnalysis(
            dayWindowStart: windowStart, dayWindowEnd: windowEnd, blocks: blocks,
            totalFreeMinutes: total, avgFreeMinutes: total / days,
            bigCount: big.count, bigMinutes: big.minutes,
            shortCount: short.count, shortMinutes: short.minutes,
            fragCount: fragment.count, fragMinutes: fragment.minutes
        )
    }
}

// MARK: - 洞察统计 UI

/// 课表洞察页。主代理接线：放入任一 Tab，依赖 @EnvironmentObject CourseStore。
struct StatsView: View {
    @EnvironmentObject private var store: CourseStore
    @StateObject private var metaStore = CourseMetaStore()
    @StateObject private var busyStore = BusyBlockStore()
    @StateObject private var presetStore = SchedulePresetStore()

    @AppStorage("yuyu.showWeekend") private var showWeekend = true
    @AppStorage("yuyu.tuitionFee") private var tuitionFee = 6000
    @AppStorage("yuyu.majorName") private var majorName = ""
    /// 0 = 自动（max(16, 课程最晚结束周)）；原项目默认 16 周、可在设置改 4–30。
    @AppStorage("yuyu.termWeeks") private var termWeeksSetting = 0

    @State private var week: Int = TermCalendar.currentWeek()
    @State private var showingMetaEditor = false
    @State private var showingBusyEditor = false

    private let dayMarks = ["一", "二", "三", "四", "五", "六", "日"]

    private var termWeeks: Int {
        if termWeeksSetting > 0 { return min(max(termWeeksSetting, 4), 30) }
        return max(16, store.courses.map(\.endWeek).max() ?? 16)
    }

    private var periods: [PeriodTime] { presetStore.currentPeriodTimes }
    private var statDays: Int { showWeekend ? 7 : 5 }

    var body: some View {
        let bundle = CourseStatsCalculator.compute(
            courses: store.courses, week: week, termWeeks: termWeeks, periods: periods
        )
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                header(bundle: bundle)
                weekPicker
                if store.courses.isEmpty {
                    emptyCard("还没有课程\n先在课表页添加课程，再来看统计")
                } else if !bundle.hasData {
                    emptyCard("本周没有课程\n切到有课的周次再来查看统计")
                } else {
                    overviewCard(bundle: bundle)
                    semesterCard
                    tuitionCard(bundle: bundle)
                    slotCard(bundle: bundle)
                    typeCard
                    densityCard(bundle: bundle)
                    healthCard
                    prisonCard
                    freeCard
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 20)
        }
        .onAppear { week = min(max(week, 1), termWeeks) }
        .sheet(isPresented: $showingMetaEditor) {
            CourseMetaEditorView(
                courseNames: Array(Set(store.courses.map(\.name))).sorted(),
                metaStore: metaStore
            )
        }
        .sheet(isPresented: $showingBusyEditor) {
            BusyBlockEditorView(weekDays: statDays) { block in
                busyStore.add(block)
            }
        }
    }

    // MARK: 头部与周次

    private func header(bundle: CourseStatsCalculator.Bundle) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("课表洞察")
                .font(.title2.bold())
            Text(bundle.hasData
                 ? "第 \(bundle.week) 周 · 共 \(bundle.weekCourses.count) 个时段 · \(bundle.distinctCourseCount) 门课"
                 : "暂无课表数据")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }

    private var weekPicker: some View {
        HStack(spacing: 10) {
            Button {
                week = max(week - 1, 1)
            } label: {
                Image(systemName: "chevron.left")
                    .frame(width: 34, height: 34)
            }
            .buttonStyle(.plain)
            .glassCapsule()
            .disabled(week <= 1)

            Text("第 \(week) 周\(week == TermCalendar.currentWeek() ? " · 本周" : "")")
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity)

            Button {
                week = min(week + 1, termWeeks)
            } label: {
                Image(systemName: "chevron.right")
                    .frame(width: 34, height: 34)
            }
            .buttonStyle(.plain)
            .glassCapsule()
            .disabled(week >= termWeeks)

            Toggle("周末", isOn: $showWeekend)
                .labelsHidden()
                .accessibilityLabel("统计包含周六周日")
            Text("含周末")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(8)
        .glassCard(cornerRadius: 20)
    }

    private func emptyCard(_ text: String) -> some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 28)
            .glassCard(cornerRadius: 20)
    }

    // MARK: 通用卡片

    private func card<Content: View>(
        title: String, icon: String, color: Color,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(title, systemImage: icon)
                .font(.headline)
                .foregroundStyle(color)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .glassCard(cornerRadius: 20)
    }

    private func metric(_ title: String, _ value: String, _ detail: String = "") -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(.title3.bold())
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            if !detail.isEmpty {
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func progressBar(_ fraction: Double, color: Color) -> some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.08))
                Capsule().fill(color.gradient)
                    .frame(width: geo.size.width * min(max(fraction, 0), 1))
            }
        }
        .frame(height: 8)
    }

    // MARK: 本周总览

    private func overviewCard(bundle: CourseStatsCalculator.Bundle) -> some View {
        card(title: "本周总览", icon: "chart.bar.fill", color: .teal) {
            HStack(alignment: .top) {
                metric("周课时", "\(bundle.totalLessons) 节",
                       "\(bundle.distinctCourseCount) 门课")
                metric("早八", "\(bundle.earlyCount) 次",
                       "\(bundle.earlyPercent)% · \(bundle.earlyLevel)")
                metric("晚课", "\(bundle.lateCount) 次",
                       "\(bundle.latePercent)% · \(bundle.lateLevel)")
            }
            HStack(alignment: .top) {
                metric("最长连堂", "\(bundle.maxConsecutive) 节",
                       "连堂 \(bundle.consecutiveCount) 段")
                metric("尴尬空档", "\(bundle.gapCount) 次",
                       "共 \(bundle.gapMinutes) 分钟")
                metric("周课间", CourseStatsCalculator.durationText(bundle.breakMinutes))
            }
            Text("单周累计 \(bundle.oddLessons) 节 · 双周累计 \(bundle.evenLessons) 节（全学期）")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: 学期进度

    private var progress: CourseStatsCalculator.SemesterProgress {
        CourseStatsCalculator.semesterProgress(
            courses: store.courses,
            currentWeek: TermCalendar.currentWeek(),
            termWeeks: termWeeks
        )
    }

    private var semesterCard: some View {
        let progress = self.progress
        return card(title: "学期进度追踪", icon: "chart.line.uptrend.xyaxis", color: .indigo) {
            HStack(alignment: .firstTextBaseline) {
                Text("\(progress.percent)%")
                    .font(.largeTitle.bold())
                Spacer()
                Text("已上 \(progress.doneLessons) / \(progress.totalLessons) 节")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            progressBar(Double(progress.percent) / 100, color: .indigo)
            HStack(alignment: .top) {
                metric("剩余课时", "\(progress.remainLessons) 节")
                metric("满课天数换算", "\(progress.daysEquivalent) 天", "按 8 节/天")
                metric("距考试周", "\(progress.weeksToExam) 周",
                       "考前剩 \(progress.remainBeforeExam) 节")
            }
            Stepper("学期周数：\(termWeeks) 周\(termWeeksSetting == 0 ? "（自动）" : "")",
                    value: Binding(
                        get: { termWeeks },
                        set: { termWeeksSetting = $0 }
                    ),
                    in: 4...30)
                .font(.subheadline)
        }
    }

    // MARK: 学费换算

    private var tuitionInfo: (major: String, fee: Int)? {
        MajorFee.lookup(majorName)
    }

    private var tuition: Int { tuitionInfo?.fee ?? tuitionFee }

    private func tuitionCard(bundle: CourseStatsCalculator.Bundle) -> some View {
        let progress = self.progress
        let perLesson = progress.totalLessons > 0
            ? Double(tuition) / Double(progress.totalLessons) : 0
        let consumed = perLesson * Double(progress.doneLessons)
        return card(title: "学费换算", icon: "wallet.pass.fill", color: .orange) {
            TextField("专业名（填了自动匹配年学费，如：数据科学与大数据技术）",
                      text: $majorName)
                .textFieldStyle(.roundedBorder)
                .font(.subheadline)
            if let info = tuitionInfo {
                Text("已匹配「\(info.major)」年学费 ¥\(info.fee)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Stepper("年学费：¥\(tuitionFee)",
                        value: $tuitionFee, in: 0...1_000_000, step: 100)
                    .font(.subheadline)
            }
            HStack(alignment: .top) {
                metric("每节课", String(format: "¥%.1f", perLesson),
                       "¥\(tuition) ÷ \(progress.totalLessons) 节")
                metric("已燃烧", "¥\(Int(consumed))", "学费回本进度")
                metric("本周价值", "¥\(Int(perLesson * Double(bundle.totalLessons)))",
                       "\(bundle.totalLessons) 节")
            }
            progressBar(tuition > 0 ? consumed / Double(tuition) : 0, color: .orange)
            Text("每日上课价值：" + (0..<7).map { day in
                "周\(dayMarks[day]) ¥\(Int(perLesson * Double(bundle.dailyLessons[day])))"
            }.joined(separator: " · "))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: 时段分布

    private func slotCard(bundle: CourseStatsCalculator.Bundle) -> some View {
        let slots: [(name: String, lessons: Int, color: Color)] = [
            ("上午", bundle.morningLessons, .orange),
            ("下午", bundle.afternoonLessons, .teal),
            ("晚上", bundle.eveningLessons, .indigo),
        ]
        return card(title: "时段分布画像", icon: "sun.max.fill", color: .indigo) {
            Chart(slots, id: \.name) { slot in
                SectorMark(
                    angle: .value("节数", slot.lessons),
                    innerRadius: .ratio(0.62),
                    angularInset: 2
                )
                .foregroundStyle(slot.color)
                .annotation(position: .overlay) {
                    if slot.lessons > 0 {
                        Text("\(slot.lessons)")
                            .font(.caption.bold())
                            .foregroundStyle(.white)
                    }
                }
            }
            .frame(height: 170)
            .chartLegend(position: .bottom)
            Text("共 \(bundle.totalLessons) 节 / 周 · 按开始节次钟点划分（<12 上午，12–18 下午，≥18 晚间）")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: 类型画像

    private var typeCard: some View {
        let portrait = CourseStatsCalculator.typePortrait(
            courses: store.courses, overrides: metaStore.metaByName
        )
        let majorPercent = portrait.totalLessons > 0
            ? portrait.majorLessons * 100 / portrait.totalLessons : 0
        return card(title: "课程类型画像", icon: "square.grid.2x2.fill", color: .purple) {
            Chart(portrait.items) { item in
                BarMark(
                    x: .value("全学期节数", item.lessons),
                    y: .value("类型", item.type.label)
                )
                .foregroundStyle(by: .value("类型", item.type.label))
                .annotation(position: .trailing) {
                    Text("\(item.lessons) 节 · \(String(format: "%.1f", item.credits)) 学分")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(height: CGFloat(max(portrait.items.count, 1)) * 44 + 20)
            .chartLegend(.hidden)

            HStack(alignment: .top) {
                metric("总学分（估）", String(format: "%.1f", portrait.totalCredits),
                       "未设学分按周节数估")
                metric("每学分课时", String(format: "%.1f 节", portrait.creditsGold),
                       "越高学分越难拿")
                metric("专业课占比", "\(majorPercent)%",
                       "水课 \(100 - majorPercent)%")
            }
            progressBar(Double(majorPercent) / 100, color: .purple)
            Text("专业课 \(portrait.majorLessons) 节 vs 水课（非专业课）\(portrait.softLessons) 节 · 类型按课名推断，可手动调整")
                .font(.caption)
                .foregroundStyle(.secondary)
            Button("调整课程类型标签") { showingMetaEditor = true }
                .font(.subheadline.weight(.semibold))
        }
    }

    // MARK: 周度密度

    private func densityCard(bundle: CourseStatsCalculator.Bundle) -> some View {
        card(title: "周度密度", icon: "equal.circle.fill", color: .indigo) {
            Chart(Array(bundle.dailyLessons.enumerated()), id: \.offset) { day, lessons in
                BarMark(
                    x: .value("星期", "周\(dayMarks[day])"),
                    y: .value("节数", lessons)
                )
                .foregroundStyle(
                    day == bundle.deathDay ? Color.red.gradient : Color.teal.gradient
                )
                .annotation(position: .top) {
                    Text("\(lessons)")
                        .font(.caption2.bold())
                        .foregroundStyle(.secondary)
                }
            }
            .frame(height: 160)
            HStack {
                if let death = bundle.deathDay {
                    Label("最忙：周\(dayMarks[death]) \(bundle.dailyLessons[death]) 节",
                          systemImage: "flame.fill")
                        .foregroundStyle(.red)
                }
                Spacer()
                if let happy = bundle.happyDay {
                    Label("最闲：周\(dayMarks[happy]) \(bundle.dailyLessons[happy]) 节",
                          systemImage: "leaf.fill")
                        .foregroundStyle(.green)
                }
            }
            .font(.caption.weight(.semibold))
        }
    }

    // MARK: 作息健康指数

    private var healthCard: some View {
        let health = CourseStatsCalculator.healthIndex(
            courses: store.courses, week: week, periods: periods, weekDays: statDays
        )
        return card(title: "作息健康指数", icon: "leaf.fill", color: .green) {
            HStack(alignment: .firstTextBaseline) {
                Text("\(health.score)")
                    .font(.largeTitle.bold())
                    .foregroundStyle(.green)
                Text(health.level)
                    .font(.headline)
                Spacer()
                Text("早餐缺失率 \(health.breakfastMissRate)%")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            progressBar(Double(health.score) / 100, color: .green)
            HStack(alignment: .top) {
                metric("早八天数", "\(health.earlyDays)/\(health.weekDays) 天",
                       health.breakfastTag)
                metric("最晚下课", health.latestEndText,
                       health.latestDay.map { "周\(dayMarks[$0])" } ?? "")
                metric("熬夜风险", health.nightRisk,
                       "最早 \(health.earliestStartText) 上课")
            }
            Text("喘息半天 \(health.breathHalfDays)/\(health.totalHalfDays) 个")
                .font(.subheadline)
            Text(health.advice)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: 课程坐牢指数

    private var prisonCard: some View {
        let prison = CourseStatsCalculator.prisonIndex(
            courses: store.courses, week: week, periods: periods, weekDays: statDays
        )
        return card(title: "课程坐牢指数", icon: "chair.fill", color: .red) {
            HStack(alignment: .firstTextBaseline) {
                Text("\(prison.score)")
                    .font(.largeTitle.bold())
                    .foregroundStyle(.red)
                Text(prison.level)
                    .font(.headline)
                Spacer()
                Text("4 节连堂 \(prison.chain4Count) 段")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            progressBar(Double(prison.score) / 100, color: .red)
            HStack(alignment: .top) {
                metric("最长连续", prison.maxContinuousText,
                       prison.maxContinuousDay.map {
                           "周\(dayMarks[$0]) · \(prison.maxContinuousPeriods) 节"
                       } ?? "")
                metric("上午坐牢", "\(prison.amPrisonDays) 天")
                metric("下午坐牢", "\(prison.pmPrisonDays) 天",
                       "全天 \(prison.fullPrisonDays) 天")
            }
            HStack(spacing: 6) {
                ForEach(Array(prison.dayFlags.enumerated()), id: \.offset) { day, flag in
                    VStack(spacing: 2) {
                        Text("周\(dayMarks[day])")
                            .font(.caption2.weight(.semibold))
                        Text(flag.label)
                            .font(.system(size: 9))
                            .foregroundStyle(flag == .free ? Color.green
                                             : flag == .busy ? Color.secondary : Color.red)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .background(Color.primary.opacity(0.05),
                                in: RoundedRectangle(cornerRadius: 8))
                }
            }
            Text(prison.roast)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: 空闲时间块

    private var freeCard: some View {
        let analysis = CourseStatsCalculator.freeBlockAnalysis(
            courses: store.courses, week: week, periods: periods,
            weekDays: statDays, busyBlocks: busyStore.blocks
        )
        let bigBlocks = analysis.blocks
            .filter { $0.category == .big }
            .sorted { $0.minutes > $1.minutes }
        return card(title: "空闲时间块分析", icon: "hourglass", color: .green) {
            Text("窗口 \(String(format: "%02d:%02d", analysis.dayWindowStart / 60, analysis.dayWindowStart % 60))–\(String(format: "%02d:%02d", analysis.dayWindowEnd / 60, analysis.dayWindowEnd % 60)) · 跟随作息表")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(alignment: .top) {
                metric("周空闲总量", CourseStatsCalculator.durationText(analysis.totalFreeMinutes),
                       "日均 \(CourseStatsCalculator.durationText(analysis.avgFreeMinutes))")
                metric("完整大段", "\(analysis.bigCount) 块",
                       CourseStatsCalculator.durationText(analysis.bigMinutes))
                metric("短空闲 / 碎片", "\(analysis.shortCount) / \(analysis.fragCount) 块",
                       "\(CourseStatsCalculator.durationText(analysis.shortMinutes)) / \(CourseStatsCalculator.durationText(analysis.fragMinutes))")
            }
            if bigBlocks.isEmpty {
                Text("本周没有 2 小时以上的完整大段空闲。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                Text("大段空闲推荐")
                    .font(.subheadline.weight(.semibold))
                ForEach(bigBlocks.prefix(6)) { block in
                    HStack {
                        Text("周\(dayMarks[block.dayOfWeek - 1])")
                            .font(.caption.weight(.bold))
                            .frame(width: 34, alignment: .leading)
                        Text(block.rangeText)
                            .font(.subheadline.monospacedDigit())
                        Text(CourseStatsCalculator.durationText(block.minutes))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if let tag = block.tag {
                            Text(tag)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.green)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Color.green.opacity(0.14), in: Capsule())
                        }
                    }
                }
            }

            Divider()
            HStack {
                Text("已添加事务（每周重复）")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button("添加事务") { showingBusyEditor = true }
                    .font(.subheadline.weight(.semibold))
            }
            if busyStore.blocks.isEmpty {
                Text("把社团例会、兼职等固定占用加进来，空闲分析会把它们扣掉。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(busyStore.blocks) { block in
                    HStack {
                        Text("周\(dayMarks[block.dayOfWeek - 1])")
                            .font(.caption.weight(.bold))
                        Text(block.title)
                            .font(.subheadline)
                        Text(String(format: "%02d:%02d–%02d:%02d",
                                    block.startMin / 60, block.startMin % 60,
                                    block.endMin / 60, block.endMin % 60))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button(role: .destructive) {
                            busyStore.remove(block)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }
}

// MARK: - 课程类型标签编辑（对照原 MetaSheet）

struct CourseMetaEditorView: View {
    let courseNames: [String]
    @ObservedObject var metaStore: CourseMetaStore
    @Environment(\.dismiss) private var dismiss
    @State private var drafts: [String: CourseMeta] = [:]

    var body: some View {
        NavigationStack {
            Form {
                ForEach(courseNames, id: \.self) { name in
                    Section(name) {
                        Picker("类型", selection: binding(for: name, keyPath: \.type)) {
                            ForEach(CourseType.allCases) { type in
                                Text(type.label).tag(type)
                            }
                        }
                        HStack {
                            Text("学分")
                            Spacer()
                            TextField("0 = 按周节数估",
                                      value: binding(for: name, keyPath: \.credits),
                                      format: .number.precision(.fractionLength(0...1)))
                                .keyboardType(.decimalPad)
                                .multilineTextAlignment(.trailing)
                                .frame(width: 130)
                        }
                        Toggle("硬核课", isOn: binding(for: name, keyPath: \.isHard))
                    }
                }
            }
            .navigationTitle("调整课程类型标签")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        for (name, meta) in drafts {
                            metaStore.setMeta(meta, for: name)
                        }
                        dismiss()
                    }
                }
            }
            .onAppear {
                drafts = Dictionary(uniqueKeysWithValues: courseNames.map { name in
                    (name, metaStore.meta(for: name)
                        ?? CourseMeta(type: CourseType.infer(name: name)))
                })
            }
        }
    }

    private func binding<Value>(
        for name: String, keyPath: WritableKeyPath<CourseMeta, Value>
    ) -> Binding<Value> {
        Binding(
            get: { (drafts[name] ?? CourseMeta())[keyPath: keyPath] },
            set: { newValue in
                var meta = drafts[name] ?? CourseMeta(type: CourseType.infer(name: name))
                meta[keyPath: keyPath] = newValue
                drafts[name] = meta
            }
        )
    }
}

// MARK: - 添加事务占用（对照原 BusyBlockDialog）

struct BusyBlockEditorView: View {
    let weekDays: Int
    var onConfirm: (BusyBlock) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var title = ""
    @State private var dayOfWeek = 1
    @State private var start = Calendar.current.date(
        bySettingHour: 19, minute: 0, second: 0, of: Date()) ?? Date()
    @State private var end = Calendar.current.date(
        bySettingHour: 20, minute: 0, second: 0, of: Date()) ?? Date()

    private let dayMarks = ["一", "二", "三", "四", "五", "六", "日"]

    private var startMin: Int {
        let comps = Calendar.current.dateComponents([.hour, .minute], from: start)
        return (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
    }

    private var endMin: Int {
        let comps = Calendar.current.dateComponents([.hour, .minute], from: end)
        return (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("事务名称（如：社团例会）", text: $title)
                Picker("星期（每周重复）", selection: $dayOfWeek) {
                    ForEach(1...min(max(weekDays, 1), 7), id: \.self) { day in
                        Text("周\(dayMarks[day - 1])").tag(day)
                    }
                }
                DatePicker("开始", selection: $start, displayedComponents: .hourAndMinute)
                DatePicker("结束", selection: $end, displayedComponents: .hourAndMinute)
                if endMin <= startMin {
                    Text("结束时间要晚于开始时间")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            .navigationTitle("添加事务占用")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("添加") {
                        onConfirm(BusyBlock(
                            title: title.trimmingCharacters(in: .whitespaces),
                            dayOfWeek: dayOfWeek,
                            startMin: startMin,
                            endMin: endMin
                        ))
                        dismiss()
                    }
                    .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty
                              || endMin <= startMin)
                }
            }
        }
    }
}
