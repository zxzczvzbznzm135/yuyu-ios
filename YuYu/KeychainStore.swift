import Foundation
import Security

/// iOS Keychain 通用读写删（SecItem）。
///
/// 账号、密码、会话 Cookie 只存这里，不落 UserDefaults / 明文文件。
/// 对应 Android 原版 data/local/Crypto.kt + 各 Store 的加密凭据存储，
/// iOS 上改用系统 Keychain（kSecClassGenericPassword）。
enum KeychainStore {
    /// Keychain service 名；与 BGTask 标识符同前缀（见 BackgroundRefresh.swift）。
    static let service = "com.rayadas.yuyu"

    /// 常用键名，避免各模块拼写不一致。凭据按模块隔离（原版 XuexitongStore 注释同理）。
    enum Key {
        static let portalAccount = "portal.account"
        static let portalPassword = "portal.password"
        static let xuexitongAccount = "xuexitong.account"
        static let xuexitongPassword = "xuexitong.password"
        /// 学习通会话 Cookie 的 JSON 转储（原版 XuexitongCookieJar.dump() 等价物）。
        static let xuexitongCookies = "xuexitong.cookies"
    }

    @discardableResult
    static func save(_ value: String, for key: String) -> Bool {
        save(Data(value.utf8), for: key)
    }

    @discardableResult
    static func save(_ data: Data, for key: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            // 设备解锁后可读；后台刷新（BGAppRefreshTask）在锁屏时也要读凭据重登，
            // 故不用 WhenUnlocked，改用 AfterFirstUnlock。
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        var addQuery = query
        for (k, v) in attributes { addQuery[k] = v }
        return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
    }

    static func loadData(for key: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }

    static func load(for key: String) -> String? {
        guard let data = loadData(for: key) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func delete(for key: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}
