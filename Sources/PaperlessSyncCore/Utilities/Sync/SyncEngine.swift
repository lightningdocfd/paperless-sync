// SPDX-License-Identifier: GPL-3.0-only
import CryptoKit
import Foundation
import PaperlessSyncShared

/// What a user-facing outcome needs: the name to show and whether/how to show it.
///
/// These three values are derived together from the queue row and the runtime config, and every
/// outcome path — success, duplicate, failure — needs all three. Passing them as one value keeps
/// them from drifting apart across the call chain.
struct NotificationTarget: Sendable {
    let filename: String
    let mode: NotificationMode
    let enabled: Bool
}

/// Main synchronization engine for Paperless Sync.
/// Orchestrates pause management, cycle scheduling, and batch processing.
/// Delegates pause/resume concerns to PauseManager and cycle delays to CycleScheduler.
actor SyncEngine {
    /// How long a row may sit `processing` before `resetExpiredLeases` reclaims it as abandoned.
    /// Comfortably above `UploadConfirmationPolicy.confirmationTimeout` (3600s), since a row can
    /// legitimately sit in `processing` for the whole poll loop plus an upload's own duration.
    static let processingLeaseTimeout: Double = 3900

    var isRunning = false
    /// Identifies the loop that currently owns `isRunning`; `start()` takes a new value and `stop()` invalidates it.
    private var loopGeneration = 0
    /// True while a `start()` loop body is executing, so a successor waits for it instead of overlapping.
    private var loopBodyGeneration: Int?
    private var isShutDown = false
    fileprivate var manifestSourceLoaded = false
    private var loopTaskHash: Int?
    private var loopExitWaiters: [CheckedContinuation<Void, Never>] = []
    /// The loop task a watchdog restart started; `stop()` cancels it so shutdown reaches in-flight uploads.
    var watchdogLoopTask: Task<Void, Never>?

    /// The moment the most recent cycle began work or last showed progress: when `processBatch`
    /// was invoked, restamped each time an item in that batch finishes (see `markCycleActivity()`
    /// and its call site in `SyncEngine+Cycle.swift.runUploads`). `LivenessWatchdog` compares it
    /// against "now" to notice a loop that is running but doing nothing, including a `start()` that
    /// bailed out before this was set. Per-item restamping keeps a long but healthy batch (up to
    /// `PaperlessTransport`'s 3600s resource timeout) from looking like a stall.
    private(set) var lastCycleStartedAt: Date?

    /// Restamps `lastCycleStartedAt` to now, as proof of progress. `private(set)` on the property
    /// itself only grants same-file write access, so `SyncEngine+Cycle.swift.runUploads` — a
    /// different file — goes through this rather than widening the property's access.
    func markCycleActivity() {
        lastCycleStartedAt = Date()
    }
    let client: any PaperlessUploading
    let syncRepo: any SyncRepositoryProtocol
    let cacheRepo: any CacheRepositoryProtocol
    let isOpenProvider: @Sendable () -> Bool
    let notifier: any NotificationSending
    let runtimeConfigProvider: any SyncRuntimeConfigProviding
    let progressReporter: any SyncProgressReporting
    let circuitBreaker: CircuitBreaker
    var forceNextSync = false
    let pauseManager: PauseManager
    let cycleScheduler: CycleScheduler

    // // Upload concurrency
    var activeUploads = Set<Int64>()

    /// Hashes that a row claimed in this batch has passed local dedup for and is uploading, keyed
    /// by row id so `processItem`'s `defer` releases the reservation however the item finishes.
    ///
    /// `checkDeduplicate` only trusts a `done` row, so two rows with identical content in the same
    /// batch would both upload. This in-memory reservation closes that window: the losing row is
    /// deferred back to `pending` and re-evaluated next cycle. See `checkDeduplicate` in
    /// `SyncEngine+Upload.swift`.
    var inFlightUploadHashesByItemID: [Int64: String] = [:]

    // Phase 4: Snapshot State
    var snapshotRefreshNeeded = true
    var lastSnapshotRefresh: Date?
    /// The Paperless URL the current snapshot was fetched from. `snapshotNeedsRefresh` is
    /// otherwise time-only, so switching the primary/secondary server (or editing the URL) kept
    /// serving dedup decisions against the OLD server's manifest until the hour-long cache expired
    /// on its own — silently skipping uploads to the new server as "already there".
    var lastSnapshotURL: String?

    init(
        client: any PaperlessUploading,
        syncRepo: any SyncRepositoryProtocol,
        cacheRepo: any CacheRepositoryProtocol,
        isOpenProvider: @Sendable @escaping () -> Bool,
        notifier: any NotificationSending,
        runtimeConfigProvider: any SyncRuntimeConfigProviding,
        progressReporter: any SyncProgressReporting,
        circuitBreaker: CircuitBreaker = CircuitBreaker()
    ) {
        self.client = client
        self.syncRepo = syncRepo
        self.cacheRepo = cacheRepo
        self.isOpenProvider = isOpenProvider
        self.notifier = notifier
        self.runtimeConfigProvider = runtimeConfigProvider
        self.progressReporter = AggregatingProgressReporter(base: progressReporter)
        self.circuitBreaker = circuitBreaker
        self.pauseManager = PauseManager()
        self.cycleScheduler = CycleScheduler()
        if isOpenProvider() {
            manifestSourceLoaded = true
            lastSnapshotURL = Self.trustedManifestSource(cacheRepo)
        }
    }

    /// Runs a cycle now, bypassing power checks once; clears a breaker pause, never a manual one.
    func forceSync() async {
        await resetCircuitBreaker()
        if await pauseManager.isPaused { Logger.info("Force sync ignored while paused", log: .sync); triggerSync(); return }
        forceNextSync = true
        triggerSync()
        Logger.info("Force sync requested (bypassing power checks)", log: .sync)
    }

    // swiftlint:disable:next cyclomatic_complexity
    func start() async {
        guard !isRunning, !isShutDown else { return }

        guard isOpenProvider() else {
            Logger.fault("SyncEngine cannot start: Database is not open.", log: .sync)
            // Logging alone left the status menu reading "Idle" — nothing else ever learns the
            // loop never began. Reuse the existing engineStalled channel (SyncStatus.engineStalled
            // -> AppController.engineStalledActive -> AppPauseReason.engineStalled) so this
            // failure is visible the same way a tripped circuit breaker already is, rather than
            // silently leaving `isRunning` false forever.
            await progressReporter.setEngineStalled(true)
            return
        }

        adoptManifestSourceIfNeeded()
        isRunning = true
        loopGeneration += 1
        let generation = loopGeneration

        // A previous loop invalidated by `stop()` may still be inside `processBatch`; wait it out.
        while loopBodyGeneration != nil {
            await withCheckedContinuation { loopExitWaiters.append($0) }
        }
        guard isRunning, !isShutDown, loopGeneration == generation, !Task.isCancelled else {
            if loopGeneration == generation { isRunning = false }
            return
        }
        loopBodyGeneration = generation
        loopTaskHash = withUnsafeCurrentTask { $0?.hashValue }
        defer {
            loopBodyGeneration = nil
            loopTaskHash = nil
            let waiters = loopExitWaiters
            loopExitWaiters = []
            waiters.forEach { $0.resume() }
            if loopGeneration == generation { isRunning = false }
        }

        lastCycleStartedAt = nil
        // Clear a stall a previous failed `start()` (or a tripped circuit breaker) may have left
        // set, now that the loop is actually about to run.
        if await !pauseManager.isPausedByBreaker { await progressReporter.setEngineStalled(false) }
        Logger.info("SyncEngine started", log: .sync)

        var authLockoutWasActive = false
        while isRunning && loopGeneration == generation && !Task.isCancelled {
            let cycleID = UUID()
            let paused = await pauseManager.isPaused
            if paused {
                await cycleScheduler.waitForNextCycleSignal(timeout: .seconds(2))
                if Task.isCancelled { break }
                continue
            }

            if await authLockoutHoldsCycle(wasActive: &authLockoutWasActive) {
                if Task.isCancelled { break }
                continue
            }

            let start = Date()
            let result = await processBatch(cycleID: cycleID)
            let duration = Date().timeIntervalSince(start)

            if result.total > 0 {
                Logger.logSyncEvent(.cycleEnd(
                    id: cycleID, successCount: result.success, failedCount: result.failed,
                    skippedCount: result.skipped, duration: duration
                ))
            }

            let jitter = Double.random(in: 0...1.0)
            await cycleScheduler.waitForNextCycleSignal(timeout: .milliseconds(Int((2.0 + jitter) * 1000)))
            if Task.isCancelled { break }
        }

        Logger.info("SyncEngine stopped", log: .sync)
    }

    /// Invalidates the loop and returns once the batch body of every loop it invalidated has exited
    /// (never waits on a newer loop, nor on itself when called from the loop).
    func stop() async {
        isRunning = false
        loopGeneration += 1
        watchdogLoopTask?.cancel()
        watchdogLoopTask = nil
        Task {
            await cycleScheduler.cancelDelay()
            await progressReporter.setAuthPauseActive(false)
        }
        let calledFromLoop = withUnsafeCurrentTask { $0?.hashValue } == loopTaskHash
        let invalidatedBefore = loopGeneration
        while let owner = loopBodyGeneration, owner < invalidatedBefore, !calledFromLoop {
            await withCheckedContinuation { loopExitWaiters.append($0) }
        }
    }

    func setPaused(_ paused: Bool) async {
        if paused { forceNextSync = false }
        let applied = await pauseManager.setPaused(paused,
            circuitBreakerReset: { [weak self] in
                guard let self else { return }
                await self.circuitBreaker.reset()
            },
            progressReporterReset: { [weak self] in
                guard let self else { return }
                await self.progressReporter.setAuthPauseActive(false)
            },
            stallClear: { [weak self] in
                guard let self else { return }
                await self.progressReporter.setEngineStalled(false)
            }
        )
        if !paused && applied {
            triggerSync()
        }
        Logger.info(paused ? "SyncEngine paused" : (applied ? "SyncEngine resumed" : "SyncEngine resume superseded"), log: .sync)
    }

    func triggerSync() {
        Task {
            await cycleScheduler.triggerSync()
        }
    }

    /// Resets the circuit breaker and the pause and stall flag a trip set, leaving a manual pause alone.
    func resetCircuitBreaker() async {
        await circuitBreaker.reset()
        await progressReporter.setAuthPauseActive(false)
        if await pauseManager.isPausedByBreaker {
            await pauseManager.setPausedByBreaker(false)
            await progressReporter.setEngineStalled(false)
            triggerSync()
        }
    }

    // periphery:ignore - test hook: lets tests await the next scheduled cycle deterministically
    func waitForNextCycleSignal(timeout: Duration) async {
        await cycleScheduler.waitForNextCycleSignal(timeout: timeout)
    }

    // periphery:ignore - test hook: runs one batch synchronously without the cycle scheduler
    func runOneBatchForTesting() async {
        _ = await processBatch(cycleID: UUID())
    }

    // MARK: - Batch Processing

    var snapshotNeedsRefresh: Bool {
        snapshotRefreshNeeded
            || (lastSnapshotRefresh.map { Date().timeIntervalSince($0) > 3600 } ?? true)
    }

    func shouldPauseForPower(cfg: SyncRuntimeConfig) -> Bool {
        (cfg.pauseOnLowPowerMode && cfg.isLowPowerMode)
            || (cfg.pauseOnBattery && cfg.isOnBattery)
    }

    struct BatchResult {
        let success: Int
        let failed: Int
        let skipped: Int
        /// Subset of `failed` caused by 401/403; excluded from the global failure breaker.
        var authFailed = 0
        /// Subset of `skipped`: uploads the server accepted and parked for confirmation.
        var accepted = 0
        var total: Int { success + failed + skipped }

        static let empty = BatchResult(success: 0, failed: 0, skipped: 0)

        func adding(_ other: BatchResult) -> BatchResult {
            BatchResult(
                success: success + other.success, failed: failed + other.failed, skipped: skipped + other.skipped,
                authFailed: authFailed + other.authFailed, accepted: accepted + other.accepted
            )
        }
    }

    func processBatch(cycleID: UUID) async -> BatchResult {
        var confirmationResult = BatchResult.empty
        lastCycleStartedAt = Date()

        do {
            let syncCfg = await runtimeConfigProvider.currentSyncRuntimeConfig()

            if syncCfg.networkShouldPause {
                forceNextSync = false
                return .empty
            }

            if await shouldSkipCycleForPower(syncCfg: syncCfg) { return .empty }
            if forceNextSync { forceNextSync = false }

            let notifMode = NotificationMode(rawValue: syncCfg.notificationMode) ?? .both

            // `resetAllProcessingItems` only ever runs once, at startup, so a row that crashes or
            // hangs mid-upload after that point stays claimed forever and is never retried. Sweep
            // for that every cycle instead; the lease is generous (65 minutes) so it never reclaims
            // a row a live upload still holds.
            syncRepo.resetExpiredLeases(leaseTimeout: Self.processingLeaseTimeout)

            // Settle anything the server already has before spending slots on new bytes. These rows
            // are not uploads — they cost one GET each — so they run outside the upload task group.
            confirmationResult = await processAwaitingConfirmations(syncCfg: syncCfg, notifMode: notifMode)

            let items = try syncRepo.claimNextPendingBatch(
                debounce: syncCfg.debounceInterval,
                maxRetries: syncCfg.maxRetries,
                limit: max(1, syncCfg.maxConcurrentUploads)
            )
            guard !items.isEmpty else { return confirmationResult }

            await refreshSnapshotIfStale(syncCfg: syncCfg)

            Logger.logSyncEvent(.cycleStart(id: cycleID))
            await progressReporter.setSyncing(true)
            let uploads = await runUploads(items: items, syncCfg: syncCfg, notifMode: notifMode)
            await progressReporter.setSyncing(false)

            if Task.isCancelled { return uploads.adding(confirmationResult) }

            await recordCycleOutcome(
                failedCount: uploads.failed - uploads.authFailed, authFailedCount: uploads.authFailed,
                successCount: uploads.success + uploads.accepted + confirmationResult.success, syncCfg: syncCfg, notifMode: notifMode
            )
            return uploads.adding(confirmationResult)

        } catch {
            Logger.error("Sync loop error: \(error)", log: .sync)
            // If manifest refresh failed, try again next cycle
            snapshotRefreshNeeded = true
            await progressReporter.setSyncing(false)
            return confirmationResult
        }
    }

    func refreshSnapshot(uploadCfg: UploadConfig) async throws {
        guard let baseURL = URL(string: uploadCfg.paperlessURL) else {
            let safeURL = Self.safePaperlessURLForLogs(uploadCfg.paperlessURL)
            Logger.error("❌ Snapshot Refresh FAILED: Invalid Paperless URL: '\(safeURL)'", log: .sync)
            throw NetworkError.invalidURL
        }

        do {
            try validateURLScheme(baseURL)
        } catch {
            Logger.error("❌ Snapshot Refresh FAILED: \(error.localizedDescription)", log: .sync)
            throw error
        }

        Logger.info("🔄 Phase 4: Starting Snapshot Refresh for \(Self.safePaperlessURLForLogs(uploadCfg.paperlessURL))...", log: .sync)
        
        do {
            // 1. Verify Identity (Heartbeat)
            try await client.verifyServerIdentity(
                baseURL: baseURL,
                credentials: uploadCfg.credentials,
                extraHeaders: uploadCfg.extraHeaders
            )
            
            // 2. Fetch & Cache Tags
            let tags = try await client.fetchRemoteTags(
                baseURL: baseURL,
                credentials: uploadCfg.credentials,
                extraHeaders: uploadCfg.extraHeaders
            )
            try cacheRepo.upsertTagCache(tags: tags)
            
            // 3. Fetch & Cache Document Manifest (Checksums)
            let manifest = try await client.fetchRemoteManifest(
                baseURL: baseURL,
                credentials: uploadCfg.credentials,
                extraHeaders: uploadCfg.extraHeaders
            )
            try cacheRepo.replaceRemoteManifest(checksums: manifest, sourceURL: ManifestSource.identifier(for: uploadCfg.paperlessURL))
            Logger.logSyncEvent(.snapshotRefresh(itemCount: manifest.count))
            
        } catch {
            Logger.error("❌ Snapshot Refresh FAILED: \(error.localizedDescription)", log: .sync)
            throw error
        }
    }

    static func safePaperlessURLForLogs(_ rawURL: String) -> String {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "<empty-url>" }
        guard let components = URLComponents(string: trimmed) else {
            return "<invalid-url>"
        }

        var result = ""
        if let scheme = components.scheme {
            result += scheme + "://"
        }

        if let host = components.host {
            result += host
        } else if !components.path.isEmpty, components.scheme == nil {
            return "<invalid-url>"
        }

        if let port = components.port {
            result += ":\(port)"
        }

        let path = components.percentEncodedPath.isEmpty ? components.path : components.percentEncodedPath
        if path.isEmpty {
            result += "/"
        } else {
            result += path
        }

        return result.isEmpty ? "<invalid-url>" : result
    }
}

extension SyncEngine {
    /// Adopts the stored manifest's source server when the database was not yet open at init.
    fileprivate func adoptManifestSourceIfNeeded() {
        guard !manifestSourceLoaded else { return }
        manifestSourceLoaded = true
        adoptStoredManifestSource()
    }

    /// Takes the stored manifest's source marker; a missing or older raw-URL marker drops the manifest
    /// so the next refresh rewrites it under the hashed marker.
    fileprivate func adoptStoredManifestSource() {
        if let source = cacheRepo.remoteManifestSourceURL(), ManifestSource.isIdentifier(source) {
            lastSnapshotURL = source
        } else {
            lastSnapshotURL = nil
            try? cacheRepo.replaceRemoteManifest(checksums: [:])
        }
    }

    /// Waits out an active auth lockout (returns true) and announces its end (returns false) once.
    private func authLockoutHoldsCycle(wasActive: inout Bool) async -> Bool {
        if await circuitBreaker.checkAuthLockout() != nil {
            wasActive = true
            await cycleScheduler.waitForNextCycleSignal(timeout: .seconds(10))
            return true
        }
        if wasActive {
            wasActive = false
            await progressReporter.setAuthPauseActive(false)
            Logger.logSyncEvent(.circuitBreakerReset)
        }
        return false
    }

    /// Terminal stop for app shutdown: after it, `start()` refuses to run until `rearm()`.
    func shutdown() async {
        isShutDown = true
        await stop()
    }

    /// Allows `start()` again after `shutdown()`.
    func rearm() {
        isShutDown = false
    }
}
