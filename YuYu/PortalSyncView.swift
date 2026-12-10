import SwiftUI

/// 教务账号同步表单：账号密码仅存 iOS Keychain，同步逻辑见 PortalClient。
struct PortalSyncView: View {
    let onImported: ([Course]) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var account: String = PortalClient.savedCredentials()?.account ?? ""
    @State private var password: String = ""
    @State private var isSyncing = false
    @State private var errorText: String?

    var body: some View {
        NavigationStack {
            ZStack {
                GlassBackground()
                VStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("新余学院手机门户账号")
                            .font(.headline)
                        TextField("学号 / 账号", text: $account)
                            .textContentType(.username)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .padding(12)
                            .glassCard(cornerRadius: 14)
                        SecureField("密码", text: $password)
                            .textContentType(.password)
                            .padding(12)
                            .glassCard(cornerRadius: 14)
                        Text("账号密码仅保存在本机 iOS Keychain，用于登录学校门户同步课表，不上传任何服务器。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if let errorText {
                            Text(errorText)
                                .font(.subheadline)
                                .foregroundStyle(.red)
                        }
                    }
                    .padding(16)
                    .glassCard(cornerRadius: 22)

                    Button {
                        Task { await sync() }
                    } label: {
                        HStack {
                            if isSyncing { ProgressView().tint(.white) }
                            Text(isSyncing ? "同步中…" : "登录并同步课表")
                                .font(.headline)
                        }
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                        .background(Capsule().fill(Color.teal.gradient))
                    }
                    .buttonStyle(.plain)
                    .disabled(isSyncing || account.isEmpty || password.isEmpty)

                    Spacer()
                }
                .padding(16)
            }
            .navigationTitle("教务同步")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
    }

    private func sync() async {
        isSyncing = true
        errorText = nil
        PortalClient.saveCredentials(account: account, password: password)
        do {
            let courses = try await PortalClient().fetchCourses(account: account, password: password)
            onImported(courses)
        } catch {
            errorText = error.localizedDescription
        }
        isSyncing = false
    }
}
