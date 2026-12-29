@testable import PaperlessSyncCore
@testable import PaperlessSyncShared
// SPDX-License-Identifier: GPL-3.0-only
import SQLite3
import XCTest

final class ReleaseHardeningTests: XCTestCase {
    private var cleanupDefaults: [String] = []

    override func tearDownWithError() throws {
        for key in cleanupDefaults {
            SettingsStore.defaults.removeObject(forKey: key)
        }
        cleanupDefaults.removeAll()
    }

    func testNormalizedMappingTrimsAndDropsEmptyValues() {
        let normalized = SyncSettings.normalizedMapping([
            "  invoices  ": " Finance ",
            "": "ignored",
            "  ": "also-ignored"
        ])

        XCTAssertEqual(normalized, ["invoices": "Finance"])
        XCTAssertEqual(SyncSettings.normalizedPostUploadAction("  invalid  "), PostUploadAction.keep.rawValue)
        XCTAssertEqual(
            SyncSettings.normalizedArchiveFolderPath(" /tmp/archive/../archive "),
            ""
        )
    }

    func testPostUploadPathValidatorRejectsArchiveInsideWatchedFolder() {
        let error = PostUploadPathValidator.validationError(
            actionRawValue: PostUploadAction.moveToArchive.rawValue,
            archiveFolderPath: "/tmp/inbox/archive",
            watchPaths: ["/tmp/inbox"]
        )

        XCTAssertEqual(error, "Archive folder cannot be inside a watched folder")
    }

    @MainActor
    func testInsecureURLDetection() {
        let initialSyncRepo = CompositeSyncRepository(dbManager: DatabaseManager(path: ":memory:"))
        let connectionSettings = ConnectionSettings(syncRepo: initialSyncRepo)

        // Secure HTTPS
        connectionSettings.paperlessURL = "https://example.com"
        XCTAssertFalse(connectionSettings.isPrimaryInsecure)

        // Localhost/127.0.0.1 HTTP (Safe)
        connectionSettings.paperlessURL = "http://localhost:8000"
        XCTAssertFalse(connectionSettings.isPrimaryInsecure)
        connectionSettings.paperlessURL = "http://127.0.0.1:8000"
        XCTAssertFalse(connectionSettings.isPrimaryInsecure)

        // Remote HTTP (Insecure)
        connectionSettings.paperlessURL = "http://paperless.example.com"
        XCTAssertTrue(connectionSettings.isPrimaryInsecure)
        connectionSettings.paperlessURL = "http://192.168.1.100"
        XCTAssertTrue(connectionSettings.isPrimaryInsecure)

        // Secondary URL
        connectionSettings.useSecondaryURL = true
        connectionSettings.secondaryPaperlessURL = "http://localhost"
        XCTAssertFalse(connectionSettings.isSecondaryInsecure)
        connectionSettings.secondaryPaperlessURL = "http://192.168.1.50"
        XCTAssertTrue(connectionSettings.isSecondaryInsecure)
    }

    @MainActor
    func testDiagnosticsSummaryRedactsSecrets() {
        let connectionSettings = ConnectionSettings(syncRepo: nil)
        // ConnectionSettings persists to the single shared "connectionVault" Keychain item
        // (SettingsStore.testKeychainService) every test process reads from; without this, the
        // headers set below leak into whatever test next constructs a ConnectionSettings.
        defer {
            connectionSettings.primaryHeaders = [:]
            connectionSettings.secondaryHeaders = [:]
        }
        let syncSettings = SyncSettings(permissionManager: PermissionManager())
        let notificationSettings = NotificationSettings()
        let powerSettings = PowerSettings()

        connectionSettings.paperlessURL = "https://alice:supersecret@example.com/api?token=abc"
        connectionSettings.secondaryPaperlessURL = "https://bob:hunter2@example.net/path?secret=1"
        connectionSettings.apiToken = "token-value"
        connectionSettings.username = "alice"
        connectionSettings.password = "password"
        connectionSettings.primaryHeaders = ["X-Api-Key": "value"]
        connectionSettings.secondaryHeaders = ["CF-Secret": "value"]
        syncSettings.postUploadAction = PostUploadAction.keep.rawValue
        syncSettings.archiveFolderPath = "/tmp/inbox/archive"

        let summary = DiagnosticsExporter.makeConfigSummary(
            settings: DiagnosticsSettingsSources(
                connection: connectionSettings, sync: syncSettings,
                notification: notificationSettings,
                power: powerSettings
            )
        )

        XCTAssertTrue(summary.paperlessURL.hasPrefix("https://host-"))
        XCTAssertTrue(try XCTUnwrap(summary.secondaryPaperlessURL).hasPrefix("https://host-"))
        XCTAssertNotEqual(summary.paperlessURL, summary.secondaryPaperlessURL, "Two servers stay distinguishable")
        for shown in [summary.paperlessURL, summary.secondaryPaperlessURL ?? ""] {
            XCTAssertFalse(shown.contains("example") || shown.contains("alice") || shown.contains("/api"), shown)
        }
        XCTAssertTrue(summary.hasAPIToken)
        XCTAssertTrue(summary.hasUsername)
        XCTAssertTrue(summary.hasPassword)
        XCTAssertEqual(summary.primaryHeaderKeys.map { $0.hasPrefix("header-") }, [true])
        XCTAssertEqual(summary.secondaryHeaderKeys.map { $0.hasPrefix("header-") }, [true])
    }

    func testDiagnosticsRedactedURLDropsSensitiveQueryItems() {
        let redacted = DiagnosticsExporter.redactedURL("https://alice:supersecret@example.com:8443/api/documents?token=abc123&next=/inbox")

        XCTAssertEqual(redacted, "https://[REDACTED]:[REDACTED]@example.com:8443/api/documents")
        XCTAssertFalse(redacted.contains("abc123"))
        XCTAssertFalse(redacted.contains("next="))
    }

    func testLoggerRedactsAuthorizationHeadersInPersistedLogs() {
        let tokenMarker = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let basicMarker = Data("codex:\(UUID().uuidString)".utf8).base64EncodedString()

        Logger.info("Token auth Authorization: Token \(tokenMarker)", log: .network)
        Logger.error("Basic auth Authorization: Basic \(basicMarker)", log: .network)
        Logger.flush()

        // Other tests' background tasks also log, so search a wide window for this test's own lines.
        let lines = Logger.readRecentLogs(limit: 5000)
        let recentLogs = lines.joined(separator: "\n")

        XCTAssertFalse(recentLogs.contains(tokenMarker), "Token values should never be persisted verbatim in support logs.")
        XCTAssertFalse(recentLogs.contains(basicMarker), "Basic auth payloads should never be persisted verbatim in support logs.")
        XCTAssertTrue(lines.contains { $0.contains("Token auth Authorization: Token [REDACTED]") })
        XCTAssertTrue(lines.contains { $0.contains("Basic auth Authorization: Basic [REDACTED]") })
    }

    func testSupportLogsUseApplicationSupportInsteadOfTmp() throws {
        let logPath = SettingsStore.supportDirectory(forTests: false).path

        XCTAssertTrue(logPath.hasSuffix("/Library/Application Support/PaperlessSync"))
        XCTAssertTrue(try XCTUnwrap(Logger.supportLogFilePathForTesting()).hasSuffix("/Logs/paperlesssync.log"))
    }

    @MainActor
    func testDiagnosticsExportIncludesBreadcrumbTail() throws {
        let syncSettings = SyncSettings(permissionManager: PermissionManager())
        let notificationSettings = NotificationSettings()
        let powerSettings = PowerSettings()
        let dbPath = FileManager.default.temporaryDirectory.appendingPathComponent("paperlesssync-phase3-\(UUID().uuidString).db")
        let db = DatabaseManager(path: dbPath.path)
        try db.open()
        let syncRepo = CompositeSyncRepository(dbManager: db)
        let connectionSettings = ConnectionSettings(syncRepo: syncRepo)
        defer {
            db.close()
            try? FileManager.default.removeItem(at: dbPath)
        }

        _ = try syncRepo.addFile("/tmp/example.pdf", fileSize: 42, initialStatus: .pending)

        // Redirect the process-wide breadcrumb recorder to a private temp file rather than
        // writing straight into `DiagnosticsExporter.breadcrumbLogURL()` (the real
        // `Application Support/PaperlessSync/paperlesssync_crash_trace.log` the installed app owns).
        // `Logger.breadcrumbRecorder` is a singleton shared by every test in this process, so
        // writing to the production path directly — even with a backup/restore `defer` — races
        // every other test that logs a warning/error/fault through `Logger` while this test has
        // the real file open for its own synthetic content, and a killed/interrupted run skips
        // the `defer` entirely and leaves the user's real crash trace overwritten. Mirrors the
        // pattern `BreadcrumbRecorderTests` uses.
        let tempBreadcrumbDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("release-hardening-breadcrumbs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempBreadcrumbDirectory, withIntermediateDirectories: true)
        let breadcrumbURL = tempBreadcrumbDirectory.appendingPathComponent("paperlesssync_crash_trace.log")
        Logger.configureBreadcrumbRecorderForTesting(url: breadcrumbURL)
        try Data("[1] first\n[2] second\n[3] third\n".utf8).write(to: breadcrumbURL, options: .atomic)
        defer {
            // Point the singleton back at the real location for every later test in this process,
            // same as `BreadcrumbRecorderTests.tearDownWithError`.
            Logger.configureBreadcrumbRecorderForTesting(url: Logger.breadcrumbLogURL())
            try? FileManager.default.removeItem(at: tempBreadcrumbDirectory)
        }

        let exportURL = FileManager.default.temporaryDirectory.appendingPathComponent("paperlesssync-diagnostics-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: exportURL) }

        try DiagnosticsExporter.export(
            to: exportURL,
            settings: DiagnosticsSettingsSources(
                connection: connectionSettings, sync: syncSettings, notification: notificationSettings,
                power: powerSettings
            ),
            db: syncRepo,
            appSnapshot: DiagnosticsAppSnapshot(
                isSyncing: false,
                isPaused: false,
                pauseReason: nil,
                pendingCount: 1,
                failedCount: 0,
                currentNetworkID: "Office WiFi",
                networkConnected: true,
                networkPauseReason: nil,
                secondaryReachable: true,
                lowPowerMode: false,
                onBattery: false
            ),
            breadcrumbLines: 2
        )

        let data = try Data(contentsOf: exportURL)
        let bundle = try JSONDecoder().decode(DiagnosticsExporter.Bundle.self, from: data)
        XCTAssertEqual(bundle.breadcrumbs, ["[2] second", "[3] third"])
        XCTAssertEqual(bundle.queueHealth.totalPending, 1)
        // The diagnostics bundle is user-facing — people email it to support — so the Wi-Fi SSID
        // must not travel in it verbatim. This asserts the masking.
        XCTAssertEqual(bundle.runtime.currentNetworkID?.hasPrefix("network-"), true)
        XCTAssertNotEqual(bundle.runtime.currentNetworkID, "Office WiFi", "Raw SSID must never be exported")
    }

    func testRestoreDatabaseRejectsFutureSchemaBackup() throws {
        let liveURL = FileManager.default.temporaryDirectory.appendingPathComponent("paperlesssync-live-\(UUID().uuidString).db")
        let backupURL = FileManager.default.temporaryDirectory.appendingPathComponent("paperlesssync-backup-\(UUID().uuidString).db")
        defer {
            try? FileManager.default.removeItem(at: liveURL)
            try? FileManager.default.removeItem(at: backupURL)
        }

        let db = DatabaseManager(path: liveURL.path)
        try db.open()
        defer { db.close() }

        var sqlite: OpaquePointer?
        XCTAssertEqual(sqlite3_open(backupURL.path, &sqlite), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(sqlite, "PRAGMA user_version = 999;", nil, nil, nil), SQLITE_OK)
        sqlite3_close(sqlite)

        XCTAssertThrowsError(try db.restoreDatabase(from: backupURL)) { error in
            guard case DatabaseError.migrationFailed(let version, _) = error else {
                return XCTFail("Expected migrationFailed, got \(error)")
            }
            XCTAssertEqual(version, 999)
        }
    }
}
