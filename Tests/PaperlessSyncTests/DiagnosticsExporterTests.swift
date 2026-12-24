// SPDX-License-Identifier: GPL-3.0-only
@testable import PaperlessSyncCore
import XCTest

@MainActor
final class DiagnosticsExporterTests: XCTestCase {

    // MARK: - redactedURL

    func testRedactedURL_plainHTTPS_returnsHostOnly() {
        let result = DiagnosticsExporter.redactedURL("https://paperless.example.com")
        XCTAssertEqual(result, "https://paperless.example.com")
    }

    func testRedactedURL_withUserAndPassword_redactsBoth() {
        let result = DiagnosticsExporter.redactedURL("https://admin:secret@paperless.local:8080")
        XCTAssertTrue(result.contains("[REDACTED]"), "Expected credentials to be redacted, got: \(result)")
        XCTAssertFalse(result.contains("secret"), "Password must not appear in output")
        XCTAssertFalse(result.contains("admin"), "Username must not appear in output")
        XCTAssertTrue(result.contains("paperless.local"), "Host should be preserved")
    }

    func testRedactedURL_emptyString_returnsEmpty() {
        let result = DiagnosticsExporter.redactedURL("")
        XCTAssertEqual(result, "")
    }

    func testRedactedURL_nonURL_returnsTrimmedInput() {
        // URLComponents can parse most strings; the trimmed value is returned as-is
        // when the result would be empty, so just check trimming happened.
        let result = DiagnosticsExporter.redactedURL("  https://host.local  ")
        XCTAssertEqual(result, "https://host.local", "Whitespace should be trimmed")
    }

    // MARK: - iso8601

    func testISO8601_producesValidDate() throws {
        let now = Date()
        let string = DiagnosticsExporter.iso8601(now)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let parsed = try XCTUnwrap(formatter.date(from: string), "iso8601 output should be parseable back to a Date")
        XCTAssertEqual(now.timeIntervalSince1970, parsed.timeIntervalSince1970, accuracy: 0.001)
    }

    // MARK: - recentBreadcrumbs

    func testRecentBreadcrumbs_zeroLines_returnsEmpty() {
        let result = DiagnosticsExporter.recentBreadcrumbs(maxLines: 0)
        XCTAssertTrue(result.isEmpty)
    }

    // MARK: - export: symlink rejection

    func testExport_rejectsSymlinkDestination() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
        let realFile = tmpDir.appendingPathComponent("diag_real_\(UUID()).json")
        let symlinkURL = tmpDir.appendingPathComponent("diag_link_\(UUID()).json")

        // Create a real file to link to
        try Data().write(to: realFile)
        defer {
            try? FileManager.default.removeItem(at: realFile)
            try? FileManager.default.removeItem(at: symlinkURL)
        }

        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: realFile)

        let db = DatabaseManager(path: ":memory:")
        try db.open()
        let syncRepo = CompositeSyncRepository(dbManager: db)
        let permissionManager = PermissionManager()
        let connectionSettings = ConnectionSettings(syncRepo: syncRepo)
        let syncSettings = SyncSettings(permissionManager: permissionManager)
        let notificationSettings = NotificationSettings()
        let powerSettings = PowerSettings()
        let snapshot = DiagnosticsAppSnapshot(
            isSyncing: false, isPaused: false, pauseReason: nil,
            pendingCount: 0, failedCount: 0, currentNetworkID: nil,
            networkConnected: true, networkPauseReason: nil,
            secondaryReachable: false, lowPowerMode: false, onBattery: false
        )

        XCTAssertThrowsError(
            try DiagnosticsExporter.export(
                to: symlinkURL,
                settings: DiagnosticsSettingsSources(
                    connection: connectionSettings, sync: syncSettings,
                    notification: notificationSettings,
                    power: powerSettings
                ),
                db: syncRepo,
                appSnapshot: snapshot
            )
        ) { error in
            let nsErr = error as NSError
            XCTAssertEqual(nsErr.domain, "DiagnosticsExporter")
            XCTAssertEqual(nsErr.code, 1)
        }
    }
}
