import BackgroundTasks
import Foundation
import UserNotifications

// 后台刷新移植自 Android 原版「余屿」（MIT）:
//   data/xuexitong/XuexitongNoticeWorker.kt（30 分钟周期抓取、首次基线、失效停轮询）
//   data/xuexitong/XuexitongNotifier.kt（新通知系统通知文案）
// iOS 对应物为 BGAppRefreshTask + 本地通知；系统调度时机由 iOS 决定，
// earliestBeginDate 只是下限，不保证准时（与 Android WorkManager 周期不同）。
//
// 接入要求（主代理处理，本文件不改工程配置）：
// 1. Info.plist 增加 BGTaskSchedulerPermittedIdentifiers = ["com.rayadas.yuyu.notice-refresh"]
//    （如工程用生成式 Info.plist，则在构建设置 INFOPLIST_KEY_... 中添加等价项）；
// 2. YuYuApp.init() 里、App 完成启动前调用 BackgroundRefresh.register()；
// 3. 登录成功 / 打开「新通知提醒」时调用 BackgroundRefresh.schedule()
//    （NoticeCenterView 已调用），并按需 requestAuthorization()。

enum BackgroundRefresh {
    static let taskIdentifier = "com.rayadas.yuyu.notice-refresh"
    /// 原版周期 30 分钟。
    static let periodMinutes: TimeInterval = 30 * 60

    /// 注册后台任务处理。必须在 App 完成启动前调用（YuYuApp.init）。
    static func register() {
        // 只调用一次（YuYuApp.init）。
        BGTaskScheduler.shared.register(forTaskWithIdentifier: taskIdentifier,
                                        using: nil) { task in
            guard let refreshTask = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            handle(refreshTask)
        }
    }

    /// 安排下一次抓取：30 分钟后 + 0~10 分钟随机延迟（原版 initialDelay 随机 0~10 分钟）。
    /// 未登录或已关闭提醒时不安排。
    static func schedule() {
        Task { @MainActor in
            let client = XuexitongClient()
            guard client.hasSession(), client.notifyEnabled else { return }
            let request = BGAppRefreshTaskRequest(identifier: taskIdentifier)
            request.earliestBeginDate = Date(
                timeIntervalSinceNow: periodMinutes + TimeInterval.random(in: 0...(10 * 60)))
            try? BGTaskScheduler.shared.submit(request)
        }
    }

    static func cancel() {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: taskIdentifier)
    }

    static func requestAuthorization() {
        UNUserNotificationCenter.current().requestAuthorization(
            options: [.alert, .sound, .badge]) { _, _ in }
    }

    // MARK: - 任务处理（原 XuexitongNoticeWorker.doWork）

    private static func handle(_ task: BGAppRefreshTask) {
        // 先排下一次，保证本次失败/超时后链条不断；登录失效时再取消。
        schedule()

        let work = Task { @MainActor in
            let client = XuexitongClient()
            guard client.hasSession(), client.notifyEnabled else {
                task.setTaskCompleted(success: true)
                return
            }
            switch await client.refresh() {
            case .success(_, let unreadCount, let newUnread, let firstBaseline):
                if !firstBaseline, !newUnread.isEmpty {
                    await notifyNew(newUnread, unreadCount: unreadCount)
                }
                task.setTaskCompleted(success: true)
            case .needLogin:
                // 自动重登也失败时暂停轮询，避免反复尝试触发风控（原版 cancel）。
                cancel()
                task.setTaskCompleted(success: true)
            case .failure:
                // 原版指数退避重试；iOS 交给系统按失败结果调整下次调度。
                task.setTaskCompleted(success: false)
            case .notConfigured:
                task.setTaskCompleted(success: true)
            }
        }
        task.expirationHandler = {
            work.cancel()
            task.setTaskCompleted(success: false)
        }
    }

    // MARK: - 本地通知（原 XuexitongNotifier.notifyNew）

    static func notifyNew(_ notices: [NoticeItem], unreadCount: Int) async {
        guard !notices.isEmpty else { return }
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        guard settings.authorizationStatus == .authorized
                || settings.authorizationStatus == .provisional else { return }

        let first = notices[0]
        let content = UNMutableNotificationContent()
        content.title = notices.count == 1
            ? "学习通 · 新通知"
            : "学习通 · \(notices.count) 条新通知"
        content.body = notices.count == 1
            ? (first.title.isEmpty ? "有新的学习通通知" : first.title)
            : notices.prefix(3).map { "· \($0.title)" }.joined(separator: "\n")
        content.sound = .default
        content.badge = NSNumber(value: unreadCount)
        content.userInfo = ["route": "notice"] // 点击后由 App 路由到通知中心

        // 固定 identifier：新通知替换旧通知（原版固定 NOTIFICATION_ID）。
        let request = UNNotificationRequest(identifier: "xuexitong_notices",
                                            content: content, trigger: nil)
        try? await center.add(request)
    }
}
