// SPDX-License-Identifier: GPL-3.0-only
import Observation
import XCTest

@testable import PaperlessSyncCore
@testable import PaperlessSyncShared

/// Proves the "redacted support bundle" advertised in the README actually is one.
///
/// Every test plants a unique marker in the settings/queue that feed the exporter, encodes the
/// bundle exactly as `export` does, and asserts the marker is absent from the resulting JSON.
/// Searching the serialized bytes rather than individual fields catches leaks that move between
/// keys as the bundle evolves.
@MainActor
final class DiagnosticsRedactionTests: XCTestCase {

    // MARK: - Fixtures

    /// Minimal stand-in for `SyncSettings`. The real type derives `watchPaths` from granted
    /// folder bookmarks and persists to `SettingsStore.defaults`, neither of which a redaction
    /// test should need.
    @Observable
    final class StubSyncSettings: SyncSettingsProtocol {
        var watchPaths: [String] = []
        var archiveFolderPath: String = ""
        var postUploadArchivePathIssue: String? { nil }
        var exclusionRules = ExclusionRules()
        var applyFolderTags: Bool = true
        var correspondentMappings: [String: String] = [:]
        var folderTagRules: [String: String] = [:]
        var filenameTagRules: [String: String] = [:]
        var filenameCorrespondentRules: [String: String] = [:]
        var documentTypeRules: [String: String] = [:]
        var skipDuplicates: Bool = true
        var enableHashDedup: Bool = true
        var enableServerSideDedup: Bool = false
        var maxRetries: Int = 3
        var debounceInterval: Double = 5.0
        var maxFileSizeMB: Int = 0
        var autoPauseEnabled: Bool = false
        var allowedNetworkSSID: String = ""
        var postUploadAction: String = "keep"
        var maxConcurrentUploads: Int = 3
        var autoClearDays: Int = 30
        var autoClearCount: Int = 0
        var enableSupportLogging: Bool = false
        var lastRunTime: Date = .distantPast
        var maxFileSizeBytes: Int64 { 0 }

        func addWatchPath(_ url: URL) -> Bool {
            watchPaths.append(url.path)
            return true
        }
        func removeWatchPath(_ path: String) { watchPaths.removeAll { $0 == path } }
        func setCorrespondentMapping(folder: String, correspondent: String) { correspondentMappings[folder] = correspondent }
        func removeCorrespondentMapping(folder: String) { correspondentMappings.removeValue(forKey: folder) }
        func updateLastRunTime() { lastRunTime = Date() }
    }

    struct Harness {
        let syncSettings: StubSyncSettings
        let connectionSettings: ConnectionSettings
        let notificationSettings: NotificationSettings
        let powerSettings: PowerSettings
        let generalSettings: GeneralSettings
        let repository: CompositeSyncRepository
        let database: DatabaseManager
        let databaseURL: URL
    }

    private var harnesses: [Harness] = []

    func makeHarness() throws -> Harness {
        let dbURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("paperlesssync-redaction-\(UUID().uuidString).db")
        let database = DatabaseManager(path: dbURL.path)
        try database.open()
        let repository = CompositeSyncRepository(dbManager: database)
        let harness = Harness(
            syncSettings: StubSyncSettings(),
            connectionSettings: ConnectionSettings(syncRepo: repository),
            notificationSettings: NotificationSettings(),
            powerSettings: PowerSettings(),
            generalSettings: GeneralSettings(),
            repository: repository,
            database: database,
            databaseURL: dbURL
        )
        harnesses.append(harness)
        _ = redirectBreadcrumbLog()
        return harness
    }

    private var breadcrumbDirectory: URL?

    /// Points the breadcrumb recorder at a temporary file so no test touches the app's real trail.
    func redirectBreadcrumbLog() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("redaction-breadcrumbs-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        breadcrumbDirectory = directory
        let url = directory.appendingPathComponent("paperlesssync_crash_trace.log")
        Logger.configureBreadcrumbRecorderForTesting(url: url)
        return url
    }

    override func tearDown() async throws {
        if let breadcrumbDirectory {
            Logger.configureBreadcrumbRecorderForTesting(url: Logger.breadcrumbLogURL())
            try? FileManager.default.removeItem(at: breadcrumbDirectory)
            self.breadcrumbDirectory = nil
        }
        for harness in harnesses {
            harness.database.close()
            try? FileManager.default.removeItem(at: harness.databaseURL)
        }
        harnesses.removeAll()
    }

    func makeSnapshot(networkID: String? = nil) -> DiagnosticsAppSnapshot {
        DiagnosticsAppSnapshot(
            isSyncing: false,
            isPaused: false,
            pauseReason: nil,
            pendingCount: 0,
            failedCount: 0,
            currentNetworkID: networkID,
            networkConnected: true,
            networkPauseReason: nil,
            secondaryReachable: false,
            lowPowerMode: false,
            onBattery: false
        )
    }

    /// Builds a bundle and returns it alongside its serialized form, matching what `export` writes.
    func encodedBundle(
        _ harness: Harness,
        snapshot: DiagnosticsAppSnapshot,
        breadcrumbLines: Int = 80
    ) throws -> (bundle: DiagnosticsExporter.Bundle, json: String) {
        let bundle = try DiagnosticsExporter.makeBundle(
            settings: DiagnosticsSettingsSources(
                connection: harness.connectionSettings, sync: harness.syncSettings, notification: harness.notificationSettings,
                power: harness.powerSettings
            ),
            db: harness.repository,
            appSnapshot: snapshot,
            breadcrumbLines: breadcrumbLines
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let json = try XCTUnwrap(String(bytes: try encoder.encode(bundle), encoding: .utf8))
        return (bundle, json)
    }

    // MARK: - Document paths

    func testRecentItemPathsAreMaskedInBundle() throws {
        let harness = try makeHarness()
        let marker = "AcmeClient\(UUID().uuidString.prefix(8))"
        let path = "/Users/\(marker)/Documents/\(marker)Folder/invoice.pdf"
        _ = try harness.repository.addFile(path, fileSize: 128, initialStatus: .pending)

        let result = try encodedBundle(harness, snapshot: makeSnapshot())

        XCTAssertFalse(result.json.contains(marker), "Absolute document paths must not appear in the bundle")
        XCTAssertFalse(result.json.contains("invoice"), "The filename must not appear either")
        let shown = try XCTUnwrap(result.bundle.recentItems.first?.filePath)
        XCTAssertTrue(shown.hasPrefix("file-") && shown.hasSuffix(".pdf"), "Expected a hashed name keeping the extension: \(shown)")
    }

    /// Item 10: `lastError` and `skippedReason` are free text, not a dedicated path field like
    /// `filePath` — before the fix they went through `Logger.redact` only, which strips
    /// credentials but does not touch a path, so a message like "moved to /Users/<name>/..."
    /// still leaked the directory structure into a bundle otherwise advertised as redacted.
    func testLastErrorAndSkippedReasonPathsAreMaskedInBundle() throws {
        let harness = try makeHarness()
        let marker = "AcmeClient\(UUID().uuidString.prefix(8))"
        let errorPath = "/Users/\(marker)/Documents/errors/rejected.pdf"
        let skippedPath = "/Users/\(marker)/Documents/archive/already-there.pdf"
        _ = try harness.repository.addFile("/tmp/failed-item.pdf", fileSize: 10, initialStatus: .pending)
        _ = try harness.repository.addFile("/tmp/skipped-item.pdf", fileSize: 10, initialStatus: .pending)

        let items = try harness.repository.getHistory(limit: 10)
        let failedItem = try XCTUnwrap(items.first { $0.filePath == "/tmp/failed-item.pdf" })
        let skippedItem = try XCTUnwrap(items.first { $0.filePath == "/tmp/skipped-item.pdf" })

        try harness.repository.setStatus(
            id: failedItem.id, status: .failed,
            error: "Failed to move file to \(errorPath): permission denied",
            nextRetry: nil, incrementRetry: false
        )
        try harness.repository.setSkipped(id: skippedItem.id, reason: "Duplicate of \(skippedPath)")

        let result = try encodedBundle(harness, snapshot: makeSnapshot())

        XCTAssertFalse(result.json.contains(marker), "A path embedded in free text must not leak the account/directory name")
        let failedEntry = try XCTUnwrap(result.bundle.recentItems.first { $0.id == failedItem.id })
        let skippedEntry = try XCTUnwrap(result.bundle.recentItems.first { $0.id == skippedItem.id })
        XCTAssertFalse(result.json.contains("rejected.pdf") || result.json.contains("already-there"))
        XCTAssertTrue(try XCTUnwrap(failedEntry.lastError).hasSuffix(": permission denied"))
        XCTAssertTrue(try XCTUnwrap(skippedEntry.skippedReason).hasPrefix("Duplicate of file-"))
    }

    // MARK: - Watch and archive paths

    func testWatchPathsAreMaskedInBundle() throws {
        let harness = try makeHarness()
        let marker = "accountname\(UUID().uuidString.prefix(8))"
        harness.syncSettings.watchPaths = ["/Users/\(marker)/Documents/Inbox"]

        let result = try encodedBundle(harness, snapshot: makeSnapshot())

        XCTAssertFalse(result.json.contains(marker), "The home directory (and therefore the account name) must not leak")
        XCTAssertFalse(result.json.contains("Inbox"), "Folder names must not leak")
        XCTAssertEqual(result.bundle.config.watchPaths.count, 1)
        XCTAssertTrue(try XCTUnwrap(result.bundle.config.watchPaths.first).hasPrefix("folder-"))
    }

    func testArchiveFolderPathIsMaskedInBundle() throws {
        let harness = try makeHarness()
        let marker = "archiveowner\(UUID().uuidString.prefix(8))"
        harness.syncSettings.archiveFolderPath = "/Users/\(marker)/Documents/Archive"

        let result = try encodedBundle(harness, snapshot: makeSnapshot())

        XCTAssertFalse(result.json.contains(marker))
        XCTAssertTrue(try XCTUnwrap(result.bundle.config.archiveFolderPath).hasPrefix("folder-"))
        XCTAssertFalse(result.json.contains("Archive"))
    }

    // MARK: - Filenames, hosts and usernames together

    func testBundleContainsNoFilenamesFoldersUsernamesOrServerHost() throws {
        let harness = try makeHarness()
        harness.connectionSettings.paperlessURL = "https://paperless.home.example:8443/sub"
        defer { harness.connectionSettings.paperlessURL = "" }
        harness.syncSettings.watchPaths = ["/Users/Test_User/Documents/Family Scans"]
        harness.syncSettings.archiveFolderPath = "/Users/Test_User/Documents/Filed Away"
        _ = try harness.repository.addFile(
            "/Users/Test_User/Documents/Family Scans/Tax Return 2025.pdf", fileSize: 9, initialStatus: .pending)
        let item = try XCTUnwrap(try harness.repository.getHistory(limit: 5).first)
        try harness.repository.setStatus(
            id: item.id, status: .failed,
            error: "Upload to https://paperless.home.example:8443/sub failed for "
                + "/Users/Test_User/Documents/Family Scans/Tax Return 2025.pdf",
            nextRetry: nil, incrementRetry: false)

        let result = try encodedBundle(harness, snapshot: makeSnapshot())

        for leak in [
            "Tax Return", "2025.pdf", "someone", "Family", "Filed Away", "paperless.home", "home.example", "8443", "/sub"
        ] {
            XCTAssertFalse(result.json.contains(leak), "\(leak) leaked into the bundle")
        }
        XCTAssertTrue(result.bundle.config.paperlessURL.hasPrefix("https://host-"))
        XCTAssertTrue(result.bundle.recentItems.contains { $0.status == "failed" && $0.lastError != nil })
    }

    func testBreadcrumbFilenamesAreHashedInBundle() throws {
        let harness = try makeHarness()
        let breadcrumbURL = redirectBreadcrumbLog()
        let planted = "[1] boot\n[2] Failed to move .../Tax Return 2025.pdf to /Users/Test_User/Archive/x.pdf\n"
        try Data(planted.utf8).write(to: breadcrumbURL, options: .atomic)

        let result = try encodedBundle(harness, snapshot: makeSnapshot(), breadcrumbLines: 10)

        for leak in ["Tax Return", "someone", "Archive", "x.pdf"] { XCTAssertFalse(result.json.contains(leak), leak) }
        XCTAssertTrue(result.bundle.breadcrumbs.contains { $0.contains("[1] boot") })
    }

    // MARK: - Network identifier

    func testCurrentNetworkIDIsHashedInBundle() throws {
        let harness = try makeHarness()
        let ssid = "HomeNet-\(UUID().uuidString.prefix(8))"

        let result = try encodedBundle(harness, snapshot: makeSnapshot(networkID: ssid))

        XCTAssertFalse(result.json.contains(ssid), "The raw SSID is geolocatable and must never be exported")
        let masked = try XCTUnwrap(result.bundle.runtime.currentNetworkID)
        XCTAssertTrue(masked.hasPrefix("sha256:"), "Expected a digest, got: \(masked)")
    }

    func testMaskedNetworkIDIsStableAndDistinguishesNetworks() {
        let first = DiagnosticsExporter.maskedNetworkID("Office WiFi")
        XCTAssertEqual(first, DiagnosticsExporter.maskedNetworkID("Office WiFi"), "Digest must be stable across reports")
        XCTAssertNotEqual(first, DiagnosticsExporter.maskedNetworkID("Cafe WiFi"), "Different networks must stay distinguishable")
        XCTAssertNil(DiagnosticsExporter.maskedNetworkID(nil))
        XCTAssertNil(DiagnosticsExporter.maskedNetworkID(""))
        XCTAssertEqual(DiagnosticsExporter.maskedNetworkID("Ethernet"), "Ethernet", "Fixed placeholder is not user data")
    }

    // MARK: - Routing rules

    func testRoutingRuleContentIsReplacedByShapeSummary() throws {
        let harness = try makeHarness()
        let employer = "Employer\(UUID().uuidString.prefix(8))"
        let client = "Client\(UUID().uuidString.prefix(8))"
        harness.syncSettings.correspondentMappings = ["\(employer)Folder": client]
        harness.syncSettings.folderTagRules = ["\(employer)Scans": "tag-\(client)"]
        harness.syncSettings.filenameTagRules = ["*\(client)*": "invoices"]
        harness.syncSettings.filenameCorrespondentRules = ["\(client)-*.pdf": employer]
        harness.syncSettings.documentTypeRules = ["\(employer)*": "Invoice"]

        let result = try encodedBundle(harness, snapshot: makeSnapshot())

        XCTAssertFalse(result.json.contains(employer), "Rule text naming an employer must not be exported")
        XCTAssertFalse(result.json.contains(client), "Rule text naming a client must not be exported")

        // The shape survives so support can still spot a misconfigured rule set.
        XCTAssertEqual(result.bundle.config.filenameTagRules.count, 1)
        XCTAssertEqual(result.bundle.config.filenameTagRules.wildcardKeys, 1)
        XCTAssertEqual(result.bundle.config.correspondentMappings.wildcardKeys, 0)
    }

    func testRuleSummaryFlagsEmptyValues() {
        let summary = DiagnosticsExporter.summarizeRules(["a": "tag", "b": "  ", "c*": ""])
        XCTAssertEqual(summary.count, 3)
        XCTAssertEqual(summary.emptyValues, 2)
        XCTAssertEqual(summary.wildcardKeys, 1)
        XCTAssertEqual(summary.keyLengths, [1, 1, 2])
    }

    // MARK: - Breadcrumbs

    func testBreadcrumbsAreRedactedBeforeExport() throws {
        let harness = try makeHarness()
        let secret = "PlantedSecret\(UUID().uuidString)"
        let breadcrumbURL = redirectBreadcrumbLog()

        // Any local process can write this file; a bundle claiming to be redacted must not
        // forward whatever it finds there verbatim.
        let planted = """
        [1] boot
        [2] Authorization: Bearer \(secret)
        [3] {"access_token":"\(secret)"}
        """
        try Data(planted.utf8).write(to: breadcrumbURL, options: .atomic)

        let result = try encodedBundle(harness, snapshot: makeSnapshot(), breadcrumbLines: 10)

        XCTAssertFalse(result.json.contains(secret), "Planted breadcrumb content must be redacted before export")
        XCTAssertTrue(result.bundle.breadcrumbs.contains { $0.contains("[REDACTED]") })
        XCTAssertTrue(result.bundle.breadcrumbs.contains { $0.contains("[1] boot") }, "Benign breadcrumbs stay readable")
    }

    // MARK: - File permissions

    func testExportedBundleIsOwnerReadableOnly() throws {
        let harness = try makeHarness()
        let exportURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("paperlesssync-perm-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: exportURL) }

        try DiagnosticsExporter.export(
            to: exportURL,
            settings: DiagnosticsSettingsSources(
                connection: harness.connectionSettings, sync: harness.syncSettings, notification: harness.notificationSettings,
                power: harness.powerSettings
            ),
            db: harness.repository,
            appSnapshot: makeSnapshot()
        )

        let attributes = try FileManager.default.attributesOfItem(atPath: exportURL.path)
        let permissions = try XCTUnwrap(attributes[.posixPermissions] as? NSNumber)
        XCTAssertEqual(permissions.int16Value, 0o600, "Support bundles must not be world-readable")
    }

    func testExportOverwritesExistingBundleAndTightensPermissions() throws {
        let harness = try makeHarness()
        let exportURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("paperlesssync-perm-existing-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: exportURL) }

        // A stale, world-readable file from an earlier export must not keep its mode.
        FileManager.default.createFile(atPath: exportURL.path, contents: Data("{}".utf8), attributes: [.posixPermissions: 0o644])

        try DiagnosticsExporter.export(
            to: exportURL,
            settings: DiagnosticsSettingsSources(
                connection: harness.connectionSettings, sync: harness.syncSettings, notification: harness.notificationSettings,
                power: harness.powerSettings
            ),
            db: harness.repository,
            appSnapshot: makeSnapshot()
        )

        let attributes = try FileManager.default.attributesOfItem(atPath: exportURL.path)
        let permissions = try XCTUnwrap(attributes[.posixPermissions] as? NSNumber)
        XCTAssertEqual(permissions.int16Value, 0o600)
    }
}
