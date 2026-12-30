// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Foundation
import PaperlessSyncShared

/// Dedicated coordinator for startup/shutdown maintenance tasks.
@MainActor
final class LifecycleCoordinator {
    private let dbManager: DatabaseManager
    private let syncRepo: any SyncRepositoryProtocol
    private let syncSettings: SyncSettings
    private let notificationManager: NotificationManager
    /// Whether this session scanned every configured watch root; only then may `lastRunTime` advance.
    var sessionScannedAllRoots = true
    /// Set from the start of a restore until its rescan starts; holds `lastRunTime`, also when a quit cuts the restore short.
    var restoreAwaitingRescan = false
    /// Reports whether the file monitor holds events that were never recorded; set by the runtime coordinator.
    var hasUncommittedMonitorEvents: @MainActor () -> Bool = { false }
    /// When this session began; `lastRunTime` falls back to it on a first run that never finished scanning.
    private let sessionStart = Date()

    init(
        dbManager: DatabaseManager,
        syncRepo: any SyncRepositoryProtocol,
        syncSettings: SyncSettings,
        notificationManager: NotificationManager
    ) {
        self.dbManager = dbManager
        self.syncRepo = syncRepo
        self.syncSettings = syncSettings
        self.notificationManager = notificationManager
    }

    // periphery:ignore - called through the lifecycle runtime in tests and by the startup task
    /// Performs essential startup maintenance work.
    ///
    /// Every database call here blocks on `DatabaseManager`'s serial queue, and a VACUUM rewrites
    /// the whole file. This type is `@MainActor`, so running them inline parked the main thread
    /// for the length of the VACUUM plus whatever transaction the sync engine already had in
    /// flight — a beachball during launch on a large queue. The work runs off the main thread and
    /// is awaited, so ordering is still deterministic for callers and tests.
    ///
    /// Order matters: prune first, then vacuum, so the vacuum reclaims the space the prune freed.
    /// `vacuumIfNeeded()` rather than `optimize()`: on a healthy file there is nothing to reclaim,
    /// and paying a full rewrite on every launch is the cost without the benefit.
    func performStartupMaintenance() async {
        await performStartupRecovery()
        await performStartupHousekeeping()
    }

    /// Returns rows abandoned in `processing` by a previous run to `pending`; must finish before the engine claims anything.
    func performStartupRecovery() async {
        let syncRepo = self.syncRepo
        await Task.detached(priority: .utility) {
            syncRepo.resetAllProcessingItems()
        }.value
    }

    /// Retention pruning, VACUUM, scratch purge and the notification permission request; safe to run beside the engine.
    func performStartupHousekeeping() async {
        let syncRepo = self.syncRepo
        let dbManager = self.dbManager
        let days = syncSettings.autoClearDays
        let count = syncSettings.autoClearCount

        await Task.detached(priority: .utility) {
            Self.pruneHistory(syncRepo: syncRepo, olderThanDays: days, limit: count)
            dbManager.vacuumIfNeeded()
            PaperlessTransport.purgeStaleUploadScratch()
        }.value

        notificationManager.requestPermission()
    }

    // periphery:ignore - called through the lifecycle runtime in tests and by the shutdown path
    /// Performs essential shutdown maintenance work.
    ///
    /// Deliberately does *not* VACUUM. AppKit does not wait for work spawned from
    /// `willTerminate`, so a multi-second vacuum at quit either blocks the main thread while the
    /// system is trying to tear the process down, or gets killed halfway. Closing the connection
    /// checkpoints the WAL, which is the part that actually protects the data; the vacuum already
    /// runs at startup and on sleep.
    func performShutdownMaintenance() {
        recordRunTime()
        dbManager.close()
    }

    /// Same as `performShutdownMaintenance()` but closes the database off the main actor, so a busy queue cannot stall shutdown's timeout.
    func performShutdownMaintenanceOffMain() async {
        recordRunTime()
        let dbManager = self.dbManager
        await Task.detached(priority: .utility) { dbManager.close() }.value
    }

    /// Advances `lastRunTime` only when the monitor reported a clean scan of every root, so a session that never finished scanning cannot hide files.
    /// A first run that never finished still records its start, so the next launch does not treat everything as new-since-now.
    func recordRunTime() {
        let queueRefused = syncRepo.notifications.capacity.everRefused
        guard sessionScannedAllRoots, !restoreAwaitingRescan, syncSettings.unavailableWatchPaths.isEmpty, !queueRefused else {
            Logger.info("Keeping lastRunTime: this session did not finish scanning every watch root", log: .general)
            if syncSettings.lastRunTime == .distantPast { syncSettings.lastRunTime = sessionStart }
            return
        }
        // Events the monitor discarded at quit would be skipped by the next scan, so keep them newer than lastRunTime.
        if hasUncommittedMonitorEvents() {
            Logger.info("Holding lastRunTime at the session start: monitor events were not yet recorded", log: .general)
            if syncSettings.lastRunTime < sessionStart { syncSettings.lastRunTime = sessionStart }
            return
        }
        // FSEvents still holds events for its 1 s stream latency at quit; the margin re-covers them (done files dedup).
        syncSettings.updateLastRunTime(safetyMargin: 5)
    }

    /// Flushes any notification batch still waiting out its debounce window. Without this, a
    /// batch that hadn't hit its 3s debounce (or the 15s cap) yet at the moment the process
    /// exits is simply lost — the user never learns those uploads succeeded or failed.
    func flushPendingNotifications() async {
        await notificationManager.flushPendingBatches()
    }

    /// Performs maintenance when the workspace goes to sleep.
    ///
    /// Best-effort and detached: blocking the main thread while the machine is suspending is
    /// strictly worse than the vacuum being cut short, and macOS gives no completion guarantee
    /// either way. Conditional for the same reason as startup — sleep happens many times a day.
    func performSleepMaintenance() {
        let dbManager = self.dbManager
        Task.detached(priority: .utility) {
            dbManager.vacuumIfNeeded()
        }
    }

    /// Applies the configured history-retention limits. Runs on whatever context the caller
    /// provides — never call this from the main thread.
    private nonisolated static func pruneHistory(
        syncRepo: any SyncRepositoryProtocol,
        olderThanDays days: Int,
        limit count: Int
    ) {
        guard days > 0 || count > 0 else { return }
        do {
            if days > 0 {
                try syncRepo.pruneHistory(olderThanDays: days)
            }
            if count > 0 {
                try syncRepo.pruneHistory(limit: count)
            }
        } catch {
            Logger.error("Auto-cleanup failed: \(error)", log: .database)
        }
    }
}
