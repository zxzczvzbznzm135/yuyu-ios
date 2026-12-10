import Foundation
import WidgetKit

// MARK: - Widget 共享数据
//
// 对照原 Android 项目 widget/WidgetData.kt + widget/WidgetText.kt：
// 状态机（无课/上课中/≤20 分钟即将上课/>20 分钟下一节/课间已下课/当天结束/假期）、
// 徽章文案、倒计时大数字、进度环、建议刷新间隔、课名清洗与教室缩写均按原实现移植。
// 差异：原 dayOver 的 nextText 会取到今天第一节（nextDay 搜索从今天起），这里改为
// 只取未来课程；原「明日课程」实为下一个有课日的课程，这里保留该语义。
//
// 接线：主 App 与 Widget 扩展都需开启 App Group `group.com.rayadas.yuyu`。
// 下方「共享模型」一节只依赖 Foundation，Widget 扩展复制该节即可解码同一份 JSON。

// ===== 共享模型（Widget 扩展复制此节） BEGIN =====

enum YuYuWidgetTone: String, Codable {
case next, soon, active, done, idle
}

enum YuYuWidgetCourseState: Int, Codable {
case past = 0
case current = 1
case upcoming = 2
}

struct YuYuWidgetCourse: Codable, Identifiable, Equatable {
var id: String { key}
/// 课程 stableKey（点击跳详情用）
let key: String
/// 清洗后全称（去括号备注）
let name: String
/// 简称：用户自定义 > 全称
let nameShort: String
/// 教室缩写
let place: String
let start: Date
let end: Date
let state: YuYuWidgetCourseState

var startText: String { Self.timeText(start)}
var endText: String { Self.timeText(end)}

static func timeText(_ date: Date) -> String {
let comps = Calendar.current.dateComponents([.hour,.minute], from: date)
return String(format: "%02d:%02d", comps.hour ?? 0, comps.minute ?? 0)
}
}

enum YuYuWidgetStatusKind: String, Codable {
case countdown, inClass, dayOver, noToday, vacation, courseGap, noData
}

struct YuYuWidgetStatus: Codable, Equatable {
let kind: YuYuWidgetStatusKind
let tone: YuYuWidgetTone
/// 徽章文案：正在上课 / 即将上课 / 下一节课 / 已下课 / 课程已结束 / 今天无课 / 假期中
let label: String
let title: String
var titleShort: String?
var subTitle: String?
var prefix: String?
/// 大数字（两位补零；>99 显示 99+）
var bigNumber: String?
var unit: String?
var place: String?
var cardLabel: String?
var cardMain: String?
var cardPost: String?
var courseKey: String?
var restText: String?
/// 建议刷新间隔（分钟），Widget Timeline 可据此排下一次刷新
var refreshMinutes: Int = 30
/// 进度环比例 0~100
var ringProgress: Int = 0
var nextText: String?

var needsMinuteTick: Bool { kind == .countdown || kind == .inClass}
}

struct YuYuWidgetSnapshot: Codable, Equatable {
let generatedAt: Date
/// 生成时所在学期周（假期/未开学时可能 ≤0 或 > 学期周数）
let week: Int
let status: YuYuWidgetStatus
let today: [YuYuWidgetCourse]
/// 今天没课时右栏「明日课程」（实为下一个有课日的课程）
var tomorrow: [YuYuWidgetCourse] = []
var tomorrowLabel: String = "明日课程"
/// 下一节课（今天剩余或未来 7 天内第一节未开始的课）
var nextCourse: YuYuWidgetCourse?
/// 正在上的课
var currentCourse: YuYuWidgetCourse?

static var placeholder: YuYuWidgetSnapshot {
YuYuWidgetSnapshot(
generatedAt: Date(),
week: 1,
status: YuYuWidgetStatus(
kind:.noData, tone:.idle, label: "课程表",
title: "打开 App 同步课表", restText: "从门户导入课表"
),
today: []
)
}
}

/// 共享编解码配置：主 App 写入与 Widget 读取必须一致。
enum YuYuWidgetCoding {
static var encoder: JSONEncoder {
let encoder = JSONEncoder()
encoder.dateEncodingStrategy = .iso8601
encoder.outputFormatting = [.sortedKeys]
return encoder
}

static var decoder: JSONDecoder {
let decoder = JSONDecoder()
decoder.dateDecodingStrategy = .iso8601
return decoder
}

static let appGroupID = "group.com.rayadas.yuyu"
static let defaultsKey = "yuyu.widgetSnapshot"
static let fileName = "widget_snapshot.json"

/// 从 App Group 读取快照（Widget 扩展侧入口）；无数据返回 nil。
static func loadSnapshot() -> YuYuWidgetSnapshot? {
if let defaults = UserDefaults(suiteName: appGroupID),
let data = defaults.data(forKey: defaultsKey),
let snapshot = try? decoder.decode(YuYuWidgetSnapshot.self, from: data) {
return snapshot
}
if let container = FileManager.default
.containerURL(forSecurityApplicationGroupIdentifier: appGroupID),
let data = try? Data(contentsOf: container.appendingPathComponent(fileName)),
let snapshot = try? decoder.decode(YuYuWidgetSnapshot.self, from: data) {
return snapshot
}
return nil
}
}

// ===== 共享模型 END =====

// MARK: - 课名清洗与教室缩写（对照 WidgetText）

enum WidgetTextCleaner {
private static func replacing(
_ text: String, pattern: String, template: String
) -> String {
guard let regex = try? NSRegularExpression(pattern: pattern) else { return text}
return regex.stringByReplacingMatches(
in: text,
range: NSRange(text.startIndex..., in: text),
withTemplate: template
)
}

/// 去掉括号内的教学班/教师/语种/班次备注。
static func cleanName(_ raw: String) -> String {
let cleaned = replacing(
raw, pattern: "[（(【\\[][^（）()\\[\\]]*[）)】\\]]", template: ""
).trimmingCharacters(in:.whitespaces)
return cleaned.isEmpty ? raw.trimmingCharacters(in : .whitespaces) : cleaned
}

/// 用户自定义简称 > 清洗后全称。
static func shortName(_ cleaned: String, overrides: [String: String] = [:]) -> String {
overrides[cleaned] ?? cleaned
}

/// 教室缩写（规则与原 abbrRoom 一致）。
static func abbrRoom(_ raw: String) -> String {
var text = raw
.replacingOccurrences(of: "（", with: "(")
.replacingOccurrences(of: "）", with: ")")
.replacingOccurrences(of: "　", with: " ")
text = replacing(text, pattern: "[（(][^()（）]*[)）]", template: "")
text = replacing(text, pattern: "[\\s\\-—–]", template: "")
text = replacing(text, pattern: "第?(\\d+)号?教学楼", template: "$1教")
text = replacing(text, pattern: "楼(?=[A-Za-z0-9])", template: "")
text = replacing(text, pattern: "栋(?=[A-Za-z0-9])", template: "")
text = replacing(text, pattern: "风雨球馆(\\d+)楼", template: "球馆$1F")
text = replacing(text, pattern: "体育馆主馆", template: "体育馆")
text = replacing(text, pattern: "实训室$", template: "实训")
text = replacing(text, pattern: "^(运动场|室外田径场|田径场)", template: "操场")
let trimmed = text.trimmingCharacters(in:.whitespaces)
return trimmed.isEmpty ? raw.trimmingCharacters(in : .whitespaces) : trimmed
}
}

// MARK: - 快照生成与写入

enum WidgetDataWriter {
static let nameOverridesKey = "yuyu.nameOverrides"

/// Widget 显示简称（课名→简称，对照原 SettingsStore.nameOverrides）。
static func loadNameOverrides(defaults: UserDefaults = .standard) -> [String: String] {
guard let data = defaults.data(forKey: nameOverridesKey),
let decoded = try? JSONDecoder().decode([String: String].self, from: data)
else { return [:]}
return decoded
}

static func setNameOverride(fullName: String, short: String,
defaults: UserDefaults = .standard) {
var overrides = loadNameOverrides(defaults: defaults)
if short.trimmingCharacters(in:.whitespaces).isEmpty {
overrides.removeValue(forKey: fullName)
} else {
overrides[fullName] = short
}
if overrides.isEmpty {
defaults.removeObject(forKey: nameOverridesKey)
} else if let data = try? JSONEncoder().encode(overrides) {
defaults.set(data, forKey: nameOverridesKey)
}
}

/// 生成快照（不写盘），逻辑对照原 WidgetData.load。
static func makeSnapshot(
courses: [Course],
periods: [PeriodTime] = periodTimes,
hiddenKeys: Set<String> = HiddenCourses.load(),
nameOverrides: [String: String] = loadNameOverrides(),
termWeeks: Int? = nil,
termStart: Date = TermCalendar.termStart,
now: Date = Date()
) -> YuYuWidgetSnapshot {
let calendar = Calendar.current
let today = calendar.startOfDay(for: now)
let startDay = calendar.startOfDay(for: termStart)
let totalWeeks = termWeeks ?? max(16, courses.map(\.endWeek).max() ?? 16)
let week = weekNumber(of: today, termStart: startDay, calendar: calendar)

guard !courses.isEmpty else {
return YuYuWidgetSnapshot(
generatedAt: now, week: week,
status: YuYuWidgetStatus(
kind:.noData, tone:.idle, label: "课程表",
title: "打开 App 同步课表", restText: "从门户导入课表"
),
today: []
)
}

func coursesOfDay(_ day: Date) -> [YuYuWidgetCourse] {
let dayWeek = weekNumber(of: day, termStart: startDay, calendar: calendar)
guard dayWeek >= 1, dayWeek <= totalWeeks else { return []}
let weekday = TermCalendar.todayWeekday(now: day)
return courses
.filter {
$0.dayOfWeek == weekday
&& $0.occurs(inWeek: dayWeek)
&& !hiddenKeys.contains($0.stableKey)
}
.compactMap { course -> YuYuWidgetCourse? in
guard periods.indices.contains(course.startPeriod - 1),
periods.indices.contains(course.endPeriod - 1),
let startMin = PresetPeriodTime.minutes(
of: periods[course.startPeriod - 1].start),
let endMin = PresetPeriodTime.minutes(
of: periods[course.endPeriod - 1].end)
else { return nil}
let start = calendar.date(
byAdding:.minute, value: startMin, to: day) ?? day
let end = calendar.date(
byAdding:.minute, value: endMin, to: day) ?? day
let state: YuYuWidgetCourseState
if day != today || now < start {
state = .upcoming
} else if now > end {
state = .past
} else {
state = .current
}
let fullName = WidgetTextCleaner.cleanName(course.name)
return YuYuWidgetCourse(
key: course.stableKey,
name: fullName,
nameShort: WidgetTextCleaner.shortName(
fullName, overrides: nameOverrides),
place: WidgetTextCleaner.abbrRoom(course.place),
start: start, end: end, state: state
)
}
.sorted { $0.start < $1.start}
}

// 下一个有课的日子（今天起 7 天内）与下一节未开始的课
var nextDay: Date?
var nextDayCourses: [YuYuWidgetCourse] = []
var nextCourse: YuYuWidgetCourse?
for offset in 0...7 {
guard let day = calendar.date(byAdding:.day, value: offset, to: today)
else { continue}
let list = coursesOfDay(day)
if nextDay == nil, !list.isEmpty {
nextDay = day
nextDayCourses = list
}
if nextCourse == nil {
nextCourse = list.first { $0.state == .upcoming}
}
if nextDay != nil, nextCourse != nil { break}
}
// 未来第一个有课日（今天全部结束/无课时的预告用）
var futureDay: Date?
var futureCourses: [YuYuWidgetCourse] = []
for offset in 1...7 {
guard let day = calendar.date(byAdding:.day, value: offset, to: today)
else { continue}
let list = coursesOfDay(day)
if !list.isEmpty {
futureDay = day
futureCourses = list
break
}
}

let inTerm = today >= startDay && week >= 1 && week <= totalWeeks
let todayCourses = inTerm ? coursesOfDay(today) : []
let current = todayCourses.first { $0.state == .current}
let next = todayCourses.first { $0.state == .upcoming}

let status: YuYuWidgetStatus
if !inTerm {
status = idleOrVacation(
nextDay: nextDay, nextCourses: nextDayCourses,
today: today, vacation: true, calendar: calendar)
} else if let current {
status = inClassStatus(current, now: now)
} else if let next {
status = countdownOrGap(next: next, now: now, todayCourses: todayCourses)
} else if !todayCourses.isEmpty {
status = dayOverStatus(
nextDay: futureDay, nextCourses: futureCourses,
today: today, calendar: calendar)
} else {
status = idleOrVacation(
nextDay: futureDay, nextCourses: futureCourses,
today: today, vacation: false, calendar: calendar)
}

let showTomorrow = status.kind == .noToday || status.kind == .vacation
return YuYuWidgetSnapshot(
generatedAt: now,
week: week,
status: status,
today: todayCourses,
tomorrow : showTomorrow ? (status.kind == .vacation ? nextDayCourses : futureCourses) : [],
tomorrowLabel: "明日课程",
nextCourse: nextCourse,
currentCourse: current
)
}

/// 生成并写入 App Group（UserDefaults suite + 共享容器文件双写），然后刷新 Widget。
/// 返回是否写成功（未开 App Group 能力时 suite 可能不可用）。
@discardableResult
static func publish(
courses: [Course],
periods: [PeriodTime] = periodTimes,
hiddenKeys: Set<String> = HiddenCourses.load(),
nameOverrides: [String: String] = loadNameOverrides(),
termWeeks: Int? = nil,
now: Date = Date()
) -> Bool {
let snapshot = makeSnapshot(
courses: courses, periods: periods, hiddenKeys: hiddenKeys,
nameOverrides: nameOverrides, termWeeks: termWeeks, now: now
)
return write(snapshot)
}

@discardableResult
static func write(_ snapshot: YuYuWidgetSnapshot) -> Bool {
guard let data = try? YuYuWidgetCoding.encoder.encode(snapshot) else { return false}
var wrote = false
if let defaults = UserDefaults(suiteName: YuYuWidgetCoding.appGroupID) {
defaults.set(data, forKey: YuYuWidgetCoding.defaultsKey)
wrote = true
}
if let container = FileManager.default.containerURL(
forSecurityApplicationGroupIdentifier: YuYuWidgetCoding.appGroupID) {
let file = container.appendingPathComponent(YuYuWidgetCoding.fileName)
if (try? data.write(to: file, options:.atomic)) != nil {
wrote = true
}
}
if wrote {
WidgetCenter.shared.reloadAllTimelines()
}
return wrote
}

static func clear() {
UserDefaults(suiteName: YuYuWidgetCoding.appGroupID)?
.removeObject(forKey: YuYuWidgetCoding.defaultsKey)
if let container = FileManager.default.containerURL(
forSecurityApplicationGroupIdentifier: YuYuWidgetCoding.appGroupID) {
try? FileManager.default.removeItem(
at: container.appendingPathComponent(YuYuWidgetCoding.fileName))
}
WidgetCenter.shared.reloadAllTimelines()
}

// MARK: 状态构造（对照原 WidgetData 各分支）

private static func minutesUntil(_ now: Date, _ target: Date) -> Int {
Int((target.timeIntervalSince(now) + 59) / 60)
}

private static func inClassStatus(_ course: YuYuWidgetCourse, now: Date) -> YuYuWidgetStatus {
let remaining = max(minutesUntil(now, course.end), 0)
let total = max(minutesUntil(course.start, course.end), 1)
let elapsed = min(max(total - remaining, 0), total)
return YuYuWidgetStatus(
kind:.inClass, tone:.active, label: "正在上课",
title: course.name, titleShort: course.nameShort,
place : course.place.isEmpty ? nil : course.place,
cardLabel: "还剩", cardMain: "\(remaining)", cardPost: "分钟",
courseKey: course.key,
refreshMinutes: 1,
ringProgress: min(max(elapsed * 100 / total, 2), 99)
)
}

private static func countdownOrGap(
next: YuYuWidgetCourse, now: Date, todayCourses: [YuYuWidgetCourse]
) -> YuYuWidgetStatus {
let minutes = minutesUntil(now, next.start)
if minutes <= 20 {
return YuYuWidgetStatus(
kind:.countdown, tone:.soon, label: "即将上课",
title: next.name, titleShort: next.nameShort,
bigNumber: String(format: "%02d", max(minutes, 0)),
unit: "分钟后",
place : next.place.isEmpty ? nil : next.place,
cardLabel: "预计 \(next.startText) 上课",
courseKey: next.key,
refreshMinutes: 1, ringProgress: 22
)
}
if let lastPast = todayCourses.last(where: { $0.state == .past}) {
return YuYuWidgetStatus(
kind:.courseGap, tone:.done, label: "已下课",
title: lastPast.name, titleShort: lastPast.nameShort,
place : lastPast.place.isEmpty ? nil : lastPast.place,
courseKey: lastPast.key,
refreshMinutes: 5
)
}
return YuYuWidgetStatus(
kind:.countdown, tone:.next, label: "下一节课",
title: next.name, titleShort: next.nameShort,
bigNumber: minutes > 99 ? "99+" : "\(minutes)",
unit: "分钟后",
place : next.place.isEmpty ? nil : next.place,
cardLabel: "预计 \(next.startText) 上课",
courseKey: next.key,
refreshMinutes : minutes > 60 ? 15 : 5, ringProgress : 14
)
}

private static func dayOverStatus(
nextDay: Date?, nextCourses: [YuYuWidgetCourse],
today: Date, calendar: Calendar
) -> YuYuWidgetStatus {
YuYuWidgetStatus(
kind:.dayOver, tone:.next, label: "课程已结束",
title: "今天课程已结束", subTitle: "辛苦啦！",
refreshMinutes: 30,
nextText: nextInfoText(
today: today, nextDay: nextDay,
first: nextCourses.first, calendar: calendar)
)
}

private static func idleOrVacation(
nextDay: Date?, nextCourses: [YuYuWidgetCourse],
today: Date, vacation: Bool, calendar: Calendar
) -> YuYuWidgetStatus {
YuYuWidgetStatus(
kind : vacation ? .vacation : .noToday, tone : .idle,
label: vacation ? "假期中" : "今天无课",
title: vacation ? "假期中" : "今天没有课程",
restText: vacation && nextCourses.isEmpty ? "下学期见" : "好好休息一下吧",
refreshMinutes: 30,
nextText: nextInfoText(
today: today, nextDay: nextDay,
first: nextCourses.first, calendar: calendar)
)
}

private static func nextInfoText(
today: Date, nextDay: Date?, first: YuYuWidgetCourse?, calendar: Calendar
) -> String? {
guard let nextDay, let first else { return nil}
let days = calendar.dateComponents([.day], from: today, to: nextDay).day ?? 0
let marks = ["一", "二", "三", "四", "五", "六", "日"]
let label: String
switch days {
case 0: label = "今天"
case 1: label = "明天"
case 2: label = "后天"
default: label = "周\(marks[TermCalendar.todayWeekday(now: nextDay) - 1])"
}
return "\(label) \(first.startText) · \(first.name)"
}

/// 学期周序号（不钳制：开学前 ≤0，假期后 > 总周数）。
private static func weekNumber(of day: Date, termStart: Date, calendar: Calendar) -> Int {
let days = calendar.dateComponents([.day], from: termStart, to: day).day ?? 0
let quotient = days >= 0 ? days / 7 : -((-days + 6) / 7)
return quotient + 1
}
}

// MARK: - 主 App 便捷接线

extension WidgetDataWriter {
/// 从现有 Store 一键发布：课表变更、App 回到前台时调用。
@MainActor
@discardableResult
static func publish(from store: CourseStore,
presetStore: SchedulePresetStore? = nil) -> Bool {
publish(
courses: store.courses,
periods: presetStore?.currentPeriodTimes ?? periodTimes,
hiddenKeys: presetStore?.hiddenCourseKeys ?? HiddenCourses.load()
)
}
}
