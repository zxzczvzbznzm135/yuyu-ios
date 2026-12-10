import SwiftUI

struct TimetableView: View {
    @EnvironmentObject private var store: CourseStore
    @EnvironmentObject private var presetStore: SchedulePresetStore
    @State private var conflictMessage: String?
    @State private var dragOffsets: [UUID: CGSize] = [:]
    @State private var week: Int = TermCalendar.currentWeek()
    @State private var editingCourse: Course?
    @State private var showingAdd = false

    private let rowHeight: CGFloat = 62
    private let periodColumnWidth: CGFloat = 36
    private let dayNames = ["一", "二", "三", "四", "五", "六", "日"]

    var body: some View {
        VStack(spacing: 12) {
            header
            weekPicker
            grid
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .sheet(isPresented: $showingAdd) {
            CourseEditView(course: nil)
        }
        .sheet(item: $editingCourse) { course in
            CourseEditView(course: course)
        }
        .alert("排课冲突", isPresented: Binding(
            get: { conflictMessage != nil },
            set: { if !$0 { conflictMessage = nil } }
        )) {
            Button("知道了", role: .cancel) { conflictMessage = nil }
        } message: {
            Text(conflictMessage ?? "")
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text("余屿课表")
                    .font(.title2.bold())
                Text("第 \(week) 周\(week == TermCalendar.currentWeek() ? " · 本周" : "")")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                showingAdd = true
            } label: {
                Image(systemName: "plus")
                    .font(.headline)
                    .frame(width: 40, height: 40)
            }
            .buttonStyle(.plain)
            .glassCapsule()
        }
    }

    private var weekPicker: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(1...20, id: \.self) { item in
                    Button {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.9)) { week = item }
                    } label: {
                        Text("\(item)")
                            .font(.subheadline.weight(.semibold))
                            .frame(width: 38, height: 34)
                            .foregroundStyle(week == item ? Color.white : Color.primary.opacity(0.7))
                            .background {
                                if week == item {
                                    Capsule().fill(Color.teal.gradient)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(6)
        }
        .glassCard(cornerRadius: 24)
    }

    private var grid: some View {
        GeometryReader { geo in
            let dayWidth = (geo.size.width - periodColumnWidth) / 7
            let today = TermCalendar.todayWeekday()
            let isCurrentWeek = week == TermCalendar.currentWeek()
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 0) {
                    // 星期表头
                    HStack(spacing: 0) {
                        Text("")
                            .frame(width: periodColumnWidth)
                        ForEach(1...7, id: \.self) { day in
                            VStack(spacing: 1) {
                                Text("周\(dayNames[day - 1])")
                                    .font(.caption.weight(.semibold))
                                Text(dayText(day))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(width: dayWidth)
                            .padding(.vertical, 6)
                            .background {
                                if isCurrentWeek && day == today {
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .fill(Color.teal.opacity(0.18))
                                }
                            }
                        }
                    }

                    ZStack(alignment: .topLeading) {
                        // 网格底纹 + 今日列高亮
                        ForEach(presetStore.currentPeriodTimes) { period in
                            HStack(spacing: 0) {
                                VStack(spacing: 1) {
                                    Text("\(period.period)")
                                        .font(.caption.weight(.bold))
                                    Text(period.start)
                                        .font(.system(size: 8))
                                        .foregroundStyle(.secondary)
                                }
                                .frame(width: periodColumnWidth, height: rowHeight)
                                ForEach(1...7, id: \.self) { day in
                                    Rectangle()
                                        .fill(isCurrentWeek && day == today ? Color.teal.opacity(0.10) : Color.white.opacity(0.18))
                                        .frame(width: dayWidth, height: rowHeight)
                                        .overlay(Rectangle().stroke(Color.primary.opacity(0.05), lineWidth: 0.5))
                                }
                            }
                            .offset(y: CGFloat(period.period - 1) * rowHeight)
                        }

                        // 课程块
                        ForEach(presetStore.visibleCourses(from: store.courses(inWeek: week))) { course in
                            courseBlock(course, dayWidth: dayWidth, isToday: isCurrentWeek && course.dayOfWeek == today)
                        }

                        if store.courses.isEmpty {
                            VStack(spacing: 8) {
                                Image(systemName: "calendar.badge.plus")
                                    .font(.largeTitle)
                                    .foregroundStyle(.secondary)
                                Text("还没有课程，点右上角 + 手动添加\n教务自动同步为后续版本功能")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.center)
                            }
                            .frame(width: geo.size.width, height: rowHeight * 4)
                            .offset(y: rowHeight * 2)
                        }
                    }
                    .frame(height: rowHeight * CGFloat(presetStore.currentPeriodTimes.count))
                }
                .padding(8)
            }
            .glassCard(cornerRadius: 24)
        }
    }

    private func courseBlock(_ course: Course, dayWidth: CGFloat, isToday: Bool) -> some View {
        let span = max(course.endPeriod - course.startPeriod + 1, 1)
        return Button {
            editingCourse = course
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(course.name)
                    .font(.system(size: 11, weight: .bold))
                    .lineLimit(3)
                if !course.place.isEmpty {
                    Text(course.place)
                        .font(.system(size: 9))
                        .opacity(0.85)
                        .lineLimit(2)
                }
                if span >= 2 && !course.teacher.isEmpty {
                    Text(course.teacher)
                        .font(.system(size: 9))
                        .opacity(0.75)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .foregroundStyle(.white)
            .padding(5)
            .frame(width: dayWidth - 4, height: rowHeight * CGFloat(span) - 4, alignment: .topLeading)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(course.color.gradient)
                    .shadow(color: course.color.opacity(isToday ? 0.55 : 0.3), radius: isToday ? 8 : 4, x: 0, y: 3)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.white.opacity(isToday ? 0.9 : 0.35), lineWidth: isToday ? 1.6 : 0.8)
            )
        }
        .buttonStyle(.plain)
        .offset(
            x: periodColumnWidth + CGFloat(course.dayOfWeek - 1) * dayWidth + 2 + (dragOffsets[course.id]?.width ?? 0),
            y: CGFloat(course.startPeriod - 1) * rowHeight + 2 + (dragOffsets[course.id]?.height ?? 0)
        )
        .gesture(
            LongPressGesture(minimumDuration: 0.35)
                .sequenced(before: DragGesture())
                .onChanged { value in
                    if case .second(true, let drag?) = value {
                        dragOffsets[course.id] = drag.translation
                    }
                }
                .onEnded { value in
                    defer { dragOffsets[course.id] = nil }
                    guard case .second(true, let drag?) = value else { return }
                    moveCourse(course, translation: drag.translation, dayWidth: dayWidth)
                }
        )
    }

    /// 拖拽排课：按格吸附移动，冲突时拒绝并提示（对照原 ScheduleArrange）。
    private func moveCourse(_ course: Course, translation: CGSize, dayWidth: CGFloat) {
        let dayDelta = Int((translation.width / dayWidth).rounded())
        let periodDelta = Int((translation.height / rowHeight).rounded())
        guard dayDelta != 0 || periodDelta != 0 else { return }
        var moved = course
        let span = course.endPeriod - course.startPeriod
        moved.dayOfWeek = min(max(course.dayOfWeek + dayDelta, 1), 7)
        moved.startPeriod = min(max(course.startPeriod + periodDelta, 1), 12 - span)
        moved.endPeriod = moved.startPeriod + span
        let conflicts = ScheduleConflictChecker.conflicts(for: moved, in: store.courses, excludingID: course.id)
        if conflicts.isEmpty {
            store.update(moved)
            WidgetDataWriter.publish(from: store, presetStore: presetStore)
        } else {
            conflictMessage = "与「\(conflicts.map(\.course.name).joined(separator: "、"))」时间冲突，未移动"
        }
    }

    private func dayText(_ day: Int) -> String {
        let date = TermCalendar.date(ofWeek: week, dayOfWeek: day)
        let comps = Calendar.current.dateComponents([.month, .day], from: date)
        return "\(comps.month ?? 0)/\(comps.day ?? 0)"
    }
}
