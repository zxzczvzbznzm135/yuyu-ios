import Combine
import CommonCrypto
import CryptoKit
import Foundation

// 学习通模块移植自 Android 原版「余屿」（MIT）data/xuexitong/ 全部文件：
// XuexitongApi.kt / XuexitongCrypto.kt / XuexitongCookieJar.kt / XuexitongNotice.kt
// NoticeFormat.kt / NoticeExtract.kt / NoticeMerge.kt
// XuexitongRepository.kt / XuexitongStore.kt
// （XuexitongNoticeWorker.kt / XuexitongNotifier.kt 对应 BackgroundRefresh.swift。）
// 接口 URL、参数、解析与分类规则逐项对照原代码，未臆造。
// 凭据与会话 Cookie 只存 Keychain（原版为加密 SharedPreferences）；
// 通知缓存、本地已读、归档等非敏感状态存 UserDefaults。

enum NoticeCategory: String, Codable, CaseIterable {
case homework = "作业"
case signin = "签到"
case announcement = "公告"
case other = "通知"

var label: String { rawValue}
}

/// 学习通通知中心的一条通知；正文为纯文本，列表接口已经返回全文（原 XuexitongNotice）。
struct NoticeItem: Identifiable, Codable, Equatable {
var id: String
var title: String
var content: String = ""
var sender: String = ""
var timeText: String = ""
/// 毫秒时间戳（Asia/Shanghai 解析，失败为 0）。
var timeMillis: Int64 = 0
var serverUnread: Bool = true
var category: NoticeCategory = .other
var deadline: String? = nil
/// 学习通附件：作业/考试标题，或云盘文件名。
var attachmentName: String = ""
var attachmentUrl: String = ""
/// "work" / "exam" / "file" / ""（原 attachmentKind）。
var attachmentKind: String = ""
var attachmentSize: String = ""
}

enum XuexitongError: LocalizedError {
case sessionExpired(String = "学习通登录已失效，请重新登录")
case message(String)

var errorDescription: String? {
switch self {
case.sessionExpired(let text),.message(let text): return text
}
}
}

enum XuexitongRefresh {
case success(notices: [NoticeItem], unreadCount: Int, newUnread: [NoticeItem], firstBaseline: Bool)
case needLogin(String)
case failure(String)
case notConfigured
}

/// 学习通登录参数加密：AES-128-CBC + PKCS7，固定 key/iv，输出 Base64（原 XuexitongCrypto）。
/// 与网页端 fanyalogin 的表单格式保持一致；固定串为协议参数，非用户密钥。
enum XuexitongCrypto {
private static let key = Array("u2oh6Vu^HWe4_AES".utf8)

static func encrypt(_ text: String) -> String {
let input = Array(text.utf8)
var output = [UInt8](repeating: 0, count: input.count + kCCBlockSizeAES128)
var moved = 0
let status = CCCrypt(
CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES),
CCOptions(kCCOptionPKCS7Padding),
key, kCCKeySizeAES128, key,
input, input.count, &output, output.count, &moved
)
guard status == kCCSuccess else { return ""}
return Data(output.prefix(moved)).base64EncodedString()
}
}

// MARK: - 通知纯函数解析（原 NoticeFormat）

enum NoticeFormat {
static let timeZone = TimeZone(identifier: "Asia/Shanghai")!

static func stripHTML(_ raw: String) -> String {
if raw.isEmpty { return ""}
var text = raw.replacingOccurrences(of: "\r\n", with: "\n")
.replacingOccurrences(of: "\r", with: "\n")
text = replace(#"<br\s*/?>"#, in: text, with: "\n", options: [.caseInsensitive])
text = replace(#"</p\s*>"#, in: text, with: "\n", options: [.caseInsensitive])
text = replace(#"</div\s*>"#, in: text, with: "\n", options: [.caseInsensitive])
text = replace(#"<script[\s\S]*?</script>"#, in: text, with: " ", options: [.caseInsensitive])
text = replace(#"<style[\s\S]*?</style>"#, in: text, with: " ", options: [.caseInsensitive])
text = replace(#"<[^>]+>"#, in: text, with: " ")
text = text.replacingOccurrences(of: "&nbsp;", with: " ")
.replacingOccurrences(of: "&lt;", with: "<")
.replacingOccurrences(of: "&gt;", with: ">")
.replacingOccurrences(of: "&quot;", with: "\"")
.replacingOccurrences(of: "&#39;", with: "'")
.replacingOccurrences(of: "&apos;", with: "'")
.replacingOccurrences(of: "&amp;", with: "&")
// &#123; 数字实体
for match in allMatches(#"&#(\d+);"#, in: text).reversed() {
guard let digits = match.group(1), let code = UInt32(digits),
let scalar = UnicodeScalar(code),
let range = Range(match.result.range, in: text) else { continue}
text.replaceSubrange(range, with: String(Character(scalar)))
}
let lines = text.components(separatedBy: "\n")
.map { $0.trimmingCharacters(in:.whitespaces)}
.joined(separator: "\n")
return replace(#"\n{3,}"#, in: lines, with: "\n\n")
.trimmingCharacters(in:.whitespacesAndNewlines)
}

static func classify(title: String, content: String) -> NoticeCategory {
let text = "\(title)\n\(content)"
if contains(#"签到|手势签到|位置签到|签到码|扫码签到"#, in: text) { return.signin}
if contains(#"作业|测验|测试|实验报告|提交|截止|习题|考试|小组任务"#, in: text) { return.homework}
if contains(#"公告|通知|调课|停课|补课|讲座|活动|课程安排|课件|资料|附件|安装方法|学习资料"#, in: text) {
return.announcement
}
return.other
}

private static let deadlinePatterns = [
#"(?:截止|结束)时间[：:\s]*([^\n，。；;]{1,28})"#,
#"截止(?:时间|日期)?[：:\s]*([^\n，。；;]{1,28})"#,
#"(?:请)?于\s*([^\n，。；;]{1,24}?)\s*(?:前|之前)"#,
#"([本今明后]?周[一二三四五六日天]\s*(?:\d{1,2}[:：]\d{2})?)"#,
#"(\d{1,2}月\d{1,2}日(?:\s*\d{1,2}[:：]\d{2})?)"#,
]

static func extractDeadline(title: String, content: String) -> String? {
let text = "\(title)\n\(content)"
for pattern in deadlinePatterns {
let raw = firstMatch(pattern, in: text)?.group(1)?
.trimmingCharacters(in:.whitespaces) ?? ""
let cleaned = raw.trimmingCharacters(in: CharacterSet(charactersIn: " ：:，,。；;"))
if !cleaned.isEmpty { return String(cleaned.prefix(28))}
}
return nil
}

/// 解析通知时间文本为毫秒；短格式以当前年份补齐，超前 30 天以上视为去年。
static func parseTime(_ raw: String, now: Date = Date()) -> Int64 {
let text = raw.trimmingCharacters(in:.whitespaces)
if text.isEmpty { return 0}
let fullFormats = [
"yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm",
"yyyy/MM/dd HH:mm:ss", "yyyy/MM/dd HH:mm",
"yyyy-MM-dd", "yyyy/MM/dd",
]
for format in fullFormats {
if let date = date(from: text, format: format) {
return Int64(date.timeIntervalSince1970 * 1000)
}
}
var calendar = Calendar(identifier:.gregorian)
calendar.timeZone = timeZone
let year = calendar.component(.year, from: now)
// (原短格式, 补年份后的文本, 对应格式)
let shortFormats: [(String, String)] = [
("\(year)-\(text)", "yyyy-MM-dd HH:mm"),
("\(year)/\(text)", "yyyy/MM/dd HH:mm"),
("\(year)年\(text)", "yyyy年M月d日 HH:mm"),
("\(year)-\(text)", "yyyy-MM-dd"),
("\(year)/\(text)", "yyyy/MM/dd"),
("\(year)年\(text)", "yyyy年M月d日"),
]
for (candidate, format) in shortFormats {
if var date = date(from: candidate, format: format) {
if date > now.addingTimeInterval(30 * 86_400) {
date = calendar.date(byAdding:.year, value: -1, to: date) ?? date
}
return Int64(date.timeIntervalSince1970 * 1000)
}
}
return 0
}

static func relativeTime(millis: Int64, now: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) -> String {
if millis <= 0 { return ""}
let diff = now - millis
if diff < 0 { return format(millis, "M月d日 HH:mm")}
let minutes = diff / 60_000
switch minutes {
case ..<1: return "刚刚"
case ..<60: return "\(minutes)分钟前"
case ..<(24 * 60): return "\(minutes / 60)小时前"
case ..<(48 * 60): return "昨天 " + format(millis, "HH:mm")
case ..<(7 * 24 * 60): return "\(minutes / (24 * 60))天前"
default: return format(millis, "M月d日")
}
}

static func fetchAge(millis: Int64, now: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) -> String {
if millis <= 0 { return "尚未抓取"}
let minutes = max(now - millis, 0) / 60_000
switch minutes {
case ..<1: return "刚刚抓取"
case ..<60: return "\(minutes)分钟前抓取"
case ..<(24 * 60): return "\(minutes / 60)小时前抓取"
default: return "昨天抓取"
}
}

/// 类型标签已在 UI 前置渲染，标题自带的「作业:」「」前缀属于重复信息，去掉。
static func cleanTitle(_ title: String, category: NoticeCategory) -> String {
let text = title.trimmingCharacters(in:.whitespaces)
if text.isEmpty { return ""}
var stripped = replace(#"^\s*[\[]\s*[:：]?\s*"#,
in: text, with: "")
stripped = replace(#"^\s*(作业|签到|公告|通知|测验|考试)\s*[:：]\s*"#, in: stripped, with: "")
.trimmingCharacters(in:.whitespaces)
return stripped.isEmpty ? text : stripped
}

private static let systemSenders: Set<String> = ["学习通知", "系统通知", "超星", "学习通", "通知中心", "教务通知"]

/// 通知发送者 →「老师姓名」；系统账号、含数字、过长的一律不展示。
static func senderLabel(_ raw: String) -> String {
let name = raw.trimmingCharacters(in:.whitespaces)
if name.isEmpty || systemSenders.contains(name) { return ""}
if name.contains(where: { $0.isNumber}) { return ""}
if name.hasSuffix("老师") || name.hasSuffix("助教") || name.hasSuffix("管理员") { return name}
return name.count <= 6 ? "\(name)老师" : ""
}

/// 「明科楼713（软件室2）」→「明科楼713」：胶囊里只保留主地点。
static func shortPlace(_ raw: String) -> String {
let text = raw.trimmingCharacters(in:.whitespaces)
if text.isEmpty { return ""}
guard let cut = text.firstIndex(where: { "（(【[".contains($0)}),
text.distance(from: text.startIndex, to: cut) > 1 else { return text}
let head = String(text[..<cut])
.trimmingCharacters(in: CharacterSet(charactersIn: " ·,，、"))
return head.isEmpty ? text : head
}

/// 课程名精简：`WEB应用开发技术（2026春）` → `WEB应用开发技术`。
static func shortCourse(_ raw: String) -> String {
let text = raw.trimmingCharacters(in:.whitespaces)
if text.isEmpty { return ""}
let head = shortPlace(text)
if head != text { return head}
if let group = firstMatch(#"^(.+?)[\s·]*[-—]\s*20\d{2}.*$"#, in: text)?.group(1) {
let trimmed = group.trimmingCharacters(in:.whitespaces)
if !trimmed.isEmpty { return trimmed}
}
return text
}

/// 正文清洗：丢「课程名称：」行与重复的「作业名称：」行，
/// 「开始时间/结束时间」合并成一行（原 cleanContent）。
static func cleanContent(_ content: String, title: String = "", attachmentName: String = "") -> String {
if content.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty { return ""}
let titleKey = replace(#"\s"#, in: title, with: "")
let attachKey = replace(#"\s"#, in: attachmentName, with: "")
var start = ""
var end = ""
var kept: [String] = []
for rawLine in content.components(separatedBy: "\n") {
let line = rawLine.trimmingCharacters(in:.whitespaces)
if contains(#"^课程名称\s*[:：]"#, in: line) { continue}
if let name = firstMatch(#"^作业名称\s*[:：]\s*(.+)$"#, in: line)?.group(1) {
let key = replace(#"\s"#, in: name, with: "")
if !key.isEmpty, titleKey.contains(key) || (!attachKey.isEmpty && attachKey == key) {
continue
}
}
if let value = firstMatch(#"^\s*开始时间\s*[:：]\s*(.+)$"#, in: line)?.group(1) {
start = value.trimmingCharacters(in:.whitespaces)
continue
}
if let value = firstMatch(#"^\s*结束时间\s*[:：]\s*(.+)$"#, in: line)?.group(1) {
end = value.trimmingCharacters(in:.whitespaces)
continue
}
kept.append(line)
}
let head: [String]
if !start.isEmpty, !end.isEmpty { head = ["\(start) → \(end)"]}
else if !start.isEmpty { head = [start]}
else if !end.isEmpty { head = [end]}
else { head = []}
return replace(#"\n{3,}"#, in: (head + kept).joined(separator: "\n"), with: "\n\n")
.trimmingCharacters(in:.whitespacesAndNewlines)
}

/// 在标题与正文中寻找最长命中的课程名；找不到返回空串。
static func matchCourseName(title: String, content: String, courseNames: [String]) -> String {
let haystack = (title + " " + content).replacingOccurrences(of: " ", with: "").lowercased()
func hit(_ candidate: String) -> Bool {
let key = candidate.replacingOccurrences(of: " ", with: "").lowercased()
return !candidate.trimmingCharacters(in:.whitespaces).isEmpty && haystack.contains(key)
}
if let best = courseNames.filter(hit).max(by: { $0.count < $1.count}) { return best}
// 教务课名常带方向/班级后缀（如「软件工程（卓越班）」），通知里只写主干名。
let stems = courseNames.map {
String($0.split(separator: "（").first ?? "").split(separator: "(").first.map(String.init) ?? $0
}.map { $0.trimmingCharacters(in:.whitespaces)}.filter { $0.count >= 3}
return stems.filter(hit).max(by: { $0.count < $1.count}) ?? ""
}

// MARK: 小工具

static func date(from text: String, format: String) -> Date? {
let formatter = DateFormatter()
formatter.locale = Locale(identifier: "zh_CN")
formatter.timeZone = timeZone
formatter.dateFormat = format
return formatter.date(from: text)
}

static func format(_ millis: Int64, _ pattern: String) -> String {
let formatter = DateFormatter()
formatter.locale = Locale(identifier: "zh_CN")
formatter.timeZone = timeZone
formatter.dateFormat = pattern
return formatter.string(from: Date(timeIntervalSince1970: Double(millis) / 1000))
}

static func contains(_ pattern: String, in text: String) -> Bool {
firstMatch(pattern, in: text) != nil
}

static func replace(_ pattern: String, in text: String, with template: String,
options: NSRegularExpression.Options = []) -> String {
guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return text}
return regex.stringByReplacingMatches(
in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
}
}

// MARK: - 待办 / 课表异动抽取（原 NoticeExtract）

/// 待办的类型；只有学习通真正挂了作业/考试附件的通知才算待办。
enum NoticeTaskKind: String {
    case homework = "作业"
    case exam = "考试"
    var label: String { rawValue }
}

enum NoticeTaskStatus { case urgent, open, closed, undated }

/// 只有原文自己写了「仍未提交」才标 notSubmitted；没写就是 unknown。
enum SubmitState { case unknown, notSubmitted }

/// 由同一 taskrefId 的多条通知合并出的一件「待办事项」（原 TaskItem）。
struct NoticeTaskItem: Identifiable {
    var key: String
    var kind: NoticeTaskKind
    var courseName: String
    var title: String
    /// 截止毫秒；nil 表示原文没有给出任何可用的截止信息。
    var deadlineMillis: Int64?
    /// true 表示截止时间是从「还有 N 小时就要结束」反推出来的，UI 上要加「约」。
    var deadlineEstimated: Bool
    var status: NoticeTaskStatus
    var submitState: SubmitState
    /// 同一件事收到了几条通知。
    var reminderCount: Int
    var latest: NoticeItem
    /// 开放窗口超过 30 天（如自主考试）。
    var longWindow: Bool

    var id: String { key }
}

enum ChangeKind {
    /// 明确的新时间地点。
    case move
    /// 两门课互调，单边解析会改错课表。
    case swap
    /// 只有「停课」，没有改到哪。
    case cancel
    /// 只说「去教务系统看」，抽不出任何可用字段。
    case syncHint
}

/// 从课程公告里抽出的课表异动（原 ScheduleChange）。拿不准的一律降级。
struct ScheduleChangeItem: Identifiable {
    var noticeId: String
    var courseName: String
    var kind: ChangeKind
    var toDate: Date?
    var toStartPeriod: Int?
    var toEndPeriod: Int?
    var fromStartPeriod: Int?
    var fromEndPeriod: Int?
    var place: String
    /// 命中原文的一句摘要，让用户能自己核对。
    var excerpt: String
    var notice: NoticeItem

    var id: String { noticeId }

    /// 能否安全地预填「改课表」表单：必须知道改到哪天、第几节。
    var applicable: Bool {
        kind == .move && toDate != nil && toStartPeriod != nil && toEndPeriod != nil
    }
}

/// 学习通通知的二次抽取：纯函数，输入「通知列表 + 当前时间」。
enum NoticeExtract {
    private static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = NoticeFormat.timeZone
        return calendar
    }

    private static func firstGroup(_ pattern: String, in text: String,
                                   options: NSRegularExpression.Options = []) -> String {
        firstMatch(pattern, in: text, options: options)?.group(1)?
            .trimmingCharacters(in: .whitespaces) ?? ""
    }

    private static func taskRef(_ notice: NoticeItem) -> String {
        guard let range = notice.attachmentUrl.range(of: "taskrefId=") else { return "" }
        let rest = notice.attachmentUrl[range.upperBound...]
        return String(rest.split(separator: "&").first ?? "")
            .split(separator: "#").first.map(String.init)?
            .trimmingCharacters(in: .whitespaces) ?? ""
    }

    private static func kindOf(_ notice: NoticeItem) -> NoticeTaskKind? {
        switch notice.attachmentKind {
        case "work": return .homework
        case "exam": return .exam
        default: return nil
        }
    }

    /// 抽取一件任务的截止毫秒；估出来的第二个返回值置 true。
    private static func deadlineOf(_ notices: [NoticeItem]) -> (Int64?, Bool) {
        // 1) 明确写死的结束时间优先级最高
        for notice in notices {
            let explicit = firstGroup(
                #"(?:结束时间|截止时间|截止日期)\s*[:：]\s*(\d{4}-\d{2}-\d{2}\s+\d{1,2}:\d{2}(?::\d{2})?)"#,
                in: notice.content)
            if !explicit.isEmpty, let millis = parseDateTime(explicit) { return (millis, false) }
            // 考试区间取终点组为截止。
            if let match = firstMatch(
                #"考试时间\s*[:：]\s*((?:\d{4}-)?\d{2}-\d{2}\s+\d{1,2}:\d{2}(?::\d{2})?)\s*(?:至|到|—|－|-)\s*((?:\d{4}-)?\d{2}-\d{2}\s+\d{1,2}:\d{2}(?::\d{2})?)"#,
                in: notice.content),
               let raw = match.group(2),
               let millis = parseDateTime(raw, refMillis: notice.timeMillis) {
                return (millis, false)
            }
        }
        // 2) 「还有 39 小时 57 分就要结束」+ 通知发出时间反推
        for notice in notices {
            guard let match = firstMatch(
                #"还有\s*(?:(\d{1,3})\s*个?\s*小时)?\s*(?:(\d{1,2})\s*分(?:钟)?)?\s*就要结束"#,
                in: notice.content) else { continue }
            let hours = Int64(match.group(1) ?? "") ?? 0
            let minutes = Int64(match.group(2) ?? "") ?? 0
            if hours == 0, minutes == 0 { continue }
            if notice.timeMillis <= 0 { continue }
            return (notice.timeMillis + hours * 3_600_000 + minutes * 60_000, true)
        }
        return (nil, false)
    }

    private static func parseDateTime(_ raw: String, refMillis: Int64 = 0) -> Int64? {
        let text = raw.trimmingCharacters(in: .whitespaces)
        for format in ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm"] {
            if let date = NoticeFormat.date(from: text, format: format) {
                return Int64(date.timeIntervalSince1970 * 1000)
            }
        }
        // 短格式「07-02 19:30」没有年份：以通知发出时间的年份为基准，跨年时补一年
        let refDate = refMillis > 0
            ? Date(timeIntervalSince1970 : Double(refMillis) / 1000) : Date()
        let year = calendar.component(.year, from: refDate)
        for format in ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm"] {
            if let date = NoticeFormat.date(from: "\(year)-\(text)", format: format) {
                var millis = Int64(date.timeIntervalSince1970 * 1000)
                if refMillis > 0, millis < refMillis - 60 * 86_400_000 {
                    let next = calendar.date(byAdding: .year, value: 1, to: date) ?? date
                    millis = Int64(next.timeIntervalSince1970 * 1000)
                }
                return millis
            }
        }
        return nil
    }

    static func statusOf(deadline: Int64?, now: Int64) -> NoticeTaskStatus {
        guard let deadline else { return .undated }
        if deadline < now { return .closed }
        if deadline - now <= 24 * 3_600_000 { return .urgent }
        return .open
    }

    /// 把通知列表压成待办列表。排序：紧急 > 开放（按截止升序）> 长期窗口 > 无期限 > 已截止。
    static func buildTasks(_ notices: [NoticeItem],
                           now: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) -> [NoticeTaskItem] {
        var order: [String] = []
        var groups: [String: [NoticeItem]] = [:]
        for notice in notices {
            guard kindOf(notice) != nil else { continue }
            let ref = taskRef(notice)
            let course = firstGroup(#"^课程名称\s*[:：]\s*(.+)$"#, in: notice.content,
                                    options: [.anchorsMatchLines])
            var name = firstGroup(#"^(?:作业名称|作业标题)\s*[:：]\s*(.+)$"#, in: notice.content,
                                  options: [.anchorsMatchLines])
            if name.isEmpty {
                name = firstGroup(#"^(?:考试名称|试卷名称)\s*[:：]\s*(.+)$"#, in: notice.content,
                                  options: [.anchorsMatchLines])
            }
            if name.isEmpty { name = notice.attachmentName }
            let key: String
            if !ref.isEmpty { key = "t:\(ref)" }
            else if !course.isEmpty, !name.isEmpty { key = "c:\(course)|\(name)" }
            else { key = "n:\(notice.id)" }
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(notice)
        }

        let tasks: [NoticeTaskItem] = order.compactMap { key in
            guard let list = groups[key], !list.isEmpty else { return nil }
            let sorted = list.sorted { $0.timeMillis > $1.timeMillis }
            let latest = sorted[0]
            let course = sorted.map {
                firstGroup(#"^课程名称\s*[:：]\s*(.+)$"#, in: $0.content, options: [.anchorsMatchLines])
            }.first { !$0.isEmpty } ?? ""
            var name = sorted.map { notice -> String in
                let homework = firstGroup(#"^(?:作业名称|作业标题)\s*[:：]\s*(.+)$"#,
                                          in: notice.content, options: [.anchorsMatchLines])
                return homework.isEmpty
                    ? firstGroup(#"^(?:考试名称|试卷名称)\s*[:：]\s*(.+)$"#,
                                 in: notice.content, options: [.anchorsMatchLines])
                    : homework
            }.first { !$0.isEmpty } ?? ""
            if name.isEmpty { name = latest.attachmentName }
            if name.isEmpty {
                let cleaned = NoticeFormat.cleanTitle(latest.title, category: latest.category)
                name = cleaned.isEmpty ? latest.title : cleaned
            }
            let (deadline, estimated) = deadlineOf(sorted)
            let notSubmitted = sorted.contains {
                $0.content.contains("仍未提交") || $0.content.contains("未提交")
            }
            let windowDays: Int64 = if let deadline, latest.timeMillis > 0 {
                (deadline - latest.timeMillis) / 86_400_000
            } else { 0 }
            return NoticeTaskItem(
                key: key,
                kind: kindOf(latest) ?? .homework,
                courseName: course,
                title: name.trimmingCharacters(in: .whitespaces),
                deadlineMillis: deadline,
                deadlineEstimated: estimated && deadline != nil,
                status: statusOf(deadline: deadline, now: now),
                submitState : notSubmitted ? .notSubmitted : .unknown,
                reminderCount: list.count,
                latest: latest,
                longWindow: windowDays > 30
            )
        }
        func rank(_ status: NoticeTaskStatus) -> Int {
            switch status {
            case .urgent: return 0
            case .open: return 1
            case .undated: return 3
            case .closed: return 4
            }
        }
        return tasks.sorted {
            (rank($0.status), $0.longWindow ? 1 : 0, $0.deadlineMillis ?? Int64.max, -$0.latest.timeMillis)
                < (rank($1.status), $1.longWindow ? 1 : 0, $1.deadlineMillis ?? Int64.max, -$1.latest.timeMillis)
        }
    }

    // MARK: 课表异动

    private static func weekdayValue(_ ch: Character) -> Int {
        switch ch {
        case "一": return 1
        case "二": return 2
        case "三": return 3
        case "四": return 4
        case "五": return 5
        case "六": return 6
        default: return 7
        }
    }

    /// 「345节」→(3,5)；「3.4.5节」→(3,5)；「第6-8节」→(6,8)。
    private static func periodsOf(_ raw: String) -> (Int, Int)? {
        let text = raw.trimmingCharacters(in: .whitespaces)
        if text.isEmpty { return nil }
        let digits = text.filter { $0.isNumber }
        if digits.isEmpty { return nil }
        if text.contains(where: { "-、,，.".contains($0) }) {
            let parts = text.split(whereSeparator: { "-、,，.".contains($0) })
                .compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            if parts.count >= 2 { return (parts.min()!, parts.max()!) }
            if parts.count == 1 { return (parts[0], parts[0]) }
        }
        if digits.count >= 2 {
            // 「345节」这种把节次连写的形式，按单个数字拆开
            let nums = digits.compactMap { $0.wholeNumberValue }.filter { (1...12).contains($0) }
            if nums.count >= 2 { return (nums.min()!, nums.max()!) }
        }
        guard let single = Int(digits), (1...12).contains(single) else { return nil }
        return (single, single)
    }

    private static func dateOf(_ text: String, ref: Date) -> Date? {
        if let match = firstMatch(#"(\d{1,2})\s*月\s*(\d{1,2})\s*[日号]"#, in: text),
           let month = Int(match.group(1) ?? ""), let day = Int(match.group(2) ?? "") {
            var components = DateComponents()
            components.year = calendar.component(.year, from: ref)
            components.month = month
            components.day = day
            if var date = calendar.date(from: components) {
                // 通知是 12 月发的「1月3日」多半指下一年
                let refDay = calendar.startOfDay(for: ref)
                if date < calendar.date(byAdding: .day, value: -180, to: refDay)! {
                    date = calendar.date(byAdding: .year, value: 1, to: date) ?? date
                }
                return calendar.startOfDay(for: date)
            }
        }
        let today = calendar.startOfDay(for: ref)
        if text.contains("今天") || text.contains("今日") { return today }
        if text.contains("明天") || text.contains("明日") {
            return calendar.date(byAdding: .day, value: 1, to: today)
        }
        if text.contains("后天") { return calendar.date(byAdding: .day, value: 2, to: today) }
        if let match = firstMatch(#"(本周|这周|下周|周|星期|礼拜)\s*([一二三四五六日天])"#, in: text),
           let prefix = match.group(1), let dayChar = match.group(2)?.first {
            let target = weekdayValue(dayChar)
            // Calendar weekday: 1=周日；换算成 1=周一...7=周日
            let weekday = calendar.component(.weekday, from: today)
            let current = weekday == 1 ? 7 : weekday - 1
            if prefix == "下周" {
                let delta = (target - current + 7) % 7
                return calendar.date(byAdding : .day, value : delta == 0 ? 7 : delta + 7, to : today)
            }
            return calendar.date(byAdding: .day, value: (target - current + 7) % 7, to: today)
        }
        return nil
    }

    /// 从公告里抽课表异动。抽不出关键字段就降级成 swap / cancel / syncHint，只提醒不改表。
    static func buildChanges(_ notices: [NoticeItem], now: Date = Date()) -> [ScheduleChangeItem] {
        var result: [ScheduleChangeItem] = []
        for notice in notices {
            let text = notice.content
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
            let isChange = NoticeFormat.contains(#"调课|停课|补课|互调|课程调整|上课时间调整|调整到"#, in: text)
                || NoticeFormat.contains(#"调课|停课|补课|调整"#, in: notice.title)
            if !isChange { continue }

            let ref = notice.timeMillis > 0
                ? Date(timeIntervalSince1970 : Double(notice.timeMillis) / 1000) : now
            var course = firstGroup(#"^课程名称\s*[:：]\s*(.+)$"#, in: text,
                                    options: [.anchorsMatchLines])
            if course.isEmpty {
                course = firstGroup(#"《([^》]{2,20})》"#, in: notice.title)
            }
            if course.isEmpty {
                course = firstGroup(#"《([^》]{2,20})》"#, in: text)
            }
            // 「地点在科技楼K708」「地点：软件2实验室（K713）」——长分支必须排在短分支前面。
            var place = firstGroup(
                #"(?:地点在|教室在|地点为|地点|教室|在)\s*([^\s，。；,;]{2,20}?(?:楼|室|馆|中心)[A-Za-z]?\d{0,4})"#,
                in: text)
            if place.isEmpty {
                place = firstGroup(#"([A-Za-z]{0,3}\d{2,4}\s*实验室)"#, in: text)
            }
            let excerpt = text.components(separatedBy: "\n").first {
                NoticeFormat.contains(#"调课|停课|调整|互调"#, in: $0)
            }?.trimmingCharacters(in: .whitespaces) ?? ""

            func item(_ kind: ChangeKind, toDate: Date? = nil,
                      toPeriods: (Int, Int)? = nil, fromPeriods: (Int, Int)? = nil) -> ScheduleChangeItem {
                ScheduleChangeItem(
                    noticeId: notice.id, courseName: course, kind: kind,
                    toDate: toDate, toStartPeriod: toPeriods?.0, toEndPeriod: toPeriods?.1,
                    fromStartPeriod: fromPeriods?.0, fromEndPeriod: fromPeriods?.1,
                    place: place, excerpt: String(excerpt.prefix(60)), notice: notice)
            }

            let swap = text.contains("互调")
            let cancel = !swap
                && NoticeFormat.contains(#"停课|不上课|暂停上课|取消"#, in: text)
                && !NoticeFormat.contains(#"调整到|调到|改为"#, in: text)
            if swap { result.append(item(.swap)); continue }
            if cancel { result.append(item(.cancel)); continue }

            // 「调整到 / 调到 / 改到」之后的片段才是目标
            let movePart = firstGroup(#"(?:调整到|调到|改到|改为|改在|移至|换到)(.*)"#, in: text)
            let target = movePart.isEmpty ? text : movePart
            let targetDate = dateOf(target, ref: ref) ?? dateOf(text, ref: ref)
            var targetPeriods = firstMatch(#"([0-9][0-9.、,，\-]*)\s*节"#, in: target)
                .flatMap { $0.group(1) }.flatMap(periodsOf)
            if targetPeriods == nil {
                targetPeriods = firstMatch(#"(?:上午|下午|晚上)\s*([0-9][0-9.、,，\-]*)\s*节"#, in: target)
                    .flatMap { $0.group(1) }.flatMap(periodsOf)
            }
            let before = text.components(separatedBy: "调整到").first ?? text
            let fromPeriods = firstMatch(#"(?:上午|下午|晚上)\s*([0-9][0-9.、,，\-]*)\s*节"#,
                                         in : before.isEmpty ? text : before)
                .flatMap { $0.group(1) }.flatMap(periodsOf)

            if let targetDate, let targetPeriods {
                result.append(item(.move, toDate: targetDate,
                                   toPeriods: targetPeriods, fromPeriods: fromPeriods))
            } else {
                result.append(item(.syncHint, fromPeriods: fromPeriods))
            }
        }
        return result.sorted { $0.notice.timeMillis > $1.notice.timeMillis }
    }
}

// MARK: - 合并（原 NoticeMerge）

struct NoticeMergeResult {
    var notices: [NoticeItem]
    var newUnread: [NoticeItem]
    var unreadCount: Int
}

/// 把「本次抓取」与「本地历史」合并，找出需要推送的新未读。
/// 首次抓取只建立基线，不把历史未读当成新通知。
func mergeNotices(fetched: [NoticeItem], old: [NoticeItem], locallyRead: Set<String>,
                  firstBaseline: Bool, limit: Int = 200) -> NoticeMergeResult {
    let oldIds = Set(old.map(\.id))
    let fetchedIds = Set(fetched.map(\.id))
    let merged = Array((fetched + old.filter { !fetchedIds.contains($0.id) })
        .sorted { ($0.timeMillis, $1.id) > ($1.timeMillis, $0.id) }
        .prefix(limit))
    let newUnread = firstBaseline ? [] : fetched.filter {
        $0.serverUnread && !oldIds.contains($0.id) && !locallyRead.contains($0.id)
    }
    return NoticeMergeResult(
        notices: merged,
        newUnread: newUnread,
        unreadCount: merged.filter { $0.serverUnread && !locallyRead.contains($0.id) }.count
    )
}

// MARK: - 本地状态（原 XuexitongStore，非敏感部分）

/// 通知缓存与本地状态；账号/密码/Cookie 在 Keychain，不在这里。
struct XuexitongStore {
    private let defaults = UserDefaults.standard
    private enum Key {
        static let notices = "xuexitong.notices_json"
        static let localRead = "xuexitong.local_read"
        static let archived = "xuexitong.archived_ids"
        static let doneTasks = "xuexitong.done_task_keys"
        static let baselineDone = "xuexitong.baseline_done"
        static let lastFetch = "xuexitong.last_fetch_at"
        static let notifyEnabled = "xuexitong.notify_enabled"
        static let sessionExpired = "xuexitong.session_expired"
    }

    func notices() -> [NoticeItem] {
        guard let data = defaults.data(forKey: Key.notices),
              let decoded = try? JSONDecoder().decode([NoticeItem].self, from: data)
        else { return [] }
        return decoded
    }

    func saveNotices(_ notices: [NoticeItem]) {
        if let data = try? JSONEncoder().encode(Array(notices.prefix(200))) {
            defaults.set(data, forKey: Key.notices)
        }
    }

    func localReadIds() -> Set<String> {
        Set(defaults.stringArray(forKey: Key.localRead) ?? [])
    }

    func markLocallyRead(_ ids: [String]) {
        if ids.isEmpty { return }
        var merged = localReadIds().union(ids)
        // 只保留仍存在的通知，避免集合无限增长。
        let known = Set(notices().map(\.id)).union(ids)
        merged.formIntersection(known)
        defaults.set(Array(merged), forKey: Key.localRead)
    }

    func archivedIds() -> Set<String> {
        Set(defaults.stringArray(forKey: Key.archived) ?? [])
    }

    func setArchived(_ ids: Set<String>) {
        let known = Set(notices().map(\.id))
        defaults.set(Array(ids.intersection(known)), forKey: Key.archived)
    }

    func doneTaskKeys() -> Set<String> {
        Set(defaults.stringArray(forKey: Key.doneTasks) ?? [])
    }

    func setDoneTaskKeys(_ keys: Set<String>) {
        defaults.set(Array(keys), forKey: Key.doneTasks)
    }

    func baselineDone() -> Bool { defaults.bool(forKey: Key.baselineDone) }
    func setBaselineDone() { defaults.set(true, forKey: Key.baselineDone) }

    func lastFetchAt() -> Int64 { Int64(defaults.double(forKey: Key.lastFetch)) }
    func setLastFetchAt(_ value: Int64) { defaults.set(Double(value), forKey: Key.lastFetch) }

    func notifyEnabled() -> Bool {
        defaults.object(forKey: Key.notifyEnabled) as? Bool ?? true
    }
    func setNotifyEnabled(_ value: Bool) { defaults.set(value, forKey: Key.notifyEnabled) }

    func sessionExpired() -> Bool { defaults.bool(forKey: Key.sessionExpired) }
    func setSessionExpired(_ value: Bool) { defaults.set(value, forKey: Key.sessionExpired) }

    /// 换号登录时清掉上一账号的缓存状态（原 saveLogin 的 changed 分支）。
    func clearAccountCache() {
        for key in [Key.notices, Key.localRead, Key.archived, Key.doneTasks,
                    Key.baselineDone, Key.lastFetch] {
            defaults.removeObject(forKey: key)
        }
    }

    func clear() {
        clearAccountCache()
        defaults.removeObject(forKey: Key.notifyEnabled)
        defaults.removeObject(forKey: Key.sessionExpired)
    }
}

// MARK: - 客户端（原 XuexitongApi + XuexitongRepository）

/**
 * 学习通（超星）只读接口 + 通知仓库：登录态、通知拉取、本地已读与「新通知」判定。
 *
 * 协议参考 DanMo661/Xuexitong-mcp（MIT，原版注释）：登录走
 * passport2.chaoxing.com/fanyalogin，通知走 notice.chaoxing.com/pc/notice/getNoticeList，
 * 列表正文 content 即全文。
 *
 * 已读状态只在本机维护：通知列表接口没有稳定的已读回写协议，直接改服务端状态
 * 反而可能影响官方 App。因此「全部已读」是本地覆盖。
 */
@MainActor
final class XuexitongClient: ObservableObject {
    static let userAgent = "Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 (KHTML, like Gecko) "
        + "Chrome/118.0.0.0 Mobile Safari/537.36"

    @Published private(set) var notices: [NoticeItem]
    @Published private(set) var lastFetchAt: Int64
    @Published private(set) var sessionExpired: Bool
    @Published var notifyEnabled: Bool {
        didSet { store.setNotifyEnabled(notifyEnabled) }
    }

    private let passportBase: URL
    private let noticeBase: URL
    private let store = XuexitongStore()
    private let session: URLSession
    private var busy = false

    init(passportBase: URL = URL(string: "https://passport2.chaoxing.com")!,
         noticeBase: URL = URL(string: "https://notice.chaoxing.com")!) {
        self.passportBase = passportBase
        self.noticeBase = noticeBase
        let config = URLSessionConfiguration.default
        config.httpCookieStorage = .shared
        config.httpCookieAcceptPolicy = .always
        config.httpShouldSetCookies = true
        config.timeoutIntervalForRequest = 20
        session = URLSession(configuration: config)
        notices = store.notices()
        lastFetchAt = store.lastFetchAt()
        sessionExpired = store.sessionExpired()
        notifyEnabled = store.notifyEnabled()
        restoreCookies()
    }

    // MARK: 状态

    /// 已保存账号（Keychain），未登录为 nil。
    var account: String? {
        let value = KeychainStore.load(for: KeychainStore.Key.xuexitongAccount) ?? ""
        return value.isEmpty ? nil : value
    }

    func hasSession() -> Bool {
        account != nil
            && !(KeychainStore.load(for: KeychainStore.Key.xuexitongCookies) ?? "").isEmpty
    }

    func localReadIds() -> Set<String> { store.localReadIds() }
    func archivedIds() -> Set<String> { store.archivedIds() }
    func doneTaskKeys() -> Set<String> { store.doneTaskKeys() }

    var unreadCount: Int {
        let read = store.localReadIds()
        let archived = store.archivedIds()
        return notices.filter {
            $0.serverUnread && !read.contains($0.id) && !archived.contains($0.id)
        }.count
    }

    func markRead(id: String) { store.markLocallyRead([id]) }
    func markAllRead() { store.markLocallyRead(notices.map(\.id)) }

    /// 归档一条通知：同时视为已读，否则未读角标会一直挂着一条看不见的通知。
    func archive(id: String) {
        store.setArchived(store.archivedIds().union([id]))
        store.markLocallyRead([id])
    }

    func unarchive(id: String) {
        store.setArchived(store.archivedIds().subtracting([id]))
    }

    /// 把当前所有已读一次性收进归档。
    func archiveAllRead() {
        let read = store.localReadIds()
        let targets = notices.filter { !$0.serverUnread || read.contains($0.id) }.map(\.id)
        if targets.isEmpty { return }
        store.setArchived(store.archivedIds().union(targets))
    }

    func setTaskDone(key: String, done: Bool) {
        var keys = store.doneTaskKeys()
        if done { keys.insert(key) } else { keys.remove(key) }
        store.setDoneTaskKeys(keys)
    }

    // MARK: 登录 / 刷新 / 登出

    func login(account: String, password: String) async throws {
        let name = account.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !password.isEmpty else {
            throw XuexitongError.message("请输入学习通账号和密码")
        }
        let switching = self.account != nil && self.account != name
        let previousCookies = dumpCookies()
        if switching { clearCookies() }
        let result = try await apiLogin(account: name, password: password)
        guard result.ok else {
            // 换号失败时恢复旧账号的登录态，避免把原有会话一并清掉。
            if switching { loadCookies(previousCookies) }
            throw XuexitongError.message(result.message)
        }
        if switching { store.clearAccountCache() }
        KeychainStore.save(name, for: KeychainStore.Key.xuexitongAccount)
        KeychainStore.save(password, for: KeychainStore.Key.xuexitongPassword)
        persistCookies()
        store.setSessionExpired(false)
        sessionExpired = false
        notices = store.notices()
    }

    func refresh() async -> XuexitongRefresh {
        guard hasSession() else { return .notConfigured }
        guard !busy else { return .failure("正在抓取，请稍候") }
        busy = true
        defer { busy = false }
        do {
            let first = !store.baselineDone()
            // 首次多取一页建立较完整的历史；日常轮询只取第一页，降低风控与流量。
            let fetched = try await fetchWithRelogin(pages : first ? 2 : 1)
            let merged = mergeNotices(fetched: fetched, old: store.notices(),
                                       locallyRead: store.localReadIds(), firstBaseline: first)
            store.saveNotices(merged.notices)
            let now = Int64(Date().timeIntervalSince1970 * 1000)
            store.setLastFetchAt(now)
            lastFetchAt = now
            if !fetched.isEmpty { store.setBaselineDone() }
            store.setSessionExpired(false)
            sessionExpired = false
            notices = merged.notices
            persistCookies()
            return .success(notices: merged.notices, unreadCount: merged.unreadCount,
                            newUnread: merged.newUnread, firstBaseline: first)
        } catch let error as XuexitongError {
            if case .sessionExpired = error {
                store.setSessionExpired(true)
                sessionExpired = true
                return .needLogin(error.localizedDescription)
            }
            return .failure(error.localizedDescription)
        } catch {
            return .failure("学习通通知抓取失败")
        }
    }

    func logout() {
        clearCookies()
        KeychainStore.delete(for: KeychainStore.Key.xuexitongAccount)
        KeychainStore.delete(for: KeychainStore.Key.xuexitongPassword)
        KeychainStore.delete(for: KeychainStore.Key.xuexitongCookies)
        store.clear()
        notices = []
        lastFetchAt = 0
        sessionExpired = false
        notifyEnabled = store.notifyEnabled()
    }

    private func fetchWithRelogin(pages: Int) async throws -> [NoticeItem] {
        do {
            return try await fetchNotices(maxPages: pages)
        } catch let first as XuexitongError {
            guard case .sessionExpired = first,
                  let account,
                  let password = KeychainStore.load(for: KeychainStore.Key.xuexitongPassword),
                  !password.isEmpty
            else { throw first }
            let result = try await apiLogin(account: account, password: password)
            guard result.ok else { throw XuexitongError.sessionExpired() }
            persistCookies()
            return try await fetchNotices(maxPages: pages)
        }
    }

    // MARK: 接口（原 XuexitongApi）

    private func apiLogin(account: String, password: String) async throws -> (ok: Bool, message: String) {
        let form: [String: String] = [
            "fid": "-1",
            "uname": XuexitongCrypto.encrypt(account),
            "password": XuexitongCrypto.encrypt(password),
            "refer": "https%3A%2F%2Fi.chaoxing.com",
            "t": "true",
            "forbidotherlogin": "0",
            "validate": "",
            "doubleFactorLogin": "0",
            "independentId": "0",
        ]
        var request = URLRequest(url: passportBase.appendingPathComponent("fanyalogin"))
        request.httpMethod = "POST"
        request.httpBody = PortalClient.formBody(form)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await execute(request)
        guard (200..<300).contains(response.statusCode) else {
            return (false, "登录服务暂时不可用（\(response.statusCode)）")
        }
        let body = String(data: data, encoding: .utf8) ?? ""
        guard let json = PortalClient.jsonObject(data) else {
            return (false, body.trimmingCharacters(in: .whitespaces).hasPrefix("<")
                ? "学习通触发了安全验证，请稍后重试或先在官方 App 登录一次"
                : "登录响应异常，请检查网络")
        }
        let ok = Self.optBoolean(json, "status")
        var message = PortalClient.optString(json, "msg2")
        if message.isEmpty { message = ok ? "登录成功" : "账号或密码错误" }
        return (ok, message)
    }

    /// 读取最近的通知（默认最多两页），列表已按服务端顺序倒序返回。
    func fetchNotices(maxPages: Int = 2) async throws -> [NoticeItem] {
        var result: [NoticeItem] = []
        var lastId = ""
        var page = 0
        while page < max(maxPages, 1) {
            let form: [String: String] = [
                "type": "0", "notice_type": "0", "lastValue": lastId, "sort": "0",
                "folderUUID": "", "kw": "", "startTime": "", "endTime": "",
                "gKw": "", "gName": "", "year": "", "tag": "", "fidsCode": "",
                "filterSenderPuids": "", "filterTags": "",
            ]
            var request = URLRequest(
                url: noticeBase.appendingPathComponent("pc/notice/getNoticeList"))
            request.httpMethod = "POST"
            request.httpBody = PortalClient.formBody(form)
            request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
            request.setValue("https://notice.chaoxing.com/pc/notice/myNotice",
                             forHTTPHeaderField: "Referer")
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            let (data, response) = try await execute(request)
            let body = String(data: data, encoding: .utf8) ?? ""
            if (response.url?.host?.contains("passport") ?? false)
                || body.trimmingCharacters(in: .whitespaces).hasPrefix("<") {
                throw XuexitongError.sessionExpired()
            }
            guard (200..<300).contains(response.statusCode) else {
                throw XuexitongError.message("通知服务暂时不可用（\(response.statusCode)）")
            }
            guard let json = PortalClient.jsonObject(data) else {
                throw XuexitongError.message("通知接口返回异常")
            }
            if !Self.optBoolean(json, "status") {
                let message = PortalClient.optString(json, "msg")
                if message.contains("登录") || message.contains("失效") || message.contains("未授权") {
                    throw XuexitongError.sessionExpired()
                }
                throw XuexitongError.message(message.isEmpty ? "通知接口返回失败" : message)
            }
            let noticesObject = PortalClient.optDict(json, "notices") ?? [:]
            let list = PortalClient.optArray(noticesObject, "list")
            for case let item as [String: Any] in list {
                result.append(Self.parseNotice(item))
            }
            let next = PortalClient.optString(noticesObject, "lastGetId")
            let lastPage = Self.optBoolean(noticesObject, "lastPage")
            page += 1
            if lastPage || next.isEmpty || next == lastId || list.isEmpty {
                break
            }
            lastId = next
        }
        var seen = Set<String>()
        return result.filter { seen.insert($0.id).inserted }
    }

    private func execute(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw XuexitongError.message("网络连接失败，请检查网络后重试")
            }
            return (data, http)
        } catch let error as XuexitongError {
            throw error
        } catch {
            throw XuexitongError.message("网络连接失败，请检查网络后重试")
        }
    }

    // MARK: 通知解析

    private static func parseNotice(_ item: [String: Any]) -> NoticeItem {
        let title = NoticeFormat.stripHTML(text(item, "title"))
        let content = NoticeFormat.stripHTML(text(item, "content"))
        let sender = NoticeFormat.stripHTML(text(item, "createrName"))
        let timeText = text(item, "completeTime")
        let id = ["idCode", "uuid", "id", "noticeId", "noticeid", "notice_id", "noticeID"]
            .map { text(item, $0) }
            .first { !$0.isEmpty } ?? hashOf("\(title)|\(timeText)|\(sender)")
        let attachment = parseAttachment(text(item, "attachment"))
        return NoticeItem(
            id: id, title: title, content: content, sender: sender,
            timeText: timeText,
            timeMillis: NoticeFormat.parseTime(timeText),
            serverUnread: isUnread(item),
            category: NoticeFormat.classify(title: title, content: content),
            deadline: NoticeFormat.extractDeadline(title: title, content: content),
            attachmentName: attachment?.name ?? "",
            attachmentUrl: attachment?.url ?? "",
            attachmentKind: attachment?.kind ?? "",
            attachmentSize: attachment?.size ?? ""
        )
    }

    private struct Attachment {
        var name: String
        var url: String
        var kind: String
        var size: String
    }

    private static func parseAttachment(_ raw: String) -> Attachment? {
        if raw.isEmpty || raw == "[]" || raw == "null" { return nil }
        let first: [String: Any]?
        if raw.trimmingCharacters(in: .whitespaces).hasPrefix("[") {
            let array = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [Any]
            first = array?.first as? [String: Any]
        } else {
            first = PortalClient.jsonObject(Data(raw.utf8))
        }
        guard let first else { return nil }
        if let web = PortalClient.optDict(first, "att_web") {
            var name = PortalClient.optString(web, "title")
            if name.isEmpty { name = PortalClient.optString(web, "atypeName") }
            var kind = PortalClient.optString(web, "examOrWork")
            if kind.isEmpty { kind = "work" }
            return Attachment(name: name, url: PortalClient.optString(web, "url"),
                              kind: kind, size: "")
        }
        if let disk = PortalClient.optDict(first, "att_clouddisk") {
            return Attachment(name: PortalClient.optString(disk, "name"),
                              url: PortalClient.optString(disk, "downPath"),
                              kind: "file", size: PortalClient.optString(disk, "fileSize"))
        }
        return nil
    }

    private static func isUnread(_ item: [String: Any]) -> Bool {
        guard let value = item["isread"], !(value is NSNull) else { return true }
        if CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID(),
           let bool = value as? Bool {
            return !bool
        }
        if let number = value as? NSNumber { return number.intValue == 0 }
        if let string = value as? String {
            return string == "0" || string.lowercased() == "false"
        }
        return true
    }

    private static func optBoolean(_ json: [String: Any], _ key: String) -> Bool {
        guard let value = json[key], !(value is NSNull) else { return false }
        if CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID(),
           let bool = value as? Bool {
            return bool
        }
        if let number = value as? NSNumber { return number.boolValue }
        if let string = value as? String { return string.lowercased() == "true" || string == "1" }
        return false
    }

    private static func text(_ item: [String: Any], _ key: String) -> String {
        PortalClient.optString(item, key)
    }

    private static func hashOf(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8))
            .map { String(format: "%02x", $0) }.joined().prefix(32).description
    }

    // MARK: Cookie 持久化（原 XuexitongCookieJar：跨子域保留 domain/path/expiry）

    private func chaoxingCookies() -> [HTTPCookie] {
        (HTTPCookieStorage.shared.cookies ?? []).filter {
            $0.domain == "chaoxing.com" || $0.domain.hasSuffix(".chaoxing.com")
        }
    }

    private func dumpCookies() -> String {
        let array: [[String: Any]] = chaoxingCookies().map { cookie in
            [
                "name": cookie.name, "value": cookie.value, "domain": cookie.domain,
                "path": cookie.path,
                "expiresAt": (cookie.expiresDate?.timeIntervalSince1970 ?? 0) * 1000,
                "secure": cookie.isSecure, "httpOnly": cookie.isHTTPOnly,
                "hostOnly": !cookie.domain.hasPrefix("."),
            ]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: array) else { return "[]" }
        return String(data: data, encoding: .utf8) ?? "[]"
    }

    private func loadCookies(_ json: String) {
        guard !json.isEmpty,
              let array = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [Any]
        else { return }
        for case let item as [String: Any] in array {
            let name = PortalClient.optString(item, "name")
            let domain = PortalClient.optString(item, "domain")
            if name.isEmpty || domain.isEmpty { continue }
            var properties: [HTTPCookiePropertyKey: Any] = [
                .name: name,
                .value: PortalClient.optString(item, "value"),
                .domain: domain,
                .path: {
                    let path = PortalClient.optString(item, "path")
                    return path.isEmpty ? "/" : path
                }(),
            ]
            let expires = (item["expiresAt"] as? NSNumber)?.doubleValue ?? 0
            if expires > 0 {
                properties[.expires] = Date(timeIntervalSince1970: expires / 1000)
            }
            if Self.optBoolean(item, "secure") { properties[.secure] = "TRUE" }
            if let cookie = HTTPCookie(properties: properties) {
                HTTPCookieStorage.shared.setCookie(cookie)
            }
        }
    }

    private func persistCookies() {
        KeychainStore.save(dumpCookies(), for: KeychainStore.Key.xuexitongCookies)
    }

    private func restoreCookies() {
        if let json = KeychainStore.load(for: KeychainStore.Key.xuexitongCookies) {
            loadCookies(json)
        }
    }

    private func clearCookies() {
        for cookie in chaoxingCookies() {
            HTTPCookieStorage.shared.deleteCookie(cookie)
        }
    }
}
