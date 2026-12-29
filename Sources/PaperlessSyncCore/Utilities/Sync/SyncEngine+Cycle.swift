// SPDX-License-Identifier: GPL-3.0-only
//
//  SyncEngine+Cycle.swift
//  The steps one sync cycle is made of: the power-policy gate, snapshot freshness, the
//  concurrent upload group, and feeding the cycle's result to the circuit breaker.
//
//  Split out of SyncEngine.swift so `processBatch` reads as the sequence of those steps.

import Foundation
import PaperlessSyncShared

extension SyncEngine {
    /// Whether power policy says this cycle should not run, keeping `pauseManager`'s
    /// power-pause flag in step either way so the UI can explain why nothing is happening.
    func shouldSkipCycleForPower(syncCfg: SyncRuntimeConfig) async -> Bool {
        guard shouldPauseForPower(cfg: syncCfg), !forceNextSync else {
            if await pauseManager.isPausedByPower {
                Logger.info("Resuming from Power Saving Mode (Force: \(forceNextSync))", log: .sync)
                await pauseManager.setPausedByPower(false)
            }
            return false
        }

        if await !pauseManager.isPausedByPower {
            Logger.info(
                "Paused due to Power Saving Mode (Low Power: \(syncCfg.isLowPowerMode), Battery: \(syncCfg.isOnBattery))",
                log: .sync
            )
            await pauseManager.setPausedByPower(true)
        }
        return true
    }

    /// Refreshes the remote snapshot when it is stale. Deliberately non-throwing: uploads are
    /// still correct without a fresh manifest, they just lose the cheap dedup shortcut.
    func refreshSnapshotIfStale(syncCfg: SyncRuntimeConfig) async {
        let targetURL = ManifestSource.identifier(for: syncCfg.uploadConfig.paperlessURL)
        // The cached snapshot belongs to whichever server it was fetched from. Switching servers
        // (primary/secondary fallback, or editing the URL in Settings) must invalidate it
        // immediately — otherwise dedup keeps consulting the OLD server's manifest for up to an
        // hour, silently skipping uploads to the new server as "already there".
        if let lastSnapshotURL, lastSnapshotURL != targetURL {
            // Drop the old server's checksums now so a failed refresh cannot leave them driving dedup.
            do {
                try cacheRepo.replaceRemoteManifest(checksums: [:])
                self.lastSnapshotURL = nil
                lastSnapshotRefresh = nil
            } catch {
                Logger.error("Could not clear the previous server's manifest: \(error.localizedDescription)", log: .sync)
            }
            snapshotRefreshNeeded = true
        }
        guard snapshotNeedsRefresh else { return }
        do {
            try await refreshSnapshot(uploadCfg: syncCfg.uploadConfig)
            snapshotRefreshNeeded = false
            lastSnapshotRefresh = Date()
            lastSnapshotURL = targetURL
        } catch {
            Logger.error("Snapshot refresh failed (non-fatal): \(error.localizedDescription)", log: .sync)
            snapshotRefreshNeeded = true
        }
    }

    /// Whether anything has paused the engine. No suspension separates the answer from the caller acting on it.
    private func isPausedNow() async -> Bool {
        let pausedByManager = await pauseManager.isPaused
        return isPauseRequested || pausedByManager
    }

    func removedFoldersNow() async -> RemovedFolders {
        await RemovedFolders.current { [runtimeConfigProvider] in
            await runtimeConfigProvider.currentSyncRuntimeConfig().removedFolders
        }
    }

    /// Hands back and drops the claimed files of removed folders that were never sent; returns their ids.
    func cancelRemoved(_ items: [QueueItem], in removed: RemovedFolders, debounce: Double) async -> Set<Int64> {
        let cancelled = items.filter { removed.covers($0.filePath) && $0.taskID?.isEmpty != false && !$0.uploadAttempted }
        guard !cancelled.isEmpty else { return [] }
        releaseUnstarted(cancelled, debounce: debounce)
        // A stale snapshot deletes nothing; the released rows are checked again when next claimed.
        await removed.dropQueuedUploads(from: syncRepo)
        return Set(cancelled.map(\.id))
    }

    /// Claims the next batch and readies dedup for it. Claims nothing while paused.
    func claimBatchUnlessPaused(syncCfg: SyncRuntimeConfig) async throws -> [QueueItem] {
        if await isPausedNow() { return [] }
        let items = try syncRepo.claimNextPendingBatch(
            debounce: syncCfg.debounceInterval,
            maxRetries: syncCfg.maxRetries,
            limit: max(1, syncCfg.maxConcurrentUploads)
        )
        guard !items.isEmpty else { return [] }

        await refreshSnapshotIfStale(syncCfg: syncCfg)
        return items
    }

    private func releaseUnstarted(_ items: [QueueItem], debounce: Double) {
        do {
            try syncRepo.releaseClaims(ids: items.map(\.id), settledFor: debounce)
        } catch {
            // The rows stay claimed until their lease expires.
            Logger.error("Could not release claimed files: \(error.localizedDescription)", log: .database)
        }
    }

    /// Uploads a claimed batch concurrently and tallies the outcomes.
    func runUploads(
        items: [QueueItem],
        syncCfg: SyncRuntimeConfig,
        notifMode: NotificationMode
    ) async -> BatchResult {
        var success = 0
        var failed = 0
        var skipped = 0
        var authFailed = 0
        var accepted = 0
        // Read again: rules applied and folders removed while the batch waited on the server cover it too.
        let latest = await runtimeConfigProvider.currentSyncRuntimeConfig()
        let rules = latest.exclusionRules
        let exclusions = ExclusionEvaluator(rules: rules, watchRoots: syncCfg.watchPaths)
        // Before the pause check, so resolving folders adds no wait between that check and the uploads.
        // Read now: a removed folder may have been added back since syncCfg was taken.
        let removed = await removedFoldersNow()
        let cancelledIDs = await cancelRemoved(items, in: removed, debounce: syncCfg.debounceInterval)

        // Last check before any upload starts: Pause may have arrived since the claim, so hand the files back.
        if await isPausedNow() {
            releaseUnstarted(items, debounce: syncCfg.debounceInterval)
            return BatchResult(success: 0, failed: 0, skipped: 0, authFailed: 0, accepted: 0)
        }

        await withTaskGroup(of: SyncItemResult.self) { group in
            for item in items where !cancelledIDs.contains(item.id) {
                group.addTask {
                    await self.processItem(
                        item,
                        maxFileSizeBytes: syncCfg.maxFileSizeBytes,
                        maxRetries: syncCfg.maxRetries,
                        showProgress: syncCfg.showUploadProgress,
                        uploadCfg: syncCfg.uploadConfig,
                        watchPaths: syncCfg.watchPaths,
                        exclusions: exclusions,
                        enableHashDedup: syncCfg.enableHashDedup,
                        enableServerSideDedup: syncCfg.enableServerSideDedup,
                        correspondentMappings: syncCfg.correspondentMappings,
                        notificationsEnabled: syncCfg.notificationsEnabled,
                        notifMode: notifMode
                    )
                }
            }

            for await outcome in group {
                // Each finished item is proof the loop is still making progress, not just that a
                // batch was dispatched. `processBatch` only calls `markCycleActivity()` once, at
                // the top of the batch, before this task group is even created — for a batch of
                // large files (`PaperlessTransport`'s own resource timeout allows a single upload
                // up to 3600s) that timestamp can go stale well past `LivenessWatchdog`'s threshold
                // while the batch is still legitimately, actively uploading. Restamping here on
                // every completion keeps a genuinely busy batch looking alive to the watchdog for
                // as long as it keeps finishing items, while a batch that is truly wedged (nothing
                // ever completes) still goes stale exactly as before.
                markCycleActivity()
                switch outcome {
                case .success: success += 1
                case .failed: failed += 1
                case .authFailed:
                    failed += 1
                    authFailed += 1
                case .skipped: skipped += 1
                case .accepted:
                    skipped += 1
                    accepted += 1
                }
            }
        }

        return BatchResult(success: success, failed: failed, skipped: skipped, authFailed: authFailed, accepted: accepted)
    }

    /// Feeds the cycle's failure count to the circuit breaker, pausing the engine if it trips.
    func recordCycleOutcome(
        failedCount: Int,
        authFailedCount: Int = 0,
        successCount: Int,
        syncCfg: SyncRuntimeConfig,
        notifMode: NotificationMode
    ) async {
        guard failedCount > 0 else {
            // Auth failures have their own recoverable lockout; they neither count against nor clear the global breaker.
            if authFailedCount > 0 { return }
            // An all-skipped batch proves nothing about the server, so it must not reset the breaker.
            if successCount == 0 { return }
            await circuitBreaker.recordGlobalSuccess()
            await progressReporter.setEngineStalled(false)
            return
        }

        // A server-accepted or confirmed upload in the same cycle ends the earlier failure streak.
        if successCount > 0 { await circuitBreaker.recordGlobalSuccess() }

        guard await circuitBreaker.recordGlobalFailures(failedCount) else { return }
        Logger.logSyncEvent(.circuitBreakerTripped(reason: "Global failure limit reached", lockoutSeconds: 0))
        await pauseManager.setPausedByBreaker(true)
        await progressReporter.setEngineStalled(true)
        notifier.notifyFailure(
            filename: "System", error: "Sync Paused: Excessive Errors",
            mode: notifMode, enabled: syncCfg.notificationsEnabled
        )
    }
}

extension SyncEngine {
    /// Why a watchdog restart cannot start a new loop right now, or nil when it can.
    func restartBlockedReason() -> String? {
        isRunning ? "the previous loop still owns the engine (likely wedged inside a batch)" : nil
    }

    /// Starts the loop on a task the engine owns (cancelled by `stop()`); false when a loop is still running.
    func restartFromWatchdog() -> Bool {
        guard restartBlockedReason() == nil else { return false }
        watchdogLoopTask = Task { await self.start() }
        return true
    }

    /// Call after the queue database file was replaced (restore), with the engine paused and drained.
    /// Drops server-snapshot and hash-reservation state tied to the old file, clears the restored
    /// manifest until the next refresh, and returns restored `processing` rows to `pending`.
    /// Refused (logged, no change) while an upload is still in flight.
    func databaseReplaced() async {
        guard activeUploads.isEmpty else {
            Logger.error("databaseReplaced ignored: \(activeUploads.count) upload(s) still in flight", log: .sync)
            return
        }
        forceNextSync = false
        snapshotRefreshNeeded = true
        lastSnapshotRefresh = nil
        lastSnapshotURL = nil
        inFlightUploadHashesByItemID.removeAll()
        do {
            try cacheRepo.replaceRemoteManifest(checksums: [:])
        } catch {
            Logger.error("Could not clear the restored manifest: \(error.localizedDescription)", log: .sync)
        }
        syncRepo.resetAllProcessingItems()
        triggerSync()
    }

    // periphery:ignore - test hook: pretends an upload is in flight
    func addActiveUploadForTesting(_ id: Int64) { activeUploads.insert(id) }

    // periphery:ignore - test hook: marks the snapshot as freshly fetched
    func markSnapshotFreshForTesting() {
        snapshotRefreshNeeded = false
        lastSnapshotRefresh = Date()
        lastSnapshotURL = ManifestSource.identifier(for: "https://example.com")
    }
}
