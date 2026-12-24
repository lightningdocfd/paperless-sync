// SPDX-License-Identifier: GPL-3.0-only
@testable import PaperlessSyncCore
import XCTest

/// Stress, second half: primary/secondary failover and the scope of auth-pause/circuit
/// breaking. `MetadataRoutingStressTests.swift` covers metadata resolution and routing rules,
/// which need only `LoopbackTestServer`; these need `NetworkMonitor`/`ConnectionSettings` because
/// server selection lives in `DefaultSyncRuntimeConfigProvider`
/// (`Utilities/Sync/SyncEngineDependencies.swift`).
@MainActor
final class MetadataFailoverStressTests: XCTestCase {

    // MARK: - (f) Failover selects the secondary and recovers automatically

    /// Primary unreachable + secondary reachable must route uploads to the secondary using ONLY
    /// the secondary's own custom headers -- never the primary's (this doubles as (g)'s "no
    /// credential/header crosses to the other host"). When the primary becomes reachable again,
    /// the very next config read must flip back to it with no manual intervention: selection is
    /// re-derived fresh on every call from `NetworkMonitor.isPrimaryReachable`, so there is
    /// nothing to "reset" -- this compresses the scenario's "refused for 5s then recovers" into
    /// two direct reachability states rather than a real 5-second sleep, since the code path that
    /// matters (`DefaultSyncRuntimeConfigProvider.currentSyncRuntimeConfig`) is not time-based.
    func testFailoverSelectsSecondaryHeadersOnlyAndRecoversAutomatically() async throws {
        let permissionManager = PermissionManager()
        let syncSettings = SyncSettings(permissionManager: permissionManager)
        let notificationSettings = NotificationSettings()
        let powerSettings = PowerSettings()
        let generalSettings = GeneralSettings()

        let connectionSettings = ConnectionSettings()
        // ConnectionSettings persists to the single shared "connectionVault" Keychain item
        // (SettingsStore.testKeychainService) every test process reads from; without this, the
        // headers set below leak into whatever test next constructs a ConnectionSettings.
        defer {
            connectionSettings.primaryHeaders = [:]
            connectionSettings.secondaryHeaders = [:]
        }
        connectionSettings.paperlessURL = "http://primary.invalid"
        connectionSettings.secondaryPaperlessURL = "http://secondary.invalid"
        connectionSettings.useSecondaryURL = true
        connectionSettings.primaryHeaders = ["X-Api-Token": "primary-secret"]
        connectionSettings.secondaryHeaders = ["X-Api-Token": "secondary-secret"]

        let networkMonitor = NetworkMonitor(
            dependencies: NetworkMonitorDependencies(connectionSettings: connectionSettings, syncSettings: syncSettings)
        )
        let powerMonitor = PowerMonitor()

        let provider = DefaultSyncRuntimeConfigProvider(dependencies: SyncRuntimeConfigProviderDependencies(
            connectionSettings: connectionSettings, syncSettings: syncSettings,
            notificationSettings: notificationSettings, powerSettings: powerSettings,
            generalSettings: generalSettings, networkMonitor: networkMonitor, powerMonitor: powerMonitor
        ))

        // Primary refused, secondary healthy.
        networkMonitor.isPrimaryReachable = false
        networkMonitor.isSecondaryReachable = true

        let duringOutage = await provider.currentSyncRuntimeConfig()
        XCTAssertEqual(duringOutage.uploadConfig.paperlessURL, "http://secondary.invalid")
        XCTAssertEqual(
            duringOutage.uploadConfig.extraHeaders, ["X-Api-Token": "secondary-secret"],
            "only the secondary's own headers may be sent while failed over"
        )
        XCTAssertNotEqual(
            duringOutage.uploadConfig.extraHeaders["X-Api-Token"], "primary-secret",
            "the primary's SSO-bypass header must never reach the secondary host"
        )

        // Primary recovers.
        networkMonitor.isPrimaryReachable = true

        let afterRecovery = await provider.currentSyncRuntimeConfig()
        XCTAssertEqual(afterRecovery.uploadConfig.paperlessURL, "http://primary.invalid", "primary is always preferred once reachable again")
        XCTAssertEqual(afterRecovery.uploadConfig.extraHeaders, ["X-Api-Token": "primary-secret"])
    }

    /// `remote_manifest` (the local dedup table `CacheRepository` reads/writes) has no
    /// server-URL column, only the per-server document id -- see `CacheRepository.swift`.
    /// `done` rows also back local dedup via their stored hashes. A hash recorded
    /// from an upload that actually landed on the SECONDARY is therefore treated as
    /// already-remote for every later attempt, including one that would otherwise target the
    /// PRIMARY. This pins that as the app's actual (if implicit) policy: dedup is scoped to this
    /// Paperless Sync install, not to which of primary/secondary a file landed on, so a `done` on the
    /// secondary does NOT get re-uploaded to the primary later.
    func testDedupStateIsGlobalNotPerServerByDesign() throws {
        let dbManager = DatabaseManager(path: ":memory:")
        try dbManager.open()
        defer { dbManager.close() }
        let cacheRepo = CacheRepository(dbManager: dbManager)

        try cacheRepo.replaceRemoteManifest(checksums: ["hash-uploaded-to-secondary": 77])

        XCTAssertTrue(
            cacheRepo.isChecksumRemote("hash-uploaded-to-secondary"),
            "a hash recorded from any server counts as already-remote for every future upload attempt"
        )
    }

    // MARK: - (g) Auth-pause is global, not per-server

    /// `SyncEngine` holds exactly one `CircuitBreaker` instance regardless of which URL
    /// `currentSyncRuntimeConfig()` selects on a given cycle (see `SyncEngine.swift`'s
    /// `circuitBreaker` property and `SyncEngine+Confirmation.swift`'s `recordAuthFailure()`
    /// call). Five 401s recorded while the engine happened to be pointed at the primary must
    /// still lock out the very next cycle even if server selection has since flipped to the
    /// secondary -- there is no per-server breaker to bypass.
    func testAuthLockoutIsGlobalAcrossServerSelection() async {
        let breaker = CircuitBreaker()

        var tripped = false
        for _ in 0..<5 {
            let result = await breaker.recordAuthFailure()
            tripped = tripped || result.tripped
        }
        XCTAssertTrue(tripped, "5 consecutive auth failures must trip the breaker")

        let lockedOut = await breaker.checkAuthLockout()
        XCTAssertNotNil(
            lockedOut,
            "the lockout must still be in effect for whatever the NEXT cycle's target is -- primary or "
                + "secondary -- since there is only one breaker instance shared across every target URL"
        )
    }

    /// The global failure counter (as opposed to the auth-specific one above) closes itself on
    /// the very next success with no manual reset -- `SyncEngine+Cycle.swift` calls
    /// `recordGlobalSuccess()` after each batch item that succeeds. This is exactly the shape of
    /// the failover scenario: uploads to a refused primary accumulate failures, then the first
    /// upload that succeeds against the secondary clears the counter automatically.
    func testGlobalFailureCounterClosesOnNextSuccessWithoutManualReset() async {
        let breaker = CircuitBreaker()

        // Failures accumulate (below the trip threshold) while the primary is refusing connections.
        let trippedEarly = await breaker.recordGlobalFailures(10)
        XCTAssertFalse(trippedEarly, "10 failures alone must not trip the 20-failure global threshold")

        // The first upload against the now-reachable secondary succeeds.
        await breaker.recordGlobalSuccess()

        // A further burst of failures that would have tripped the breaker on top of the
        // un-reset earlier count must NOT trip it now that the counter has been cleared.
        let trippedAfterReset = await breaker.recordGlobalFailures(15)
        XCTAssertFalse(
            trippedAfterReset,
            "recordGlobalSuccess() must have closed the breaker automatically -- 15 new failures alone stay under the 20 threshold"
        )
    }
}
