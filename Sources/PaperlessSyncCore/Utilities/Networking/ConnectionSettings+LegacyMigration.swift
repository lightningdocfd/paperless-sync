// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import PaperlessSyncShared

/// The pre-vault-consolidation Keychain/UserDefaults migration path for `ConnectionSettings`,
/// split out of the main file to keep it under SwiftLint's file/type-length limits.
extension ConnectionSettings {

    /// The vault as loaded, plus whether anything had to be migrated into it on the way.
    struct LoadedVault {
        let vault: ConnectionVault
        /// True when values were adopted from the legacy per-item Keychain entries or from
        /// `UserDefaults`, meaning the vault must be written back and the old copies deleted.
        let needsMigration: Bool
        /// True when the stored vault could not be read/decoded and this session is running on an
        /// empty in-memory placeholder instead (see `recoverFromUndecodableVault`/
        /// `recoverFromKeychainReadFailure`). `ConnectionSettings.saveVault()` refuses to write
        /// while this is set: without it, the *very next* settings edit — any of them, since every
        /// `didSet` calls `saveVault()` — would silently persist that empty placeholder over the
        /// real stored vault, even though the corrupt/failed read might have been transient.
        var loadFailed: Bool = false
    }

    /// Reads the consolidated Keychain vault, falling back to the pre-vault storage layout.
    ///
    /// The fallback is the dangerous path: it runs whenever the vault is genuinely absent, and the
    /// legacy branch reads individual Keychain items that a completed migration already deleted.
    /// That is why `ConnectionVault` decodes key by key — a vault written by an older build has
    /// fewer keys, and synthesized decoding would throw, land here, and wipe the credentials.
    ///
    /// A vault that is *present but undecodable* (corrupt) or a Keychain read that fails outright
    /// are deliberately not routed through that fallback — see `recoverFromUndecodableVault` and
    /// `recoverFromKeychainReadFailure`.
    static func loadVault(keychain: KeychainManager, defaults: UserDefaults) -> LoadedVault {
        var vault = ConnectionVault()
        var needsMigration = false

        switch keychain.readOutcome(key: SecureKeys.connectionVault) {
        case .found(let vaultJson):
            if let decoded = decodeVault(vaultJson) {
                vault = decoded
            } else {
                return recoverFromUndecodableVault(vaultJson, keychain: keychain)
            }
        case .notFound:
            switch adoptLegacyKeychainItems(into: &vault, keychain: keychain) {
            case .readFailed: return recoverFromKeychainReadFailure()
            case .adopted: needsMigration = true
            case .nothingFound: needsMigration = false
            }
        case .failure:
            return recoverFromKeychainReadFailure()
        }

        return applyLegacyMigrationGates(to: vault, needsMigration: needsMigration, defaults: defaults)
    }

    private static func decodeVault(_ json: String) -> ConnectionVault? {
        guard let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(ConnectionVault.self, from: data)
    }

    /// The blob exists but won't decode. Falling through to legacy adoption would save an empty
    /// vault over a possibly recoverable one, so this preserves the raw blob for manual recovery,
    /// leaves the stored vault and legacy items untouched, and runs with an empty in-memory vault.
    private static func recoverFromUndecodableVault(_ vaultJson: String, keychain: KeychainManager) -> LoadedVault {
        backUpCorruptVault(vaultJson, keychain: keychain)
        Logger.error(
            "ConnectionSettings: stored vault failed to decode; left untouched in the "
                + "Keychain and backed up under '\(SecureKeys.connectionVaultCorruptBackup)'",
            log: .secureStorage
        )
        var vault = ConnectionVault()
        if vault.paperlessURL.isEmpty { vault.paperlessURL = defaultPaperlessURL }
        return LoadedVault(vault: vault, needsMigration: false, loadFailed: true)
    }

    /// A real Keychain-level failure (not "never stored"). Treat like the corrupt case: don't
    /// adopt legacy storage (which could look empty for the wrong reason) and don't force a save
    /// that would overwrite whatever is actually stored.
    private static func recoverFromKeychainReadFailure() -> LoadedVault {
        Logger.error(
            "ConnectionSettings: Keychain read for the vault failed (not simply absent); "
                + "leaving all storage untouched for this session",
            log: .secureStorage
        )
        var vault = ConnectionVault()
        if vault.paperlessURL.isEmpty { vault.paperlessURL = defaultPaperlessURL }
        return LoadedVault(vault: vault, needsMigration: false, loadFailed: true)
    }

    /// Applies the header-safety filter and the legacy-`UserDefaults`/schema-version migration
    /// gates to a vault that was either freshly decoded or freshly adopted from legacy storage.
    private static func applyLegacyMigrationGates(
        to vault: ConnectionVault,
        needsMigration: Bool,
        defaults: UserDefaults
    ) -> LoadedVault {
        var vault = vault
        var needsMigration = needsMigration
        vault.primaryHeaders = vault.primaryHeaders.filter { isSafeCustomHeader(key: $0.key, value: $0.value) }
        vault.secondaryHeaders = vault.secondaryHeaders.filter { isSafeCustomHeader(key: $0.key, value: $0.value) }

        if vault.schemaVersion < legacyAdoptionSchemaVersion {
            if adoptLegacyDefaults(into: &vault, defaults: defaults) { needsMigration = true }
            if adoptLegacyCredentialDefaults(into: &vault, defaults: defaults) { needsMigration = true }
        } else if hasLegacyDefaults(defaults) {
            // Residue, or a key someone re-introduced after the migration. Either way the vault is
            // the authority and this is deleted unread — the whole point of the version gate.
            needsMigration = true
        }

        if vault.schemaVersion != currentVaultSchemaVersion {
            vault.schemaVersion = currentVaultSchemaVersion
            needsMigration = true
        }

        if vault.paperlessURL.isEmpty { vault.paperlessURL = defaultPaperlessURL }
        return LoadedVault(vault: vault, needsMigration: needsMigration)
    }

    /// Copies an undecodable vault blob to `connectionVaultCorruptBackup`, but only if that slot
    /// is empty — a second corruption event must not overwrite the first backup, since either one
    /// might be what a human ends up needing to recover from.
    static func backUpCorruptVault(_ vaultJson: String, keychain: KeychainManager) {
        guard keychain.read(key: SecureKeys.connectionVaultCorruptBackup) == nil else { return }
        do {
            try keychain.save(key: SecureKeys.connectionVaultCorruptBackup, value: vaultJson)
        } catch {
            Logger.error("ConnectionSettings: failed to back up corrupt vault blob: \(error)", log: .secureStorage)
        }
    }

    /// Pulls credentials and headers out of the pre-vault Keychain entries.
    /// `.adopted` means a critical item existed (a migration really happened); `.readFailed` means
    /// an item could not be read and the caller aborts without wiping anything.
    enum LegacyAdoption { case adopted, nothingFound, readFailed }

    /// A read failure aborts the migration only for the three credential items; header items are skipped.
    static func legacyReadFailureAborts(key: String) -> Bool {
        key == SecureKeys.username || key == SecureKeys.password || key == SecureKeys.apiToken
    }

    static func adoptLegacyKeychainItems(
        into vault: inout ConnectionVault,
        keychain: KeychainManager
    ) -> LegacyAdoption {
        var values: [String: String] = [:]
        let keys = [
            SecureKeys.username, SecureKeys.password, SecureKeys.apiToken,
            SecureKeys.secondaryHeaders, SecureKeys.primaryHeaders
        ]
        for key in keys {
            switch keychain.readOutcome(key: key) {
            case .found(let value): values[key] = value
            case .notFound: break
            case .failure(let status):
                if legacyReadFailureAborts(key: key) { return .readFailed }
                Logger.error("Skipping unreadable legacy header item (status \(status))")
            }
        }

        let legacyUser = values[SecureKeys.username]
        let legacyPass = values[SecureKeys.password]
        let legacyToken = values[SecureKeys.apiToken]

        vault.username = legacyUser ?? ""
        vault.password = legacyPass ?? ""
        vault.apiToken = legacyToken ?? ""

        if let hJson = values[SecureKeys.secondaryHeaders], let data = hJson.data(using: .utf8) {
            vault.secondaryHeaders = (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
        }
        if let hJson = values[SecureKeys.primaryHeaders], let data = hJson.data(using: .utf8) {
            vault.primaryHeaders = (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
        }

        let adoptedAnything = legacyUser != nil || legacyPass != nil || legacyToken != nil
            || !vault.secondaryHeaders.isEmpty || !vault.primaryHeaders.isEmpty
        return adoptedAnything ? .adopted : .nothingFound
    }

    /// True when any legacy `UserDefaults` key is present, whatever its value.
    static func hasLegacyDefaults(_ defaults: UserDefaults) -> Bool {
        (LegacyDefaultsKeys.all + LegacyCredentialDefaultsKeys.all)
            .contains { defaults.object(forKey: $0) != nil }
    }

    /// Adopts anything still sitting in `UserDefaults`, which the caller then deletes.
    ///
    /// A value already in the vault wins: the vault is the authority once migrated, and a stale
    /// `UserDefaults` key left behind by a downgrade must not silently re-point the app at a
    /// different server.
    static func adoptLegacyDefaults(into vault: inout ConnectionVault, defaults: UserDefaults) -> Bool {
        guard LegacyDefaultsKeys.all.contains(where: { defaults.object(forKey: $0) != nil }) else { return false }

        if vault.paperlessURL.isEmpty,
           let legacyURL = defaults.string(forKey: LegacyDefaultsKeys.paperlessURL) {
            vault.paperlessURL = legacyURL
        }
        if vault.secondaryPaperlessURL.isEmpty,
           let legacySecondary = defaults.string(forKey: LegacyDefaultsKeys.secondaryPaperlessURL) {
            vault.secondaryPaperlessURL = legacySecondary
        }
        if !vault.useSecondaryURL,
           let legacyUseSecondary = defaults.object(forKey: LegacyDefaultsKeys.useSecondaryURL) as? Bool {
            vault.useSecondaryURL = legacyUseSecondary
        }
        if !vault.allowSelfSignedCertificates,
           let legacyAllowSelfSigned = defaults.object(forKey: LegacyDefaultsKeys.allowSelfSignedCertificates) as? Bool {
            vault.allowSelfSignedCertificates = legacyAllowSelfSigned
        }
        return true
    }

    /// Adopts plaintext credentials still sitting in `UserDefaults`, which the caller then deletes.
    ///
    /// Returns true whenever any of the keys is merely *present*, even if nothing was adopted and
    /// even if the value is empty — presence alone is what has to trigger the write-back-and-delete
    /// pass, because leaving a plaintext token on disk is the defect being fixed.
    static func adoptLegacyCredentialDefaults(
        into vault: inout ConnectionVault,
        defaults: UserDefaults
    ) -> Bool {
        guard LegacyCredentialDefaultsKeys.all.contains(where: { defaults.object(forKey: $0) != nil }) else {
            return false
        }
        if vault.apiToken.isEmpty,
           let legacyToken = defaults.string(forKey: LegacyCredentialDefaultsKeys.apiToken) {
            vault.apiToken = legacyToken
        }
        if vault.password.isEmpty,
           let legacyPassword = defaults.string(forKey: LegacyCredentialDefaultsKeys.password) {
            vault.password = legacyPassword
        }
        if vault.username.isEmpty,
           let legacyUsername = defaults.string(forKey: LegacyCredentialDefaultsKeys.username) {
            vault.username = legacyUsername
        }
        return true
    }

    /// RFC 9110 `token`: non-empty ASCII alphanumerics plus ``!#$%&'*+-.^_`|~``.
    nonisolated static func isHTTPTokenName(_ name: String) -> Bool {
        let punctuation = Set("!#$%&'*+-.^_`|~".unicodeScalars)
        return !name.isEmpty && name.unicodeScalars.allSatisfy { scalar in
            (scalar.isASCII && (scalar.properties.isAlphabetic || ("0"..."9").contains(scalar)))
                || punctuation.contains(scalar)
        }
    }

    /// Rejects reserved header names, non-token characters in the name, and CR/LF/NUL in the
    /// value — the three ways a stored custom header could rewrite the request it rides on.
    nonisolated static func isSafeCustomHeader(key: String, value: String) -> Bool {
        let name = key.trimmingCharacters(in: .whitespacesAndNewlines)
        return isHTTPTokenName(name)
            && !reservedHeaderNames.contains(name.lowercased())
            && !value.unicodeScalars.contains(where: { $0 == "\r" || $0 == "\n" || $0 == "\0" })
    }

    /// Removes the pre-vault copies once their contents are safely in the vault.
    func deleteLegacyStorage(keychain: KeychainManager, defaults: UserDefaults) {
        keychain.delete(key: SecureKeys.apiToken)
        keychain.delete(key: SecureKeys.password)
        keychain.delete(key: SecureKeys.username)
        keychain.delete(key: SecureKeys.secondaryHeaders)
        keychain.delete(key: SecureKeys.primaryHeaders)
        for key in LegacyDefaultsKeys.all + LegacyCredentialDefaultsKeys.all {
            defaults.removeObject(forKey: key)
        }
    }
}
