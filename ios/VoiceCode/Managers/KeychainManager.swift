// KeychainManager.swift
// Secure API key storage using iOS Keychain

import Foundation
import Security

enum KeychainError: Error, Equatable {
    case duplicateItem
    case itemNotFound
    case unexpectedStatus(OSStatus)
    case invalidData

    var localizedDescription: String {
        switch self {
        case .duplicateItem:
            return "Item already exists in Keychain"
        case .itemNotFound:
            return "Item not found in Keychain"
        case .unexpectedStatus(let status):
            return "Keychain error: \(status)"
        case .invalidData:
            return "Invalid data format"
        }
    }
}

/// Manages secure storage of API keys in the iOS Keychain
/// with support for sharing between app and Share Extension via access group.
class KeychainManager {
    static let shared = KeychainManager()

    /// The service the app's real key is stored under. The Share Extension reads
    /// the same item.
    static let productionService = "dev.910labs.voice-code"
    /// The service used while this process is hosting unit tests.
    static let unitTestService = "dev.910labs.voice-code.unit-tests"

    /// The service for a process: the real one, except in the unit-test host.
    ///
    /// The Mac unit tests run inside the app, with the app's own keychain access.
    /// Many of them save a made-up key and delete "the API key", and with one
    /// service name that was the real key: after a test run on the Mac the app is
    /// used on, the app could no longer authenticate ("No API key available")
    /// until the key was entered again. Tests now work on an item of their own.
    static func serviceName(hostingUnitTests: Bool) -> String {
        hostingUnitTests ? unitTestService : productionService
    }

    let service = KeychainManager.serviceName(
        hostingUnitTests: TestingEnvironment.isHostingUnitTests || TestingEnvironment.isUnitTesting)
    private let account = "api-key"

    /// Access group for sharing keychain items with app extensions.
    /// This allows the Share Extension to access the same API key.
    /// Format: $(AppIdentifierPrefix)dev.910labs.voice-code
    /// The AppIdentifierPrefix is automatically added by iOS when using keychain-access-groups.
    /// Since the entitlements specify the full access group, we set this to nil to let iOS
    /// use the first group from the keychain-access-groups entitlement automatically.
    ///
    /// Note: When both main app and extension share the same keychain-access-groups entitlement,
    /// items stored without an explicit access group are accessible to both.
    private let accessGroup: String? = nil

    private init() {}

    // MARK: - API Key Validation

    /// Validate API key format before saving.
    /// Key must start with "untethered-", be exactly 43 characters,
    /// and contain only lowercase hex characters after the prefix.
    func isValidAPIKeyFormat(_ key: String) -> Bool {
        // Must start with "untethered-" prefix
        guard key.hasPrefix("untethered-") else {
            return false
        }

        // Must be exactly 43 characters (11 prefix + 32 hex)
        guard key.count == 43 else {
            return false
        }

        // Characters after prefix must be lowercase hex (0-9, a-f)
        let hexPart = key.dropFirst(11)  // Remove "untethered-" prefix
        let hexCharacterSet = CharacterSet(charactersIn: "0123456789abcdef")
        return hexPart.unicodeScalars.allSatisfy { hexCharacterSet.contains($0) }
    }

    /// Why a key was rejected, for the log, without any of the key itself: its
    /// length, whether each rule passed, and whether it has spaces or line breaks
    /// around it (a pasted key is not trimmed before it is checked).
    static func describeRejectedAPIKey(_ key: String) -> String {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let hex = CharacterSet(charactersIn: "0123456789abcdef")
        let body = key.hasPrefix("untethered-") ? String(key.dropFirst(11)) : key
        let nonHex = body.unicodeScalars.filter { !hex.contains($0) }.count
        return "length=\(key.count) (want 43), prefix 'untethered-'=\(key.hasPrefix("untethered-")), "
            + "old prefix 'voice-code-'=\(trimmed.hasPrefix("voice-code-")), "
            + "characters that are not lowercase hex after the prefix=\(nonHex), "
            + "surrounding whitespace=\(trimmed.count != key.count), "
            + "valid once trimmed=\(KeychainManager.shared.isValidAPIKeyFormat(trimmed))"
    }

    // MARK: - Keychain Operations

    /// Save API key to Keychain
    /// - Parameter key: The API key to save
    /// - Throws: KeychainError if save fails
    func saveAPIKey(_ key: String) throws {
        guard let data = key.data(using: .utf8) else {
            throw KeychainError.invalidData
        }

        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]

        if let accessGroup = accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }

        // Try to add, if exists then update
        var status = SecItemAdd(query as CFDictionary, nil)

        if status == errSecDuplicateItem {
            // Item exists, update it
            var searchQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account
            ]

            if let accessGroup = accessGroup {
                searchQuery[kSecAttrAccessGroup as String] = accessGroup
            }

            let updateAttributes: [String: Any] = [
                kSecValueData as String: data
            ]

            status = SecItemUpdate(searchQuery as CFDictionary, updateAttributes as CFDictionary)
        }

        guard status == errSecSuccess else {
            throw KeychainError.unexpectedStatus(status)
        }
    }

    /// Retrieve API key from Keychain
    /// - Returns: The API key if found, nil otherwise
    func retrieveAPIKey() -> String? {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        if let accessGroup = accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        guard status == errSecSuccess,
              let data = result as? Data,
              let key = String(data: data, encoding: .utf8) else {
            return nil
        }

        return key
    }

    /// Delete API key from Keychain
    /// - Throws: KeychainError if delete fails (except for itemNotFound which is ignored)
    func deleteAPIKey() throws {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]

        if let accessGroup = accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }

        let status = SecItemDelete(query as CFDictionary)

        // Success or item not found are both acceptable
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.unexpectedStatus(status)
        }
    }

    /// Check if API key exists in Keychain
    /// - Returns: true if key exists, false otherwise
    func hasAPIKey() -> Bool {
        return retrieveAPIKey() != nil
    }
}
