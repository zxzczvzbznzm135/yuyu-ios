import SwiftUI
import UIKit
import WebKit

// 校园快递页：取件列表 + 身份码入口 + 粘贴解析 + 手动添加。
// 对照原 ui/parcel/ParcelScreen.kt 与 IdentityCodeSheet.kt 的功能面，
// 网页 URL 与原项目一致（见 ParcelModels.IdentityPlatform）。
// iOS 差异：无通知监听/短信读取/后台自动同步，包裹靠粘贴取件短信解析
// 或手动添加入库；电商登录只在 WKWebView 内完成，不保存任何账号凭据。

struct ParcelView: View {
    @StateObject private var store = ParcelStore()
    @State private var webTarget: ParcelWebTarget?
    @State private var showingPaste = false
    @State private var showingManualAdd = false

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                header
                identityCard
                differenceNote
                if store.records.isEmpty {
                    emptyCard
                } else {
                    parcelSection(title: "待取件", records: store.pendingPickup)
                    parcelSection(title: "运输中", records: store.inTransit)
                    parcelSection(title: "已取件", records: store.pickedUp)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 24)
        }
        .sheet(item: $webTarget) { target in
            ParcelWebSheet(target: target)
        }
        .sheet(isPresented: $showingPaste) {
            PasteParseSheet(store: store)
        }
        .sheet(isPresented: $showingManualAdd) {
            ManualAddSheet(store: store)
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text("校园快递")
                .font(.title2.bold())
                Text("待取 \(store.pendingPickup.count) 件 · 运输中 \(store.inTransit.count) 件")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            }
            Spacer()
            Menu {
                Button {
                    showingPaste = true
                } label: {
                    Label("粘贴取件短信解析", systemImage: "doc.on.clipboard")
                }
                Button {
                    showingManualAdd = true
                } label: {
                    Label("手动添加包裹", systemImage: "plus")
                }
                if !store.pickedUp.isEmpty {
                    Divider()
                    Button(role: .destructive) {
                        store.clearPickedUp()
                    } label: {
                        Label("清空已取件", systemImage: "trash")
                    }
                }
            } label: {
                Image(systemName: "plus")
                .font(.headline)
                .frame(width: 36, height: 36)
                .glassCard(cornerRadius: 18, interactive: true)
            }
        }
    }

    /// 身份码入口：菜鸟 / 拼多多 / 淘宝 / 京东网页（登录在网页内完成）。
    private var identityCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("身份码 / 取件码", systemImage: "qrcode")
            .font(.headline)
            LazyVGrid(
                columns: [GridItem(.flexible()), GridItem(.flexible())],
                spacing: 10
            ) {
                ForEach(IdentityPlatform.allCases) { platform in
                    Button {
                        webTarget = ParcelWebTarget(
                            title: platform.label,
                            url: platform.identityURL
                        )
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: platform.systemImage)
                            Text(platform.shortLabel)
                            .font(.subheadline.weight(.semibold))
                            Spacer()
                            Image(systemName: "chevron.right")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 12)
                        .glassCard(cornerRadius: 14, interactive: true)
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button {
                            webTarget = ParcelWebTarget(
                                title: "\(platform.shortLabel)待取包裹",
                                url: platform.packagesURL
                            )
                        } label: {
                            Label("待取包裹", systemImage: "shippingbox")
                        }
                        Button {
                            webTarget = ParcelWebTarget(
                                title: "\(platform.shortLabel)登录",
                                url: platform.loginURL
                            )
                        } label: {
                            Label("登录页", systemImage: "person.crop.circle")
                        }
                    }
                }
            }
            Text("长按可打开待取包裹 / 登录页。登录状态保存在网页内，本应用不保存账号密码。")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard()
    }

    private var differenceNote: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "info.circle")
            .foregroundStyle(.secondary)
            Text("iOS 无通知监听，无法像 Android 版自动收集取件通知。请把取件短信复制后用「粘贴解析」入库，或手动添加。")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(cornerRadius: 14)
    }

    private var emptyCard: some View {
        VStack(spacing: 8) {
            Image(systemName: "shippingbox")
            .font(.largeTitle)
            .foregroundStyle(.secondary)
            Text("暂无包裹")
            .font(.headline)
            Text("粘贴一条取件短信，或手动添加第一个包裹。")
            .font(.subheadline)
            .foregroundStyle(.secondary)
            HStack(spacing: 10) {
                Button("粘贴解析") { showingPaste = true }
                .buttonStyle(.borderedProminent)
                Button("手动添加") { showingManualAdd = true }
                .buttonStyle(.bordered)
            }
            .padding(.top, 4)
        }
        .padding(20)
        .frame(maxWidth: .infinity)
        .glassCard()
    }

    @ViewBuilder
    private func parcelSection(title: String, records: [ParcelRecord]) -> some View {
        if !records.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text(title)
                .font(.headline)
                ForEach(records) { record in
                    ParcelRow(
                        record: record,
                        onTogglePickedUp: {
                            if record.status == .pickedUp {
                                store.unmarkPickedUp(record)
                            } else {
                                store.markPickedUp(record)
                            }
                        },
                        onDelete: { store.delete(record) }
                    )
                }
            }
        }
    }
}

private struct ParcelRow: View {
    let record: ParcelRecord
    let onTogglePickedUp: () -> Void
    let onDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(record.displayTitle)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                Spacer()
                Text(record.status.label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(statusColor)
            }
            if let pickupCode = record.pickupCode {
                HStack(spacing: 8) {
                    Text(pickupCode)
                    .font(.title3.bold().monospaced())
                    Button {
                        UIPasteboard.general.string = pickupCode
                    } label: {
                        Image(systemName: "doc.on.doc")
                        .font(.caption)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    if let station = record.station {
                        Text(station)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    }
                }
            } else if let station = record.station {
                Text(station)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            }
            detailLine
            HStack(spacing: 10) {
                Button(record.status == .pickedUp ? "撤销已取" : "标记已取") {
                    onTogglePickedUp()
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.bordered)
                Button(role: .destructive) {
                    onDelete()
                } label: {
                    Text("删除")
                    .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                Spacer()
                Text(record.updatedAt, style: .date)
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(cornerRadius: 16)
        .opacity(record.status == .pickedUp ? 0.65 : 1)
    }

    @ViewBuilder
    private var detailLine: some View {
        let parts: [String] = [
            record.carrier,
            record.trackingTail.map { "尾号\($0)" },
            record.etaText,
            record.deliveryStage?.label,
        ].compactMap { $0 }
        if !parts.isEmpty {
            Text(parts.joined(separator: " · "))
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        if let trace = record.latestTrace, record.pickupCode == nil {
            Text(trace)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(2)
        }
    }

    private var statusColor: Color {
        switch record.status {
        case .pendingPickup: return .orange
        case .inTransit: return .blue
        case .pickedUp: return .green
        }
    }
}

// MARK: - 粘贴解析

private struct PasteParseSheet: View {
    @ObservedObject var store: ParcelStore
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var parseFailed = false

    private var parsed: ParsedParcel? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return ParcelParser.parse(text: trimmed)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextEditor(text: $text)
                    .frame(minHeight: 120)
                    Button {
                        if let clipboard = UIPasteboard.general.string {
                            text = clipboard
                            parseFailed = false
                        }
                    } label: {
                        Label("从剪贴板粘贴", systemImage: "doc.on.clipboard")
                    }
                } header: {
                    Text("取件短信 / 通知文本")
                } footer: {
                    Text("iOS 无通知监听：把菜鸟、丰巢等取件短信复制到这里，解析规则与 Android 版一致（验证码、账单类文本会被拦截）。")
                }

                if let parsed {
                    Section("解析结果") {
                        if let code = parsed.pickupCode {
                            LabeledContent("取件码", value: code)
                        }
                        if let station = parsed.station {
                            LabeledContent("驿站", value: station)
                        }
                        if let carrier = parsed.carrier {
                            LabeledContent("快递公司", value: carrier)
                        }
                        if let trackingNo = parsed.trackingNo {
                            LabeledContent("运单号", value: trackingNo)
                        } else if let tail = parsed.trackingTail {
                            LabeledContent("运单尾号", value: tail)
                        }
                        LabeledContent("状态", value: parsed.status.label)
                    }
                } else if parseFailed {
                    Section {
                        Text("未能解析出取件码或运单号，请确认文本包含驿站与取件码，或改用手动添加。")
                        .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("粘贴解析")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        if let parsed {
                            store.addParsed(parsed)
                            dismiss()
                        } else {
                            parseFailed = true
                        }
                    }
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}

// MARK: - 手动添加

private struct ManualAddSheet: View {
    @ObservedObject var store: ParcelStore
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var pickupCode = ""
    @State private var station = ""
    @State private var trackingNo = ""
    @State private var carrier = ""

    private var canSave: Bool {
        !pickupCode.trimmingCharacters(in: .whitespaces).isEmpty
        || !trackingNo.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("取件信息") {
                    TextField("取件码（如 12-3-4567）", text: $pickupCode)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    TextField("驿站（如 南区菜鸟驿站）", text: $station)
                }
                Section("包裹信息（可选）") {
                    TextField("备注 / 商品名", text: $title)
                    TextField("运单号", text: $trackingNo)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    TextField("快递公司（如 圆通速递）", text: $carrier)
                }
            }
            .navigationTitle("手动添加包裹")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        store.addManual(
                            title: nilIfEmpty(title),
                            pickupCode: nilIfEmpty(pickupCode),
                            station: nilIfEmpty(station),
                            trackingNo: nilIfEmpty(trackingNo),
                            carrier: nilIfEmpty(carrier)
                        )
                        dismiss()
                    }
                    .disabled(!canSave)
                }
            }
        }
    }

    private func nilIfEmpty(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : trimmed
    }
}

// MARK: - 身份码网页

struct ParcelWebTarget: Identifiable {
    let id = UUID()
    let title: String
    let url: URL
}

private struct ParcelWebSheet: View {
    let target: ParcelWebTarget
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ParcelWebView(url: target.url)
            .ignoresSafeArea(edges: .bottom)
            .navigationTitle(target.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}

/// 电商/身份码网页容器：使用系统默认 WebsiteDataStore 持久化登录态，
/// 与原 Android 版 WebView 会话方式对应；不抓取 Cookie、不保存凭据。
struct ParcelWebView: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.allowsBackForwardNavigationGestures = true
        // 移动端 UA，避免部分电商页按桌面端渲染（原项目用移动 Chrome UA）。
        webView.customUserAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) "
        + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        if webView.url == nil {
            webView.load(URLRequest(url: url))
        }
    }
}
