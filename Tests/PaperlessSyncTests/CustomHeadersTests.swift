// SPDX-License-Identifier: GPL-3.0-only
@testable import PaperlessSyncCore
import XCTest

@MainActor
final class CustomHeadersTests: XCTestCase {
    var connectionSettings: ConnectionSettings!
    var syncSettings: SyncSettings!

    override func setUp() async throws {
        let permissionManager = PermissionManager()
        let initialSyncRepo = CompositeSyncRepository(dbManager: DatabaseManager(path: ":memory:"))
        connectionSettings = ConnectionSettings(syncRepo: initialSyncRepo)
        syncSettings = SyncSettings(permissionManager: permissionManager)
        connectionSettings.primaryHeaders = [:]
        connectionSettings.secondaryHeaders = [:]
        connectionSettings.useSecondaryURL = false
        connectionSettings.secondaryPaperlessURL = ""
        connectionSettings.paperlessURL = "http://primary.com"
    }
    
    override func tearDown() async throws {
        connectionSettings.primaryHeaders = [:]
        connectionSettings.secondaryHeaders = [:]
        connectionSettings.useSecondaryURL = false
    }

    func testAddAndRemoveHeaders() {
        // Test Adding
        connectionSettings.addSecondaryHeader(key: "CF-Access-Client-Id", value: "12345")
        connectionSettings.addSecondaryHeader(key: "CF-Access-Client-Secret", value: "abcdef")
        
        XCTAssertEqual(connectionSettings.secondaryHeaders["CF-Access-Client-Id"], "12345")
        XCTAssertEqual(connectionSettings.secondaryHeaders["CF-Access-Client-Secret"], "abcdef")
        XCTAssertEqual(connectionSettings.secondaryHeaders.count, 2)
        
        // Test Overwriting
        connectionSettings.addSecondaryHeader(key: "CF-Access-Client-Id", value: "67890")
        XCTAssertEqual(connectionSettings.secondaryHeaders["CF-Access-Client-Id"], "67890")
        
        // Test Removing
        connectionSettings.removeSecondaryHeader(key: "CF-Access-Client-Id")
        XCTAssertNil(connectionSettings.secondaryHeaders["CF-Access-Client-Id"])
        XCTAssertEqual(connectionSettings.secondaryHeaders.count, 1)
        
        // Test Whitespace Trimming
        connectionSettings.addSecondaryHeader(key: "  Key  ", value: "  Value  ")
        XCTAssertEqual(connectionSettings.secondaryHeaders["Key"], "Value")
    }
    
    @MainActor
    func testActiveURLHeaders() {
        connectionSettings.secondaryPaperlessURL = "http://secondary.com"
        connectionSettings.secondaryHeaders = ["X-Custom": "Test"]

        connectionSettings.useSecondaryURL = false
        XCTAssertFalse(connectionSettings.useSecondaryURL)

        connectionSettings.useSecondaryURL = true
        XCTAssertTrue(connectionSettings.useSecondaryURL)
        XCTAssertEqual(connectionSettings.secondaryPaperlessURL, "http://secondary.com")
        XCTAssertEqual(connectionSettings.secondaryHeaders["X-Custom"], "Test")
    }

    // Helper: decode the consolidated vault from Keychain.
    private func readVault() throws -> ConnectionVault {
        let stored = try XCTUnwrap(
            KeychainManager.standard.read(key: "connectionVault"),
            "Expected connectionVault to be present in Keychain"
        )
        let data = try XCTUnwrap(stored.data(using: .utf8))
        return try JSONDecoder().decode(ConnectionVault.self, from: data)
    }

    @MainActor
    func testSecondaryHeadersPersistToKeychainOnMutationHelpers() throws {
        connectionSettings.addSecondaryHeader(key: "X-Test", value: "secondary")

        let vault = try readVault()
        XCTAssertEqual(vault.secondaryHeaders["X-Test"], "secondary")

        connectionSettings.removeSecondaryHeader(key: "X-Test")
        let vaultAfterRemove = try readVault()
        XCTAssertNil(vaultAfterRemove.secondaryHeaders["X-Test"])
    }

    @MainActor
    func testPrimaryHeadersPersistToKeychainOnMutationHelpers() throws {
        connectionSettings.addPrimaryHeader(key: "X-Primary", value: "primary")

        let vault = try readVault()
        XCTAssertEqual(vault.primaryHeaders["X-Primary"], "primary")

        connectionSettings.removePrimaryHeader(key: "X-Primary")
        let vaultAfterRemove = try readVault()
        XCTAssertNil(vaultAfterRemove.primaryHeaders["X-Primary"])
    }

    @MainActor
    func testReservedHeadersAreNotPersisted() throws {
        connectionSettings.addPrimaryHeader(key: "Authorization", value: "Bearer token")
        connectionSettings.addSecondaryHeader(key: "Content-Length", value: "999")

        let vault = try readVault()
        XCTAssertNil(vault.primaryHeaders["Authorization"])
        XCTAssertNil(vault.secondaryHeaders["Content-Length"])
    }
}
