// SPDX-License-Identifier: GPL-3.0-only
@testable import PaperlessSyncCore
import XCTest

/// Tests that verify the keychain vault consolidation migration path.
///
/// The migration reads individual legacy keychain keys (apiToken, password, username,
/// primaryHeaders, secondaryHeaders), writes them as a single JSON blob under
/// "connectionVault", and then deletes the legacy keys.
final class VaultMigrationTests: XCTestCase {

    // MARK: - Key constants (must match ConnectionSettings.SecureKeys)

    private let vaultKey = "connectionVault"
    private let legacyApiTokenKey = "apiToken"
    private let legacyPasswordKey = "password"
    private let legacyUsernameKey = "username"
    private let legacyPrimaryHeadersKey = "primaryHeaders"
    private let legacySecondaryHeadersKey = "secondaryHeaders"

    // MARK: - Helpers

    /// Write a legacy individual keychain entry.
    private func writeLegacy(key: String, value: String) {
        try? KeychainManager.standard.save(key: key, value: value)
    }

    /// Write a legacy headers dict as a JSON string.
    private func writeLegacyHeaders(key: String, headers: [String: String]) {
        guard let data = try? JSONEncoder().encode(headers),
              let json = String(data: data, encoding: .utf8) else { return }
        try? KeychainManager.standard.save(key: key, value: json)
    }

    /// Decode the consolidated vault from the keychain.
    private func readVault() -> ConnectionVault? {
        guard let json = KeychainManager.standard.read(key: vaultKey),
              let data = json.data(using: .utf8),
              let vault = try? JSONDecoder().decode(ConnectionVault.self, from: data)
        else { return nil }
        return vault
    }

    // MARK: - Test isolation

    override func setUp() {
        super.setUp()
        // Ensure each test starts with a clean keychain state.
        KeychainManager.standard.delete(key: vaultKey)
        KeychainManager.standard.delete(key: legacyApiTokenKey)
        KeychainManager.standard.delete(key: legacyPasswordKey)
        KeychainManager.standard.delete(key: legacyUsernameKey)
        KeychainManager.standard.delete(key: legacyPrimaryHeadersKey)
        KeychainManager.standard.delete(key: legacySecondaryHeadersKey)
    }

    // MARK: - Tear-down

    override func tearDown() {
        super.tearDown()
        // Remove all keys written during any test to avoid cross-test pollution.
        KeychainManager.standard.delete(key: vaultKey)
        KeychainManager.standard.delete(key: legacyApiTokenKey)
        KeychainManager.standard.delete(key: legacyPasswordKey)
        KeychainManager.standard.delete(key: legacyUsernameKey)
        KeychainManager.standard.delete(key: legacyPrimaryHeadersKey)
        KeychainManager.standard.delete(key: legacySecondaryHeadersKey)
    }

    // MARK: - 1. Happy path migration

    @MainActor
    func testHappyPathMigration() {
        // Arrange: write all legacy keys.
        writeLegacy(key: legacyApiTokenKey, value: "tok_abc123")
        writeLegacy(key: legacyUsernameKey, value: "alice")
        writeLegacy(key: legacyPasswordKey, value: "s3cr3t")
        writeLegacyHeaders(key: legacyPrimaryHeadersKey, headers: ["X-Primary": "pval"])
        writeLegacyHeaders(key: legacySecondaryHeadersKey, headers: ["X-Secondary": "sval"])

        // Act: initialising ConnectionSettings triggers the migration.
        _ = ConnectionSettings()

        // Assert: consolidated vault exists and contains every credential.
        let vault = readVault()
        XCTAssertNotNil(vault, "Consolidated vault should exist after migration")
        XCTAssertEqual(vault?.apiToken, "tok_abc123")
        XCTAssertEqual(vault?.username, "alice")
        XCTAssertEqual(vault?.password, "s3cr3t")
        XCTAssertEqual(vault?.primaryHeaders["X-Primary"], "pval")
        XCTAssertEqual(vault?.secondaryHeaders["X-Secondary"], "sval")

        // Assert: legacy keys have been deleted.
        XCTAssertNil(KeychainManager.standard.read(key: legacyApiTokenKey), "Legacy apiToken key should be deleted")
        XCTAssertNil(KeychainManager.standard.read(key: legacyPasswordKey), "Legacy password key should be deleted")
        XCTAssertNil(KeychainManager.standard.read(key: legacyUsernameKey), "Legacy username key should be deleted")
        XCTAssertNil(KeychainManager.standard.read(key: legacyPrimaryHeadersKey), "Legacy primaryHeaders key should be deleted")
        XCTAssertNil(KeychainManager.standard.read(key: legacySecondaryHeadersKey), "Legacy secondaryHeaders key should be deleted")
    }

    // MARK: - 2. Idempotency

    @MainActor
    func testMigrationIsIdempotent() {
        // Arrange: write legacy keys and run migration once.
        writeLegacy(key: legacyApiTokenKey, value: "tok_idempotent")
        writeLegacy(key: legacyUsernameKey, value: "bob")
        writeLegacy(key: legacyPasswordKey, value: "pass1")
        _ = ConnectionSettings()

        let vaultAfterFirst = readVault()
        XCTAssertNotNil(vaultAfterFirst)

        // Act: run migration a second time (no legacy keys remain).
        _ = ConnectionSettings()

        // Assert: vault data is unchanged and not corrupted.
        let vaultAfterSecond = readVault()
        XCTAssertNotNil(vaultAfterSecond, "Vault should still exist after second init")
        XCTAssertEqual(vaultAfterSecond?.apiToken, vaultAfterFirst?.apiToken)
        XCTAssertEqual(vaultAfterSecond?.username, vaultAfterFirst?.username)
        XCTAssertEqual(vaultAfterSecond?.password, vaultAfterFirst?.password)
    }

    // MARK: - 3. Partial legacy state

    @MainActor
    func testPartialLegacyStateMigratesWithoutCrash() {
        // Arrange: only url + token exist — no username or password.
        writeLegacy(key: legacyApiTokenKey, value: "tok_partial")
        // username and password intentionally omitted.

        // Act: should not crash.
        let settings = ConnectionSettings()

        // Assert: migrated values are correct; missing ones default to empty string.
        XCTAssertEqual(settings.apiToken, "tok_partial")
        XCTAssertEqual(settings.username, "")
        XCTAssertEqual(settings.password, "")

        // Assert: vault was written.
        let vault = readVault()
        XCTAssertNotNil(vault)
        XCTAssertEqual(vault?.apiToken, "tok_partial")
        XCTAssertEqual(vault?.username, "")
        XCTAssertEqual(vault?.password, "")

        // Assert: legacy key cleaned up.
        XCTAssertNil(KeychainManager.standard.read(key: legacyApiTokenKey))
    }

    // MARK: - 4. No legacy keys (fresh install)

    @MainActor
    func testNoLegacyKeysFreshInstall() {
        // Arrange: ensure no vault and no legacy keys exist (tearDown handles this,
        // but belt-and-suspenders delete here in case prior test left residue).
        KeychainManager.standard.delete(key: vaultKey)

        // Act: fresh init — no migration triggered, no crash.
        let settings = ConnectionSettings()

        // Assert: settings have safe default values.
        XCTAssertEqual(settings.apiToken, "")
        XCTAssertEqual(settings.username, "")
        XCTAssertEqual(settings.password, "")
        XCTAssertTrue(settings.primaryHeaders.isEmpty)
        XCTAssertTrue(settings.secondaryHeaders.isEmpty)

        // Assert: vault was NOT written (no legacy data to migrate, no existing vault).
        // The vault key should remain absent — ConnectionSettings does not persist an
        // empty vault on fresh install unless a property is mutated.
        // We just verify there is no corrupted/invalid entry.
        if let vault = readVault() {
            // If a vault was written for some reason it should at least be decodable
            // and have safe defaults.
            XCTAssertEqual(vault.apiToken, "")
            XCTAssertEqual(vault.username, "")
            XCTAssertEqual(vault.password, "")
        }
        // Not finding the vault key is also an acceptable outcome for a fresh install.
    }

    // MARK: - 5. Data integrity

    @MainActor
    func testDataIntegrityRoundTrip() {
        // Arrange: write realistic credentials as legacy keys.
        let expectedToken = "supersecrettoken_xyz"
        let expectedUser = "carol@example.com"
        let expectedPass = "P@$$w0rd!"
        let expectedPrimary = ["Accept": "application/json", "X-Org-ID": "42"]
        let expectedSecondary = ["X-Backup-Header": "yes"]

        writeLegacy(key: legacyApiTokenKey, value: expectedToken)
        writeLegacy(key: legacyUsernameKey, value: expectedUser)
        writeLegacy(key: legacyPasswordKey, value: expectedPass)
        writeLegacyHeaders(key: legacyPrimaryHeadersKey, headers: expectedPrimary)
        writeLegacyHeaders(key: legacySecondaryHeadersKey, headers: expectedSecondary)

        // Act: migration runs during init.
        let settings = ConnectionSettings()

        // Assert: live properties match what was written.
        XCTAssertEqual(settings.apiToken, expectedToken)
        XCTAssertEqual(settings.username, expectedUser)
        XCTAssertEqual(settings.password, expectedPass)
        XCTAssertEqual(settings.primaryHeaders, expectedPrimary)
        XCTAssertEqual(settings.secondaryHeaders, expectedSecondary)

        // Assert: a second ConnectionSettings (simulating app restart) reads the
        // same values from the consolidated vault.
        let settings2 = ConnectionSettings()
        XCTAssertEqual(settings2.apiToken, expectedToken)
        XCTAssertEqual(settings2.username, expectedUser)
        XCTAssertEqual(settings2.password, expectedPass)
        XCTAssertEqual(settings2.primaryHeaders, expectedPrimary)
        XCTAssertEqual(settings2.secondaryHeaders, expectedSecondary)
    }
}
