// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing

@testable import PaperlessSyncCore
@testable import PaperlessSyncShared

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func bump() { lock.lock(); n += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
}

struct LifecycleHardeningTests {
    @Test func stoppedWatchdogNeverStartsLoopOrRestarts() async throws {
        let polls = Counter()
        let restarts = Counter()
        let watchdog = LivenessWatchdog(
            staleThreshold: 0,
            tickInterval: 0.01,
            lastCycleStart: { polls.bump(); return nil },
            isSupposedToRun: { true },
            setStalled: { _ in },
            attemptRestart: { restarts.bump() }
        )
        await watchdog.stop()
        await watchdog.start()
        try await Task.sleep(for: .milliseconds(150))
        await watchdog.checkOnce()
        #expect(polls.value == 0)
        #expect(restarts.value == 0)
    }

    @Test(arguments: ["/Users/Test_User/Archive..2026", "/Users/Test_User/a..b/c", "/Users/Test_User/Archive.."])
    func dotDotInsideNameIsAccepted(path: String) {
        #expect(PostUploadPathValidator.resolvedArchiveFolderPath(path) != nil)
    }

    @Test(arguments: ["/Users/Test_User/../etc", "/Users/Test_User/Archive/..", "~/../x", "/../x"])
    func dotDotComponentIsRejected(path: String) {
        #expect(PostUploadPathValidator.resolvedArchiveFolderPath(path) == nil)
    }

    @MainActor @Test func cancelledTokenSuppressesInitialEmit() async throws {
        let calls = Counter()
        let token = observeChanges(emitInitial: true, { 1 }, onChange: { _ in calls.bump() })
        token.cancel()
        try await Task.sleep(for: .milliseconds(100))
        #expect(calls.value == 0)
    }

    @Test func breadcrumbRewriteKeepsPrivateModeAndRunsOncePerBatch() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bc-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("trace.log")
        let recorder = BreadcrumbRecorder(url: url)
        for i in 0...BreadcrumbRecorder.rewriteThreshold {
            recorder.record(level: "INFO", category: "t", message: "line \(i)")
        }
        recorder.flush()
        func lineCount() throws -> Int {
            try String(contentsOf: url, encoding: .utf8).split(separator: "\n").count
        }
        #expect(try lineCount() == BreadcrumbRecorder.maxLines)
        for i in 0..<10 { recorder.record(level: "INFO", category: "t", message: "more \(i)") }
        recorder.flush()
        #expect(try lineCount() == BreadcrumbRecorder.maxLines + 10)
        let perms = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        #expect(perms == 0o600)
    }

    @MainActor @Test func negativeElapsedTimeIsNotACrash() {
        let defaults = SettingsStore.defaults
        defaults.set(true, forKey: PaperlessSyncApp.crashRunningKey)
        defaults.set(Date().addingTimeInterval(3600), forKey: PaperlessSyncApp.crashLastLaunchKey)
        defaults.set(2, forKey: PaperlessSyncApp.crashCountKey)
        _ = PaperlessSyncApp.checkCrashStatus()
        PaperlessSyncApp.cancelStabilityReset()
        #expect(defaults.integer(forKey: PaperlessSyncApp.crashCountKey) == 0)
        defaults.set(false, forKey: PaperlessSyncApp.crashRunningKey)
        PaperlessSyncApp.resetCrashLoopState()
    }

    @MainActor @Test func saveBookmarkSucceedsForPlainURL() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pm-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = TestDefaults.suiteName("pm-test")
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let manager = PermissionManager(defaults: defaults, bookmarksKey: "k")
        #expect(manager.saveBookmark(for: dir))
        #expect(manager.accessibleFolders.contains { $0.path == dir.path })
    }
}
