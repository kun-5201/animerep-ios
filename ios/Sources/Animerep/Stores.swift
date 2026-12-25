import Foundation
import Security

/// Token 与登录账号存 Keychain（原版是明文存本地，本 App 改用 Keychain）。
/// 只存 token 与账号（账号供登录页预填），绝不存密码——
/// 旧版存过密码，启动/登录时 purgeLegacyPassword() 把它删掉。
enum TokenStore {
    private static let service = "com.kun5201.animerep"
    private static let tokenAccount = "x-token"
    private static let loginAccount = "login-account"
    private static let loginPassword = "login-password"

    // MARK: - 通用 Keychain 读写

    private static func save(_ value: String, account: String) {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        var attributes = query
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(attributes as CFDictionary, nil)
    }

    private static func load(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
            let data = result as? Data
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }

    // MARK: - Token / 账号

    static func saveToken(_ token: String) { save(token, account: tokenAccount) }
    static func loadToken() -> String? { load(account: tokenAccount) }
    static func deleteToken() { delete(account: tokenAccount) }

    /// 只存账号，不存密码（密码只在登录请求里用一次，用完即弃）。
    static func saveAccount(_ account: String) {
        save(account, account: loginAccount)
        delete(account: loginPassword)
    }

    static func loadAccount() -> String? {
        load(account: loginAccount)
    }

    /// 删掉旧版存进 Keychain 的明文密码（幂等，删不存在的也无妨）。
    static func purgeLegacyPassword() {
        delete(account: loginPassword)
    }

    static func clearAll() {
        delete(account: tokenAccount)
        delete(account: loginAccount)
        delete(account: loginPassword)
    }
}

/// 未登录时的本地观看历史（UserDefaults 存 JSON）。
enum LocalHistoryStore {
    private static let key = "animerep.local.history"
    private static let maxItems = 200

    static func load() -> [LocalHistoryItem] {
        guard let data = UserDefaults.standard.data(forKey: key),
            let items = try? JSONDecoder().decode([LocalHistoryItem].self, from: data)
        else { return [] }
        return items
    }

    static func save(_ item: LocalHistoryItem) {
        var items = load().filter { $0.historyKey != item.historyKey }
        items.insert(item, at: 0)
        if items.count > maxItems { items = Array(items.prefix(maxItems)) }
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    static func delete(vid: Int, part: String) {
        let items = load().filter { !($0.vid == vid && $0.part == part) }
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    /// 按条删（历史页左滑删除用）：影视的 vodId 可能是非数字字符串，
    /// 按 vid+part 删会误删同名集，改按整条的去重键删。
    static func delete(_ item: LocalHistoryItem) {
        let items = load().filter { $0.historyKey != item.historyKey }
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: key)
    }
}
