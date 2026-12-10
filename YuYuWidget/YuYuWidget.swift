import WidgetKit
import SwiftUI
import Foundation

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

struct YuYuEntry: TimelineEntry {
    let date: Date
    let snapshot: YuYuWidgetSnapshot?
}

struct YuYuProvider: TimelineProvider {
    func placeholder(in context: Context) -> YuYuEntry { YuYuEntry(date: Date(), snapshot: .placeholder) }
    func getSnapshot(in context: Context, completion: @escaping (YuYuEntry) -> Void) {
        completion(YuYuEntry(date: Date(), snapshot: YuYuWidgetCoding.loadSnapshot()))
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<YuYuEntry>) -> Void) {
        let snapshot = YuYuWidgetCoding.loadSnapshot()
        let minutes = max(snapshot?.status.refreshMinutes ?? 30, 1)
        let next = Calendar.current.date(byAdding: .minute, value: minutes, to: Date()) ?? Date()
        completion(Timeline(entries: [YuYuEntry(date: Date(), snapshot: snapshot)], policy: .after(next)))
    }
}

struct NextCourseWidgetView: View {
    var entry: YuYuEntry
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(entry.snapshot?.status.label ?? "下一节课", systemImage: "calendar")
                .font(.caption.weight(.semibold)).foregroundStyle(.teal)
            if let course = entry.snapshot?.currentCourse ?? entry.snapshot?.nextCourse {
                Text(course.nameShort).font(.headline).lineLimit(2)
                Text("\(course.startText)–\(course.endText)").font(.subheadline).foregroundStyle(.secondary)
                if !course.place.isEmpty { Text(course.place).font(.caption).foregroundStyle(.secondary) }
            } else {
                Text(entry.snapshot?.status.title ?? "今天没有课了").font(.headline)
                Text("打开余屿同步课表").font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).padding(4)
    }
}

struct TodayOverviewWidgetView: View {
    var entry: YuYuEntry
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("今日概览", systemImage: "sun.max").font(.caption.weight(.semibold)).foregroundStyle(.teal)
                Spacer()
                if let week = entry.snapshot?.week { Text("第 \(week) 周").font(.caption).foregroundStyle(.secondary) }
            }
            let courses = entry.snapshot?.today ?? []
            if courses.isEmpty {
                Text("今天无课").font(.headline)
            } else {
                ForEach(courses.prefix(4)) { course in
                    HStack(spacing: 8) {
                        Text(course.startText).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        Text(course.nameShort).font(.subheadline.weight(.medium)).lineLimit(1)
                        Spacer()
                        Text(course.place).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).padding(4)
    }
}

struct ServiceShortcutWidgetView: View {
    var entry: YuYuEntry
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("校园服务", systemImage: "drop").font(.caption.weight(.semibold)).foregroundStyle(.teal)
            HStack(spacing: 10) {
                Link(destination: URL(string: "yuyu://water")!) {
                    VStack(spacing: 4) { Image(systemName: "drop.fill").font(.title3); Text("喝水").font(.caption) }
                        .frame(maxWidth: .infinity).padding(.vertical, 10)
                        .background(RoundedRectangle(cornerRadius: 14).fill(Color.blue.opacity(0.15)))
                }
                Link(destination: URL(string: "yuyu://shower")!) {
                    VStack(spacing: 4) { Image(systemName: "shower.fill").font(.title3); Text("洗澡").font(.caption) }
                        .frame(maxWidth: .infinity).padding(.vertical, 10)
                        .background(RoundedRectangle(cornerRadius: 14).fill(Color.cyan.opacity(0.15)))
                }
            }
            Text("点按打开余屿对应服务").font(.caption2).foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).padding(4)
    }
}

struct NextCourseWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "YuYuNextCourse", provider: YuYuProvider()) { entry in
            NextCourseWidgetView(entry: entry).containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("下一节课").description("显示下一节课的时间与教室")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

struct TodayOverviewWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "YuYuTodayOverview", provider: YuYuProvider()) { entry in
            TodayOverviewWidgetView(entry: entry).containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("今日概览").description("显示今天的全部课程")
        .supportedFamilies([.systemMedium, .systemLarge])
    }
}

struct ServiceShortcutWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "YuYuServiceShortcut", provider: YuYuProvider()) { entry in
            ServiceShortcutWidgetView(entry: entry).containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("喝水 / 洗澡").description("快速打开喝水与洗澡服务（iOS 组件内无法直接蓝牙控制，点按进 App 操作）")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

@main
struct YuYuWidgetBundle: WidgetBundle {
    var body: some Widget { NextCourseWidget(); TodayOverviewWidget(); ServiceShortcutWidget() }
}
