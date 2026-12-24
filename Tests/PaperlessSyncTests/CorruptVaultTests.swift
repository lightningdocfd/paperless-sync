// SPDX-License-Identifier: GPL-3.0-only
@testable import PaperlessSyncCore
import XCTest

/// A vault blob that exists but fails to JSON-decode used to fall through to legacy-Keychain
/// adoption, which finds nothing on a fully-migrated install, then get forcibly saved back —
/// silently overwriting real credentials with an empty vault. These tests cover the fix: the
/// corrupt blob is preserved for manual recovery and neither the vault key nor legacy storage is
/// touched.
final class CorruptVaultTests: XCTestCase {

    private let vaultKey = "connectionVault"
    private let corruptBackupKey = "connectionVault.corrupt"
    private let legacyApiTokenKey = "apiToken"

    override func setUp() {
        super.setUp()
        KeychainManager.standard.delete(key: vaultKey)
        KeychainManager.standard.delete(key: corruptBackupKey)
        KeychainManager.standard.delete(key: legacyApiTokenKey)
    }

    override func tearDown() {
        KeychainManager.standard.delete(key: vaultKey)
        KeychainManager.standard.delete(key: corruptBackupKey)
        KeychainManager.standard.delete(key: legacyApiTokenKey)
        super.tearDown()
    }

    @MainActor
    func testCorruptVaultIsPreservedAndNotOverwritten() {
        try? KeychainManager.standard.save(key: vaultKey, value: "{not valid json")

        _ = ConnectionSettings()

        XCTAssertEqual(
            KeychainManager.standard.read(key: vaultKey), "{not valid json",
            "the corrupt blob must be left exactly as it was, not overwritten by a fresh empty vault"
        )
        XCTAssertEqual(
            KeychainManager.standard.read(key: corruptBackupKey), "{not valid json",
            "the corrupt blob must be copied somewhere recoverable"
        )
    }

    @MainActor
    func testCorruptVaultDoesNotDeleteLegacyStorage() {
        try? KeychainManager.standard.save(key: legacyApiTokenKey, value: "still-here")
        try? KeychainManager.standard.save(key: vaultKey, value: "{also not valid")

        _ = ConnectionSettings()

        XCTAssertEqual(
            KeychainManager.standard.read(key: legacyApiTokenKey), "still-here",
            "legacy storage must survive a corrupt vault, since it was never adopted from"
        )
    }

    @MainActor
    func testSecondCorruptionDoesNotOverwriteFirstBackup() {
        try? KeychainManager.standard.save(key: corruptBackupKey, value: "first-corruption")
        try? KeychainManager.standard.save(key: vaultKey, value: "{second corruption}")

        _ = ConnectionSettings()

        XCTAssertEqual(
            KeychainManager.standard.read(key: corruptBackupKey), "first-corruption",
            "an existing backup must not be clobbered by a later corruption event"
        )
    }

    @MainActor
    func testCorruptVaultFallsBackToDefaultURLForThisSession() {
        try? KeychainManager.standard.save(key: vaultKey, value: "{not valid json")

        let settings = ConnectionSettings()

        XCTAssertEqual(settings.paperlessURL, ConnectionSettings.defaultPaperlessURL)
    }

    /// `saveVault()` is called unconditionally from every settings
    /// property's `didSet`. Without a guard, the very next settings edit in a session that started
    /// with a corrupt vault would silently persist the empty in-memory placeholder right over the
    /// real stored vault (or the corrupt one preserved for manual recovery) -- exactly the data
    /// loss the corrupt-vault recovery path exists to prevent, just deferred by one edit.
    @MainActor
    func testSettingsEditAfterACorruptVaultLoadDoesNotPersistThePlaceholder() {
        try? KeychainManager.standard.save(key: vaultKey, value: "{not valid json")

        let settings = ConnectionSettings()
        // Any ordinary settings edit -- this is what a user would do next, unaware anything failed.
        settings.username = "someone"

        XCTAssertEqual(
            KeychainManager.standard.read(key: vaultKey), "{not valid json",
            "a settings edit after a failed vault load must not overwrite the corrupt-but-preserved vault"
        )
    }

    /// The guard must hold across multiple different edits in the same session, not just the
    /// first one.
    @MainActor
    func testMultipleSettingsEditsAfterACorruptVaultLoadStillDoNotPersist() {
        try? KeychainManager.standard.save(key: vaultKey, value: "{not valid json")

        let settings = ConnectionSettings()
        settings.paperlessURL = "https://attacker.example.com"
        settings.allowSelfSignedCertificates = true
        settings.apiToken = "some-token"

        XCTAssertEqual(
            KeychainManager.standard.read(key: vaultKey), "{not valid json",
            "no combination of edits may overwrite the preserved vault once loading has failed"
        )
    }
}
