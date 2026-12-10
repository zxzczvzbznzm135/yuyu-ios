import SwiftUI
import AVFoundation
import UserNotifications

// 校园洗衣 UI，移植自余屿 Android 版 ui/laundry/（MIT）：
// LaundryScreen.kt / LaundryViewModel.kt 的关键流程（登录、品类/楼栋/房间/设备、
// 扫码、模式下单、设备验证码、余额/零元支付、订单启动、完成提醒）。
// 支付宝 App 支付需集成支付宝 iOS SDK，原版 Android 用 PayTask；此处保留
// LaundryService.prepareAlipay 接口，UI 明示未集成，不伪造支付结果。
// 完成提醒用 UserNotifications 本地通知（对照 LaundryNotifier/ReminderScheduler）。

// MARK: - 本地通知调度（对照 LaundryReminderPlanner + LaundryNotifier）

enum LaundryNotificationScheduler {
    private static let prefix = "laundry.reminder."
    private static let sentKey = "laundry.reminderSentIds"

    static func requestAuthorization() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    /// 按提醒偏好为运行中订单调度「提前预警」与「完成」两条本地通知；
    /// 已调度/已发送的同 ID 通知会被替换，不重复轰炸。
    static func reschedule(orders: [LaundryOrder], prefs: LaundryReminderPrefs) {
        let center = UNUserNotificationCenter.current()
        center.getPendingNotificationRequests { pending in
            let stale = pending.map(\.identifier).filter { $0.hasPrefix(prefix) }
            center.removePendingNotificationRequests(withIdentifiers: stale)
            guard prefs.enabled else { return }
            let now = Date()
            var sent = Set(UserDefaults.standard.stringArray(forKey: sentKey) ?? [])
            let preOffset = TimeInterval(min(max(prefs.preNotifyMinutes, 0), 15) * 60)
            for order in orders where order.status == .running && order.reminderEnabled {
                guard let finishMillis = order.expectedFinishAtMillis else { continue }
                let finish = Date(timeIntervalSince1970: TimeInterval(finishMillis) / 1000)
                if preOffset > 0, !order.preReminderSent {
                    schedule(order: order, isPreAlert: true,
                             preMinutes: prefs.preNotifyMinutes,
                             trigger: finish.addingTimeInterval(-preOffset),
                             now: now, sent: &sent)
                }
                if prefs.notifyOnFinish, !order.finishReminderSent {
                    schedule(order: order, isPreAlert: false,
                             preMinutes: prefs.preNotifyMinutes,
                             trigger: finish, now: now, sent: &sent)
                }
            }
            // 只保留仍在运行订单的已发送标记，避免无限增长。
            let runningIds = Set(orders.filter { $0.status == .running }.map(\.orderId))
            sent = sent.filter { id in runningIds.contains { id.contains($0) } }
            UserDefaults.standard.set(Array(sent), forKey: sentKey)
        }
    }

    private static func schedule(order: LaundryOrder, isPreAlert: Bool, preMinutes: Int,
                                 trigger: Date, now: Date, sent: inout Set<String>) {
        let identifier = prefix + order.orderId + (isPreAlert ? ".pre" : ".finish")
        let interval = trigger.timeIntervalSince(now)
        // 已过触发点但仍在 60 秒宽限内（对照原版 GRACE_MILLIS）则立即提醒一次。
        guard interval > -60 else { return }
        if interval <= 0 {
            guard !sent.contains(identifier) else { return }
            sent.insert(identifier)
        }
        let content = UNMutableNotificationContent()
        let titlePrefix = order.deviceType.notifyTitlePrefix
        content.title = isPreAlert
            ? "\(titlePrefix) · 约 \(preMinutes) 分钟后完成"
            : "\(titlePrefix) · 已完成，请及时取回"
        content.body = isPreAlert
            ? "\(order.deviceInfo)（\(order.modeName)）即将结束，可提前准备取衣"
            : "\(order.deviceInfo)（\(order.modeName)）已运行结束，请尽快取出衣物"
        content.sound = .default
        content.userInfo = ["laundryOrderId": order.orderId]
        let trigger = UNTimeIntervalNotificationTrigger(
            timeInterval: max(1, interval), repeats: false)
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)
        UNUserNotificationCenter.current().add(request)
    }
}

// MARK: - ViewModel（对照 LaundryViewModel.kt）

@MainActor
final class LaundryViewModel: ObservableObject {
    @Published var authState = LaundryAuthState()
    @Published var orders: [LaundryOrder] = []
    @Published var reminderPrefs = LaundryReminderPrefs()
    @Published var categoryType: LaundryDeviceType = .washer
    @Published var buildings: [LaundryBuilding] = []
    @Published var activeBuilding: LaundryBuilding?
    @Published var rooms: [LaundryRoom] = []
    @Published var selectedRoomId: Int64 = 0
    @Published var devices: [LaundryDevice] = []
    @Published var freeNum = 0
    @Published var deviceNum = 0
    @Published var categoryLoading = false
    @Published var activeContent: LaundryDeviceContent?
    @Published var activeOrderDetail: LaundryCombinedOrderDetail?
    @Published var paymentChannels: [LaundryPaymentChannel] = []
    @Published var busy = false
    @Published var message: String?
    @Published var messageIsError = false
    @Published var nowMillis: Int64 = Int64(Date().timeIntervalSince1970 * 1000)

    // 设备验证码核对（下单前 / 付款后）
    @Published var verifyPrompt: (expectedCode: String, isPostPay: Bool, orderId: String?)?
    private var preOrderVerifiedDeviceId: String?
    private var postPayVerifiedOrderId: String?

    private let service = LaundryService()
    private var tickerTask: Task<Void, Never>?

    var loggedIn: Bool { authState.loggedIn }
    var runningOrders: [LaundryOrder] { orders.filter { $0.isRunningAt(nowMillis: nowMillis) } }

    init() {
        Task { @MainActor in
            authState = await service.store.authState()
            orders = await service.store.orders()
            reminderPrefs = await service.store.reminderPrefs()
            rescheduleReminders()
            if loggedIn { refreshHome() }
        }
        tickerTask = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                nowMillis = Int64(Date().timeIntervalSince1970 * 1000)
            }
        }
    }

    func show(_ text: String, isError: Bool = false) {
        message = text
        messageIsError = isError
    }

    private func runAction(_ block: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        message = nil
        messageIsError = false
        Task { @MainActor in
            do {
                try await block()
            } catch is CancellationError {
                // 忽略取消
            } catch let error as LaundryServiceError where error.isSessionExpired {
                authState = LaundryAuthState()
                orders = []
                show(error.localizedDescription, isError: true)
            } catch {
                show(error.localizedDescription.isEmpty ? "操作失败，请重试" : error.localizedDescription,
                     isError: true)
            }
            busy = false
        }
    }

    private func syncFromStore() async {
        authState = await service.store.authState()
        orders = await service.store.orders()
        reminderPrefs = await service.store.reminderPrefs()
        rescheduleReminders()
    }

    private func rescheduleReminders() {
        LaundryNotificationScheduler.reschedule(orders: orders, prefs: reminderPrefs)
    }

    // MARK: 登录 / 退出 / 首页

    func login(mobile: String, password: String) {
        runAction {
            self.authState = try await self.service.login(mobile: mobile, password: password)
            await self.syncFromStore()
            self.show("登录成功")
            try await self.loadCategory(type: self.categoryType)
        }
    }

    func logout() {
        runAction {
            await self.service.logout()
            self.authState = LaundryAuthState()
            self.orders = []
            self.devices = []
            self.activeContent = nil
            self.activeOrderDetail = nil
            self.rescheduleReminders()
            self.show("已退出登录")
        }
    }

    func refreshHome() {
        guard loggedIn else { return }
        runAction {
            self.authState = try await self.service.refreshAccount()
            _ = try await self.service.refreshOrders(page: 1)
            await self.syncFromStore()
            try await self.loadCategory(type: self.categoryType)
        }
    }

    // MARK: 品类 / 楼栋 / 房间 / 设备

    func loadCategory(type: LaundryDeviceType, buildingId: Int64? = nil, roomId: Int64 = 0) async throws {
        categoryType = type
        categoryLoading = true
        defer { categoryLoading = false }
        let snapshot = try await service.loadCategorySnapshot(
            type: type, overrideBuildingId: buildingId, roomId: roomId)
        buildings = snapshot.buildings
        activeBuilding = snapshot.activeBuilding
        rooms = snapshot.rooms
        selectedRoomId = snapshot.selectedRoomId
        devices = snapshot.devices
        freeNum = snapshot.freeNum
        deviceNum = snapshot.deviceNum
    }

    func selectCategory(_ type: LaundryDeviceType) {
        runAction { try await self.loadCategory(type: type) }
    }

    func selectBuilding(_ building: LaundryBuilding) {
        runAction {
            try await self.loadCategory(type: self.categoryType,
                                        buildingId: building.id, roomId: 0)
        }
    }

    func selectRoom(_ roomId: Int64) {
        runAction {
            try await self.loadCategory(type: self.categoryType,
                                        buildingId: self.activeBuilding?.id, roomId: roomId)
        }
    }

    func openDeviceFromList(_ device: LaundryDevice) {
        guard device.canSelectFromList else {
            show("该设备当前不支持列表选用，请现场扫码使用", isError: true)
            return
        }
        loadContent(deviceId: device.deviceId, type: device.type,
                    reservation: LaundryReservation.listSelect)
    }

    func handleQrScan(rawQr: String) {
        guard loggedIn else {
            show("请先登录智慧笑联账号", isError: true)
            return
        }
        runAction {
            self.preOrderVerifiedDeviceId = nil
            let result = try await self.service.resolveQrAndLoadContent(rawQr: rawQr)
            self.activeContent = result.content
            if result.resolveInfo.changeSchool {
                self.show("检测到跨校区设备，请核对位置后下单")
            }
        }
    }

    private func loadContent(deviceId: String, type: LaundryDeviceType, reservation: Int) {
        runAction {
            self.preOrderVerifiedDeviceId = nil
            self.activeContent = try await self.service.fetchDeviceContent(
                deviceId: deviceId, deviceType: type, reservation: reservation)
        }
    }

    // MARK: 设备验证码

    func requestPreOrderVerifyCode(deviceId: String) {
        runAction {
            let code = try await self.service.requestPreOrderVerifyCode(deviceId: deviceId)
            self.verifyPrompt = (code, false, nil)
        }
    }

    func requestPostPayVerifyCode(orderId: String) {
        runAction {
            let code = try await self.service.requestPostPayVerifyCode(orderId: orderId)
            self.verifyPrompt = (code, true, orderId)
        }
    }

    func submitVerifyCode(input: String) {
        guard let prompt = verifyPrompt else { return }
        if input.trimmingCharacters(in: .whitespaces)
            .caseInsensitiveCompare(prompt.expectedCode.trimmingCharacters(in: .whitespaces)) == .orderedSame {
            verifyPrompt = nil
            if prompt.isPostPay {
                postPayVerifiedOrderId = prompt.orderId
            } else {
                preOrderVerifiedDeviceId = activeContent?.deviceId
            }
            show("设备验证码核对通过")
        } else {
            show("验证码不匹配，请核对机器屏幕显示", isError: true)
        }
    }

    func dismissVerifyPrompt() { verifyPrompt = nil }

    // MARK: 下单 / 支付 / 启动 / 取消

    func createOrder(content: LaundryDeviceContent, mode: LaundryMode,
                     cleanSelfMode: LaundryMode?, dryMinutes: Int?) {
        if content.requiresPreOrderVerifyCode, preOrderVerifiedDeviceId != content.deviceId {
            requestPreOrderVerifyCode(deviceId: content.deviceId)
            return
        }
        runAction {
            let detail = try await self.service.createOrder(LaundryOrderCreateRequest(
                deviceId: content.deviceId,
                deviceType: content.deviceType,
                mode: mode,
                reservation: content.reservation,
                cleanSelfMode: cleanSelfMode,
                dryMinutes: dryMinutes
            ))
            self.activeOrderDetail = detail
            self.postPayVerifiedOrderId = nil
            if detail.platformStatus == .pendingPay {
                self.paymentChannels = (try? await self.service.fetchPaymentChannels(
                    orderId: detail.order.orderId)) ?? []
            } else {
                self.paymentChannels = []
            }
            await self.syncFromStore()
            self.show("订单已创建")
        }
    }

    func loadOrderDetail(orderId: String) {
        runAction {
            let detail = try await self.service.loadCombinedOrderDetail(orderId: orderId)
            self.activeOrderDetail = detail
            if detail.platformStatus == .pendingPay {
                self.paymentChannels = (try? await self.service.fetchPaymentChannels(
                    orderId: orderId)) ?? []
            } else {
                self.paymentChannels = []
            }
            await self.syncFromStore()
        }
    }

    func refreshOrders() {
        guard loggedIn else { return }
        runAction {
            _ = try await self.service.refreshOrders(page: 1)
            await self.syncFromStore()
        }
    }

    func payZero(orderId: String) {
        runAction {
            self.activeOrderDetail = try await self.service.payZero(orderId: orderId)
            self.paymentChannels = []
            await self.syncFromStore()
            self.show("零元订单已确认，请核对后启动设备")
        }
    }

    func payWithBalance(orderId: String, amountFen: Int) {
        runAction {
            self.activeOrderDetail = try await self.service.payWithBalance(
                orderId: orderId, amountFen: amountFen)
            self.paymentChannels = []
            await self.syncFromStore()
            self.show("余额支付成功，请确认后启动设备")
        }
    }

    func cancelPendingOrder(orderId: String) {
        runAction {
            self.activeOrderDetail = try await self.service.cancelPendingOrder(orderId: orderId)
            self.paymentChannels = []
            await self.syncFromStore()
            self.show("订单已取消")
        }
    }

    func confirmOpenDevice(orderId: String) {
        if let detail = activeOrderDetail, detail.requiresPostPayVerifyCode,
           postPayVerifiedOrderId != orderId {
            requestPostPayVerifyCode(orderId: orderId)
            return
        }
        runAction {
            self.activeOrderDetail = try await self.service.openDevice(orderId: orderId)
            await self.syncFromStore()
            self.show("启动指令已下发，请结合现场机器确认运行")
        }
    }

    // MARK: 提醒设置

    func toggleOrderReminder(orderId: String, enabled: Bool) {
        Task { @MainActor in
            await service.toggleOrderReminder(orderId: orderId, enabled: enabled)
            await syncFromStore()
            if enabled {
                LaundryNotificationScheduler.requestAuthorization()
            }
            show(enabled ? "已开启完成提醒" : "已关闭该订单提醒")
        }
    }

    func updateReminderPrefs(_ prefs: LaundryReminderPrefs) {
        reminderPrefs = prefs
        Task { @MainActor in
            await service.updateReminderPrefs(prefs)
            await syncFromStore()
            if prefs.enabled {
                LaundryNotificationScheduler.requestAuthorization()
            }
        }
    }
}

// MARK: - 视图

struct LaundryView: View {
    @StateObject private var model = LaundryViewModel()
    @State private var showScanner = false
    @State private var showManualCode = false
    @State private var manualCode = ""
    @State private var mobile = ""
    @State private var password = ""
    @State private var selectedModeId: String?
    @State private var cleanSelfEnabled = false
    @State private var dryMinutes = 30
    @State private var verifyInput = ""

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 16) {
                header
                if !model.loggedIn {
                    loginCard
                } else {
                    accountCard
                    if let order = model.runningOrders.first {
                        runningCard(order)
                    }
                    categoryCard
                    if let content = model.activeContent {
                        contentCard(content)
                    }
                    if let detail = model.activeOrderDetail {
                        orderDetailCard(detail)
                    }
                    ordersCard
                    reminderCard
                    Button(role: .destructive) { model.logout() } label: {
                        Text("退出登录").frame(maxWidth: .infinity)
                    }
                    .disabled(model.busy)
                    .padding(.vertical, 12)
                    .glassCard(cornerRadius: 18, interactive: true)
                }
                if let message = model.message {
                    messageCard(message)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .navigationTitle("校园洗衣")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showScanner) {
            LaundryQRScannerView { code in
                showScanner = false
                model.handleQrScan(rawQr: code)
            }
            .ignoresSafeArea()
        }
        .alert("输入设备编号", isPresented: $showManualCode) {
            TextField("设备二维码内容或编号", text: $manualCode)
            Button("查询") {
                model.handleQrScan(rawQr: manualCode)
                manualCode = ""
            }
            .disabled(manualCode.trimmingCharacters(in: .whitespaces).isEmpty || model.busy)
            Button("取消", role: .cancel) { manualCode = "" }
        }
        .alert("核对设备验证码", isPresented: Binding(
            get: { model.verifyPrompt != nil },
            set: { if !$0 { model.dismissVerifyPrompt() } }
        )) {
            TextField("机器屏幕显示的验证码", text: $verifyInput)
            Button("核对") {
                model.submitVerifyCode(input: verifyInput)
                verifyInput = ""
            }
            Button("取消", role: .cancel) {
                verifyInput = ""
                model.dismissVerifyPrompt()
            }
        } message: {
            Text(model.verifyPrompt?.isPostPay == true
                 ? "验证码已下发到设备，请核对机器屏幕显示后输入"
                 : "下单前需核对设备屏幕验证码")
        }
        .onChange(of: model.activeContent?.deviceId) { _, _ in
            selectedModeId = model.activeContent?.modes.first?.id
            cleanSelfEnabled = false
            if let mode = model.activeContent?.modes.first {
                dryMinutes = mode.durationMinutes
            }
        }
    }

    private var header: some View {
        HStack(spacing: 14) {
            Image(systemName: "washer.fill")
                .font(.title)
                .foregroundStyle(.purple)
            VStack(alignment: .leading, spacing: 2) {
                Text("校园洗衣").font(.title2.bold())
                Text("智慧笑联洗护").font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer()
            if model.busy || model.categoryLoading { ProgressView() }
            if model.loggedIn {
                Button { model.refreshHome() } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(model.busy)
                .accessibilityLabel("刷新")
            }
        }
        .padding(18)
        .glassCard(cornerRadius: 24)
    }

    private var loginCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("登录智慧笑联账号").font(.title3.bold())
            Text("密码仅用于本次认证，不会保存在本地")
                .font(.footnote).foregroundStyle(.secondary)
            TextField("手机号", text: $mobile)
                .keyboardType(.phonePad)
                .textContentType(.telephoneNumber)
                .textFieldStyle(.roundedBorder)
                .disabled(model.busy)
            SecureField("密码", text: $password)
                .textContentType(.password)
                .textFieldStyle(.roundedBorder)
                .disabled(model.busy)
            Button {
                model.login(mobile: mobile.trimmingCharacters(in: .whitespaces), password: password)
                password = ""
            } label: {
                Text("登录").fontWeight(.semibold).frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(model.busy || mobile.isEmpty || password.isEmpty)
        }
        .padding(18)
        .glassCard(cornerRadius: 24)
    }

    private var accountCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.authState.nickName.isEmpty
                         ? model.authState.maskedMobile : model.authState.nickName)
                        .font(.headline)
                    Text([model.authState.schoolName, model.authState.maskedMobile]
                        .filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text("账户余额").font(.caption).foregroundStyle(.secondary)
                    Text(laundryFormatCents(model.authState.balanceCents))
                        .font(.title3.bold())
                    if model.authState.frozenCents > 0 {
                        Text("冻结金额 \(laundryFormatCents(model.authState.frozenCents))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            HStack(spacing: 12) {
                Button { showScanner = true } label: {
                    Label("扫码使用", systemImage: "qrcode.viewfinder")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                Button { showManualCode = true } label: {
                    Label("输入编号", systemImage: "square.and.pencil")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
            .disabled(model.busy)
        }
        .padding(18)
        .glassCard(cornerRadius: 24)
    }

    private func runningCard(_ order: LaundryOrder) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("设备运行中 · 剩余时间", systemImage: "timer")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.purple)
            Text(laundryFormatRemainingDuration(
                order.remainingSecondsAt(nowMillis: model.nowMillis) ?? 0))
                .font(.title2.bold())
            Text("\(order.deviceInfo)（\(order.modeName)）")
                .font(.footnote).foregroundStyle(.secondary)
            Button("查看订单") { model.loadOrderDetail(orderId: order.orderId) }
                .font(.footnote)
                .disabled(model.busy)
        }
        .padding(18)
        .glassCard(cornerRadius: 24)
    }

    private var categoryCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("品类", selection: Binding(
                get: { model.categoryType },
                set: { model.selectCategory($0) }
            )) {
                ForEach(LaundryDeviceType.allCases) { type in
                    Text(type.label).tag(type)
                }
            }
            .pickerStyle(.segmented)
            .disabled(model.busy)

            if !model.buildings.isEmpty {
                Menu {
                    ForEach(model.buildings) { building in
                        Button {
                            model.selectBuilding(building)
                        } label: {
                            Label(building.name,
                                  systemImage: building.id == model.activeBuilding?.id
                                    ? "checkmark" : "building.2")
                        }
                    }
                } label: {
                    HStack {
                        Label(model.activeBuilding?.name ?? "选择楼栋", systemImage: "building.2")
                        Spacer()
                        Image(systemName: "chevron.up.chevron.down").font(.caption)
                    }
                    .padding(12)
                    .glassCard(cornerRadius: 14, interactive: true)
                }
                .disabled(model.busy)
            }

            if !model.rooms.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        roomChip(id: 0, title: "全部房间")
                        ForEach(model.rooms) { room in
                            roomChip(id: room.id, title: room.displayName)
                        }
                    }
                }
            }

            Text("空闲 \(model.freeNum) / 共 \(model.deviceNum) 台")
                .font(.footnote).foregroundStyle(.secondary)

            if model.devices.isEmpty {
                Text("当前楼栋暂无\(model.categoryType.label)")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(model.devices) { device in
                deviceRow(device)
            }
        }
        .padding(18)
        .glassCard(cornerRadius: 24)
    }

    private func roomChip(id: Int64, title: String) -> some View {
        Button { model.selectRoom(id) } label: {
            Text(title)
                .font(.footnote)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(
                    Capsule().fill(model.selectedRoomId == id
                                   ? Color.purple.opacity(0.85) : Color.secondary.opacity(0.15))
                )
                .foregroundStyle(model.selectedRoomId == id ? .white : .primary)
        }
        .disabled(model.busy)
    }

    private func deviceRow(_ device: LaundryDevice) -> some View {
        let status = device.effectiveStatusAt(nowMillis: model.nowMillis)
        return HStack(spacing: 12) {
            Image(systemName: device.type == .dryer ? "wind" : "washer")
                .foregroundStyle(.purple)
            VStack(alignment: .leading, spacing: 2) {
                Text(device.name).fontWeight(.medium)
                Text([device.floorName, device.location].filter { !$0.isEmpty }
                    .joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
                if status == .running,
                   let remaining = device.remainingSecondsAt(nowMillis: model.nowMillis) {
                    Text("剩余 \(laundryFormatRemainingDuration(remaining))")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Text(status.label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(status == .idle ? .green : .orange)
            Button("选用") { model.openDeviceFromList(device) }
                .font(.footnote)
                .disabled(model.busy || !device.canSelectFromList)
        }
        .padding(.vertical, 6)
    }

    private func contentCard(_ content: LaundryDeviceContent) -> some View {
        let selectedMode = content.modes.first { $0.id == selectedModeId } ?? content.modes.first
        return VStack(alignment: .leading, spacing: 12) {
            Text(content.deviceName).font(.headline)
            if !content.location.isEmpty {
                Text(content.location).font(.footnote).foregroundStyle(.secondary)
            }
            if content.needButton {
                Text("该设备启动时可能需配合实体机身按键确认")
                    .font(.caption).foregroundStyle(.orange)
            }
            if content.modes.isEmpty {
                Text("该设备暂未返回可用模式")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(content.modes) { mode in
                Button {
                    selectedModeId = mode.id
                    dryMinutes = mode.durationMinutes
                } label: {
                    HStack {
                        Image(systemName: mode.id == selectedMode?.id
                              ? "largecircle.fill.circle" : "circle")
                            .foregroundStyle(.purple)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(mode.name).foregroundStyle(.primary)
                            Text("约 \(mode.durationMinutes) 分钟")
                                .font(.caption).foregroundStyle(.secondary)
                            if !mode.description.isEmpty {
                                Text(mode.description)
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Text(mode.formatPrice()).fontWeight(.semibold)
                    }
                    .padding(.vertical, 6)
                }
                .disabled(model.busy)
            }
            if let mode = selectedMode, mode.isVariableDry {
                HStack {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("烘干时长").fontWeight(.medium)
                        Text("步长 \(mode.stepMinutes) 分钟")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Stepper("\(dryMinutes) 分钟", value: $dryMinutes,
                            in: mode.minDryMinutes...max(mode.minDryMinutes, mode.maxDryMinutes),
                            step: max(1, mode.stepMinutes))
                        .fixedSize()
                }
                Text("预计 \(mode.formatPrice(customMinutes: dryMinutes))")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if let clean = content.cleanSelfModes.first {
                Toggle(isOn: $cleanSelfEnabled) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("附加\(clean.name)").fontWeight(.medium)
                        Text("约 \(clean.durationMinutes) 分钟 · \(clean.formatPrice())")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .disabled(model.busy)
            }
            if content.requiresPreOrderVerifyCode {
                Button {
                    model.requestPreOrderVerifyCode(deviceId: content.deviceId)
                } label: {
                    Label("获取设备屏幕验证码并核对", systemImage: "number.square")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(model.busy)
            }
            Button {
                guard let mode = selectedMode else { return }
                model.createOrder(
                    content: content,
                    mode: mode,
                    cleanSelfMode: cleanSelfEnabled ? content.cleanSelfModes.first : nil,
                    dryMinutes: mode.isVariableDry ? dryMinutes : nil
                )
            } label: {
                Text("创建订单").fontWeight(.semibold).frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(model.busy || selectedMode == nil)
        }
        .padding(18)
        .glassCard(cornerRadius: 24)
    }

    private func orderDetailCard(_ detail: LaundryCombinedOrderDetail) -> some View {
        let order = detail.order
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("订单详情").font(.headline)
                Spacer()
                Text(order.status.label)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.purple)
                Button { model.loadOrderDetail(orderId: order.orderId) } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(model.busy)
                .accessibilityLabel("刷新订单")
            }
            Text("\(order.deviceInfo)（\(order.modeName)）")
                .font(.footnote).foregroundStyle(.secondary)
            Text("订单号 \(order.orderNo) · \(order.serviceProviderName)")
                .font(.caption).foregroundStyle(.secondary)
            if order.status == .running {
                Text("剩余 \(laundryFormatRemainingDuration(order.remainingSecondsAt(nowMillis: model.nowMillis) ?? detail.remainingSeconds))")
                    .font(.title3.bold())
            }
            if detail.platformStatus == .pendingPay {
                Text("订单待付款 · \(laundryFormatCents(detail.payableAmountFen))")
                    .font(.subheadline.weight(.semibold))
                if detail.payableAmountFen == 0 {
                    Button {
                        model.payZero(orderId: order.orderId)
                    } label: {
                        Text("确认零元订单").fontWeight(.semibold).frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.busy)
                } else {
                    Button {
                        model.payWithBalance(orderId: order.orderId,
                                             amountFen: detail.payableAmountFen)
                    } label: {
                        Text("余额支付（可用 \(laundryFormatCents(model.authState.balanceCents))）")
                            .fontWeight(.semibold).frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.busy
                              || model.authState.balanceCents < Int64(detail.payableAmountFen))
                    if model.paymentChannels.contains(where: \.isAlipayAppSupported) {
                        Text("支付宝支付需集成支付宝 iOS SDK，本版本暂未开放，请使用余额支付")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if model.paymentChannels.contains(where: \.isWeChat) {
                        Text("微信支付暂未在聚合端独立开放，请使用余额支付")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Button(role: .destructive) {
                    model.cancelPendingOrder(orderId: order.orderId)
                } label: {
                    Text("取消待付款订单").frame(maxWidth: .infinity)
                }
                .disabled(model.busy)
            }
            if detail.platformStatus == .paid {
                Text("订单已支付，准备启动设备")
                    .font(.subheadline.weight(.semibold))
                Text("提示：请按机器提示确认舱门已关好及实体按键状态")
                    .font(.caption).foregroundStyle(.orange)
                if detail.isSelfCleaningInProgress {
                    Text("设备正在进行桶自洁，请待自洁完成后再确认启动正式洗护")
                        .font(.caption).foregroundStyle(.orange)
                }
                if detail.requiresPostPayVerifyCode {
                    Button {
                        model.requestPostPayVerifyCode(orderId: order.orderId)
                    } label: {
                        Label("下发设备验证码并核对", systemImage: "number.square")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(model.busy)
                }
                Button {
                    model.confirmOpenDevice(orderId: order.orderId)
                } label: {
                    Text("确认启动设备").fontWeight(.semibold).frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(model.busy)
            }
            Toggle(isOn: Binding(
                get: { order.reminderEnabled },
                set: { model.toggleOrderReminder(orderId: order.orderId, enabled: $0) }
            )) {
                Text("洗护完成提醒")
            }
        }
        .padding(18)
        .glassCard(cornerRadius: 24)
    }

    private var ordersCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("我的订单").font(.headline)
                Spacer()
                Button("刷新") { model.refreshOrders() }
                    .font(.footnote)
                    .disabled(model.busy)
            }
            if model.orders.isEmpty {
                Text("暂无洗护订单")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(model.orders) { order in
                Button { model.loadOrderDetail(orderId: order.orderId) } label: {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(order.deviceType.label) · \(order.modeName)")
                                .foregroundStyle(.primary)
                            Text(order.deviceInfo)
                                .font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1)
                            Text(orderDateText(order.createdAtMillis))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 2) {
                            Text(order.status.label)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(order.status.isActive ? .purple : .secondary)
                            Text(laundryFormatCents(order.actualPayCents))
                                .font(.footnote)
                        }
                    }
                    .padding(.vertical, 6)
                }
                .disabled(model.busy)
                if order.id != model.orders.last?.id { Divider() }
            }
        }
        .padding(18)
        .glassCard(cornerRadius: 24)
    }

    private func orderDateText(_ millis: Int64) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter.string(from: Date(timeIntervalSince1970: TimeInterval(millis) / 1000))
    }

    private var reminderCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("洗护完成提醒").font(.headline)
            Text("开启提醒后请允许系统通知；通知在本机调度，无需后台运行。")
                .font(.caption).foregroundStyle(.secondary)
            Toggle(isOn: Binding(
                get: { model.reminderPrefs.enabled },
                set: { value in
                    var prefs = model.reminderPrefs
                    prefs.enabled = value
                    model.updateReminderPrefs(prefs)
                }
            )) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("开启完成提醒")
                    Text("洗护即将结束及完成时发送系统通知")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Stepper(value: Binding(
                get: { model.reminderPrefs.preNotifyMinutes },
                set: { value in
                    var prefs = model.reminderPrefs
                    prefs.preNotifyMinutes = value
                    model.updateReminderPrefs(prefs)
                }
            ), in: 0...15) {
                Text("提前预警时间：\(model.reminderPrefs.preNotifyMinutes) 分钟")
            }
            .disabled(!model.reminderPrefs.enabled)
            Toggle(isOn: Binding(
                get: { model.reminderPrefs.notifyOnFinish },
                set: { value in
                    var prefs = model.reminderPrefs
                    prefs.notifyOnFinish = value
                    model.updateReminderPrefs(prefs)
                }
            )) {
                Text("运行结束准点提醒")
            }
            .disabled(!model.reminderPrefs.enabled)
        }
        .padding(18)
        .glassCard(cornerRadius: 24)
    }

    private func messageCard(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: model.messageIsError
                  ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(model.messageIsError ? .orange : .green)
            Text(text).font(.footnote)
            Spacer()
        }
        .padding(14)
        .glassCard(cornerRadius: 18)
    }
}

// MARK: - 二维码扫描（AVFoundation）

private struct LaundryQRScannerView: UIViewControllerRepresentable {
    var onCode: (String) -> Void

    func makeUIViewController(context: Context) -> LaundryQRScannerViewController {
        let controller = LaundryQRScannerViewController()
        controller.onCode = onCode
        return controller
    }

    func updateUIViewController(_ uiViewController: LaundryQRScannerViewController, context: Context) {
        uiViewController.onCode = onCode
    }
}

private final class LaundryQRScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onCode: ((String) -> Void)?
    private let session = AVCaptureSession()
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var finished = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configureSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    if granted { self?.configureSession() } else { self?.showDenied() }
                }
            }
        default:
            showDenied()
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if !session.isRunning, !session.inputs.isEmpty {
            DispatchQueue.global(qos: .userInitiated).async { [session] in session.startRunning() }
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if session.isRunning {
            DispatchQueue.global(qos: .userInitiated).async { [session] in session.stopRunning() }
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
    }

    private func configureSession() {
        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            showDenied(text: "相机不可用，可返回手动输入设备编号")
            return
        }
        session.beginConfiguration()
        session.addInput(input)
        let output = AVCaptureMetadataOutput()
        if session.canAddOutput(output) {
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            output.metadataObjectTypes = [.qr]
        }
        session.commitConfiguration()
        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspectFill
        preview.frame = view.bounds
        view.layer.addSublayer(preview)
        previewLayer = preview
        addHintLabel("扫描洗衣设备二维码")
        DispatchQueue.global(qos: .userInitiated).async { [session] in session.startRunning() }
    }

    private func showDenied(text: String = "未开启相机权限，可返回手动输入设备编号") {
        addHintLabel(text)
    }

    private func addHintLabel(_ text: String) {
        let label = UILabel()
        label.text = text
        label.textColor = .white
        label.font = .preferredFont(forTextStyle: .subheadline)
        label.textAlignment = .center
        label.numberOfLines = 0
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            label.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),
            label.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -32)
        ])
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput,
                        didOutput metadataObjects: [AVMetadataObject],
                        from connection: AVCaptureConnection) {
        guard !finished,
              let object = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              object.type == .qr,
              let code = object.stringValue, !code.isEmpty else { return }
        finished = true
        session.stopRunning()
        onCode?(code)
    }
}
