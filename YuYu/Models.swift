import Foundation
import SwiftUI

struct Course: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var name: String
    var place: String = ""
    var teacher: String = ""
    /// 1 = 周一 ... 7 = 周日
    var dayOfWeek: Int
    var startPeriod: Int
    var endPeriod: Int
    var startWeek: Int = 1
    var endWeek: Int = 18
    var oddOnly: Bool = false
    var evenOnly: Bool = false

    func occurs(inWeek week: Int) -> Bool {
        guard week >= startWeek, week <= endWeek else { return false }
        if oddOnly { return week % 2 == 1 }
        if evenOnly { return week % 2 == 0 }
        return true
    }

    var weeksText: String {
        var text = "\(startWeek)-\(endWeek)周"
        if oddOnly { text += " 单周" }
        if evenOnly { text += " 双周" }
        return text
    }

    var color: Color {
        let palette: [Color] = [.teal, .indigo, .orange, .pink, .green, .blue, .purple, .red]
        let hash = name.unicodeScalars.reduce(0) { $0 + Int($1.value) }
        return palette[abs(hash) % palette.count]
    }
}

struct PeriodTime: Identifiable {
    var id: Int { period }
    let period: Int
    let start: String
    let end: String
}

/// 新余学院作息（与原项目 defaultPeriodTimes 一致，12 节）。
let periodTimes: [PeriodTime] = [
    PeriodTime(period: 1, start: "08:10", end: "08:55"),
    PeriodTime(period: 2, start: "09:00", end: "09:45"),
    PeriodTime(period: 3, start: "10:15", end: "11:00"),
    PeriodTime(period: 4, start: "11:05", end: "11:50"),
    PeriodTime(period: 5, start: "14:00", end: "14:45"),
    PeriodTime(period: 6, start: "14:50", end: "15:35"),
    PeriodTime(period: 7, start: "15:50", end: "16:35"),
    PeriodTime(period: 8, start: "16:40", end: "17:25"),
    PeriodTime(period: 9, start: "17:30", end: "18:15"),
    PeriodTime(period: 10, start: "19:00", end: "19:45"),
    PeriodTime(period: 11, start: "19:50", end: "20:35"),
    PeriodTime(period: 12, start: "20:40", end: "21:25")
]

enum TermCalendar {
    static let termStartKey = "termStartDate"

    /// 学期第一周周一（用户在「我的」里设置，默认取最近的周一）。
    static var termStart: Date {
        get {
            let raw = UserDefaults.standard.double(forKey: termStartKey)
            if raw > 0 { return Date(timeIntervalSince1970: raw) }
            return monday(of: Date())
        }
        set {
            UserDefaults.standard.set(monday(of: newValue).timeIntervalSince1970, forKey: termStartKey)
        }
    }

    static func monday(of date: Date) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.firstWeekday = 2 // 周一
        let comps = calendar.dateComponents([.yearForWeekOfYear, .weekOfYear], from: date)
        return calendar.date(from: comps) ?? calendar.startOfDay(for: date)
    }

    static func currentWeek(now: Date = Date()) -> Int {
        let days = Calendar.current.dateComponents([.day], from: termStart, to: monday(of: now)).day ?? 0
        return min(max(days / 7 + 1, 1), 30)
    }

    /// 今天是周几：1 = 周一 ... 7 = 周日
    static func todayWeekday(now: Date = Date()) -> Int {
        let weekday = Calendar.current.component(.weekday, from: now) // 1 = 周日
        return weekday == 1 ? 7 : weekday - 1
    }

    static func date(ofWeek week: Int, dayOfWeek: Int) -> Date {
        Calendar.current.date(byAdding: .day, value: (week - 1) * 7 + (dayOfWeek - 1), to: termStart) ?? termStart
    }
}
