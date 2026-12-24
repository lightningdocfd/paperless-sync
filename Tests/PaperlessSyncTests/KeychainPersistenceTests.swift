// SPDX-License-Identifier: GPL-3.0-only
@testable import PaperlessSyncCore
import XCTest

final class KeychainPersistenceTests: XCTestCase {
    
    @MainActor
    func testHeaderPersistence() async throws {
        let permissionManager = PermissionManager()
        let initialSyncRepo = CompositeSyncRepository(dbManager: DatabaseManager(path: ":memory:"))
        let connectionSettings = ConnectionSettings(syncRepo: initialSyncRepo)
        
        // "Authorization" is a reserved header and must be rejected by validation.
        let testHeaders = ["X-Custom-Header": "TestValue", "Authorization": "Secret"]

        // 1. Save — reserved headers are stripped by didSet sanitization
        connectionSettings.primaryHeaders = testHeaders

        // 2. Re-init a new config and see if it reads back (simulating app restart)
        let connectionSettings2 = ConnectionSettings(syncRepo: initialSyncRepo)
        _ = SyncSettings(permissionManager: permissionManager)

        XCTAssertEqual(connectionSettings2.primaryHeaders["X-Custom-Header"], "TestValue")
        // Authorization is a reserved header name and must not survive persistence
        XCTAssertNil(connectionSettings2.primaryHeaders["Authorization"])
    }

    @MainActor
    func testReservedHeadersStrippedOnLoad() async throws {
        // Simulate a corrupt or migrated vault that contains a reserved header.
        // Bypass the setter (which would strip it) by writing the JSON directly to the keychain.
        let corruptVaultJSON = """
        {"apiToken":"","password":"","username":"",
         "primaryHeaders":{"authorization":"SECRET","X-Custom":"keep"},
         "secondaryHeaders":{},
         "certificateSettings":{"enableCertificatePinning":false,"pinnedCertificateSHA256":""}}
        """
        try KeychainManager.standard.save(key: "connectionVault", value: corruptVaultJSON)
        defer { KeychainManager.standard.delete(key: "connectionVault") }

        let syncRepo = CompositeSyncRepository(dbManager: DatabaseManager(path: ":memory:"))
        let settings = ConnectionSettings(syncRepo: syncRepo)

        // Reserved header "authorization" must be stripped on load.
        XCTAssertNil(settings.primaryHeaders["authorization"], "Reserved header must be stripped on load")
        // Safe custom header must be preserved.
        XCTAssertEqual(settings.primaryHeaders["X-Custom"], "keep")
    }
}
