// SPDX-License-Identifier: GPL-3.0-only
@testable import PaperlessSyncCore
import XCTest

/// An out-of-range write must store the clamped value, so a fresh load reads the same value.
@MainActor
final class SyncSettingsClampPersistenceTests: XCTestCase {
    private var suiteName = ""
    private var defaults = UserDefaults.standard

    override func setUp() async throws {
        suiteName = TestDefaults.suiteName("SyncSettingsClampPersistenceTests")
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    private func makeSettings() -> SyncSettings {
        SyncSettings(permissionManager: PermissionManager(defaults: defaults), defaults: defaults)
    }

    func testClampedValuesSurviveReload() {
        let settings = makeSettings()
        settings.maxRetries = 999
        settings.debounceInterval = 0.001
        settings.maxFileSizeMB = 99_999_999
        settings.maxConcurrentUploads = 500
        settings.autoClearDays = 99_999
        settings.autoClearCount = 9_999_999
        settings.allowedNetworkSSID = String(repeating: "a", count: 100)

        XCTAssertEqual(settings.maxRetries, 20)
        let reloaded = makeSettings()
        XCTAssertEqual(reloaded.maxRetries, 20)
        XCTAssertEqual(reloaded.debounceInterval, 0.5)
        XCTAssertEqual(reloaded.maxFileSizeMB, 10_240)
        XCTAssertEqual(reloaded.maxConcurrentUploads, 10)
        XCTAssertEqual(reloaded.autoClearDays, 3_650)
        XCTAssertEqual(reloaded.autoClearCount, 100_000)
        XCTAssertEqual(reloaded.allowedNetworkSSID.count, 64)
    }

    func testClampedValueOverwritesPreviousStoredValue() {
        let settings = makeSettings()
        settings.maxRetries = 5
        settings.maxRetries = -4
        XCTAssertEqual(makeSettings().maxRetries, 0)
    }
}
