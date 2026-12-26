import Foundation
import Security
import ShelfCore

/// macOS Keychain implementation of `SecretStoring`.
/// Stores secrets exclusively as generic passwords under `SecretStoreAccount.serviceName`
/// and never writes values to `UserDefaults`, SQLite, or logs.
final class MacKeychainStore: SecretStoring, Sendable {
    init() {}

    func readSecret(for account: SecretStoreAccount) throws -> String? {
        var query = baseQuery(for: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw SecretStoreError.readFailed(Self.describeStatus(status))
        }
        guard let data = result as? Data,
              let value = String(data: data, encoding: .utf8) else {
            throw SecretStoreError.readFailed("Keychain item could not be decoded as UTF-8.")
        }

        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    func saveSecret(_ value: String, for account: SecretStoreAccount) throws {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            try deleteSecret(for: account)
            return
        }

        let encoded = Data(trimmed.utf8)
        let query = baseQuery(for: account)
        let attributesToUpdate: [String: Any] = [
            kSecValueData as String: encoded
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributesToUpdate as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus != errSecItemNotFound {
            throw SecretStoreError.writeFailed(Self.describeStatus(updateStatus))
        }

        var addQuery = query
        addQuery[kSecValueData as String] = encoded
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked

        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw SecretStoreError.writeFailed(Self.describeStatus(addStatus))
        }
    }

    func deleteSecret(for account: SecretStoreAccount) throws {
        let status = SecItemDelete(baseQuery(for: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw SecretStoreError.deleteFailed(Self.describeStatus(status))
        }
    }

    private func baseQuery(for account: SecretStoreAccount) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: SecretStoreAccount.serviceName,
            kSecAttrAccount as String: account.rawValue
        ]
    }

    private static func describeStatus(_ status: OSStatus) -> String {
        if let message = SecCopyErrorMessageString(status, nil) as String? {
            return "\(message) (OSStatus \(status))"
        }
        return "OSStatus \(status)"
    }
}
