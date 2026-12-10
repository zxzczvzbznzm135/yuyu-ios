import SwiftUI

struct CourseEditView: View {
    @EnvironmentObject private var store: CourseStore
    @EnvironmentObject private var presetStore: SchedulePresetStore
    @Environment(\.dismiss) private var dismiss

    let course: Course?

    @State private var name: String
    @State private var place: String
    @State private var teacher: String
    @State private var dayOfWeek: Int
    @State private var startPeriod: Int
    @State private var endPeriod: Int
    @State private var startWeek: Int
    @State private var endWeek: Int
    @State private var weekMode: Int // 0 每周 1 单周 2 双周
    @State private var showingDeleteConfirm = false

    init(course: Course?) {
        self.course = course
        _name = State(initialValue: course?.name ?? "")
        _place = State(initialValue: course?.place ?? "")
        _teacher = State(initialValue: course?.teacher ?? "")
        _dayOfWeek = State(initialValue: course?.dayOfWeek ?? TermCalendar.todayWeekday())
        _startPeriod = State(initialValue: course?.startPeriod ?? 1)
        _endPeriod = State(initialValue: course?.endPeriod ?? 2)
        _startWeek = State(initialValue: course?.startWeek ?? 1)
        _endWeek = State(initialValue: course?.endWeek ?? 18)
        _weekMode = State(initialValue: (course?.oddOnly ?? false) ? 1 : ((course?.evenOnly ?? false) ? 2 : 0))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("课程") {
                    TextField("课程名称", text: $name)
                    TextField("教室", text: $place)
                    TextField("教师", text: $teacher)
                }
                Section("时间") {
                    Picker("星期", selection: $dayOfWeek) {
                        ForEach(1...7, id: \.self) { day in
                            Text("周\(["一", "二", "三", "四", "五", "六", "日"][day - 1])").tag(day)
                        }
                    }
                    Picker("开始节次", selection: $startPeriod) {
                        ForEach(periodTimes) { period in
                            Text("第\(period.period)节 \(period.start)").tag(period.period)
                        }
                    }
                    Picker("结束节次", selection: $endPeriod) {
                        ForEach(periodTimes) { period in
                            Text("第\(period.period)节 \(period.end)").tag(period.period)
                        }
                    }
                }
                Section("周次") {
                    Stepper("开始周：第 \(startWeek) 周", value: $startWeek, in: 1...30)
                    Stepper("结束周：第 \(endWeek) 周", value: $endWeek, in: 1...30)
                    Picker("单双周", selection: $weekMode) {
                        Text("每周").tag(0)
                        Text("单周").tag(1)
                        Text("双周").tag(2)
                    }
                    .pickerStyle(.segmented)
                }
                if let course {
                    Section("课程笔记") {
                        NavigationLink("作业 / 笔记 / 考点") {
                            CourseNotesView(courseName: course.name)
                        }
                        Button(presetStore.isHidden(course) ? "取消隐藏此课程" : "隐藏此课程") {
                            presetStore.toggleHidden(course)
                        }
                    }
                    Section {
                        Button("删除课程", role: .destructive) {
                            showingDeleteConfirm = true
                        }
                    }
                }
            }
            .navigationTitle(course == nil ? "添加课程" : "编辑课程")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .confirmationDialog("确定删除这门课程？", isPresented: $showingDeleteConfirm, titleVisibility: .visible) {
                Button("删除", role: .destructive) {
                    if let course { store.delete(course) }
                    dismiss()
                }
                Button("取消", role: .cancel) {}
            }
        }
    }

    private func save() {
        var edited = course ?? Course(name: "", dayOfWeek: dayOfWeek, startPeriod: startPeriod, endPeriod: endPeriod)
        edited.name = name.trimmingCharacters(in: .whitespaces)
        edited.place = place.trimmingCharacters(in: .whitespaces)
        edited.teacher = teacher.trimmingCharacters(in: .whitespaces)
        edited.dayOfWeek = dayOfWeek
        edited.startPeriod = min(startPeriod, endPeriod)
        edited.endPeriod = max(startPeriod, endPeriod)
        edited.startWeek = min(startWeek, endWeek)
        edited.endWeek = max(startWeek, endWeek)
        edited.oddOnly = weekMode == 1
        edited.evenOnly = weekMode == 2
        if course == nil {
            store.add(edited)
        } else {
            store.update(edited)
        }
        dismiss()
    }
}
