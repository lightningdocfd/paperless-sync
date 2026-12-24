// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
import Testing

/// `resetCircuitBreaker()` lets a connection-settings change clear an auth lockout the *old*
/// value tripped, without going through the pause/resume flow. Without it, fixing a bad token or
/// URL in Settings did nothing to an already-open circuit breaker, and sync stayed locked out
/// until the lockout window expired on its own.
struct SyncEngineCircuitBreakerResetTests {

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
            notificationsEnabled: false,
            notificationMode: "both",
            pauseOnLowPowerMode: false,
            pauseOnBattery: false,
            isLowPowerMode: false,
            isOnBattery: false
        )
    }

    @Test func resetCircuitBreakerClearsAnOpenAuthLockout() async {
        let breaker = CircuitBreaker()
        // Trip the breaker the way repeated auth failures would.
        for _ in 0..<5 {
            _ = await breaker.recordAuthFailure()
        }
        let openBeforeReset = await breaker.checkAuthLockout()
        #expect(openBeforeReset != nil, "the breaker must actually be open before this test means anything")

        let mockRepo = MockQueueRepository()
        let engine = SyncEngine(
            client: MockUploadClient(),
            syncRepo: mockRepo,
            cacheRepo: mockRepo,
            isOpenProvider: { true },
            notifier: MockNotifier(),
            runtimeConfigProvider: MockRuntimeConfigProvider(config: makeRuntimeConfig()),
            progressReporter: MockProgressReporter(),
            circuitBreaker: breaker
        )

        await engine.resetCircuitBreaker()

        let openAfterReset = await breaker.checkAuthLockout()
        #expect(openAfterReset == nil, "resetCircuitBreaker() must clear the auth lockout")
    }
}
