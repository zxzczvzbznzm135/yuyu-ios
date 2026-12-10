import Foundation
import PhotosUI
import SwiftUI
import UIKit
import UserNotifications

// MARK: - 笔记模型
//
// 对照原 Android 项目：
// - data/model/Models.kt `CourseNote` / `NoteKind`：作业 / 笔记 / 考点同一张表，
//   字段 id、course（归属课程名）、kind、content、images、remindAt、remindText、
//   done、createdAt、updatedAt。这里逐字段对应，仅把时间戳换成 Date、
//   图片存相对文件名（原项目存绝对路径，iOS 沙盒路径会变，相对名更稳）。
// - data/local/CourseNoteStore.kt：course_notes.json + notes/ 图片目录、
//   排序（有提醒未完成在前）、删除连带删图、图片长边缩到 1280 压 JPEG。
// - ui/schedule/CourseNotes.kt：列表行、类型色标、编辑弹层、快捷提醒
//   （今晚 20:00 / 明天 8:00 / 后天 8:00 / 本周末）、内容上限 600 字。

enum NoteKind: String, Codable, CaseIterable, Identifiable {
    case homework = "HOMEWORK"
    case note = "NOTE"
    case point = "POINT"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .homework: return "作业"
        case .note: return "笔记"
        case .point: return "考点"
        }
    }

    /// 对照原 NoteKindChip 配色：作业琥珀、笔记蓝、考点紫。
    var color: Color {
        switch self {
        case .homework: return Color(red: 0.72, green: 0.47, blue: 0.12)
        case .note: return Color(red: 0.17, green: 0.42, blue: 0.69)
        case .point: return Color(red: 0.50, green: 0.35, blue: 0.83)
        }
    }

    var background: Color {
        switch self {
        case .homework: return Color(red: 1.00, green: 0.95, blue: 0.78)
        case .note: return Color(red: 0.92, green: 0.97, blue: 1.00)
        case .point: return Color(red: 0.95, green: 0.91, blue: 1.00)
        }
    }

    var icon: String {
        switch self {
        case .homework: return "pencil.and.list.clipboard"
        case .note: return "note.text"
        case .point: return "target"
        }
    }
}

struct CourseNote: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    /// 归属课程名，与 Course.name 对齐（原模型字段 course）。
    var courseName: String
    var kind: NoteKind = .note
    var content: String = ""
    /// 图片相对文件名，位于 Documents/notes/ 下。
    var imageFileNames: [String] = []
    /// 可选提醒时间；nil 表示不提醒。
    var remindAt: Date?
    /// 快捷提醒的文案（如「明天 8:00」），自定义时间时为空。
    var remindText: String = ""
    var done: Bool = false
    var createdAt: Date = Date()
    var updatedAt: Date = Date()

    /// 对照原 formatRemind：「M/d HH:mm」。
    var remindDisplayText: String? {
        guard let remindAt else { return nil }
        if !remindText.isEmpty { return remindText }
        let comps = Calendar.current.dateComponents([.month, .day, .hour, .minute], from: remindAt)
        return String(format: "%d/%d %02d:%02d",
                      comps.month ?? 0, comps.day ?? 0, comps.hour ?? 0, comps.minute ?? 0)
    }
}

// MARK: - 本地通知提醒调度

/// 笔记提醒的本地通知（UserNotifications）。原项目到点发系统通知，这里同义实现。
enum NoteReminderScheduler {
    static func identifier(for noteID: UUID) -> String { "yuyu.note.\(noteID.uuidString)" }

    /// 首次开启提醒时请求授权；返回是否已授权（临时授权也算）。
    @discardableResult
    static func requestAuthorization() async -> Bool {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            return true
        case .denied:
            return false
        case .notDetermined:
            return (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        @unknown default:
            return false
        }
    }

    /// 为一条笔记排提醒：已完成、无提醒时间或时间已过则改为取消。
    static func schedule(_ note: CourseNote) async {
        let center = UNUserNotificationCenter.current()
        let id = identifier(for: note.id)
        guard !note.done, let remindAt = note.remindAt, remindAt > Date() else {
            center.removePendingNotificationRequests(withIdentifiers: [id])
            return
        }
        guard await requestAuthorization() else { return }

        let content = UNMutableNotificationContent()
        content.title = "\(note.courseName) · \(note.kind.label)"
        let body = note.content.trimmingCharacters(in: .whitespacesAndNewlines)
        content.body = body.isEmpty ? "有一条课程\(note.kind.label)待处理" : body
        content.sound = .default
        content.userInfo = ["noteID": note.id.uuidString, "courseName": note.courseName]

        let comps = Calendar.current.dateComponents(
            [.year, .month, .day, .hour, .minute], from: remindAt
        )
        let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
        let request = UNNotificationRequest(identifier: id, content: content, trigger: trigger)
        try? await center.add(request) // 同 identifier 会覆盖旧请求
    }

    static func cancel(noteID: UUID) {
        UNUserNotificationCenter.current()
            .removePendingNotificationRequests(withIdentifiers: [identifier(for: noteID)])
    }

    /// 启动时全量重排（清掉已删/已完成笔记的残留请求）。主代理可在 App 启动时调用。
    static func rescheduleAll(_ notes: [CourseNote]) async {
        let center = UNUserNotificationCenter.current()
        let pending = await center.pendingNotificationRequests()
        let stale = pending.map(\.identifier).filter { $0.hasPrefix("yuyu.note.") }
        center.removePendingNotificationRequests(withIdentifiers: stale)
        for note in notes {
            await schedule(note)
        }
    }
}

// MARK: - 笔记 Store（本地持久化）

@MainActor
final class CourseNoteStore: ObservableObject {
    @Published private(set) var notes: [CourseNote] = []

    private var fileURL: URL {
        documentsDirectory.appendingPathComponent("course_notes.json")
    }

    var imageDirectory: URL {
        documentsDirectory.appendingPathComponent("notes", isDirectory: true)
    }

    private var documentsDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    init() {
        try? FileManager.default.createDirectory(
            at: imageDirectory, withIntermediateDirectories: true
        )
        load()
    }

    // MARK: 查询

    /// 对照原 forCourse 排序：有提醒且未完成的在前，其次按提醒时间，再按更新时间倒序。
    func notes(forCourse courseName: String) -> [CourseNote] {
        sorted(notes.filter { $0.courseName == courseName })
    }

    func sorted(_ list: [CourseNote]) -> [CourseNote] {
        list.sorted { a, b in
            let aUrgent = !a.done && a.remindAt != nil
            let bUrgent = !b.done && b.remindAt != nil
            if aUrgent != bUrgent { return aUrgent }
            let aRemind = a.remindAt ?? .distantFuture
            let bRemind = b.remindAt ?? .distantFuture
            if aRemind != bRemind { return aRemind < bRemind }
            return a.updatedAt > b.updatedAt
        }
    }

    /// 未完成且有提醒的笔记（首页待办/角标可用）。
    var pendingReminders: [CourseNote] {
        sorted(notes.filter { !$0.done && $0.remindAt != nil })
    }

    var courseNamesWithNotes: [String] {
        Array(Set(notes.map(\.courseName))).sorted()
    }

    // MARK: 增删改（每次变更同步排/取消通知）

    func upsert(_ note: CourseNote) {
        var note = note
        note.updatedAt = Date()
        if let index = notes.firstIndex(where: { $0.id == note.id }) {
            notes[index] = note
        } else {
            notes.append(note)
        }
        save()
        Task { await NoteReminderScheduler.schedule(note) }
    }

    func delete(_ note: CourseNote) {
        notes.removeAll { $0.id == note.id }
        save()
        NoteReminderScheduler.cancel(noteID: note.id)
        for name in note.imageFileNames {
            try? FileManager.default.removeItem(at: imageURL(fileName: name))
        }
    }

    func setDone(_ note: CourseNote, done: Bool) {
        guard var target = notes.first(where: { $0.id == note.id }) else { return }
        target.done = done
        upsert(target)
    }

    func toggleDone(_ note: CourseNote) {
        setDone(note, done: !note.done)
    }

    // MARK: 图片

    func imageURL(fileName: String) -> URL {
        imageDirectory.appendingPathComponent(fileName)
    }

    /// 把相册选中的图片数据缩到长边 1280、压 JPEG 存入 notes/，返回相对文件名。
    /// 对照原 downscaleJpeg + addImageBytes。
    func importImage(data: Data) -> String? {
        guard let image = UIImage(data: data) else { return nil }
        let maxSide: CGFloat = 1280
        let longest = max(image.size.width, image.size.height)
        let scaled: UIImage
        if longest > maxSide {
            let ratio = maxSide / longest
            let size = CGSize(width: image.size.width * ratio, height: image.size.height * ratio)
            scaled = UIGraphicsImageRenderer(size: size).image { _ in
                image.draw(in: CGRect(origin: .zero, size: size))
            }
        } else {
            scaled = image
        }
        guard let jpeg = scaled.jpegData(compressionQuality: 0.82) else { return nil }
        let fileName = "note_\(UUID().uuidString).jpg"
        do {
            try jpeg.write(to: imageURL(fileName: fileName), options: .atomic)
            return fileName
        } catch {
            return nil
        }
    }

    /// 清理不再被任何笔记引用的图片文件（对照原 pruneNoteImages）。
    func pruneImages() {
        let keep = Set(notes.flatMap(\.imageFileNames))
        let children = (try? FileManager.default.contentsOfDirectory(
            at: imageDirectory, includingPropertiesForKeys: nil
        )) ?? []
        for child in children where !keep.contains(child.lastPathComponent) {
            try? FileManager.default.removeItem(at: child)
        }
    }

    // MARK: 持久化

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([CourseNote].self, from: data) else {
            notes = []
            return
        }
        notes = decoded
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(notes) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}

// MARK: - 快捷提醒时间（对照原 quickRemind）

enum NoteQuickRemind: Int, CaseIterable, Identifiable {
    case tonight = 0   // 今晚 20:00（已过则明晚）
    case tomorrow = 1  // 明天 8:00
    case dayAfter = 2  // 后天 8:00
    case weekend = 3   // 本周日 20:00（已过则下周日）

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .tonight: return "今晚 20:00"
        case .tomorrow: return "明天 8:00"
        case .dayAfter: return "后天 8:00"
        case .weekend: return "本周末"
        }
    }

    func date(now: Date = Date(), calendar: Calendar = .current) -> Date {
        func at(_ base: Date, hour: Int) -> Date {
            calendar.date(bySettingHour: hour, minute: 0, second: 0, of: base) ?? base
        }
        switch self {
        case .tonight:
            let target = at(now, hour: 20)
            return target < now ? calendar.date(byAdding: .day, value: 1, to: target) ?? target : target
        case .tomorrow:
            return at(calendar.date(byAdding: .day, value: 1, to: now) ?? now, hour: 8)
        case .dayAfter:
            return at(calendar.date(byAdding: .day, value: 2, to: now) ?? now, hour: 8)
        case .weekend:
            // 本周日：weekday 1 = 周日
            let weekday = calendar.component(.weekday, from: now)
            let addDays = (8 - weekday) % 7
            let sunday = calendar.date(byAdding: .day, value: addDays, to: now) ?? now
            let target = at(sunday, hour: 20)
            return target < now ? calendar.date(byAdding: .day, value: 7, to: target) ?? target : target
        }
    }
}

// MARK: - 笔记列表 UI

/// 某门课的笔记区块（对照原 CourseNotesSection）：类型筛选 + 添加 + 列表。
/// 主代理接线：课程详情里放 `CourseNotesView(courseName: course.name)`。
struct CourseNotesView: View {
    let courseName: String
    @StateObject private var store = CourseNoteStore()
    @State private var filter: NoteKind?
    @State private var editingNote: CourseNote?
    @State private var showingAdd = false

    private var visibleNotes: [CourseNote] {
        let all = store.notes(forCourse: courseName)
        guard let filter else { return all }
        return all.filter { $0.kind == filter }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            filterBar
            if visibleNotes.isEmpty {
                Text("还没有记录。可以记作业、课堂笔记或考点，也能贴图片、加提醒。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .glassCard(cornerRadius: 16)
            } else {
                ForEach(visibleNotes) { note in
                    CourseNoteRow(note: note, store: store) {
                        editingNote = note
                    }
                }
            }
        }
        .sheet(isPresented: $showingAdd) {
            CourseNoteEditorView(courseName: courseName, existing: nil, store: store)
        }
        .sheet(item: $editingNote) { note in
            CourseNoteEditorView(courseName: courseName, existing: note, store: store)
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("课程笔记")
                .font(.headline)
            let all = store.notes(forCourse: courseName)
            if !all.isEmpty {
                Text("\(all.filter { !$0.done }.count)/\(all.count)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                showingAdd = true
            } label: {
                Label("添加", systemImage: "plus")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.plain)
            .glassCapsule()
        }
    }

    private var filterBar: some View {
        HStack(spacing: 8) {
            filterChip(title: "全部", kind: nil)
            ForEach(NoteKind.allCases) { kind in
                filterChip(title: kind.label, kind: kind)
            }
            Spacer()
        }
    }

    private func filterChip(title: String, kind: NoteKind?) -> some View {
        Button {
            filter = kind
        } label: {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(filter == kind ? Color.white : Color.primary.opacity(0.7))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background {
                    if filter == kind {
                        Capsule().fill(Color.teal.gradient)
                    }
                }
        }
        .buttonStyle(.plain)
        .glassCapsule()
    }
}

/// 全部课程的笔记汇总（按课程分组），供「服务/我的」页接线。
struct AllCourseNotesView: View {
    @StateObject private var store = CourseNoteStore()
    @State private var searchText = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if store.notes.isEmpty {
                    Text("还没有任何课程笔记。在课程详情里点「添加」记一条。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .glassCard(cornerRadius: 16)
                }
                ForEach(store.courseNamesWithNotes, id: \.self) { name in
                    let group = store.notes(forCourse: name).filter {
                        searchText.isEmpty || $0.content.localizedCaseInsensitiveContains(searchText)
                    }
                    if !group.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(name)
                                .font(.headline)
                            ForEach(group) { note in
                                CourseNoteRow(note: note, store: store) {}
                            }
                        }
                    }
                }
            }
            .padding(16)
        }
        .searchable(text: $searchText, prompt: "搜索笔记内容")
    }
}

struct CourseNoteRow: View {
    let note: CourseNote
    @ObservedObject var store: CourseNoteStore
    var onOpen: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Button {
                store.toggleDone(note)
            } label: {
                Image(systemName: note.done ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(note.done ? Color.teal : Color.secondary)
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(note.kind.label)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(note.kind.color)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(note.kind.background, in: RoundedRectangle(cornerRadius: 5))
                    if let remind = note.remindDisplayText {
                        Label(remind, systemImage: "bell")
                            .font(.caption2)
                            .foregroundStyle(
                                !note.done && (note.remindAt ?? .distantFuture) < Date()
                                    ? Color.red : Color.secondary
                            )
                    }
                    if !note.imageFileNames.isEmpty {
                        Label("\(note.imageFileNames.count)", systemImage: "photo")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                Text(note.content.isEmpty
                     ? (note.imageFileNames.isEmpty ? "（空）" : "（图片）")
                     : note.content)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(note.done ? Color.secondary : Color.primary)
                    .strikethrough(note.done)
                    .lineLimit(2)
                if let first = note.imageFileNames.first,
                   let image = UIImage(contentsOfFile: store.imageURL(fileName: first).path) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(height: 90)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            }
        }
        .padding(12)
        .contentShape(Rectangle())
        .glassCard(cornerRadius: 16, interactive: true)
        .onTapGesture { onOpen() }
        .contextMenu {
            Button(note.done ? "标为未完成" : "标为完成",
                   systemImage: note.done ? "circle" : "checkmark.circle") {
                store.toggleDone(note)
            }
            Button("删除", systemImage: "trash", role: .destructive) {
                store.delete(note)
            }
        }
    }
}

// MARK: - 笔记编辑 UI（对照原 NoteEditorSheet）

struct CourseNoteEditorView: View {
    let courseName: String
    let existing: CourseNote?
    @ObservedObject var store: CourseNoteStore
    @Environment(\.dismiss) private var dismiss

    @State private var kind: NoteKind
    @State private var text: String
    @State private var imageFileNames: [String]
    @State private var remindEnabled: Bool
    @State private var remindAt: Date
    @State private var remindText: String
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var showingDeleteConfirm = false

    init(courseName: String, existing: CourseNote?, store: CourseNoteStore) {
        self.courseName = courseName
        self.existing = existing
        self.store = store
        _kind = State(initialValue: existing?.kind ?? .note)
        _text = State(initialValue: existing?.content ?? "")
        _imageFileNames = State(initialValue: existing?.imageFileNames ?? [])
        _remindEnabled = State(initialValue: existing?.remindAt != nil)
        _remindAt = State(initialValue: existing?.remindAt
                          ?? Date().addingTimeInterval(24 * 3600))
        _remindText = State(initialValue: existing?.remindText ?? "")
    }

    private var canSave: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !imageFileNames.isEmpty
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    kindPicker
                    contentEditor
                    imageStrip
                    remindSection
                    if existing != nil {
                        Button("删除这条笔记", role: .destructive) {
                            showingDeleteConfirm = true
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .glassCard(cornerRadius: 14, interactive: true)
                    }
                }
                .padding(16)
            }
            .background(GlassBackground())
            .navigationTitle(existing == nil ? "记一条" : "编辑笔记")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .disabled(!canSave)
                }
            }
            .confirmationDialog("确定删除这条笔记？",
                                isPresented: $showingDeleteConfirm,
                                titleVisibility: .visible) {
                Button("删除", role: .destructive) {
                    if let existing { store.delete(existing) }
                    dismiss()
                }
                Button("取消", role: .cancel) {}
            }
            .onChange(of: photoItems) { _, items in
                Task { await importPhotos(items) }
            }
        }
    }

    private var kindPicker: some View {
        HStack(spacing: 8) {
            ForEach(NoteKind.allCases) { item in
                Button {
                    kind = item
                } label: {
                    Label(item.label, systemImage: item.icon)
                        .font(.subheadline.weight(kind == item ? .semibold : .regular))
                        .foregroundStyle(kind == item ? Color.white : Color.primary.opacity(0.75))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background {
                            if kind == item {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(item.color.gradient)
                            }
                        }
                }
                .buttonStyle(.plain)
                .glassCard(cornerRadius: 12, interactive: true)
            }
        }
    }

    private var contentEditor: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(courseName)
                .font(.caption)
                .foregroundStyle(.secondary)
            TextEditor(text: $text)
                .frame(minHeight: 110)
                .scrollContentBackground(.hidden)
                .onChange(of: text) { _, newValue in
                    if newValue.count > 600 { text = String(newValue.prefix(600)) }
                }
            HStack {
                Text("例如：第三章习题 1-8 题，周四交")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(text.count)/600")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .glassCard(cornerRadius: 16)
    }

    private var imageStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(imageFileNames, id: \.self) { name in
                    ZStack(alignment: .topTrailing) {
                        if let image = UIImage(
                            contentsOfFile: store.imageURL(fileName: name).path
                        ) {
                            Image(uiImage: image)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 72, height: 72)
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        } else {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color.secondary.opacity(0.15))
                                .frame(width: 72, height: 72)
                        }
                        Button {
                            imageFileNames.removeAll { $0 == name }
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.white, .black.opacity(0.55))
                        }
                        .buttonStyle(.plain)
                        .padding(3)
                    }
                }
                PhotosPicker(selection: $photoItems, matching: .images) {
                    VStack(spacing: 2) {
                        Image(systemName: "plus")
                        Text("图片").font(.caption2)
                    }
                    .frame(width: 72, height: 72)
                    .glassCard(cornerRadius: 10, interactive: true)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var remindSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle(isOn: $remindEnabled) {
                Label(remindEnabled ? "提醒：\(remindSummary)" : "不提醒",
                      systemImage: "bell")
                    .font(.subheadline)
            }
            if remindEnabled {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(NoteQuickRemind.allCases) { quick in
                            Button(quick.label) {
                                remindAt = quick.date()
                                remindText = quick.label
                            }
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .buttonStyle(.plain)
                            .glassCapsule()
                        }
                    }
                }
                DatePicker("自定义时间", selection: $remindAt,
                           in: Date()..., displayedComponents: [.date, .hourAndMinute])
                    .font(.subheadline)
                    .onChange(of: remindAt) { _, _ in
                        // 手动改时间后快捷文案失效（与原项目一致）
                        if !NoteQuickRemind.allCases.contains(where: {
                            abs($0.date().timeIntervalSince(remindAt)) < 60
                        }) {
                            remindText = ""
                        }
                    }
                Text("到点会发一条系统通知")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .glassCard(cornerRadius: 16)
    }

    private var remindSummary: String {
        if !remindText.isEmpty { return remindText }
        let comps = Calendar.current.dateComponents([.month, .day, .hour, .minute], from: remindAt)
        return String(format: "%d/%d %02d:%02d",
                      comps.month ?? 0, comps.day ?? 0, comps.hour ?? 0, comps.minute ?? 0)
    }

    private func importPhotos(_ items: [PhotosPickerItem]) async {
        for item in items {
            if let data = try? await item.loadTransferable(type: Data.self),
               let fileName = store.importImage(data: data) {
                imageFileNames.append(fileName)
            }
        }
        photoItems = []
    }

    private func save() {
        var note = existing ?? CourseNote(courseName: courseName)
        note.courseName = courseName
        note.kind = kind
        note.content = text.trimmingCharacters(in: .whitespacesAndNewlines)
        note.imageFileNames = imageFileNames
        note.remindAt = remindEnabled ? remindAt : nil
        note.remindText = remindEnabled ? remindText : ""
        store.upsert(note)
        dismiss()
    }
}
