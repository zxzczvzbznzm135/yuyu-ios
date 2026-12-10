import SwiftUI
import AVFoundation
import Combine

// 洗澡 UI，移植自余屿 Android 版 ui/shower/ShowerScreen.kt + ShowerViewModel.kt（MIT）。
// iOS 差异：CoreBluetooth 拿不到 MAC，附近扫描用于把外设 UUID 关联到已绑定设备
// （需用户确认），扫码/手动绑定仍按原版用 12 位设备码查设备信息。

@MainActor
final class ShowerViewModel: ObservableObject {
    @Published var loggedIn = false
    @Published var phone = ""
    @Published var secret = ""
    @Published var smsMode = true
    @Published var smsSeconds = 0
    @Published var busy = false
    @Published var devices: [ShowerDevice] = []
    @Published var selected = ""
    @Published var active = false
    @Published var owner = false
    @Published var order = ""
    @Published var unknown = false
    @Published var message: String?
    @Published var messageIsError = false
    @Published var refreshFailed = false
    @Published var accountPhones: [String] = []
    @Published var selectedAccountPhone = ""
    @Published var accountNotes: [String: String] = [:]
    @Published var accountBalances: [String: ShowerBalance] = [:]
    @Published var accountBalanceErrors: [String: String] = [:]
    @Published var refreshingAccounts = false
    @Published var confirming = false

    // 第二账户登录表单
    @Published var secondPhone = ""
    @Published var secondSecret = ""
    @Published var secondSmsMode = true
    @Published var secondSmsSeconds = 0
    @Published var secondMessage: String?
    @Published var secondComplete = false

    // 蓝牙扫描镜像（来自 ShowerBLEController）
    @Published var nearby: [ShowerNearbyDevice] = []
    @Published var scanning = false
    @Published var bluetoothOn = false
    @Published var bluetoothStateText = ""
    @Published var scanCompleted = false

    let ble = ShowerBLEController()
    private let api = ShowerService()
    private let store = ShowerAccountStore()
    private var auth: ShowerAuth?
    private var cancellables = Set<AnyCancellable>()
    private var smsCountdownTask: Task<Void, Never>?
    private var secondSmsCountdownTask: Task<Void, Never>?

    init() {
        auth = store.activeAuth()
        let savedBle = store.bleSession()
        var savedDevices = store.devices()
        if let savedBle, !savedDevices.contains(where: { $0.sn == savedBle.sn }) {
            savedDevices.append(ShowerDevice(sn: savedBle.sn, name: "当前用水设备",
                                             mac: savedBle.mac, bluetoothOnly: true))
        }
        loggedIn = auth != nil
        phone = store.activePhone()
        accountPhones = store.accounts().map(\.phone)
        selectedAccountPhone = store.activePhone()
        accountNotes = store.accountNotes()
        devices = savedDevices
        selected = savedBle?.sn ?? store.selected()
        unknown = store.pending()
        active = savedBle != nil && !store.pending()
        owner = savedBle != nil
        order = savedBle?.orderNo ?? ""

        ble.$nearby.receive(on: DispatchQueue.main).sink { [weak self] in self?.nearby = $0 }
            .store(in: &cancellables)
        ble.$scanning.receive(on: DispatchQueue.main).sink { [weak self] value in
            guard let self else { return }
            if self.scanning, !value { self.scanCompleted = true }
            self.scanning = value
        }.store(in: &cancellables)
        ble.$bluetoothOn.receive(on: DispatchQueue.main).sink { [weak self] in self?.bluetoothOn = $0 }
            .store(in: &cancellables)
        ble.$bluetoothStateText.receive(on: DispatchQueue.main).sink { [weak self] in
            self?.bluetoothStateText = $0
        }.store(in: &cancellables)
    }

    var device: ShowerDevice? { devices.first { $0.sn == selected } }
    var validPhone: Bool {
        phone.count == 11 && phone.hasPrefix("1") && phone.allSatisfy(\.isNumber)
    }
    var validSecondPhone: Bool {
        secondPhone.count == 11 && secondPhone.hasPrefix("1") && secondPhone.allSatisfy(\.isNumber)
    }
    var associatedPeripheralId: UUID? {
        device.flatMap { ShowerBLEController.associatedPeripheralId(sn: $0.sn) }
    }

    func show(_ text: String, isError: Bool = true) {
        message = text
        messageIsError = isError
    }

    private func action(_ block: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        message = nil
        messageIsError = false
        Task { @MainActor in
            do {
                try await block()
            } catch is CancellationError {
                // 忽略取消
            } catch let error as ShowerServiceError where error.isSessionExpired {
                ble.stopScan()
                store.expireAccount(phone: auth?.phone ?? store.activePhone())
                auth = nil
                loggedIn = false
                phone = store.activePhone()
                secret = ""
                accountPhones = store.accounts().map(\.phone)
                selectedAccountPhone = store.activePhone()
                show(error.localizedDescription)
            } catch let error as URLError where error.code == .notConnectedToInternet
                        || error.code == .cannotFindHost || error.code == .dnsLookupFailed {
                show("无法连接洗澡服务，请检查网络")
            } catch let error as URLError where error.code == .timedOut {
                show("连接超时，请刷新设备状态后重试")
            } catch {
                show(error.localizedDescription.isEmpty ? "操作失败，请重试" : error.localizedDescription)
            }
            busy = false
            confirming = false
        }
    }

    // MARK: 登录

    func setPhone(_ value: String) {
        phone = String(value.filter(\.isNumber).prefix(11))
        secret = ""
        message = nil
    }

    func setSecret(_ value: String) {
        secret = smsMode ? String(value.filter(\.isNumber).prefix(8)) : String(value.prefix(128))
    }

    func toggleMode() {
        guard !busy else { return }
        smsMode.toggle()
        secret = ""
        message = nil
    }

    func sendSms() {
        guard validPhone, smsSeconds == 0 else { return }
        let phone = phone
        action {
            try await self.api.sendSms(phone: phone)
            self.show("短信已发送，请查收", isError: false)
            self.countdown(seconds: 60, second: false)
        }
    }

    func login() {
        guard validPhone, !secret.isEmpty else { return }
        if (store.pending() || store.bleSession() != nil), phone != store.controllingPhone() {
            show("请用当前用水账户的手机号重新登录")
            return
        }
        let phone = phone
        let secret = secret
        let sms = smsMode
        action {
            defer { self.secret = "" }
            let account = try await self.api.login(phone: phone, secret: secret, sms: sms)
            try self.store.login(auth: account)
            self.auth = account
            self.loggedIn = true
            self.devices = self.store.devices()
            self.selected = self.store.selected()
            self.accountPhones = self.store.accounts().map(\.phone)
            self.selectedAccountPhone = account.phone
            self.accountNotes = self.store.accountNotes()
            self.accountBalances = [:]
            self.accountBalanceErrors = [:]
            self.active = false
            self.owner = false
            self.order = ""
            self.unknown = self.store.pending()
            try await self.refreshAll()
        }
    }

    func logout() {
        guard !busy else { return }
        guard showerCanLogout(active: active, owner: owner, unknown: unknown, pending: store.pending()),
              store.bleSession() == nil else {
            show("请先在洗澡页结束用水并刷新确认，再退出账户")
            return
        }
        action {
            if let account = self.auth, let device = self.device, self.store.bleSession() == nil {
                let order = try await self.api.query(auth: account, sn: device.sn)
                self.updateOrder(order)
                if order.active, order.owner {
                    throw ShowerServiceError.message("该设备仍在用水，请先在洗澡页关水后再退出账户")
                }
            }
            self.store.expire()
            self.auth = nil
            self.ble.stopScan()
            self.ble.disconnect()
            self.loggedIn = false
            self.phone = self.store.phone()
            self.secret = ""
            self.accountPhones = []
            self.accountNotes = [:]
            self.accountBalances = [:]
            self.accountBalanceErrors = [:]
            self.selectedAccountPhone = ""
            self.show("已退出洗澡账户", isError: false)
        }
    }

    // MARK: 账户切换 / 第二账户 / 备注 / 余额

    private func accountChangesAllowed() -> Bool {
        showerCanChangeAccount(busy: busy, active: active, unknown: unknown,
                               pending: store.pending(), hasSession: store.bleSession() != nil)
    }

    func selectAccount(phone: String) {
        guard phone != selectedAccountPhone else { return }
        guard accountChangesAllowed() else {
            show("请先结束用水并确认状态，再切换账户")
            return
        }
        guard let next = store.accounts().first(where: { $0.phone == phone }) else { return }
        action {
            try self.store.selectAccount(phone: phone)
            self.auth = next
            self.phone = phone
            self.selectedAccountPhone = phone
            self.active = false
            self.owner = false
            self.order = ""
            try await self.refreshAll()
        }
    }

    func beginSecondLogin() {
        guard accountChangesAllowed() else { return }
        secondPhone = store.secondaryPhone()
        secondSecret = ""
        secondMessage = nil
        secondComplete = false
    }

    func setSecondPhone(_ value: String) {
        guard !busy else { return }
        secondPhone = String(value.filter(\.isNumber).prefix(11))
        secondSecret = ""
        secondMessage = nil
        secondComplete = false
    }

    func setSecondSecret(_ value: String) {
        guard !busy else { return }
        secondSecret = secondSmsMode ? String(value.filter(\.isNumber).prefix(8)) : String(value.prefix(128))
    }

    func toggleSecondMode() {
        guard !busy else { return }
        secondSmsMode.toggle()
        secondSecret = ""
        secondMessage = nil
    }

    private func secondaryAction(_ block: @escaping @MainActor () async throws -> Void) {
        guard accountChangesAllowed(), loggedIn, !busy else { return }
        busy = true
        secondMessage = nil
        Task { @MainActor in
            do {
                try await block()
            } catch is CancellationError {
                // 忽略取消
            } catch {
                secondMessage = error.localizedDescription.isEmpty
                    ? "第二账户登录失败，请重试" : error.localizedDescription
            }
            busy = false
        }
    }

    func sendSecondSms() {
        guard validSecondPhone, secondSmsSeconds == 0 else { return }
        guard secondPhone != store.phone() else {
            secondMessage = "请填写另一个手机号"
            return
        }
        let phone = secondPhone
        secondaryAction {
            try await self.api.sendSms(phone: phone)
            self.secondMessage = "短信已发送，请查收"
            self.countdown(seconds: 60, second: true)
        }
    }

    func loginSecond() {
        guard validSecondPhone, !secondSecret.isEmpty else { return }
        guard secondPhone != store.phone() else {
            secondMessage = "请填写另一个手机号"
            return
        }
        let phone = secondPhone
        let secret = secondSecret
        let sms = secondSmsMode
        secondaryAction {
            defer { self.secondSecret = "" }
            let account = try await self.api.login(phone: phone, secret: secret, sms: sms)
            try await self.api.validate(auth: account)
            try self.store.loginSecondary(auth: account)
            let previousPhone = self.auth?.phone
            self.auth = self.store.activeAuth()
            self.accountPhones = self.store.accounts().map(\.phone)
            self.phone = self.auth?.phone ?? self.store.activePhone()
            self.selectedAccountPhone = self.store.activePhone()
            if previousPhone != self.auth?.phone {
                self.accountBalances = self.accountBalances.filter { key, _ in
                    self.store.accounts().contains { $0.phone == key }
                }
            }
            self.accountNotes = self.store.accountNotes()
            self.secondComplete = true
            self.secondMessage = nil
            self.refreshAccountBalances()
        }
    }

    func saveAccountNote(phone: String, note: String) {
        do {
            try store.saveAccountNote(phone: phone, note: note)
            accountNotes = store.accountNotes()
        } catch {
            show(error.localizedDescription.isEmpty ? "备注保存失败" : error.localizedDescription)
        }
    }

    func refreshAccountBalances() {
        guard !refreshingAccounts else { return }
        let accounts = store.accounts()
        guard !accounts.isEmpty else { return }
        refreshingAccounts = true
        Task { @MainActor in
            for account in accounts {
                do {
                    let balance = try await api.balance(auth: account)
                    accountBalances[account.phone] = balance
                    accountBalanceErrors.removeValue(forKey: account.phone)
                } catch let error as ShowerServiceError where error.isSessionExpired {
                    accountBalanceErrors[account.phone] = "登录已过期，请重新验证"
                } catch {
                    accountBalanceErrors[account.phone] = error.localizedDescription.isEmpty
                        ? "余额读取失败" : error.localizedDescription
                }
            }
            refreshingAccounts = false
        }
    }

    // MARK: 刷新 / 绑定 / 选择设备

    func enter() {
        if !busy {
            auth = store.activeAuth()
            loggedIn = auth != nil
            accountPhones = store.accounts().map(\.phone)
            selectedAccountPhone = store.activePhone()
            phone = store.activePhone()
            accountNotes = store.accountNotes()
            unknown = store.pending()
            selected = store.bleSession()?.sn ?? store.selected()
        }
        if auth != nil { refresh() }
    }

    func refresh() {
        guard auth != nil else { return }
        action { try await self.refreshAll() }
    }

    private func refreshAll() async throws {
        refreshFailed = false
        do {
            try await refreshDevice()
        } catch {
            refreshFailed = true
            throw error
        }
    }

    private func refreshDevice() async throws {
        guard let account = auth else { return }
        guard let device else {
            try await api.validate(auth: account)
            return
        }
        let session = store.bleSession()
        if session == nil, !device.mac.isEmpty {
            let fresh = try await api.device(auth: account, mac: device.mac)
            guard fresh.sn == device.sn else {
                throw ShowerServiceError.message("设备编号已变更，请重新绑定")
            }
            let updated = devices.map { $0.sn == fresh.sn ? fresh : $0 }
            store.saveDevices(updated, selected: fresh.sn)
            devices = updated
        }
        if let session {
            switch try await ble.inspect(session: session, auth: account, api: api) {
            case .running:
                store.setPending(false)
                active = true
                owner = true
                order = session.orderNo
                unknown = false
            case .settled:
                ble.disconnect()
                store.setBleSession(nil)
                store.setPending(false)
                active = false
                owner = false
                order = ""
                unknown = false
            case .pending(let text):
                unknown = true
                throw ShowerServiceError.message(text)
            }
        } else {
            // 旧版本开的云端订单仍可通过云端查询。
            let cloud: ShowerOrderInfo
            do {
                cloud = try await api.query(auth: account, sn: device.sn)
            } catch let error as ShowerServiceError where error.isSessionExpired {
                throw error
            } catch {
                cloud = ShowerOrderInfo(active: false, owner: false, number: "")
            }
            updateOrder(cloud)
        }
    }

    private func updateOrder(_ orderInfo: ShowerOrderInfo) {
        store.setPending(false)
        active = orderInfo.active
        owner = orderInfo.owner
        order = orderInfo.number
        unknown = false
    }

    func bind(raw: String) {
        guard let code = ShowerService.deviceCode(raw: raw) else {
            show("未识别到设备，请扫描趣智校园热水器二维码")
            return
        }
        guard let account = auth else { return }
        guard !active, !unknown else {
            show("请先结束当前用水或刷新确认状态")
            return
        }
        action {
            self.ble.stopScan()
            let device = try await self.api.device(auth: account, mac: code)
            let updated = self.devices.filter { $0.sn != device.sn } + [device]
            self.store.saveDevices(updated, selected: device.sn)
            self.devices = updated
            self.selected = device.sn
            self.show("已设为默认设备", isError: false)
            try await self.refreshDevice()
        }
    }

    func select(sn: String) {
        guard !active, !unknown else {
            show("请先结束当前用水或刷新确认状态")
            return
        }
        guard devices.contains(where: { $0.sn == sn }) else { return }
        action {
            self.store.saveDevices(self.devices, selected: sn)
            self.selected = sn
            self.active = false
            self.owner = false
            self.order = ""
            try await self.refreshDevice()
        }
    }

    /// 把扫描到的外设关联到当前设备（iOS 无 MAC 直连，关联前由 UI 让用户确认）。
    func associate(nearbyDevice: ShowerNearbyDevice) {
        guard let device else {
            show("请先扫码或手动绑定一台热水器，再关联蓝牙外设")
            return
        }
        ShowerBLEController.associate(sn: device.sn, peripheralId: nearbyDevice.id)
        ble.stopScan()
        show("已关联蓝牙外设「\(nearbyDevice.name)」，现在可以蓝牙开关水", isError: false)
    }

    func scanNearby() {
        guard loggedIn, !scanning else { return }
        scanCompleted = false
        ble.startScan(timeout: 5)
    }

    func stopScan() { ble.stopScan() }

    // MARK: 开关水

    func start() { action { try await self.startWater() } }
    func stop() { action { try await self.stopWater() } }

    private func startWater() async throws {
        guard let device, let account = auth, !active, !unknown else { return }
        store.setPending(true, accountPhone: account.phone)
        unknown = true
        confirming = true
        switch try await ble.open(device: device, auth: account, previous: store.bleSession(),
                                  api: api, onPrepared: { store.setBleSession($0) }) {
        case .opened(let session), .resumed(let session):
            store.setBleSession(session)
            store.setPending(false)
            active = true
            owner = true
            order = session.orderNo
            unknown = false
            confirming = false
            show("蓝牙开水成功，结束后请在设备旁关水", isError: false)
        case .recovered(let text):
            ble.disconnect()
            store.setBleSession(nil)
            store.setPending(false)
            active = false
            owner = false
            unknown = false
            confirming = false
            show(text, isError: false)
        case .failed(let text):
            ble.disconnect()
            store.setPending(false)
            unknown = false
            confirming = false
            throw ShowerServiceError.message(text)
        case .unconfirmed(let text):
            // 只轮询观察确认（5 秒内每秒一次），取消不等于开水成功。
            var running = false
            if let session = store.bleSession() {
                let deadline = Date().addingTimeInterval(5)
                while Date() < deadline {
                    if try await ble.confirmRunning(session: session, auth: account) {
                        running = true
                        break
                    }
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
            }
            guard running, let session = store.bleSession() else {
                throw ShowerServiceError.message(text)
            }
            store.setPending(false)
            active = true
            owner = true
            order = session.orderNo
            unknown = false
            confirming = false
            show("蓝牙开水成功", isError: false)
        }
    }

    private func stopWater() async throws {
        guard let account = auth, active, owner else { return }
        if let session = store.bleSession() {
            store.setPending(true, accountPhone: account.phone)
            unknown = true
            confirming = true
            switch try await ble.close(session: session, auth: account, api: api) {
            case .settled:
                ble.disconnect()
                store.setBleSession(nil)
                store.setPending(false)
                active = false
                owner = false
                order = ""
                unknown = false
                confirming = false
                show("已关水并完成结算", isError: false)
                try await refreshAll()
            case .running:
                throw ShowerServiceError.message("设备仍在用水，请靠近后重试")
            case .pending(let text):
                throw ShowerServiceError.message(text)
            }
            return
        }
        // 云端订单关水（旧版本开的订单）。
        guard let device else { return }
        let current = try await api.query(auth: account, sn: device.sn)
        guard current.active else { updateOrder(current); return }
        guard current.owner else {
            updateOrder(current)
            throw ShowerServiceError.message("该设备正在被他人使用")
        }
        let number = current.number.isEmpty ? order : current.number
        guard !number.isEmpty else {
            throw ShowerServiceError.message("订单号暂未返回，请刷新后再关水")
        }
        store.setPending(true, accountPhone: account.phone)
        unknown = true
        confirming = true
        do {
            try await api.stop(auth: account, sn: device.sn, order: number)
        } catch let error as ShowerServiceError where error.isSessionExpired {
            throw error
        } catch {
            throw ShowerServiceError.message("关水结果未确认，请查看设备并刷新状态")
        }
        var closed = false
        for _ in 0..<5 where !closed {
            try? await Task.sleep(nanoseconds: 800_000_000)
            let orderInfo = try await api.query(auth: account, sn: device.sn)
            if !orderInfo.active {
                updateOrder(orderInfo)
                closed = true
            }
        }
        guard closed else {
            throw ShowerServiceError.message("关水请求已受理，状态尚未更新，请确认设备并刷新")
        }
        show("已结束用水", isError: false)
        try await refreshAll()
    }

    private func countdown(seconds: Int, second: Bool) {
        if second { secondSmsCountdownTask?.cancel() } else { smsCountdownTask?.cancel() }
        if second { secondSmsSeconds = seconds } else { smsSeconds = seconds }
        let task = Task { @MainActor in
            let deadline = Date().addingTimeInterval(TimeInterval(seconds))
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                let remaining = max(0, Int(ceil(deadline.timeIntervalSinceNow)))
                if second { secondSmsSeconds = remaining } else { smsSeconds = remaining }
                if remaining == 0 { break }
            }
        }
        if second { secondSmsCountdownTask = task } else { smsCountdownTask = task }
    }
}

// MARK: - 视图

struct ShowerView: View {
    @StateObject private var model = ShowerViewModel()
    @State private var showScanner = false
    @State private var showManualBind = false
    @State private var showSecondLogin = false
    @State private var manualRaw = ""
    @State private var notePhone: String?
    @State private var noteText = ""
    @State private var pendingAssociate: ShowerNearbyDevice?

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 16) {
                header
                if !model.loggedIn {
                    loginCard
                } else {
                    deviceCard
                    if model.devices.count > 1 { deviceSelectorCard }
                    accountsCard
                    bindingCard
                    Button(role: .destructive) { model.logout() } label: {
                        Text("退出洗澡账户").frame(maxWidth: .infinity)
                    }
                    .disabled(model.busy)
                    .padding(.vertical, 12)
                    .glassCard(cornerRadius: 18, interactive: true)
                }
                if let message = model.message {
                    messageCard(message)
                } else if model.unknown, !model.confirming {
                    messageCard("用水状态待确认，请查看设备后重试", forceError: true)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .navigationTitle("洗澡")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            model.enter()
            model.refreshAccountBalances()
        }
        .onDisappear { model.stopScan() }
        .sheet(isPresented: $showScanner) {
            ShowerQRScannerView { code in
                showScanner = false
                model.bind(raw: code)
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showSecondLogin) {
            secondLoginSheet
        }
        .alert("绑定洗澡设备", isPresented: $showManualBind) {
            TextField("12 位设备码或二维码内容", text: $manualRaw)
            Button("绑定") {
                model.bind(raw: manualRaw)
                manualRaw = ""
            }
            .disabled(manualRaw.trimmingCharacters(in: .whitespaces).isEmpty || model.busy)
            Button("取消", role: .cancel) { manualRaw = "" }
        }
        .alert("账户备注", isPresented: Binding(
            get: { notePhone != nil },
            set: { if !$0 { notePhone = nil } }
        )) {
            TextField("备注（最多 24 字）", text: $noteText)
            Button("保存") {
                if let notePhone { model.saveAccountNote(phone: notePhone, note: noteText) }
                notePhone = nil
            }
            Button("取消", role: .cancel) { notePhone = nil }
        } message: {
            Text("留空恢复手机号显示")
        }
        .confirmationDialog(
            "关联蓝牙外设？",
            isPresented: Binding(
                get: { pendingAssociate != nil },
                set: { if !$0 { pendingAssociate = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("确认关联") {
                if let pendingAssociate { model.associate(nearbyDevice: pendingAssociate) }
                pendingAssociate = nil
            }
            Button("取消", role: .cancel) { pendingAssociate = nil }
        } message: {
            Text("iOS 无法读取设备 MAC，请确认你正站在「\(model.device?.name ?? "已绑定热水器")」旁，且扫描到的「\(pendingAssociate?.name ?? "")」（信号 \(pendingAssociate?.rssi ?? 0) dBm）就是这台设备。关联错设备可能开关他人的水。")
        }
        .onChange(of: model.secondComplete) { _, complete in
            if complete { showSecondLogin = false }
        }
    }

    private var header: some View {
        HStack(spacing: 14) {
            Image(systemName: "shower.fill")
                .font(.title)
                .foregroundStyle(.cyan)
            VStack(alignment: .leading, spacing: 2) {
                Text("洗澡").font(.title2.bold())
                Text("浴室热水").font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer()
            if model.busy { ProgressView() }
        }
        .padding(18)
        .glassCard(cornerRadius: 24)
    }

    private var loginCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("登录洗澡账户").font(.title3.bold())
            Text("首次登录后，下次直接开水")
                .font(.footnote).foregroundStyle(.secondary)
            loginFields(
                phone: Binding(get: { model.phone }, set: { model.setPhone($0) }),
                secret: Binding(get: { model.secret }, set: { model.setSecret($0) }),
                smsMode: model.smsMode,
                smsSeconds: model.smsSeconds,
                validPhone: model.validPhone,
                onToggleMode: { model.toggleMode() },
                onSendSms: { model.sendSms() },
                onLogin: { model.login() },
                submitLabel: "登录洗澡账户"
            )
        }
        .padding(18)
        .glassCard(cornerRadius: 24)
    }

    @ViewBuilder
    private func loginFields(phone: Binding<String>, secret: Binding<String>, smsMode: Bool,
                             smsSeconds: Int, validPhone: Bool,
                             onToggleMode: @escaping () -> Void,
                             onSendSms: @escaping () -> Void,
                             onLogin: @escaping () -> Void,
                             submitLabel: String) -> some View {
        TextField("手机号", text: phone)
            .keyboardType(.phonePad)
            .textContentType(.telephoneNumber)
            .textFieldStyle(.roundedBorder)
            .disabled(model.busy)
        HStack(spacing: 8) {
            if smsMode {
                TextField("短信验证码", text: secret)
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                    .textFieldStyle(.roundedBorder)
                    .disabled(model.busy)
                Button(smsSeconds > 0 ? "\(smsSeconds)s 后重发" : "发送验证码") { onSendSms() }
                    .font(.footnote)
                    .frame(width: 112)
                    .disabled(model.busy || !validPhone || smsSeconds > 0)
            } else {
                SecureField("密码", text: secret)
                    .textContentType(.password)
                    .textFieldStyle(.roundedBorder)
                    .disabled(model.busy)
            }
        }
        Button(smsMode ? "使用密码登录" : "使用验证码登录") { onToggleMode() }
            .font(.footnote)
            .disabled(model.busy)
        Button { onLogin() } label: {
            if model.busy {
                ProgressView().frame(maxWidth: .infinity)
            } else {
                Text(submitLabel).fontWeight(.semibold).frame(maxWidth: .infinity)
            }
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .disabled(model.busy || !validPhone || secret.wrappedValue.isEmpty)
        Text("登录信息加密保存在本机（Keychain）")
            .font(.footnote).foregroundStyle(.secondary)
    }

    private var deviceCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: "shower.fill")
                    .font(.title2).foregroundStyle(.cyan)
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.device?.name ?? "尚未绑定设备").font(.headline)
                    Text(deviceStatusText).font(.footnote).foregroundStyle(.secondary)
                }
                Spacer()
                Button { model.refresh() } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(model.busy)
                .accessibilityLabel("刷新状态")
            }
            if model.accountPhones.count > 1 {
                Menu {
                    ForEach(Array(model.accountPhones.enumerated()), id: \.element) { index, phone in
                        Button {
                            model.selectAccount(phone: phone)
                        } label: {
                            Label(
                                "\(showerAccountDisplayName(phone: phone, note: model.accountNotes[phone])) · 账户 \(index + 1)",
                                systemImage: phone == model.selectedAccountPhone ? "checkmark" : "person"
                            )
                        }
                    }
                } label: {
                    HStack {
                        Text("开水账户 · \(showerAccountDisplayName(phone: model.selectedAccountPhone, note: model.accountNotes[model.selectedAccountPhone]))")
                            .font(.footnote)
                        Spacer()
                        Image(systemName: "chevron.up.chevron.down").font(.caption)
                    }
                    .padding(12)
                    .glassCard(cornerRadius: 14, interactive: true)
                }
                .disabled(model.busy || model.active || model.unknown)
            }
            Button {
                if model.active, model.owner { model.stop() } else { model.start() }
            } label: {
                Text(model.active && model.owner ? "蓝牙关水 · 结算" : "蓝牙开水")
                    .fontWeight(.semibold)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(model.device == nil || model.busy || model.unknown
                      || (model.active && !model.owner))
            Text("靠近设备，用蓝牙开关水。")
                .font(.footnote).foregroundStyle(.secondary)
            if model.device != nil, model.associatedPeripheralId == nil {
                Text("尚未关联蓝牙外设：请在下方「扫描附近设备」中确认关联后再开水（iOS 无法按 MAC 直连）。")
                    .font(.footnote).foregroundStyle(.orange)
            }
        }
        .padding(18)
        .glassCard(cornerRadius: 24)
    }

    private var deviceStatusText: String {
        if model.confirming {
            return model.active && model.owner ? "正在确认关水状态…" : "正在确认开水状态…"
        }
        if model.unknown { return "用水状态待确认" }
        if model.active, model.owner { return "正在用水" }
        if model.active { return "设备正在被他人使用" }
        if model.busy { return "正在更新设备…" }
        if model.refreshFailed { return "设备更新失败" }
        if model.device == nil { return "优先扫描附近蓝牙热水器" }
        return "设备编号 \(model.device?.sn ?? "")"
    }

    private var deviceSelectorCard: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("更换设备").font(.footnote).foregroundStyle(.secondary)
            ForEach(model.devices) { device in
                Button { model.select(sn: device.sn) } label: {
                    HStack {
                        Image(systemName: device.sn == model.selected
                              ? "largecircle.fill.circle" : "circle")
                            .foregroundStyle(.cyan)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(device.name).foregroundStyle(.primary)
                            Text("设备编号 \(device.sn)")
                                .font(.caption).foregroundStyle(.secondary)
                            if !device.mac.isEmpty {
                                Text("蓝牙地址 \(device.mac)")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                    }
                    .padding(.vertical, 6)
                }
                .disabled(model.busy || model.active || model.unknown)
            }
        }
        .padding(18)
        .glassCard(cornerRadius: 24)
    }

    private var accountsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("洗澡账户").font(.headline)
                Spacer()
                Button(model.refreshingAccounts ? "读取中…" : "刷新余额") {
                    model.refreshAccountBalances()
                }
                .font(.footnote)
                .disabled(model.refreshingAccounts)
            }
            ForEach(Array(model.accountPhones.enumerated()), id: \.element) { index, phone in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Image(systemName: "person.crop.circle").foregroundStyle(.cyan)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(showerAccountDisplayName(phone: phone, note: model.accountNotes[phone]))
                                .fontWeight(.semibold)
                            Text("账户 \(index + 1) · \(showerMaskedPhone(phone))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("备注") {
                            noteText = model.accountNotes[phone] ?? ""
                            notePhone = phone
                        }
                        .font(.footnote)
                    }
                    let balance = model.accountBalances[phone]
                    Text(balance?.source ?? "账户余额")
                        .font(.caption).foregroundStyle(.secondary)
                    Text(balance.map { "¥ \($0.amount)" }
                         ?? (model.refreshingAccounts ? "读取中…" : "暂未获取"))
                        .font(.title3.bold())
                    if let error = model.accountBalanceErrors[phone] {
                        Text("余额未更新：\(error)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(14)
                .glassCard(cornerRadius: 18)
            }
        }
        .padding(18)
        .glassCard(cornerRadius: 24)
    }

    private var bindingCard: some View {
        let enabled = !model.busy && !model.active && !model.unknown
        return VStack(alignment: .leading, spacing: 4) {
            Text("账户与设备管理").font(.headline).padding(.bottom, 4)
            Button {
                model.beginSecondLogin()
                showSecondLogin = true
            } label: {
                Label(model.accountPhones.count > 1
                      ? "第二个账户已绑定 \(showerMaskedPhone(model.accountPhones[1]))"
                      : "登录第二个账户",
                      systemImage: "person.badge.plus")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 10)
            }
            .disabled(!enabled)
            Divider()
            Button {
                model.scanNearby()
            } label: {
                Label(model.scanning ? "正在扫描附近热水器…" : "蓝牙扫描附近设备",
                      systemImage: "antenna.radiowaves.left.and.right")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 10)
            }
            .disabled(!enabled || model.scanning)
            if !model.bluetoothOn, !model.bluetoothStateText.isEmpty {
                Text(model.bluetoothStateText)
                    .font(.caption).foregroundStyle(.secondary)
            }
            if model.scanCompleted, model.nearby.isEmpty, !model.scanning {
                Text("附近未发现热水器，请靠近设备后重试，或使用扫码绑定")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(model.nearby) { nearbyDevice in
                HStack {
                    Image(systemName: "antenna.radiowaves.left.and.right").foregroundStyle(.cyan)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(nearbyDevice.name)
                        Text("信号 \(nearbyDevice.rssi) dBm")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if model.device != nil {
                        Button(model.associatedPeripheralId == nearbyDevice.id ? "已关联" : "关联到当前设备") {
                            pendingAssociate = nearbyDevice
                        }
                        .font(.footnote)
                        .disabled(!enabled || model.associatedPeripheralId == nearbyDevice.id)
                    }
                }
                .padding(.vertical, 6)
            }
            Divider()
            Button { showScanner = true } label: {
                Label("扫码绑定", systemImage: "qrcode.viewfinder")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 10)
            }
            .disabled(!enabled)
            Divider()
            Button { showManualBind = true } label: {
                Label("手动输入设备编号", systemImage: "square.and.pencil")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 10)
            }
            .disabled(!enabled)
            if !enabled {
                Text("用水中或状态待确认时，不能更换设备或账户")
                    .font(.caption).foregroundStyle(.secondary)
                    .padding(.top, 6)
            }
        }
        .padding(18)
        .glassCard(cornerRadius: 24)
    }

    private var secondLoginSheet: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    loginFields(
                        phone: Binding(get: { model.secondPhone }, set: { model.setSecondPhone($0) }),
                        secret: Binding(get: { model.secondSecret }, set: { model.setSecondSecret($0) }),
                        smsMode: model.secondSmsMode,
                        smsSeconds: model.secondSmsSeconds,
                        validPhone: model.validSecondPhone,
                        onToggleMode: { model.toggleSecondMode() },
                        onSendSms: { model.sendSecondSms() },
                        onLogin: { model.loginSecond() },
                        submitLabel: "验证并绑定账户"
                    )
                    if let text = model.secondMessage {
                        Text(text).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .padding(18)
                .glassCard(cornerRadius: 24)
                .padding(16)
            }
            .background(GlassBackground())
            .navigationTitle("登录第二个账户")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showSecondLogin = false }
                        .disabled(model.busy)
                }
            }
        }
    }

    private func messageCard(_ text: String, forceError: Bool = false) -> some View {
        let isError = forceError || model.messageIsError
        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(isError ? .orange : .green)
            Text(text).font(.footnote)
            Spacer()
            if model.loggedIn, model.refreshFailed || model.unknown || isError {
                Button("重试") { model.refresh() }
                    .font(.footnote)
                    .disabled(model.busy)
            }
        }
        .padding(14)
        .glassCard(cornerRadius: 18)
    }
}

// MARK: - 二维码扫描（AVFoundation）

private struct ShowerQRScannerView: UIViewControllerRepresentable {
    var onCode: (String) -> Void

    func makeUIViewController(context: Context) -> ShowerQRScannerViewController {
        let controller = ShowerQRScannerViewController()
        controller.onCode = onCode
        return controller
    }

    func updateUIViewController(_ uiViewController: ShowerQRScannerViewController, context: Context) {
        uiViewController.onCode = onCode
    }
}

private final class ShowerQRScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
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
            showDenied(text: "相机不可用，可返回手动输入设备码")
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
        addHintLabel("扫描趣智校园热水器二维码")
        DispatchQueue.global(qos: .userInitiated).async { [session] in session.startRunning() }
    }

    private func showDenied(text: String = "未开启相机权限，可返回手动输入设备码") {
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
