import Foundation
import Security

/// Generic-password Keychain wrapper shared by macOS and iOS.
/// Keeps exact existing service/account/accessibility attributes so saved keys
/// survive upgrades with zero prompts or migration.
public struct KeychainStore: Sendable {
    public enum KeychainError: LocalizedError, Equatable, Sendable {
        case encodingFailed
        case saveFailed(OSStatus)

        public var errorDescription: String? {
            switch self {
            case .encodingFailed:
                return "Failed to encode value"
            case .saveFailed(let status):
                return "Keychain save failed: \(status)"
            }
        }
    }

    public enum Accessibility: Sendable {
        case whenUnlocked
        case afterFirstUnlockThisDeviceOnly

        var cfValue: CFString {
            switch self {
            case .whenUnlocked:
                return kSecAttrAccessibleWhenUnlocked
            case .afterFirstUnlockThisDeviceOnly:
                return kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            }
        }
    }

    public let service: String
    public let accessibility: Accessibility

    public init(service: String, accessibility: Accessibility) {
        self.service = service
        self.accessibility = accessibility
    }

    public func load(account: String) -> String? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func save(_ value: String, account: String) throws {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = trimmed.data(using: .utf8) else {
            throw KeychainError.encodingFailed
        }

        let base = baseQuery(account: account)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: accessibility.cfValue,
        ]

        let updateStatus = SecItemUpdate(base as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess { return }
        guard updateStatus == errSecItemNotFound else {
            throw KeychainError.saveFailed(updateStatus)
        }

        var addQuery = base
        for (key, val) in attributes { addQuery[key] = val }
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw KeychainError.saveFailed(addStatus)
        }
    }

    public func delete(account: String) {
        _ = SecItemDelete(baseQuery(account: account) as CFDictionary)
    }

    private func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }
}
