// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
import Testing

/// Regression coverage: `handleAuthFailure` notifies "Auth failed. Sync paused." once per outage,
/// not per row/attempt that hits a 401/403. `CircuitBreaker.shouldNotifyAuthFailure` gates the alert to
/// exactly one per outage, while `recordAuthFailure` (and therefore the lockout/retry semantics
/// that let a corrected token resume) is untouched.
struct AuthFailureNotificationDedupeTests {

    private func makeRuntimeConfig() -> SyncRuntimeConfig {
        SyncRuntimeConfig(
            debounceInterval: 0,
            maxRetries: 3,
            maxFileSizeBytes: 0,
            showUploadProgress: false,
            uploadConfig: UploadConfig(
                paperlessURL: "https://example.com",
                apiToken: "",
                username: "",
                password: "",
                applyFolderTags: false,
                skipDuplicates: false,
                correspondentMappings: [:],
                folderTagRules: [:],
                filenameTagRules: [:],
                filenameCorrespondentRules: [:],
                documentTypeRules: [:],
                postUploadAction: PostUploadAction.keep.rawValue,
                archiveFolderPath: "",
                extraHeaders: [:]
            ),
            watchPaths: [],
            exclusionRules: ExclusionRules(),
            networkShouldPause: false,
            maxConcurrentUploads: 1,
            enableHashDedup: false,
            enableServerSideDedup: false,
            correspondentMappings: [:],
            notificationsEnabled: true,
            notificationMode: "both",
            pauseOnLowPowerMode: false,
            pauseOnBattery: false,
            isLowPowerMode: false,
            isOnBattery: false
        )
    }

    private func makeItem(id: Int64) -> QueueItem {
        QueueItem(
            id: id, filePath: "/tmp/auth-failure-\(id).pdf", status: .pending, retries: 0,
            lastError: nil, nextRetryAt: nil,
            createdAt: Date().timeIntervalSince1970, updatedAt: Date().timeIntervalSince1970,
            fileSize: 10, skippedReason: nil, fileHash: nil
        )
    }

    private func makeEngine(circuitBreaker: CircuitBreaker, notifier: RecordingNotifier) -> SyncEngine {
        let repo = MockQueueRepository()
        return SyncEngine(
            client: MockUploadClient(),
            syncRepo: repo,
            cacheRepo: repo,
            isOpenProvider: { true },
            notifier: notifier,
            runtimeConfigProvider: MockRuntimeConfigProvider(config: makeRuntimeConfig()),
            progressReporter: MockProgressReporter(),
            circuitBreaker: circuitBreaker
        )
    }

    private func notify(_ filename: String) -> NotificationTarget {
        NotificationTarget(filename: filename, mode: .both, enabled: true)
    }

    /// Several rows failing auth in a row — well short of the 5-failure lockout threshold — must
    /// still only notify once, not once per row.
    @Test func multipleAuthFailuresBeforeLockoutNotifyOnce() async {
        let breaker = CircuitBreaker()
        let notifier = RecordingNotifier()
        let engine = makeEngine(circuitBreaker: breaker, notifier: notifier)

        for id in 1...3 {
            _ = await engine.handleAuthFailure(
                .unauthorized, item: makeItem(id: Int64(id)), notify: notify("file\(id).pdf")
            )
        }

        #expect(notifier.failureCount == 1, "Only the first auth failure of the outage should notify")
        #expect(notifier.failureMessages == ["Auth failed. Sync paused."])
    }

    /// Retry semantics (the breaker actually tripping, the lockout) must be untouched by the
    /// notification dedupe: five consecutive failures still trip the breaker even though only
    /// the first one notified.
    @Test func breakerStillTripsAfterFiveFailuresDespiteDedupedNotification() async {
        let breaker = CircuitBreaker()
        let notifier = RecordingNotifier()
        let engine = makeEngine(circuitBreaker: breaker, notifier: notifier)

        for id in 1...5 {
            _ = await engine.handleAuthFailure(
                .unauthorized, item: makeItem(id: Int64(id)), notify: notify("file\(id).pdf")
            )
        }

        #expect(notifier.failureCount == 1, "Still exactly one notification across the whole outage")
        let lockout = await breaker.checkAuthLockout()
        #expect(lockout != nil, "Five consecutive auth failures must still trip the breaker")
    }

    /// A successful upload (a corrected token) clears the outage — the next distinct auth failure
    /// must notify again.
    @Test func successfulUploadResetsDedupeForTheNextOutage() async {
        let breaker = CircuitBreaker()
        let notifier = RecordingNotifier()
        let engine = makeEngine(circuitBreaker: breaker, notifier: notifier)

        _ = await engine.handleAuthFailure(.unauthorized, item: makeItem(id: 1), notify: notify("a.pdf"))
        #expect(notifier.failureCount == 1)

        await breaker.recordAuthSuccess()

        _ = await engine.handleAuthFailure(.unauthorized, item: makeItem(id: 2), notify: notify("b.pdf"))
        #expect(notifier.failureCount == 2, "A fresh outage after a successful upload must notify again")
    }

    /// A connection-settings change goes through `resetCircuitBreaker()`, which must also clear
    /// the notification dedupe so a still-bad token notifies again on the next attempt rather than
    /// staying silent forever after the first outage.
    @Test func settingsChangeResetResetsDedupeForTheNextOutage() async {
        let breaker = CircuitBreaker()
        let notifier = RecordingNotifier()
        let engine = makeEngine(circuitBreaker: breaker, notifier: notifier)

        _ = await engine.handleAuthFailure(.unauthorized, item: makeItem(id: 1), notify: notify("a.pdf"))
        #expect(notifier.failureCount == 1)

        await engine.resetCircuitBreaker()

        _ = await engine.handleAuthFailure(.unauthorized, item: makeItem(id: 2), notify: notify("b.pdf"))
        #expect(notifier.failureCount == 2, "resetCircuitBreaker() must also clear the notification dedupe")
    }
}
