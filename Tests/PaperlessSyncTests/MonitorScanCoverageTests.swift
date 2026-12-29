// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
import Testing

/// The dropped-event, refused-queue and failed-stream paths must not leave state that skips files at the next launch.
@MainActor
struct MonitorScanCoverageTests {
    private func tempDir(_ tag: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("\(tag)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func isolatedSettings() -> SyncSettings {
        let suite = TestDefaults.suiteName("audit-r3")
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defaults.removePersistentDomain(forName: suite)
        return SyncSettings(permissionManager: PermissionManager(defaults: defaults), defaults: defaults)
    }

    @Test func firstRunWithRefusedFilesStillRecordsSessionStart() throws {
        let db = DatabaseManager(path: ":memory:")
        try db.open()
        defer { db.close() }
        let repo = CompositeSyncRepository(dbManager: db)
        let settings = isolatedSettings()
        let lifecycle = LifecycleCoordinator(
            dbManager: db, syncRepo: repo, syncSettings: settings, notificationManager: NotificationManager())
        #expect(settings.lastRunTime == .distantPast)
        _ = repo.notifications.capacity.noteRefusal()
        lifecycle.recordRunTime()
        #expect(settings.lastRunTime != .distantPast, "the next launch must scan from the session start, not from its own launch time")
    }

    @Test func pendingCapDropDoesNotLeaveEventUncommitted() async throws {
        let intake = FileEventIntake(
            syncRepo: MockQueueRepository(), settleDelay: .seconds(30), confirmDelay: .zero,
            unstableRetryDelay: .seconds(30), minimumQuietPeriod: 0, maxPendingPaths: 0)
        defer { intake.shutdown() }
        intake.submit(path: "/nonexistent/dropped.pdf", exclusions: .none)
        for _ in 0..<500 where intake.hasUncommittedEvents { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!intake.hasUncommittedEvents, "a dropped event is covered by the resync and must not be tracked")
    }

    @Test func unstableCapDropDoesNotLeaveEventUncommitted() async throws {
        let dir = try tempDir("unstable-drop")
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("fresh.pdf").path
        try Data("x".utf8).write(to: URL(fileURLWithPath: path))
        let intake = FileEventIntake(
            syncRepo: MockQueueRepository(), settleDelay: .milliseconds(10), confirmDelay: .milliseconds(10),
            unstableRetryDelay: .seconds(30), minimumQuietPeriod: 3600, maxPendingPaths: 4, maxUnstablePaths: 0)
        defer { intake.shutdown() }
        intake.submit(path: path, exclusions: .none)
        for _ in 0..<500 where intake.hasUncommittedEvents { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!intake.hasUncommittedEvents)
    }

    @Test func failedStreamStartDoesNotCertifyScanCoverage() async throws {
        let dir = try tempDir("stream-fail")
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = isolatedSettings()
        settings.permissionManager.accessibleFolders = [dir]
        let db = DatabaseManager(path: ":memory:")
        try db.open()
        defer { db.close() }
        let monitor = FileMonitor(dependencies: FileMonitorDependencies(
            syncSettings: settings, syncRepo: CompositeSyncRepository(dbManager: db),
            permissionManager: settings.permissionManager, fileScanner: FileScanner()))
        var reports: [Bool] = []
        monitor.onScanCompletionChanged = { reports.append($0) }
        monitor.streamStarter = { _ in false }
        monitor.startMonitoring()
        defer { monitor.stopMonitoring() }
        await monitor.waitForScanForTesting()
        #expect(!reports.contains(true), "a dead stream means events after the scan are unseen, so the cutoff must not advance")
    }
}
