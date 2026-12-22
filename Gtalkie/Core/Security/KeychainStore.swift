import Foundation
import Security

enum KeychainStore {
    private static let service = "com.gtalkie.app.secrets"
    private static let apiKeyAccount = "gemini_api_key"
    private static let openRouterKeyAccount = "openrouter_api_key"

    static func saveAPIKey(_ key: String) -> Bool {
        saveSecret(key, account: apiKeyAccount)
    }

    static func loadAPIKey() -> String? {
        loadSecret(account: apiKeyAccount)
    }

    static func hasAPIKey() -> Bool {
        loadAPIKey() != nil
    }

    static func saveOpenRouterAPIKey(_ key: String) -> Bool {
        saveSecret(key, account: openRouterKeyAccount)
    }

    static func loadOpenRouterAPIKey() -> String? {
        loadSecret(account: openRouterKeyAccount)
    }

    static func hasOpenRouterAPIKey() -> Bool {
        loadOpenRouterAPIKey() != nil
    }

    private static func saveSecret(_ key: String, account: String) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = trimmed.data(using: .utf8) else { return false }

        let deleteQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(deleteQuery as CFDictionary)

        if trimmed.isEmpty {
            return true
        }

        let addQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
    }

    private static func loadSecret(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        let key = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (key?.isEmpty == false) ? key : nil
    }
}
