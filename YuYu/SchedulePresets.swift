import Foundation
import SwiftUI

// MARK: - 多作息预设
//
// 对照原 Android 项目：
// - data/model/Models.kt `defaultPeriodTimes()`：新余学院默认 12 节作息（主教学楼）。
// - ui/profile/SettingsEditors.kt `PeriodEditorDialog`：只有两个预设按钮
//   「主教学楼 / 其它教学楼」，两者仅第 3、4 节不同（其它教学楼 10:00–10:45 / 10:50–11:35，
//   其余节次与默认表相同）。原项目没有更多预设，这里不虚构。
// - data/local/SettingsStore.kt `periodTimesJson`：用户可逐节改作息并持久化，
//   这里对应 `SchedulePresetStore.customPeriods`（自定义表优先于所选预设）。

/// 一节作息的可持久化表示（Models.swift 的 `PeriodTime` 未做 Codable，这里补一份）。
struct PresetPeriodTime: Codable, Equatable, Identifiable {
    var id: Int { period }
    let period: Int
    let start: String // "HH:mm"
    let end: String   // "HH:mm"

    var periodTime: PeriodTime { PeriodTime(period: period, start: start, end: end) }

    /// 当日 0 点起的分钟数，格式不对时返回 nil。
    static func minutes(of text: String) -> Int? {
        let parts = text.split(separator: ":")
        guard parts.count == 2, let hour = Int(parts[0]), let minute = Int(parts[1]),
              (0...23).contains(hour), (0...59).contains(minute) else { return nil }
        return hour * 60 + minute
    }

    var startMinutes: Int { Self.minutes(of: start) ?? 0 }
    var endMinutes: Int { Self.minutes(of: end) ?? 0 }
}

struct SchedulePreset: Identifiable, Equatable {
    let id: String
    let name: String
    let detail: String
    let periods: [PresetPeriodTime]

    var periodTimes: [PeriodTime] { periods.map(\.periodTime) }
}

enum SchedulePresets {
    /// 主教学楼：与 Models.swift 的 `periodTimes` / 原 `defaultPeriodTimes()` 完全一致。
    static let mainBuilding = SchedulePreset(
        id: "main-building",
        name: "主教学楼",
        detail: "第 3 节 10:15 开始（默认作息）",
        periods: periodTimes.map { PresetPeriodTime(period: $0.period, start: $0.start, end: $0.end) }
    )

    /// 其它教学楼：仅第 3、4 节提前（对照 SettingsEditors.kt 的 preset == 1 分支）。
    static let otherBuildings = SchedulePreset(
        id: "other-buildings",
        name: "其它教学楼",
        detail: "第 3 节 10:00–10:45，第 4 节 10:50–11:35，其余同主教学楼",
        periods: mainBuilding.periods.map { item in
            switch item.period {
            case 3: return PresetPeriodTime(period: 3, start: "10:00", end: "10:45")
            case 4: return PresetPeriodTime(period: 4, start: "10:50", end: "11:35")
            default: return item
            }
        }
    )

    static let all: [SchedulePreset] = [mainBuilding, otherBuildings]

    static func preset(id: String?) -> SchedulePreset {
        all.first { $0.id == id } ?? mainBuilding
    }
}

// MARK: - 课程稳定标识与隐藏课程
//
// 对照原项目 CourseBlock.stableKey（name|dayOfWeek|startPeriod|endPeriod|teacher|className）
// 与 SettingsStore.hiddenCourses（本地隐藏集合，仅影响显示，不影响同步数据）。
// iOS 的 Course 没有 className，末段留空以保持拼接形状一致；
// 刻意不用 Course.id（UUID），这样教务重新同步生成新 id 后隐藏状态仍对得上。

extension Course {
    var stableKey: String {
        [name, String(dayOfWeek), String(startPeriod), String(endPeriod), teacher, ""]
            .joined(separator: "|")
    }

    /// 本课实际出现的周次集合（考虑单双周）。
    var weekSet: Set<Int> {
        guard endWeek >= startWeek else { return [] }
        return Set((startWeek...endWeek).filter { occurs(inWeek: $0) })
    }

    var lessonCount: Int { max(endPeriod - startPeriod + 1, 0) }
}

/// 隐藏课程集合的持久化（UserDefaults，JSON 数组；空集时删 key，对照原 setHiddenCourses）。
enum HiddenCourses {
    static let defaultsKey = "yuyu.hiddenCourses"

    static func load(defaults: UserDefaults = .standard) -> Set<String> {
        guard let data = defaults.data(forKey: defaultsKey),
              let keys = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return Set(keys)
    }

    static func save(_ keys: Set<String>, defaults: UserDefaults = .standard) {
        if keys.isEmpty {
            defaults.removeObject(forKey: defaultsKey)
        } else if let data = try? JSONEncoder().encode(Array(keys).sorted()) {
            defaults.set(data, forKey: defaultsKey)
        }
    }

    static func isHidden(_ course: Course, defaults: UserDefaults = .standard) -> Bool {
        load(defaults: defaults).contains(course.stableKey)
    }

    /// 切换隐藏状态，返回切换后的集合。
    @discardableResult
    static func toggle(_ course: Course, defaults: UserDefaults = .standard) -> Set<String> {
        var keys = load(defaults: defaults)
        if keys.contains(course.stableKey) {
            keys.remove(course.stableKey)
        } else {
            keys.insert(course.stableKey)
        }
        save(keys, defaults: defaults)
        return keys
    }

    static func visible(_ courses: [Course], defaults: UserDefaults = .standard) -> [Course] {
        let keys = load(defaults: defaults)
        guard !keys.isEmpty else { return courses }
        return courses.filter { !keys.contains($0.stableKey) }
    }
}

// MARK: - 作息预设 / 隐藏课程的 ObservableObject 封装

/// 供设置页与课表页共享：当前预设、自定义作息、隐藏集合。
/// 主代理接线：以 @StateObject 注入，或直接用上面的静态函数读写。
@MainActor
final class SchedulePresetStore: ObservableObject {
    static let selectedPresetKey = "yuyu.selectedSchedulePreset"
    static let customPeriodsKey = "yuyu.customPeriodTimes"

    @Published private(set) var selectedPresetID: String
    /// 用户逐节改过的作息（对照原 periodTimesJson）；非 nil 时优先于预设。
    @Published private(set) var customPeriods: [PresetPeriodTime]?
    @Published private(set) var hiddenCourseKeys: Set<String>

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        selectedPresetID = SchedulePresets.preset(
            id: defaults.string(forKey: Self.selectedPresetKey)
        ).id
        if let data = defaults.data(forKey: Self.customPeriodsKey) {
            customPeriods = try? JSONDecoder().decode([PresetPeriodTime].self, from: data)
        }
        hiddenCourseKeys = HiddenCourses.load(defaults: defaults)
    }

    var selectedPreset: SchedulePreset { SchedulePresets.preset(id: selectedPresetID) }

    /// 当前生效的作息（自定义优先）。课表页应改用它替代全局 `periodTimes`。
    var currentPeriods: [PresetPeriodTime] { customPeriods ?? selectedPreset.periods }
    var currentPeriodTimes: [PeriodTime] { currentPeriods.map(\.periodTime) }
    var isUsingCustomPeriods: Bool { customPeriods != nil }

    /// 选预设会清掉自定义表（与原项目点预设按钮即覆盖编辑框的语义一致）。
    func selectPreset(_ preset: SchedulePreset) {
        selectedPresetID = preset.id
        defaults.set(preset.id, forKey: Self.selectedPresetKey)
        setCustomPeriods(nil)
    }

    func setCustomPeriods(_ periods: [PresetPeriodTime]?) {
        customPeriods = periods
        if let periods, let data = try? JSONEncoder().encode(periods) {
            defaults.set(data, forKey: Self.customPeriodsKey)
        } else {
            defaults.removeObject(forKey: Self.customPeriodsKey)
        }
    }

    func isHidden(_ course: Course) -> Bool { hiddenCourseKeys.contains(course.stableKey) }

    func toggleHidden(_ course: Course) {
        hiddenCourseKeys = HiddenCourses.toggle(course, defaults: defaults)
    }

    func setHidden(_ course: Course, hidden: Bool) {
        if hidden {
            hiddenCourseKeys.insert(course.stableKey)
        } else {
            hiddenCourseKeys.remove(course.stableKey)
        }
        HiddenCourses.save(hiddenCourseKeys, defaults: defaults)
    }

    func visibleCourses(from courses: [Course]) -> [Course] {
        courses.filter { !hiddenCourseKeys.contains($0.stableKey) }
    }
}

// MARK: - 冲突检测
//
// 对照 ui/schedule/ScheduleArrange.kt `ArrangeState.conflictsOf`：
// 同星期 + 节次区间重叠 + 周次集合有交集才算冲突；
// 原排课模式还排除同名课程（调课时挪走的正是自己），这里用 ignoreSameName 参数保留该行为。

/// 一个待排时段（对照 ArrangeSlot）：周几 + 第几节到第几节。
struct ArrangeSlot: Equatable, Hashable {
    var day: Int   // 1 = 周一 ... 7 = 周日
    var start: Int // 起始节次
    var end: Int   // 结束节次（含）

    var length: Int { max(end - start + 1, 1) }

    var shortText: String {
        let marks = ["一", "二", "三", "四", "五", "六", "日"]
        let dayText = marks[min(max(day - 1, 0), 6)]
        return start == end ? "周\(dayText) \(start)节" : "周\(dayText) \(start)-\(end)节"
    }
}

struct CourseConflict: Identifiable {
    var id: UUID { course.id }
    let course: Course
    /// 重叠的周次（已排序）。
    let overlappingWeeks: [Int]
    /// 重叠的节次区间。
    let overlappingPeriods: ClosedRange<Int>
}

enum ScheduleConflictChecker {
    static func periodsOverlap(_ aStart: Int, _ aEnd: Int, _ bStart: Int, _ bEnd: Int) -> Bool {
        !(aEnd < bStart || aStart > bEnd)
    }

    /// 两门课共同出现的周次（单双周已计入）。
    static func overlappingWeeks(_ a: Course, _ b: Course) -> [Int] {
        a.weekSet.intersection(b.weekSet).sorted()
    }

    static func conflicts(_ a: Course, _ b: Course) -> Bool {
        a.dayOfWeek == b.dayOfWeek
            && periodsOverlap(a.startPeriod, a.endPeriod, b.startPeriod, b.endPeriod)
            && !overlappingWeeks(a, b).isEmpty
    }

    /// 候选课程与现有课表的所有冲突。
    /// - excludingID：编辑已有课程时排除它自己。
    /// - ignoreSameName：对照原排课模式，同名课程不算冲突（调课场景）。
    static func conflicts(
        for candidate: Course,
        in courses: [Course],
        excludingID: UUID? = nil,
        ignoreSameName: Bool = false
    ) -> [CourseConflict] {
        courses.compactMap { other in
            guard other.id != candidate.id, other.id != excludingID else { return nil }
            if ignoreSameName,
               other.name.trimmingCharacters(in: .whitespaces)
                == candidate.name.trimmingCharacters(in: .whitespaces) { return nil }
            guard other.dayOfWeek == candidate.dayOfWeek,
                  periodsOverlap(candidate.startPeriod, candidate.endPeriod,
                                 other.startPeriod, other.endPeriod) else { return nil }
            let weeks = overlappingWeeks(candidate, other)
            guard !weeks.isEmpty else { return nil }
            let lower = max(candidate.startPeriod, other.startPeriod)
            let upper = min(candidate.endPeriod, other.endPeriod)
            return CourseConflict(course: other, overlappingWeeks: weeks,
                                  overlappingPeriods: lower...upper)
        }
    }

    static func hasConflict(
        for candidate: Course,
        in courses: [Course],
        excludingID: UUID? = nil,
        ignoreSameName: Bool = false
    ) -> Bool {
        !conflicts(for: candidate, in: courses,
                   excludingID: excludingID, ignoreSameName: ignoreSameName).isEmpty
    }

    /// 待排时段撞到的课名（对照 ArrangeState.conflictsOf，返回去重课名）。
    static func conflictNames(
        slot: ArrangeSlot,
        weekSet: Set<Int>,
        courseName: String,
        in courses: [Course]
    ) -> [String] {
        var seen = Set<String>()
        var names: [String] = []
        for course in courses
        where course.name != courseName.trimmingCharacters(in: .whitespaces)
            && course.dayOfWeek == slot.day
            && periodsOverlap(slot.start, slot.end, course.startPeriod, course.endPeriod)
            && !course.weekSet.intersection(weekSet).isEmpty {
            if seen.insert(course.name).inserted { names.append(course.name) }
        }
        return names
    }

    /// 从偏好日开始往外找一段没被占用的时间（对照 ArrangeState.nearestFree 的找法与顺序）。
    static func nearestFreeSlot(
        preferredDay: Int,
        length: Int,
        weekSet: Set<Int>,
        courseName: String,
        in courses: [Course],
        draftSlots: [ArrangeSlot] = [],
        maxPeriod: Int = 12
    ) -> ArrangeSlot {
        let clampedLength = min(max(length, 1), maxPeriod)
        var days: [Int] = []
        for day in [preferredDay, 1, 3, 5, 2, 4, 6, 7] {
            let normalized = ((day - 1) % 7 + 7) % 7 + 1
            if !days.contains(normalized) { days.append(normalized) }
        }
        for day in days {
            for start in 1...(maxPeriod - clampedLength + 1) {
                let slot = ArrangeSlot(day: day, start: start, end: start + clampedLength - 1)
                let clashCourse = !conflictNames(
                    slot: slot, weekSet: weekSet, courseName: courseName, in: courses
                ).isEmpty
                let clashDraft = draftSlots.contains {
                    $0.day == day && periodsOverlap(slot.start, slot.end, $0.start, $0.end)
                }
                if !clashCourse && !clashDraft { return slot }
            }
        }
        return ArrangeSlot(day: min(max(preferredDay, 1), 7), start: 1, end: clampedLength)
    }

    /// 整张课表内部的全部冲突对（每对只出现一次），供导入后自检。
    static func allConflictPairs(in courses: [Course]) -> [(Course, Course)] {
        var pairs: [(Course, Course)] = []
        for i in courses.indices {
            for j in courses.indices where j > i {
                if conflicts(courses[i], courses[j]) {
                    pairs.append((courses[i], courses[j]))
                }
            }
        }
        return pairs
    }
}

// MARK: - 预设选择 UI（设置页接线用）

struct SchedulePresetPickerView: View {
    @ObservedObject var store: SchedulePresetStore

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("作息时间")
                .font(.headline)
            ForEach(SchedulePresets.all) { preset in
                Button {
                    store.selectPreset(preset)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: store.selectedPresetID == preset.id
                              && !store.isUsingCustomPeriods
                              ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(.teal)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(preset.name)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                            Text(preset.detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .padding(12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .glassCard(cornerRadius: 16, interactive: true)
            }
            if store.isUsingCustomPeriods {
                Text("当前使用自定义作息，点选任一预设将覆盖自定义表。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
