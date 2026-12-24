// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import PaperlessSyncShared
import Security

/// Manages secure storage of credentials using the macOS Keychain.
///
/// An instance is scoped to one Keychain *service*. `standard` is the one the app uses;
/// `SettingsStore.keychainService` gives a test process a separate service, so no test can read,
/// overwrite, or delete a real credential.
struct KeychainManager: Sendable {

    /// The Keychain service every item this instance stores is filed under.
    let service: String

    /// The instance the app and the static entry points use.
    static let standard = KeychainManager(service: SettingsStore.keychainService)

    /// The keychain this instance is confined to; `nil` is the default search list.
    let target: KeychainTarget?

    init(service: String = SettingsStore.keychainService, target: KeychainTarget? = .ambient) {
        self.service = service
        self.target = target
    }

    /// Adds the keychain restriction (if any) to a query.
    private func scoped(_ query: [String: Any], adding: Bool = false) -> [String: Any] {
        guard let target else { return query }
        return query.merging(adding ? target.addAttributes : target.searchAttributes) { _, new in new }
    }

    /// Accessible after the first unlock, so background sync runs without prompting, and
    /// `ThisDeviceOnly` so the item is never eligible for iCloud Keychain sync or for restore
    /// onto a different machine from a backup.
    ///
    /// The non-`ThisDeviceOnly` variant made the Paperless token a thing that could leave this
    /// Mac inside an ordinary Time Machine or migration-assistant restore, landing in a Keychain
    /// on hardware that was never meant to hold it. Nothing about this app is portable — the
    /// queue database, watch-folder bookmarks, and LaunchAgent are all machine-local — so there
    /// is no case where the credential should travel.
    ///
    /// Changing this constant does not rewrite items already in the Keychain: `save` passes it
    /// on add, and existing items keep the class they were created with until next written.
    private nonisolated(unsafe) static let accessibility = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

    enum KeychainError: Error, LocalizedError {
        case unexpectedStatus(OSStatus)
        case invalidData

        var errorDescription: String? {
            switch self {
            case .unexpectedStatus(let status): return "Keychain error: \(status)"
            case .invalidData: return "Keychain item data is invalid"
            }
        }
    }

    /// Saves a string value to the Keychain under the given account key.
    func save(key: String, value: String) throws {
        guard !value.isEmpty else {
            // Treat saving empty string as deletion
            guard delete(key: key) else { throw KeychainError.unexpectedStatus(errSecIO) }
            return
        }

        guard let data = value.data(using: .utf8) else {
            throw KeychainError.invalidData
        }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]

        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: Self.accessibility
        ]

        let updateStatus = SecItemUpdate(scoped(query) as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }

        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = Self.accessibility
            let addStatus = SecItemAdd(scoped(addQuery, adding: true) as CFDictionary, nil)
            if addStatus == errSecSuccess {
                return
            }

            // Another writer raced us between the update-miss above and this add: it inserted the
            // item first, so the item that "wasn't found" a moment ago now exists. Retrying the
            // update (once) makes `save` correct under concurrent callers instead of surfacing a
            // spurious errSecDuplicateItem for what is, from the caller's point of view, a
            // perfectly normal write.
            if addStatus == errSecDuplicateItem {
                let retryStatus = SecItemUpdate(scoped(query) as CFDictionary, attributes as CFDictionary)
                guard retryStatus == errSecSuccess else {
                    Logger.error("Keychain save retry failed for key '\(key)' with status \(retryStatus)", log: .secureStorage)
                    throw KeychainError.unexpectedStatus(retryStatus)
                }
                return
            }

            Logger.error("Keychain save failed for key '\(key)' with status \(addStatus)", log: .secureStorage)
            throw KeychainError.unexpectedStatus(addStatus)
        }

        Logger.error("Keychain update failed for key '\(key)' with status \(updateStatus)", log: .secureStorage)
        throw KeychainError.unexpectedStatus(updateStatus)
    }

    /// The outcome of a Keychain read, distinguishing "nothing was ever stored here" from
    /// "storage itself failed" (ACL/interaction/corruption at the Security-framework level).
    ///
    /// `read(key:)` collapses both into `nil`, which is safe for most callers but dangerous for
    /// `ConnectionSettings.loadVault`: it treats "not found" as license to fall back to the
    /// pre-vault legacy storage and then force a fresh save, and that fallback silently wipes a
    /// vault whose blob merely failed to *decode* — it was found, just corrupt.
    enum ReadOutcome {
        case found(String)
        case notFound
        case failure(OSStatus)
    }

    /// Reads a string value from the Keychain for the given account key, distinguishing a
    /// genuinely absent item from a read failure. See `ReadOutcome`.
    func readOutcome(key: String) -> ReadOutcome {
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(scoped(baseQuery) as CFDictionary, &result)

        switch status {
        case errSecSuccess:
            if let string = decodeResult(result) {
                return .found(string)
            }
            // The item exists but its bytes are not valid UTF-8 — a storage-level failure, not
            // an absence.
            Logger.error("Keychain item for key '\(key)' is not valid UTF-8", log: .secureStorage)
            return .failure(errSecDecode)
        case errSecItemNotFound:
            return .notFound
        default:
            Logger.error("Keychain read failed for key '\(key)' with status \(status)", log: .secureStorage)
            return .failure(status)
        }
    }

    /// Reads a string value from the Keychain for the given account key.
    func read(key: String) -> String? {
        if case .found(let value) = readOutcome(key: key) {
            return value
        }
        return nil
    }

    private func decodeResult(_ result: AnyObject?) -> String? {
        guard let data = result as? Data,
              let string = String(data: data, encoding: .utf8) else {
            return nil
        }
        return string
    }

    /// Deletes a value from the Keychain; returns false (and logs the status) on any failure other than "not found".
    @discardableResult
    func delete(key: String) -> Bool {
        let deleteQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]
        let status = SecItemDelete(scoped(deleteQuery) as CFDictionary)
        if status == errSecSuccess || status == errSecItemNotFound { return true }
        Logger.error("Keychain delete failed for key '\(key)' with status \(status)", log: .secureStorage)
        return false
    }
}
