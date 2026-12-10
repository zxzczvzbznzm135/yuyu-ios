import SwiftUI

// 学习通通知中心 UI：三视图（待办 / 课表异动 / 通知原文），
// 数据与分类来自 XuexitongClient（原 NoticeExtract / NoticeFormat）。
// Liquid Glass 风格：GlassBackground + .glassCard()（iOS 26 glassEffect，低版本自动降级）。

struct NoticeCenterView: View {
    private enum Tab: String, CaseIterable {
        case tasks = "待办"
        case changes = "课表异动"
        case original = "通知原文"
    }

    @StateObject private var client = XuexitongClient()
    @State private var tab: Tab = .tasks
    @State private var account = ""
    @State private var password = ""
    @State private var showLoginForm = false
    @State private var busy = false
    @State private var message = ""
    @State private var expandedId: String?
    @State private var showArchived = false
    @State private var readIds: Set<String> = []
    @State private var archivedIds: Set<String> = []
    @State private var doneKeys: Set<String> = []

    var body: some View {
        ZStack {
            GlassBackground()
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 14) {
                    header
                    if !client.hasSession() || showLoginForm {
                        loginCard
                    }
                    Picker("视图", selection: $tab) {
                        ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    if !message.isEmpty {
                        Text(message)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                            .glassCard(cornerRadius: 16)
                    }
                    content
                    footer
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 24)
            }
        }
        .navigationTitle("学习通通知")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await refresh() }
                } label: {
                    if busy {
                        ProgressView()
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .disabled(busy || !client.hasSession())
            }
        }
        .onAppear {
            reloadLocal()
            if account.isEmpty { account = client.account ?? "" }
        }
        .task {
            // 与原版 30 分钟轮询节奏一致：会话在且距上次抓取超过 30 分钟才自动刷新。
            let now = Int64(Date().timeIntervalSince1970 * 1000)
            if client.hasSession(),
               client.notices.isEmpty || now - client.lastFetchAt > 30 * 60 * 1000 {
                await refresh()
            }
        }
    }

    // MARK: 头部 / 登录

    private var header: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Text("学习通通知")
                    .font(.title2.bold())
                if client.unreadCount > 0 {
                    Text("\(client.unreadCount) 条未读")
                        .font(.caption.bold())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Color.red.gradient))
                }
            }
            Text(client.hasSession()
                 ? "\(client.account ?? "") · \(NoticeFormat.fetchAge(millis: client.lastFetchAt))"
                 : "登录后汇总作业、签到与课程公告")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if client.sessionExpired {
                Text("学习通登录已失效，请重新登录")
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        }
    }

    private var loginCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(client.hasSession() ? "重新登录 / 切换账号" : "登录学习通")
                .font(.headline)
            TextField("手机号 / 账号", text: $account)
                .textContentType(.username)
                .keyboardType(.asciiCapable)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .padding(12)
                .glassCard(cornerRadius: 14)
            SecureField("密码", text: $password)
                .textContentType(.password)
                .padding(12)
                .glassCard(cornerRadius: 14)
            Button {
                Task { await login() }
            } label: {
                Text(busy ? "登录中…" : "登录并抓取通知")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
            }
            .buttonStyle(.borderedProminent)
            .disabled(busy || account.trimmingCharacters(in: .whitespaces).isEmpty || password.isEmpty)
            Text("账号与密码只保存在本机 Keychain，用于自动重登抓取通知。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .glassCard(cornerRadius: 22)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("新通知提醒", isOn: $client.notifyEnabled)
                .onChange(of: client.notifyEnabled) { _, enabled in
                    if enabled {
                        BackgroundRefresh.requestAuthorization()
                        BackgroundRefresh.schedule()
                    }
                }
            Toggle("显示已归档", isOn: $showArchived)
            HStack {
                Button("全部已读") {
                    client.markAllRead()
                    reloadLocal()
                }
                Spacer()
                Button("归档已读") {
                    client.archiveAllRead()
                    reloadLocal()
                }
                Spacer()
                if client.hasSession() {
                    Button(showLoginForm ? "收起登录" : "切换账号") {
                        showLoginForm.toggle()
                    }
                    Spacer()
                    Button("退出登录", role: .destructive) {
                        client.logout()
                        password = ""
                        showLoginForm = false
                        message = ""
                        reloadLocal()
                    }
                }
            }
            .font(.subheadline)
        }
        .padding(16)
        .glassCard(cornerRadius: 22)
    }

    // MARK: 三视图

    private var visibleNotices: [NoticeItem] {
        showArchived ? client.notices
            : client.notices.filter { !archivedIds.contains($0.id) }
    }

    @ViewBuilder
    private var content: some View {
        switch tab {
        case .tasks:
            let tasks = NoticeExtract.buildTasks(visibleNotices)
            if tasks.isEmpty {
                emptyCard(client.hasSession() ? "暂无待办" : "登录后查看待办")
            } else {
                ForEach(tasks) { taskCard($0) }
            }
        case .changes:
            let changes = NoticeExtract.buildChanges(visibleNotices)
            if changes.isEmpty {
                emptyCard(client.hasSession() ? "暂无课表异动" : "登录后查看课表异动")
            } else {
                ForEach(changes) { changeCard($0) }
            }
        case .original:
            if visibleNotices.isEmpty {
                emptyCard(client.hasSession() ? "暂无通知，点右上角刷新" : "登录后查看通知原文")
            } else {
                ForEach(visibleNotices) { noticeCard($0) }
            }
        }
    }

    private func emptyCard(_ text: String) -> some View {
        Text(text)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 28)
            .glassCard(cornerRadius: 20)
    }

    private func taskCard(_ task: NoticeTaskItem) -> some View {
        let done = doneKeys.contains(task.key)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                chip(task.kind.label, color: task.kind == .exam ? .purple : .orange)
                if !task.courseName.isEmpty {
                    chip(NoticeFormat.shortCourse(task.courseName), color: .teal)
                }
                Spacer()
                statusChip(task.status, done: done)
            }
            Text(task.title.isEmpty ? "（无标题）" : task.title)
                .font(.headline)
                .strikethrough(done)
                .foregroundStyle(done ? .secondary : .primary)
            HStack(spacing: 10) {
                if let deadline = task.deadlineMillis {
                    Label("\(task.deadlineEstimated ? "约 " : "")截止 \(NoticeFormat.format(deadline, "M月d日 HH:mm"))",
                          systemImage: "clock")
                } else {
                    Label("截止时间未注明", systemImage: "clock")
                }
                if task.submitState == .notSubmitted {
                    Text("未提交").foregroundStyle(.red)
                }
                if task.reminderCount > 1 {
                    Text("\(task.reminderCount) 条提醒")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            HStack {
                Button(done ? "恢复未完成" : "标为已完成") {
                    client.setTaskDone(key: task.key, done: !done)
                    reloadLocal()
                }
                Spacer()
                Button(expandedId == task.key ? "收起原文" : "查看原文") {
                    expandedId = expandedId == task.key ? nil : task.key
                    client.markRead(id: task.latest.id)
                    reloadLocal()
                }
            }
            .font(.subheadline)
            if expandedId == task.key {
                noticeBody(task.latest)
            }
        }
        .padding(16)
        .glassCard(cornerRadius: 20)
    }

    private func changeCard(_ change: ScheduleChangeItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                chip(changeKindLabel(change.kind),
                     color: change.kind == .move ? .indigo : .gray)
                if !change.courseName.isEmpty {
                    chip(NoticeFormat.shortCourse(change.courseName), color: .teal)
                }
                Spacer()
                Text(NoticeFormat.relativeTime(millis: change.notice.timeMillis))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if change.kind == .move, let date = change.toDate,
               let start = change.toStartPeriod, let end = change.toEndPeriod {
                Text("改到 \(Self.dayText(date)) 第\(start)-\(end)节"
                     + (change.place.isEmpty ? "" : " · \(NoticeFormat.shortPlace(change.place))"))
                    .font(.headline)
                if let fromStart = change.fromStartPeriod, let fromEnd = change.fromEndPeriod {
                    Text("原第\(fromStart)-\(fromEnd)节")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if !change.excerpt.isEmpty {
                Text(change.excerpt).font(.subheadline)
            }
            if change.applicable {
                Text("已识别目标日期与节次，可对照原文后手动调整课表。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Button(expandedId == change.noticeId ? "收起原文" : "查看原文") {
                expandedId = expandedId == change.noticeId ? nil : change.noticeId
                client.markRead(id: change.noticeId)
                reloadLocal()
            }
            .font(.subheadline)
            if expandedId == change.noticeId {
                noticeBody(change.notice)
            }
        }
        .padding(16)
        .glassCard(cornerRadius: 20)
    }

    private func noticeCard(_ notice: NoticeItem) -> some View {
        let unread = notice.serverUnread && !readIds.contains(notice.id)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if unread {
                    Circle().fill(Color.red).frame(width: 8, height: 8)
                }
                chip(notice.category.label, color: categoryColor(notice.category))
                Spacer()
                Text(NoticeFormat.relativeTime(millis: notice.timeMillis))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(NoticeFormat.cleanTitle(notice.title, category: notice.category))
                .font(.headline)
            HStack(spacing: 10) {
                let sender = NoticeFormat.senderLabel(notice.sender)
                if !sender.isEmpty { Text(sender) }
                if let deadline = notice.deadline, !deadline.isEmpty {
                    Label(deadline, systemImage: "clock")
                }
                if !notice.attachmentName.isEmpty {
                    Label(notice.attachmentName, systemImage: "paperclip")
                        .lineLimit(1)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            HStack {
                Button(expandedId == notice.id ? "收起" : "展开原文") {
                    expandedId = expandedId == notice.id ? nil : notice.id
                    client.markRead(id: notice.id)
                    reloadLocal()
                }
                Spacer()
                if archivedIds.contains(notice.id) {
                    Button("取消归档") {
                        client.unarchive(id: notice.id)
                        reloadLocal()
                    }
                } else {
                    Button("归档") {
                        client.archive(id: notice.id)
                        reloadLocal()
                    }
                }
            }
            .font(.subheadline)
            if expandedId == notice.id {
                noticeBody(notice)
            }
        }
        .padding(16)
        .glassCard(cornerRadius: 20)
    }

    private func noticeBody(_ notice: NoticeItem) -> some View {
        let body = NoticeFormat.cleanContent(
            notice.content, title: notice.title, attachmentName: notice.attachmentName)
        return VStack(alignment: .leading, spacing: 6) {
            Divider()
            Text(body.isEmpty ? notice.content : body)
                .font(.subheadline)
                .textSelection(.enabled)
            if !notice.attachmentName.isEmpty {
                Label(notice.attachmentName
                      + (notice.attachmentSize.isEmpty ? "" : "（\(notice.attachmentSize)）"),
                      systemImage: "paperclip")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: 小组件

    private func chip(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption.bold())
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(color.opacity(0.15)))
    }

    private func statusChip(_ status: NoticeTaskStatus, done: Bool) -> some View {
        if done { return chip("已完成", color: .green) }
        switch status {
        case .urgent: return chip("24 小时内", color: .red)
        case .open: return chip("进行中", color: .blue)
        case .closed: return chip("已截止", color: .gray)
        case .undated: return chip("无期限", color: .gray)
        }
    }

    private func categoryColor(_ category: NoticeCategory) -> Color {
        switch category {
        case .homework: return .orange
        case .signin: return .green
        case .announcement: return .indigo
        case .other: return .gray
        }
    }

    private func changeKindLabel(_ kind: ChangeKind) -> String {
        switch kind {
        case .move: return "调课"
        case .swap: return "互调"
        case .cancel: return "停课"
        case .syncHint: return "课程调整"
        }
    }

    private static func dayText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.timeZone = NoticeFormat.timeZone
        formatter.dateFormat = "M月d日 EEE"
        return formatter.string(from: date)
    }

    // MARK: 动作

    private func reloadLocal() {
        readIds = client.localReadIds()
        archivedIds = client.archivedIds()
        doneKeys = client.doneTaskKeys()
    }

    private func login() async {
        busy = true
        message = ""
        defer { busy = false }
        do {
            try await client.login(account: account, password: password)
            password = ""
            showLoginForm = false
            BackgroundRefresh.requestAuthorization()
            BackgroundRefresh.schedule()
            busy = false // refresh() 有防重入，先释放
            await refresh()
        } catch {
            message = error.localizedDescription
        }
    }

    private func refresh() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        switch await client.refresh() {
        case .success(_, _, let newUnread, let firstBaseline):
            reloadLocal()
            message = firstBaseline
                ? "已建立通知基线，共 \(client.notices.count) 条。"
                : (newUnread.isEmpty ? "" : "有 \(newUnread.count) 条新通知。")
        case .needLogin(let text):
            message = text
            showLoginForm = true
        case .failure(let text):
            message = text
        case .notConfigured:
            message = "请先登录学习通。"
            showLoginForm = true
        }
    }
}
SWIFT
wc -l ~/workspace/yuyu-ios/YuYu/NoticeCenterView.swift