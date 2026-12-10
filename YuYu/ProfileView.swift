import SwiftUI
import WebKit

struct ProfileView: View {
    @EnvironmentObject private var store: CourseStore
    @State private var termStart: Date = TermCalendar.termStart
    @State private var showingPortalImport = false
    @State private var showingSync = false
    @State private var syncMessage: String?
    @State private var clearedWebData = false
    @EnvironmentObject private var presetStore: SchedulePresetStore

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("我的")
                        .font(.title2.bold())
                    Text("余屿 · 新余学院校园聚合")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                sectionCard(title: "教务课表") {
                    Button {
                        showingSync = true
                    } label: {
                        row(icon: "arrow.triangle.2.circlepath", title: "教务账号同步课表", subtitle: "账号密码仅存 iOS Keychain")
                    }
                    Divider()
                    Button {
                        showingPortalImport = true
                    } label: {
                        row(icon: "safari", title: "网页导入课表（兜底）", subtitle: "在手机门户打开个人课表后一键导入")
                    }
                    if let syncMessage {
                        Text(syncMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                sectionCard(title: "学期设置") {
                    DatePicker("学期第一周周一", selection: $termStart, displayedComponents: .date)
                        .onChange(of: termStart) { _, newValue in
                            TermCalendar.termStart = newValue
                            termStart = TermCalendar.termStart
                        }
                    Text("当前为第 \(TermCalendar.currentWeek()) 周。修改后课表周次自动校准。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Divider()
                    ThemeSettingsView()
                    Divider()
                    SchedulePresetPickerView(store: presetStore)
                }

                sectionCard(title: "作息时间（新余学院 12 节）") {
                    ForEach(presetStore.currentPeriodTimes) { period in
                        HStack {
                            Text("第 \(period.period) 节")
                                .font(.subheadline.weight(.medium))
                            Spacer()
                            Text("\(period.start) – \(period.end)")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        .padding(.vertical, 2)
                    }
                }

                sectionCard(title: "数据") {
                    Button(role: .destructive) {
                        WKWebsiteDataStore.default().removeData(
                            ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
                            modifiedSince: .distantPast
                        ) {
                            clearedWebData = true
                        }
                    } label: {
                        row(icon: "trash", title: clearedWebData ? "网页登录态已清除" : "清除网页登录态", subtitle: "教务 / 学习通等 WebView 登录记录")
                    }
                }

                sectionCard(title: "关于") {
                    Text("余屿 iOS 版，移植自开源项目「余屿」（MIT License），部分基础功能源自开源项目「有梧」（MIT License）。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Link("原项目 GitHub", destination: URL(string: "https://github.com/043520lxy-cmd/YUYU")!)
                        .font(.subheadline.weight(.medium))
                    UpdateCheckView()
                    Text("版本 1.0 · 凭据均存 iOS Keychain，不上传任何服务器。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 8)
        }
        .sheet(isPresented: $showingPortalImport) {
            PortalWebImportView { courses in
                for course in courses { store.add(course) }
                syncMessage = "网页导入完成：新增 \(courses.count) 门课程"
                showingPortalImport = false
            }
        }
        .sheet(isPresented: $showingSync) {
            PortalSyncView { courses in
                for course in courses { store.add(course) }
                syncMessage = "同步完成：新增 \(courses.count) 门课程"
                showingSync = false
            }
        }
    }

    @ViewBuilder
    private func sectionCard<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.headline)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .glassCard(cornerRadius: 22)
    }

    private func row(icon: String, title: String, subtitle: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .foregroundStyle(.teal)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Image(systemName: "chevron.right")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
    }
}
