// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// Why a restore refused to start.
enum RestoreQuiesceError: LocalizedError {
    case uploadsInFlight
    case restoreInProgress
    var errorDescription: String? {
        switch self {
        case .uploadsInFlight: "An upload is still running. Pause sync, wait for it to finish, and try again."
        case .restoreInProgress: "Another restore is already running. Wait for it to finish, then try again."
        }
    }
}

extension AppController {
    /// Raises the "database unavailable" banner with the cause.
    func noteDatabaseUnavailable(_ error: any Error) {
        dbOpenFailureDetail = error.localizedDescription
        uiOrchestrator.dbOpenFailed = true
    }

    /// Banner body for `dbOpenFailed`: the cause and the way out.
    var dbOpenFailureMessage: String {
        let cause = dbOpenFailureDetail.map { " (\($0))" } ?? ""
        return "The database could not be opened\(cause), so syncing is stopped. "
            + "Use Settings > Advanced > Restore Database to load a backup, or quit and relaunch Paperless Sync."
    }

    /// Pause-reason text; a stall with the database closed is not a run of upload failures.
    func detailText(for reason: AppPauseReason) -> String {
        if reason == .engineStalled, !db.isOpen {
            return "Sync cannot run because the database is not open. Restore a backup or relaunch Paperless Sync."
        }
        return reason.detailText
    }

    /// Restores a backup with the sync loop stopped: shuts the engine down and waits for its current
    /// cycle (including confirmation polling and snapshot refresh) to exit, swaps the file, clears
    /// engine state tied to the old file, then restarts the loop. A second restore while one runs is
    /// refused with no state change. Shutdown clears the engine's auth pause and the breaker lockout
    /// re-raises it; manual and automatic pause flags are otherwise left as they were. After app
    /// shutdown the engine is never rearmed. If the database failed at launch, the startup task
    /// (recovery, then `start()`) owns the first engine start. A failed swap that leaves the
    /// database closed raises the banner.
    func restoreDatabase(from url: URL) async throws {
        guard !isRestoring else { throw RestoreQuiesceError.restoreInProgress }
        isRestoring = true
        defer { isRestoring = false }
        let startupOwnsEngine = !databaseDependentWorkStarted
        lifecycleCoordinator.restoreAwaitingRescan = true
        await syncEngine.shutdown()
        do {
            try await swapDatabase(from: url)
        } catch {
            lifecycleCoordinator.restoreAwaitingRescan = false
            // A quit during the failed restore has already passed, so record what it would have recorded.
            if hasShutDown { lifecycleCoordinator.recordRunTime() }
            await restartEngineAfterRestore(startupOwnsEngine: startupOwnsEngine)
            throw error
        }
        await restartEngineAfterRestore(startupOwnsEngine: startupOwnsEngine)
    }

    private func swapDatabase(from url: URL) async throws {
        guard await syncEngine.activeUploads.isEmpty else { throw RestoreQuiesceError.uploadsInFlight }
        let db = self.db
        recentUploads = []
        uiOrchestrator.dropHistoryRowIDs()
        uiOrchestrator.isSwappingDatabase = true
        defer { uiOrchestrator.isSwappingDatabase = false }
        do {
            // The cutoff is saved before the swap, so a quit or crash once the backup is in place still rescans.
            let staged = try await Task.detached(priority: .userInitiated) { try db.stageRestore(from: url) }.value
            let cutoff = lowerCutoff(restoredUpTo: staged.restoredUpTo)
            do {
                try await Task.detached(priority: .userInitiated) { try db.installRestore(staged) }.value
            } catch {
                cutoff.undo()
                throw error
            }
            sessionThreshold = cutoff.threshold
        } catch {
            uiOrchestrator.isSwappingDatabase = false
            if db.isOpen { refreshState() } else { noteDatabaseUnavailable(error) }
            throw error
        }
        uiOrchestrator.isSwappingDatabase = false
        await syncEngine.databaseReplaced()
        rescanAfterRestore()
        databaseDidReopen()
    }

    /// Saves the cutoff the rescan needs, which is where the backup ends if that is earlier than this session's.
    private func lowerCutoff(restoredUpTo: Date?) -> (threshold: Date, undo: () -> Void) {
        var threshold = sessionThreshold
        var forget: () -> Void = {}
        // The margin covers files that arrived shortly before the newest row but were recorded after the backup.
        if let cutoff = restoredUpTo?.addingTimeInterval(-Self.restoreRescanMargin), cutoff < threshold {
            // Scans go no further back than a folder's enrollment, so files skipped when it was added stay skipped.
            forget = WatchRootEnrollment.noteRestore(lowering: threshold, roots: syncSettings.watchPaths)
            threshold = cutoff
        }
        // A quit before the rescan finishes must leave the next launch with the same cutoff, also on a first run.
        let previous = syncSettings.lastRunTime
        if previous == .distantPast || previous > threshold { syncSettings.lastRunTime = threshold }
        return (threshold, { [self] in
            forget()
            syncSettings.lastRunTime = previous
        })
    }

    /// Files recorded after the backup have no row in it, so the watch folders are scanned again from where it ends.
    private func rescanAfterRestore() {
        // After a quit no rescan runs, so `lastRunTime` stays held.
        guard !hasShutDown else { return }
        // A monitor that has not started yet picks the cutoff up when it does.
        if lastRestartedConfig != nil { monitor.startMonitoring(scanThreshold: sessionThreshold) }
        // The scan's completion state takes over from the hold.
        lifecycleCoordinator.restoreAwaitingRescan = false
    }

    private static let restoreRescanMargin: TimeInterval = 300

    private func restartEngineAfterRestore(startupOwnsEngine: Bool) async {
        guard !hasShutDown else { return }
        await syncEngine.rearm()
        guard startBackgroundWork, databaseDependentWorkStarted, !startupOwnsEngine else { return }
        _ = await syncEngine.restartFromWatchdog()
    }

    /// Point-in-time runtime state for the diagnostics bundle.
    func diagnosticsSnapshot() -> DiagnosticsAppSnapshot {
        DiagnosticsAppSnapshot(
            isSyncing: uiOrchestrator.isSyncing,
            isPaused: uiOrchestrator.pauseReason != nil,
            pauseReason: uiOrchestrator.pauseReason?.statusTitle,
            pendingCount: uiOrchestrator.pendingCount,
            failedCount: uiOrchestrator.failedCount,
            currentNetworkID: networkMonitor.currentNetworkID,
            networkConnected: networkMonitor.isConnected,
            networkPauseReason: networkMonitor.pauseReason.map { String(describing: $0) },
            secondaryReachable: networkMonitor.isSecondaryReachable,
            lowPowerMode: powerMonitor.isLowPowerMode,
            onBattery: powerMonitor.isOnBattery
        )
    }
}
