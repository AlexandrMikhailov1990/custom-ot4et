import Foundation
import Security

enum KeychainError: LocalizedError {
    case status(OSStatus)

    var errorDescription: String? {
        switch self {
        case .status(let code): return "Ошибка Keychain (код \(code))."
        }
    }
}

/// Безопасное хранение stream key и OAuth-токенов (5.3):
/// `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, ключи никогда
/// не пишутся в логи и не попадают в UserDefaults/backups.
struct KeychainService {
    static let shared = KeychainService()

    private let service = "com.djilivebridge.secrets"

    /// Сохранить секрет для account (обычно `destination.id.uuidString`
    /// либо `oauth:<platform>`).
    func save(_ value: String, account: String) throws {
        let data = Data(value.utf8)
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)

        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError.status(status) }
        AppLogger.shared.log("Ключ сохранён в Keychain (account: \(account))", category: "keychain")
    }

    func load(account: String) -> String? {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }

    /// Маскированное представление ключа для UI (последние 4 символа).
    static func masked(_ key: String) -> String {
        guard key.count > 4 else { return "••••" }
        return "••••••" + String(key.suffix(4))
    }
}
