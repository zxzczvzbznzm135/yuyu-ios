import SwiftUI
import AVFoundation
import UIKit

// 喝水 UI，移植自余屿 Android 版 ui/water/WaterScreen.kt + WaterViewModel.kt（MIT）。
// Liquid Glass 卡片使用 GlassStyle.swift 的 .glassCard()。

@MainActor
final class WaterViewModel: ObservableObject {
    @Published var loggedIn = false
    @Published var configured = false
    @Published var phone = ""
    @Published var graphCode = ""
    @Published var smsCode = ""
    @Published var captchaImage: UIImage?
    @Published var busy = false
    @Published var smsSeconds = 0
    @Published var devices: [WaterDevice] = []
    @Published var selectedId = ""
    @Published var message: String?
    @Published var messageIsError = false
    @Published var startSeconds = 0
    @Published var refreshFailed = false

    private let api = WaterService()
    private let store = WaterAccountStore()
    private var token = ""
    private var captchaKey = ""
    private var smsPhone = ""
    private var smsCountdownTask: Task<Void, Never>?
    private var startCountdownTask: Task<Void, Never>?

    /// 钱包支付失败、可改走支付宝免密的业务码：-82 需要支付、-88 未签约代扣、-20 未绑定一卡通。
    private static let paymentFallbackCodes: Set<Int> = [-82, -88, -20]

    init() {
        token = store.token()
        loggedIn = !token.isEmpty
        configured = api.configured
        phone = store.phone()
        devices = store.devices()
        selectedId = store.selectedId()
    }

    var device: WaterDevice? { devices.first { $0.id == selectedId } }
    var validPhone: Bool {
        phone.count == 11 && phone.hasPrefix("1") && phone.allSatisfy(\.isNumber)
    }

    func reloadConfig() {
        api.reloadConfig()
        configured = api.configured
    }

    /// 仅移除喝水凭据，保留同一账户的默认设备，不影响其他服务。
    func logout() {
        guard !busy else { return }
        runAction {
            self.store.expire()
            self.token = ""
            self.captchaKey = ""
            self.smsPhone = ""
            self.loggedIn = false
            self.captchaImage = nil
            self.graphCode = ""
            self.smsCode = ""
            self.show("已退出喝水账户", isError: false)
        }
    }

    func enter() {
        reloadConfig()
        if !token.isEmpty { refresh() }
    }

    func setPhone(_ value: String) {
        captchaKey = ""
        smsPhone = ""
        phone = String(value.filter(\.isNumber).prefix(11))
        captchaImage = nil
        graphCode = ""
        smsCode = ""
        message = nil
    }

    func setGraphCode(_ value: String) {
        graphCode = String(value.trimmingCharacters(in: .whitespaces).prefix(12))
    }

    func setSmsCode(_ value: String) {
        smsCode = String(value.filter(\.isNumber).prefix(8))
    }

    func show(_ text: String, isError: Bool = true) {
        message = text
        messageIsError = isError
    }

    private func runAction(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        message = nil
        messageIsError = false
        Task { @MainActor in
            do {
                try await action()
            } catch is CancellationError {
                // 忽略取消
            } catch let error as WaterServiceError where error.isSessionExpired {
                store.expire()
                token = ""
                captchaKey = ""
                smsPhone = ""
                loggedIn = false
                captchaImage = nil
                graphCode = ""
                smsCode = ""
                show(error.localizedDescription)
            } catch {
                show(error.localizedDescription.isEmpty ? "网络连接失败，请重试" : error.localizedDescription)
            }
            busy = false
        }
    }

    func loadCaptcha() {
        guard validPhone else { show("请输入正确的手机号"); return }
        runAction {
            self.captchaKey = ""
            self.captchaImage = nil
            self.graphCode = ""
            let key = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(10))
            let data = try await self.api.captcha(key: key)
            guard let image = UIImage(data: data) else {
                throw WaterServiceError.message("图形验证码解析失败")
            }
            self.captchaKey = key
            self.captchaImage = image
        }
    }

    func sendSms() {
        guard validPhone, !captchaKey.isEmpty, !graphCode.isEmpty, smsSeconds == 0 else { return }
        let key = captchaKey
        let phone = phone
        let graph = graphCode
        runAction {
            try await self.api.sendSms(phone: phone, graph: graph, key: key)
            self.smsPhone = phone
            self.show("短信已发送，请查收", isError: false)
            self.countdown(seconds: 60, sms: true)
        }
    }

    func login() {
        guard validPhone, !smsCode.isEmpty, smsPhone == phone else {
            show("请先获取短信验证码")
            return
        }
        let phone = phone
        let code = smsCode
        runAction {
            let newToken = try await self.api.login(phone: phone, code: code)
            self.store.saveLogin(token: newToken, phone: phone)
            self.token = newToken
            self.loggedIn = true
            self.captchaImage = nil
            self.graphCode = ""
            self.smsCode = ""
            self.devices = self.store.devices()
            self.selectedId = self.store.selectedId()
            try await self.refreshDevices()
        }
    }

    private func syncDevices() async throws {
        let remote = try await api.devices(token: token)
        var seen = Set<String>()
        let merged = (remote + devices).filter { seen.insert($0.id).inserted }
        let selected = merged.contains { $0.id == selectedId } ? selectedId : (merged.first?.id ?? "")
        store.saveDevices(merged, selected: selected)
        devices = merged
        selectedId = selected
    }

    private func refreshDevices() async throws {
        refreshFailed = false
        do {
            try await syncDevices()
        } catch {
            refreshFailed = true
            throw error
        }
    }

    func refresh() {
        guard !token.isEmpty else { return }
        runAction { try await self.refreshDevices() }
    }

    func select(id: String) {
        guard !busy, devices.contains(where: { $0.id == id }) else { return }
        store.saveDevices(devices, selected: id)
        selectedId = id
        message = nil
    }

    func bind(raw: String, fromScan: Bool = false) {
        let parsed = WaterDeviceIdParser.normalize(raw)
        let patternOK = parsed.count >= 6 && parsed.count <= 64
            && (parsed.first?.isLetter == true || parsed.first?.isNumber == true)
            && parsed.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
            && parsed.contains(where: \.isNumber)
        guard patternOK else {
            show("未识别到有效设备编号，请扫描饮水机二维码")
            return
        }
        guard !token.isEmpty else { show("请先登录喝水账户"); return }
        runAction {
            // 扫码结果多是流水号，先向服务端换取真实设备 ID 再收藏；手动输入已是设备编号，不再多请求一次。
            let id = fromScan ? await self.api.resolveQrDevice(token: self.token, id: parsed) : parsed
            try await self.api.bind(token: self.token, id: id)
            var devices = self.devices
            if !devices.contains(where: { $0.id == id }) {
                devices.append(WaterDevice(id: id, name: "饮水设备"))
            }
            self.store.saveDevices(devices, selected: id)
            self.devices = devices
            self.selectedId = id
            self.show("已绑定，并设为默认设备", isError: false)
            try await self.syncDevices()
        }
    }

    func start() {
        guard let device else { return }
        runAction {
            let currentToken = self.store.token()
            guard !currentToken.isEmpty else {
                throw WaterServiceError.message("饮水账户已退出，请重新登录并绑定")
            }
            guard self.store.controlCooldownRemaining() <= 0 else {
                throw WaterServiceError.message("刚发送过启动请求，请先确认设备状态")
            }
            // 状态预检只用于给出更准确的提示；读取失败不阻止启动请求。
            let status = try? await self.api.status(token: currentToken, id: device.id)
            if status?.offline == true {
                throw WaterServiceError.message("设备当前不在线，请稍后再试")
            }
            if status?.disabled == true {
                throw WaterServiceError.message("设备已被禁用，请联系管理员")
            }
            // 发送前落盘：超时与连点都不能立即重发。
            self.store.markControlAttempt()
            do {
                try await self.api.start(token: currentToken, id: device.id, ptype: 91)
            } catch let error as URLError where error.code == .timedOut {
                throw WaterServiceError.message("启动结果未确认，请先查看设备状态，避免重复启动")
            } catch let error as WaterServiceError {
                // 仅支付方式相关失败才回退支付宝免密（21）；设备准备中/欠费等重试无意义，可能重复扣费。
                guard let code = error.apiCode, Self.paymentFallbackCodes.contains(code) else { throw error }
                do {
                    try await self.api.start(token: currentToken, id: device.id, ptype: 21)
                } catch is WaterServiceError {
                    throw error
                } catch let retry as URLError where retry.code == .timedOut {
                    throw WaterServiceError.message("启动结果未确认，请先查看设备状态，避免重复启动")
                }
            }
            self.show("设备已启动，请在饮水机上选择水温并接水", isError: false)
            self.countdown(seconds: 10, sms: false)
        }
    }

    private func countdown(seconds: Int, sms: Bool) {
        if sms { smsCountdownTask?.cancel() } else { startCountdownTask?.cancel() }
        if sms { smsSeconds = seconds } else { startSeconds = seconds }
        let task = Task { @MainActor in
            let deadline = Date().addingTimeInterval(TimeInterval(seconds))
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                let remaining = max(0, Int(ceil(deadline.timeIntervalSinceNow)))
                if sms { smsSeconds = remaining } else { startSeconds = remaining }
                if remaining == 0 { break }
            }
        }
        if sms { smsCountdownTask = task } else { startCountdownTask = task }
    }
}

// MARK: - 视图

struct WaterView: View {
    @StateObject private var model = WaterViewModel()
    @State private var showManualBind = false
    @State private var showScanner = false
    @State private var showConfig = false
    @State private var manualRaw = ""

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 16) {
                header
                if !model.loggedIn {
                    loginCard
                } else {
                    deviceCard
                    bindingCard
                }
                configCard
                if let message = model.message {
                    messageCard(message)
                }
                if model.loggedIn {
                    Button(role: .destructive) { model.logout() } label: {
                        Text("退出喝水账户").frame(maxWidth: .infinity)
                    }
                    .disabled(model.busy)
                    .padding(.vertical, 12)
                    .glassCard(cornerRadius: 18, interactive: true)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .navigationTitle("喝水")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { model.enter() }
        .sheet(isPresented: $showScanner) {
            WaterQRScannerView { code in
                showScanner = false
                model.bind(raw: code, fromScan: true)
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showConfig) {
            WaterConfigView {
                model.reloadConfig()
            }
        }
        .alert("绑定饮水设备", isPresented: $showManualBind) {
            TextField("设备编号或二维码内容", text: $manualRaw)
            Button("绑定") {
                model.bind(raw: manualRaw)
                manualRaw = ""
            }
            .disabled(manualRaw.trimmingCharacters(in: .whitespaces).isEmpty || model.busy)
            Button("取消", role: .cancel) { manualRaw = "" }
        }
    }

    private var header: some View {
        HStack(spacing: 14) {
            Image(systemName: "drop.fill")
                .font(.title)
                .foregroundStyle(.blue)
            VStack(alignment: .leading, spacing: 2) {
                Text("喝水").font(.title2.bold())
                Text("校园饮水").font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer()
            if model.busy { ProgressView() }
        }
        .padding(18)
        .glassCard(cornerRadius: 24)
    }

    private var loginCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("登录喝水账户").font(.title3.bold())
            Text("首次使用完成登录，之后即可直接接水")
                .font(.footnote).foregroundStyle(.secondary)
            TextField("手机号", text: Binding(
                get: { model.phone },
                set: { model.setPhone($0) }
            ))
            .keyboardType(.phonePad)
            .textContentType(.telephoneNumber)
            .textFieldStyle(.roundedBorder)
            .disabled(model.busy)

            HStack(spacing: 8) {
                TextField("图形验证码", text: Binding(
                    get: { model.graphCode },
                    set: { model.setGraphCode($0) }
                ))
                .textFieldStyle(.roundedBorder)
                .disabled(model.busy)
                Button {
                    model.loadCaptcha()
                } label: {
                    if let image = model.captchaImage {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 112, height: 40)
                            .accessibilityLabel("点击刷新图形验证码")
                    } else {
                        Text("获取图形码").font(.footnote).frame(width: 112, height: 40)
                    }
                }
                .disabled(model.busy || !model.validPhone || !model.configured)
            }

            HStack(spacing: 8) {
                TextField("短信验证码", text: Binding(
                    get: { model.smsCode },
                    set: { model.setSmsCode($0) }
                ))
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
                .textFieldStyle(.roundedBorder)
                .disabled(model.busy)
                Button(model.smsSeconds > 0 ? "\(model.smsSeconds)s 后重发" : "发送验证码") {
                    model.sendSms()
                }
                .font(.footnote)
                .frame(width: 112)
                .disabled(model.busy || !model.validPhone || model.captchaImage == nil
                          || model.graphCode.isEmpty || model.smsSeconds > 0)
            }

            Button {
                model.login()
            } label: {
                if model.busy {
                    ProgressView().frame(maxWidth: .infinity)
                } else {
                    Text("登录喝水账户").fontWeight(.semibold).frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(model.busy || !model.validPhone || model.smsCode.isEmpty || !model.configured)

            Text(model.configured ? "登录信息加密保存在本机（Keychain）"
                                  : "喝水服务暂未开放：需先在下方填写服务配置（API 网关与 CID）后即可登录")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .padding(18)
        .glassCard(cornerRadius: 24)
    }

    private var deviceCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: "cup.and.saucer.fill")
                    .font(.title2).foregroundStyle(.blue)
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.device?.name ?? "尚未绑定设备").font(.headline)
                    Text(deviceStatusText).font(.footnote).foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    model.refresh()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(model.busy)
                .accessibilityLabel("刷新设备")
            }
            Button {
                model.start()
            } label: {
                Text(model.startSeconds > 0 ? "已启动 · \(model.startSeconds)s" : "启动饮水设备")
                    .fontWeight(.semibold)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(model.device == nil || model.busy || model.startSeconds > 0)
            Text("启动后，在设备上选择水温并接水")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .padding(18)
        .glassCard(cornerRadius: 24)
    }

    private var deviceStatusText: String {
        if model.busy { return "正在更新设备…" }
        if model.refreshFailed { return "设备更新失败" }
        if model.device == nil { return "扫描饮水机二维码，添加第一台设备" }
        return "设备编号 \(model.device?.id ?? "")"
    }

    private var bindingCard: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                showScanner = true
            } label: {
                Label("扫码绑定", systemImage: "qrcode.viewfinder")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 10)
            }
            .disabled(model.busy)
            Divider()
            Button {
                showManualBind = true
            } label: {
                Label("手动输入设备编号", systemImage: "square.and.pencil")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 10)
            }
            .disabled(model.busy)
            if model.devices.count > 1 {
                Divider()
                Text("更换设备").font(.footnote).foregroundStyle(.secondary)
                    .padding(.top, 8)
                ForEach(model.devices) { device in
                    Button {
                        model.select(id: device.id)
                    } label: {
                        HStack {
                            Image(systemName: device.id == model.selectedId
                                  ? "largecircle.fill.circle" : "circle")
                                .foregroundStyle(.blue)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(device.name).foregroundStyle(.primary)
                                Text("设备编号 \(device.id)")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                        .padding(.vertical, 6)
                    }
                    .disabled(model.busy)
                }
            }
        }
        .padding(18)
        .glassCard(cornerRadius: 24)
    }

    private var configCard: some View {
        Button {
            showConfig = true
        } label: {
            HStack {
                Label("服务配置（API 网关 / CID）", systemImage: "gearshape")
                Spacer()
                Text(model.configured ? "已配置" : "未配置，需自行填写")
                    .font(.footnote).foregroundStyle(.secondary)
                Image(systemName: "chevron.right")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(16)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .glassCard(cornerRadius: 20, interactive: true)
    }

    private func messageCard(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: model.messageIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(model.messageIsError ? .orange : .green)
            Text(text).font(.footnote)
            Spacer()
            if model.loggedIn && (model.refreshFailed || model.messageIsError) {
                Button("重试") { model.refresh() }
                    .font(.footnote)
                    .disabled(model.busy)
            }
        }
        .padding(14)
        .glassCard(cornerRadius: 18)
    }
}

// MARK: - 配置入口（原项目 water.properties 未公开，需用户自行填写）

private struct WaterConfigView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var gateway = WaterConfig.load().gateway
    @State private var cid = WaterConfig.load().cid
    var onSaved: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("API 网关（https://…）", text: $gateway)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("API CID", text: $cid)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("慧生活798 服务配置")
                } footer: {
                    Text("对应原项目 water.properties 中的 API_GATEWAY 与 API_CID。原项目未公开这两项，需向应用维护者获取后自行填写；未填写前喝水登录不可用。配置只保存在本机。")
                }
            }
            .navigationTitle("服务配置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        WaterConfig(gateway: gateway, cid: cid).save()
                        onSaved()
                        dismiss()
                    }
                }
            }
        }
    }
}

// MARK: - 二维码扫描（AVFoundation）

private struct WaterQRScannerView: UIViewControllerRepresentable {
    var onCode: (String) -> Void

    func makeUIViewController(context: Context) -> WaterQRScannerViewController {
        let controller = WaterQRScannerViewController()
        controller.onCode = onCode
        return controller
    }

    func updateUIViewController(_ uiViewController: WaterQRScannerViewController, context: Context) {
        uiViewController.onCode = onCode
    }
}

private final class WaterQRScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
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
        if !session.isRunning, session.inputs.isEmpty == false {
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
        addHintLabel("扫描饮水设备二维码")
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
