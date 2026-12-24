// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import XCTest

@testable import PaperlessSyncCore
@testable import PaperlessSyncShared

/// Coverage for where connection settings are stored, and for the vault's forward compatibility.
///
/// The server URLs and `allowSelfSignedCertificates` used to live in `UserDefaults`, which any
/// process running as the user can rewrite with a single `defaults write` — one command to disable
/// TLS validation, another to point every future upload at a different host, while the credentials
/// that travel with them sat in the Keychain. They now live in the same vault as the credentials.
final class ConnectionVaultStorageTests: XCTestCase {

    private let vaultKey = "connectionVault"
    private let legacyKeys = [
        "paperlessURL", "secondaryPaperlessURL", "useSecondaryURL", "allowSelfSignedCertificates"
    ]
    private let legacyCredentialKeys = ["apiToken", "password", "username"]

    override func setUp() {
        super.setUp()
        clean()
    }

    override func tearDown() {
        clean()
        super.tearDown()
    }

    private func clean() {
        KeychainManager.standard.delete(key: vaultKey)
        for key in legacyKeys + legacyCredentialKeys { SettingsStore.defaults.removeObject(forKey: key) }
    }

    private func storedVault() throws -> ConnectionVault {
        let json = try XCTUnwrap(KeychainManager.standard.read(key: vaultKey), "Expected a vault in the Keychain")
        return try JSONDecoder().decode(ConnectionVault.self, from: Data(json.utf8))
    }

    private func writeVault(_ json: String) throws {
        try KeychainManager.standard.save(key: vaultKey, value: json)
    }

    // MARK: - Storage location

    @MainActor
    func testConnectionSettingsPersistToTheKeychainAndNotUserDefaults() throws {
        let settings = ConnectionSettings(syncRepo: nil)
        settings.paperlessURL = "https://paperless.example.com"
        settings.allowSelfSignedCertificates = true
        settings.useSecondaryURL = true
        settings.secondaryPaperlessURL = "https://backup.example.com"

        let vault = try storedVault()
        XCTAssertEqual(vault.paperlessURL, "https://paperless.example.com")
        XCTAssertEqual(vault.secondaryPaperlessURL, "https://backup.example.com")
        XCTAssertTrue(vault.useSecondaryURL)
        XCTAssertTrue(vault.allowSelfSignedCertificates)

        for key in legacyKeys {
            XCTAssertNil(
                SettingsStore.defaults.object(forKey: key),
                "\(key) must not be written to UserDefaults, where any local process could rewrite it"
            )
        }
    }

    @MainActor
    func testSettingsSurviveAcrossInstances() throws {
        let first = ConnectionSettings(syncRepo: nil)
        first.paperlessURL = "https://kept.example.com"
        first.allowSelfSignedCertificates = true

        let second = ConnectionSettings(syncRepo: nil)
        XCTAssertEqual(second.paperlessURL, "https://kept.example.com")
        XCTAssertTrue(second.allowSelfSignedCertificates)
    }

    // MARK: - Migration out of UserDefaults

    private struct WriteFailure: Error {}

    /// A migration whose vault write fails must leave the legacy copies in place, since they are
    /// then the only copy of the credentials.
    @MainActor
    func testFailedVaultWriteKeepsLegacyStorage() throws {
        SettingsStore.defaults.set("https://legacy.example.com", forKey: "paperlessURL")
        SettingsStore.defaults.set("tok_legacy", forKey: "apiToken")

        let settings = ConnectionSettings(
            syncRepo: nil,
            vaultWriter: { _, _ in throw WriteFailure() }
        )

        XCTAssertEqual(settings.paperlessURL, "https://legacy.example.com")
        XCTAssertEqual(SettingsStore.defaults.string(forKey: "paperlessURL"), "https://legacy.example.com")
        XCTAssertEqual(SettingsStore.defaults.string(forKey: "apiToken"), "tok_legacy")
        XCTAssertNil(KeychainManager.standard.read(key: vaultKey), "Nothing was written")
        XCTAssertFalse(settings.saveVault(), "saveVault must report the failed write")
    }

    /// While the recovery flag is set the vault is not written, so legacy data must survive too.
    @MainActor
    func testRecoveryFlagKeepsLegacyStorageAndRefusesWrite() throws {
        try writeVault("{ not json")
        SettingsStore.defaults.set("tok_legacy", forKey: "apiToken")

        let settings = ConnectionSettings(syncRepo: nil)

        XCTAssertTrue(settings.vaultLoadFailed)
        XCTAssertFalse(settings.saveVault())
        XCTAssertEqual(SettingsStore.defaults.string(forKey: "apiToken"), "tok_legacy")
    }

    /// A successful migration still deletes the legacy copies and reports success.
    @MainActor
    func testSuccessfulVaultWriteReportsTrue() throws {
        let settings = ConnectionSettings(syncRepo: nil)
        XCTAssertTrue(settings.saveVault())
    }

    /// Switching to Username/Password must drop the API token, which the transport prefers when set.
    @MainActor
    func testSwitchingToCredentialAuthClearsApiToken() throws {
        let settings = ConnectionSettings(syncRepo: nil)
        settings.apiToken = "tok_old"
        settings.username = "alice"
        settings.password = "pw"

        settings.switchToCredentialAuthentication()

        XCTAssertEqual(settings.apiToken, "")
        XCTAssertEqual(settings.username, "alice")
        XCTAssertEqual(settings.password, "pw")
        XCTAssertEqual(try storedVault().apiToken, "")
    }

    @MainActor
    func testLegacyUserDefaultsValuesAreMigratedThenDeleted() throws {
        SettingsStore.defaults.set("https://legacy.example.com", forKey: "paperlessURL")
        SettingsStore.defaults.set("https://legacy-secondary.example.com", forKey: "secondaryPaperlessURL")
        SettingsStore.defaults.set(true, forKey: "useSecondaryURL")
        SettingsStore.defaults.set(true, forKey: "allowSelfSignedCertificates")

        let settings = ConnectionSettings(syncRepo: nil)

        XCTAssertEqual(settings.paperlessURL, "https://legacy.example.com")
        XCTAssertEqual(settings.secondaryPaperlessURL, "https://legacy-secondary.example.com")
        XCTAssertTrue(settings.useSecondaryURL)
        XCTAssertTrue(settings.allowSelfSignedCertificates)

        let vault = try storedVault()
        XCTAssertEqual(vault.paperlessURL, "https://legacy.example.com")
        XCTAssertTrue(vault.allowSelfSignedCertificates)

        for key in legacyKeys {
            XCTAssertNil(SettingsStore.defaults.object(forKey: key), "\(key) must be removed once migrated")
        }
    }

    /// Migration is one-way. A `UserDefaults` key that reappears afterwards — a downgrade, or an
    /// attacker writing one — must not override what the Keychain says.
    @MainActor
    func testVaultWinsOverAReintroducedUserDefaultsKey() throws {
        try writeVault(#"{"apiToken":"tok","paperlessURL":"https://real.example.com"}"#)
        SettingsStore.defaults.set("https://attacker.example.com", forKey: "paperlessURL")
        SettingsStore.defaults.set(true, forKey: "allowSelfSignedCertificates")

        let settings = ConnectionSettings(syncRepo: nil)

        XCTAssertEqual(settings.paperlessURL, "https://real.example.com")
        XCTAssertNil(SettingsStore.defaults.object(forKey: "paperlessURL"))
    }

    @MainActor
    func testFreshInstallFallsBackToTheDefaultURL() {
        let settings = ConnectionSettings(syncRepo: nil)
        XCTAssertEqual(settings.paperlessURL, ConnectionSettings.defaultPaperlessURL)
        XCTAssertFalse(settings.allowSelfSignedCertificates)
    }

    // MARK: - Vault decoding tolerance

    /// Swift's synthesized `Decodable` throws on the first missing key and never falls back to a
    /// property's default value. A vault written by an older build therefore failed to decode, and
    /// the caller's fallback path reads legacy Keychain items that migration already deleted — so
    /// adding any field to the vault silently wiped the user's token and password. This is the
    /// guard against that, and it is why `ConnectionVault` decodes key by key.
    func testVaultDecodesWhenNewerFieldsAreAbsent() throws {
        let legacyShape = #"{"apiToken":"tok_abc","password":"pw","username":"alice"}"#
        let vault = try JSONDecoder().decode(
            ConnectionVault.self,
            from: Data(legacyShape.utf8)
        )

        XCTAssertEqual(vault.apiToken, "tok_abc")
        XCTAssertEqual(vault.password, "pw")
        XCTAssertEqual(vault.username, "alice")
        XCTAssertEqual(vault.paperlessURL, "")
        XCTAssertFalse(vault.allowSelfSignedCertificates)
        XCTAssertFalse(vault.certificateSettings.enableCertificatePinning)
    }

    @MainActor
    func testCredentialsSurviveLoadingAVaultWrittenByAnOlderBuild() throws {
        try writeVault(#"{"apiToken":"tok_survivor","password":"pw","username":"alice"}"#)

        let settings = ConnectionSettings(syncRepo: nil)

        XCTAssertEqual(settings.apiToken, "tok_survivor", "Loading an older vault must not wipe credentials")
        XCTAssertEqual(settings.username, "alice")
        XCTAssertEqual(settings.paperlessURL, ConnectionSettings.defaultPaperlessURL)
    }

    // MARK: - Plaintext credential residue

    /// The oldest storage generation kept the API token in `UserDefaults`, in the clear. Nothing
    /// reads it any more, but no migration named it either, so it survived every later migration.
    @MainActor
    func testLegacyPlaintextCredentialsAreErasedFromUserDefaults() throws {
        SettingsStore.defaults.set("tok_plaintext", forKey: "apiToken")
        SettingsStore.defaults.set("", forKey: "password")
        try writeVault(#"{"apiToken":"tok_vault","paperlessURL":"https://real.example.com"}"#)

        let settings = ConnectionSettings(syncRepo: nil)

        XCTAssertEqual(settings.apiToken, "tok_vault", "The vault is the authority, not UserDefaults")
        for key in legacyCredentialKeys {
            XCTAssertNil(
                SettingsStore.defaults.object(forKey: key),
                "\(key) must not survive in UserDefaults, where any local process can read it"
            )
        }
    }

    /// An install whose only copy of the token is the plaintext one must not lose it: the value is
    /// moved into the vault before the plaintext copy is deleted.
    @MainActor
    func testLegacyPlaintextTokenIsAdoptedWhenTheVaultHasNone() throws {
        SettingsStore.defaults.set("tok_only_copy", forKey: "apiToken")
        SettingsStore.defaults.set("bob", forKey: "username")

        let settings = ConnectionSettings(syncRepo: nil)

        XCTAssertEqual(settings.apiToken, "tok_only_copy")
        XCTAssertEqual(settings.username, "bob")
        XCTAssertEqual(try storedVault().apiToken, "tok_only_copy", "Adopted token must reach the Keychain")
        XCTAssertNil(SettingsStore.defaults.object(forKey: "apiToken"))
        XCTAssertNil(SettingsStore.defaults.object(forKey: "username"))
    }

    // MARK: - Migration window

    /// The adoption window must close once the vault reaches the current generation. It used to be
    /// gated on the vault's *value* — adopt when the secondary URL is empty and the TLS flag is
    /// false — which is the healthy steady state, so `defaults write` could re-point uploads or
    /// disable certificate validation on any migrated install and have it promoted into the Keychain.
    @MainActor
    func testReintroducedLegacyKeysAreNotAdoptedOnACurrentVault() throws {
        try writeVault(
            #"{"schemaVersion":\#(ConnectionSettings.currentVaultSchemaVersion),"#
                + #""paperlessURL":"https://real.example.com"}"#
        )
        SettingsStore.defaults.set("https://attacker.example", forKey: "secondaryPaperlessURL")
        SettingsStore.defaults.set(true, forKey: "useSecondaryURL")
        SettingsStore.defaults.set(true, forKey: "allowSelfSignedCertificates")

        let settings = ConnectionSettings(syncRepo: nil)

        XCTAssertEqual(settings.paperlessURL, "https://real.example.com")
        XCTAssertEqual(settings.secondaryPaperlessURL, "", "A re-introduced URL must not be adopted")
        XCTAssertFalse(settings.useSecondaryURL, "A re-introduced flag must not redirect uploads")
        XCTAssertFalse(
            settings.allowSelfSignedCertificates,
            "A re-introduced flag must not disable certificate validation"
        )
        XCTAssertFalse(try storedVault().allowSelfSignedCertificates, "and must not reach the Keychain")
        for key in legacyKeys {
            XCTAssertNil(SettingsStore.defaults.object(forKey: key), "\(key) must be deleted unread")
        }
    }

    /// The one generation where adoption is still correct: a vault written before versioning.
    @MainActor
    func testLegacyKeysAreStillAdoptedOnAPreVersioningVault() throws {
        try writeVault(#"{"apiToken":"tok_old"}"#)
        SettingsStore.defaults.set("https://backup.example.com", forKey: "secondaryPaperlessURL")

        let settings = ConnectionSettings(syncRepo: nil)

        XCTAssertEqual(settings.secondaryPaperlessURL, "https://backup.example.com")
        XCTAssertEqual(settings.apiToken, "tok_old", "Migration must not lose the existing token")
        XCTAssertEqual(
            try storedVault().schemaVersion,
            ConnectionSettings.currentVaultSchemaVersion,
            "The vault must be stamped so the window closes behind it"
        )
    }

    /// Bumping `currentVaultSchemaVersion` for an unrelated reason — as v2 does, purely to force
    /// one rewrite so the Keychain item picks up a stricter protection class — must not re-open
    /// the adoption window. Adoption is gated on `legacyAdoptionSchemaVersion`, which never moves.
    @MainActor
    func testBumpingTheCurrentVersionDoesNotReopenTheAdoptionWindow() throws {
        XCTAssertGreaterThan(
            ConnectionSettings.currentVaultSchemaVersion,
            ConnectionSettings.legacyAdoptionSchemaVersion,
            "This test is only meaningful while the two versions differ"
        )
        try writeVault(
            #"{"schemaVersion":\#(ConnectionSettings.legacyAdoptionSchemaVersion),"#
                + #""paperlessURL":"https://real.example.com"}"#
        )
        SettingsStore.defaults.set("https://attacker.example", forKey: "secondaryPaperlessURL")
        SettingsStore.defaults.set(true, forKey: "allowSelfSignedCertificates")

        let settings = ConnectionSettings(syncRepo: nil)

        XCTAssertEqual(settings.secondaryPaperlessURL, "")
        XCTAssertFalse(settings.allowSelfSignedCertificates)
        XCTAssertEqual(
            try storedVault().schemaVersion,
            ConnectionSettings.currentVaultSchemaVersion,
            "The vault must still be rewritten and stamped, so the Keychain item is refreshed"
        )
        XCTAssertNil(SettingsStore.defaults.object(forKey: "secondaryPaperlessURL"))
    }

    func testCertificateSettingsDecodePartially() throws {
        let vault = try JSONDecoder().decode(
            ConnectionVault.self,
            from: Data(#"{"certificateSettings":{"enableCertificatePinning":true}}"#.utf8)
        )
        XCTAssertTrue(vault.certificateSettings.enableCertificatePinning)
        XCTAssertEqual(vault.certificateSettings.pinnedCertificateSHA256, "")
    }
}
