// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Combine
import Foundation
import PaperlessSyncShared

/// Owns startup, shutdown, and lifecycle observation for the app controller.
@MainActor
final class AppControllerRuntimeCoordinator {
    private let startBackgroundWork: Bool
    private let monitor: FileMonitor
    private let syncEngine: SyncEngine
    private let uiOrchestrator: UIOrchestrator
    private let lifecycleCoordinator: LifecycleCoordinator
    // periphery:ignore - keeps the settings object alive for the coordinator's lifetime
    private let syncSettings: SyncSettings
    private var lifecycleCancellables = Set<AnyCancellable>()
    private var housekeepingTask: Task<Void, Never>?
    /// Runs beside the engine at startup; tests replace it to prove the engine does not wait for it.
    var startupHousekeeping: (@MainActor () async -> Void)?

    init(
        startBackgroundWork: Bool,
        monitor: FileMonitor,
        syncEngine: SyncEngine,
        uiOrchestrator: UIOrchestrator,
        lifecycleCoordinator: LifecycleCoordinator,
        syncSettings: SyncSettings
    ) {
        self.startBackgroundWork = startBackgroundWork
        self.monitor = monitor
        self.syncEngine = syncEngine
        self.uiOrchestrator = uiOrchestrator
        self.lifecycleCoordinator = lifecycleCoordinator
        self.syncSettings = syncSettings
        lifecycleCoordinator.sessionScannedAllRoots = false
        lifecycleCoordinator.hasUncommittedMonitorEvents = { [weak monitor] in monitor?.hasUncommittedEvents ?? false }
        monitor.onScanCompletionChanged = { [weak lifecycleCoordinator] complete in
            lifecycleCoordinator?.sessionScannedAllRoots = complete
        }
    }

    /// - Parameter livenessWatchdog: Started alongside the sync engine when not in safe mode.
    ///   Passed in rather than held as a stored dependency: it is constructed after this
    ///   coordinator (`AppController.init` needs `self.syncEngine`, which this coordinator also
    ///   depends on), so there is no ordering that lets it be an `init` parameter here too.
    func startBackgroundTasks(livenessWatchdog: LivenessWatchdog?) -> Task<Void, Never>? {
        guard startBackgroundWork else {
            Logger.fault("Safe mode active: background monitoring/sync disabled for this launch.", log: .general)
            return nil
        }

        if let livenessWatchdog {
            Task { await livenessWatchdog.start() }
        }

        return Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else {
                Logger.info("Startup task cancelled during delay — skipping maintenance and sync.", log: .general)
                return
            }
            await lifecycleCoordinator.performStartupRecovery()
            guard !Task.isCancelled else { return }
            let housekeeping = startupHousekeeping
            let lifecycle = lifecycleCoordinator
            let maintenance = Task { @MainActor in
                defer { self.housekeepingTask = nil }
                if let housekeeping { await housekeeping() } else { await lifecycle.performStartupHousekeeping() }
            }
            housekeepingTask = maintenance
            await syncEngine.start()
        }
    }

    func beginObservingLifecycle(
        onAppTermination: @escaping @MainActor () -> Void,
        onWorkspaceSleep: @escaping @MainActor () -> Void
    ) {
        NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .sink { _ in
                Task { @MainActor in onAppTermination() }
            }
            .store(in: &lifecycleCancellables)

        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)
            .sink { _ in
                Task { @MainActor in onWorkspaceSleep() }
            }
            .store(in: &lifecycleCancellables)
    }

    func stopObservingLifecycle() {
        lifecycleCancellables.removeAll()
    }

    func performShutdown(activeSyncTask: Task<Void, Never>?, livenessWatchdog: LivenessWatchdog?) async {
        // Stop the watchdog first: a legitimately stopping engine will not start a new cycle for
        // a while, and it has no reason to flag that as a stall mid-shutdown.
        await livenessWatchdog?.stop()
        activeSyncTask?.cancel()
        await syncEngine.shutdown()
        _ = await activeSyncTask?.result

        // Flush only once the engine has fully stopped: an upload still in flight above enqueues
        // its success or failure notification on the way out, and a flush taken before that
        // would leave it on a debounce timer the process will not live long enough to fire.
        await lifecycleCoordinator.flushPendingNotifications()

        monitor.stopMonitoring()
        uiOrchestrator.isSyncing = false
        uiOrchestrator.uploadProgress = nil
        if let housekeeping = housekeepingTask {
            _ = await AppController.awaitWithTimeout(housekeeping, timeout: .seconds(2))
        }
        await lifecycleCoordinator.performShutdownMaintenanceOffMain()
        Logger.info("App shutdown complete", log: .general)
    }

    func handleAppTermination(requestShutdown: @escaping @MainActor () -> Void) {
        lifecycleCoordinator.recordRunTime()
        requestShutdown()
    }

    func handleWorkspaceSleep() {
        lifecycleCoordinator.performSleepMaintenance()
    }
}
