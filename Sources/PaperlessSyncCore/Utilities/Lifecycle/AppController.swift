// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Combine
import Foundation
import Observation
import os
import PaperlessSyncShared
import SwiftUI
import Synchronization

enum AppPauseReason: Equatable {
    case safeMode
    case manual
    case authLockout
    case networkOffline
    case restrictedNetwork
    case locationPermissionNotDetermined
    case lowPowerMode
    case batteryPower
    case permissionDenied
    case engineStalled
    case monitoringUnavailable

    var statusTitle: String {
        switch self {
        case .safeMode: return "Safe Mode"
        case .manual: return "Paused"
        case .authLockout: return "Auth Locked"
        case .networkOffline: return "Offline"
        case .restrictedNetwork: return "Network Restricted"
        case .locationPermissionNotDetermined: return "Location Access Needed"
        case .lowPowerMode: return "Low Power Mode"
        case .batteryPower: return "On Battery"
        case .permissionDenied: return "Permission Required"
        case .engineStalled: return "Sync Stalled"
        case .monitoringUnavailable: return "Monitor Error"
        }
    }

    var detailText: String {
        switch self {
        case .safeMode: return "Background sync is disabled for this launch after repeated crashes."
        case .manual: return "Syncing is paused manually."
        case .authLockout: return "Sync is paused after repeated authentication failures."
        case .networkOffline: return "Sync is paused because the Mac is offline."
        case .restrictedNetwork: return "Sync is paused because the current network is not allowed."
        case .locationPermissionNotDetermined:
            return "Sync is paused because identifying the current Wi-Fi network requires Location Services. " +
                "Grant Paperless Sync access in System Settings → Privacy & Security → Location Services."
        case .lowPowerMode: return "Sync is paused while Low Power Mode is enabled."
        case .batteryPower: return "Sync is paused while the Mac is running on battery."
        // Paperless Sync is not sandboxed — this is a lost folder
        // bookmark or revoked Full Disk Access permission, not a sandbox entitlement issue.
        case .permissionDenied: return "Access to one or more watch folders was lost. Please re-add them in Settings."
        case .engineStalled: return "Sync was automatically paused after repeated failures. Check logs for details."
        case .monitoringUnavailable: return "File watching failed to start, so new files will not be detected. Check logs for details."
        }
    }

    var menuStatusPrefix: String {
        switch self {
        case .safeMode, .manual, .lowPowerMode, .batteryPower:
            return "Paused"
        case .authLockout:
            return "Auth Locked"
        case .networkOffline:
            return "Offline"
        case .restrictedNetwork:
            return "Restricted"
        case .locationPermissionNotDetermined:
            return "Location Needed"
        case .permissionDenied:
            return "Permission Error"
        case .engineStalled:
            return "Sync Stalled"
        case .monitoringUnavailable:
            return "Monitor Error"
        }
    }
}

/// Main UI and lifecycle controller. Wires all components together.
@MainActor
@Observable
class AppController {
    var recentUploads: [QueueItem] = []

    // Core Dependencies
    let monitor: FileMonitor
    let db: DatabaseManager
    let syncRepo: any SyncRepositoryProtocol
    let connectionSettings: ConnectionSettings
    let syncSettings: SyncSettings
    let notificationSettings: NotificationSettings
    let powerSettings: PowerSettings
    let generalSettings: GeneralSettings
    let networkMonitor: NetworkMonitor
    let powerMonitor: PowerMonitor
    let syncEngine: SyncEngine
    // periphery:ignore - test hook: exposes the injected NotificationManager for test assertions
    let notificationManager: NotificationManager
    let syncStatus = SyncStatus()
    let monitoringService: MonitoringService
    let uiOrchestrator: UIOrchestrator
    /// Fetches document previews for History; nil in tests that build no network client.
    let paperlessClient: PaperlessClient?
    let lifecycleCoordinator: LifecycleCoordinator
    private let runtimeCoordinator: AppControllerRuntimeCoordinator
    /// Notices a sync loop that should be cycling but silently isn't. See `LivenessWatchdog`.
    /// Optional (like `syncTask`/`shutdownTask` above) purely for initialization ordering: its
    /// own closures need to capture `self`, which Swift disallows until every *non-optional*
    /// stored property already has a value — an auto-`nil`-defaulted optional property is exempt
    /// from that requirement, same as those `Task?` properties. It is always non-`nil` once
    /// `init` returns. Not `private`: `SilentStallTests` drives it directly with an injected
    /// clock rather than waiting on its real threshold.
    @ObservationIgnored var livenessWatchdog: LivenessWatchdog?
    /// No explicit "sync interval" setting exists, so this is a fixed floor. It derives from
    /// `SyncEngine.processingLeaseTimeout` (3900s), the longest one claimed item may legitimately take
    /// (`PaperlessTransport` allows a single upload 3600s), so the watchdog never flags as stalled an
    /// upload the rest of the app treats as legitimate. `runUploads` also restamps
    /// `lastCycleStartedAt` on every item completion.
    static let livenessStaleThreshold: TimeInterval = SyncEngine.processingLeaseTimeout + 300
    
    // Public method to open/focus the main window
    func openWindow(tab: MainWindowView.Tab) {
        uiOrchestrator.openWindow(tab: tab, controller: self)
    }

    // Internal State
    @ObservationIgnored private var syncTask: Task<Void, Never>?
    @ObservationIgnored private(set) var databaseDependentWorkStarted = false
    @ObservationIgnored private var shutdownTask: Task<Void, Never>?
    /// Set by the first `shutdown()` and never cleared, so shutdown work runs at most once.
    @ObservationIgnored private(set) var hasShutDown = false
    @ObservationIgnored var isRestoring = false
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    /// Startup scan cutoff; a database restore can move it earlier.
    @ObservationIgnored var sessionThreshold: Date
    @ObservationIgnored private var cancellables = Set<AnyCancellable>()
    @ObservationIgnored private var observationTokens: [ObservationToken] = []
    // Not `private`: read/written from AppController+MonitorRestart.swift.
    @ObservationIgnored var monitorRestartTask: Task<Void, Never>?
    @ObservationIgnored var lastRestartedConfig: WatchConfig?
    // Not `private`: read from AppController+Pause.swift's refreshPauseState() too.
    let startBackgroundWork: Bool
    // Not `private`: read/written from AppController+Pause.swift too. Swift extensions cannot
    // declare stored properties, so this state must live here even though the logic that uses
    // most of it (pause()/resume()/refreshPauseState()/...) is split into that file to keep this
    // one within the project's type-body-length limit.
    let pauseStateEvaluator = AppPauseStateEvaluator()
    @ObservationIgnored var manualPauseRequested = false
    @ObservationIgnored var authPauseActive = false
    @ObservationIgnored var engineStalledActive = false
    /// The error behind `uiOrchestrator.dbOpenFailed`, shown in the banner.
    var dbOpenFailureDetail: String?
    /// Set by `LivenessWatchdog` when the sync loop is supposed to be running but has not
    /// started a cycle in a long time — a different signal from `engineStalledActive` (which the
    /// circuit breaker sets after too many upload *failures*), but both are shown to the user the
    /// same way: see `AppPauseStateEvaluator`.
    @ObservationIgnored var watchdogStalledActive = false
    /// Chains successive pause()/resume() calls to the sync engine so a rapid pause -> resume
    /// (or resume -> pause) cannot land out of order.
    @ObservationIgnored var pauseCoordinationTask: Task<Void, Never>?

    // swiftlint:disable:next function_body_length
    init(dependencies: AppControllerDependencies) {
        self.monitor = dependencies.monitor
        self.db = dependencies.db
        self.syncRepo = dependencies.syncRepo
        self.connectionSettings = dependencies.connectionSettings
        self.syncSettings = dependencies.syncSettings
        self.notificationSettings = dependencies.notificationSettings
        self.powerSettings = dependencies.powerSettings
        self.generalSettings = dependencies.generalSettings
        self.networkMonitor = dependencies.networkMonitor
        self.powerMonitor = dependencies.powerMonitor
        self.notificationManager = dependencies.notificationManager
        self.uiOrchestrator = dependencies.uiOrchestrator
        self.startBackgroundWork = dependencies.startBackgroundWork
        self.paperlessClient = dependencies.paperlessClient
        
        self.monitoringService = MonitoringService(
            syncRepo: dependencies.syncRepo,
            connectionSettings: dependencies.connectionSettings,
            syncSettings: dependencies.syncSettings,
            notificationSettings: dependencies.notificationSettings,
            powerSettings: dependencies.powerSettings,
            generalSettings: dependencies.generalSettings,
            networkMonitor: dependencies.networkMonitor,
            powerMonitor: dependencies.powerMonitor
        )
        
        self.lifecycleCoordinator = LifecycleCoordinator(
            dbManager: dependencies.db,
            syncRepo: dependencies.syncRepo,
            syncSettings: dependencies.syncSettings,
            notificationManager: dependencies.notificationManager
        )
        
        self.syncEngine = dependencies.makeSyncEngine(self.syncStatus)
        self.runtimeCoordinator = AppControllerRuntimeCoordinator(
            startBackgroundWork: dependencies.startBackgroundWork,
            monitor: dependencies.monitor,
            syncEngine: self.syncEngine,
            uiOrchestrator: dependencies.uiOrchestrator,
            lifecycleCoordinator: self.lifecycleCoordinator,
            syncSettings: dependencies.syncSettings
        )

        let lastRun = dependencies.syncSettings.lastRunTime
        self.sessionThreshold = lastRun == Date.distantPast ? Date() : lastRun

        // Extracted to `makeLivenessWatchdog()` (AppController+Pause.swift) purely to keep this
        // initializer, and the class body it lives in, within the project's type-body-length
        // lint limit. Must still happen after every other non-optional stored property above has
        // a value — `livenessWatchdog` is `Optional` (auto-`nil`-defaulted) specifically so this
        // assignment, which captures `self`, is allowed mid-`init`. See the property's doc
        // comment above.
        self.livenessWatchdog = makeLivenessWatchdog()

        Logger.trace("AppController.init: Starting")
        do {
            try db.open()
            Logger.trace("AppController.init: DB Opened")
            
            if db.wasCorruptedAndReset {
                uiOrchestrator.wasDbReset = true
                Logger.fault("Database corruption detected and resolved via reset.", log: .database)
            }
        } catch {
            Logger.error("Failed to open database: \(error)", log: .database)
            noteDatabaseUnavailable(error)
            Logger.trace("AppController.init: DB Failed")
        }

        // Bridge SyncStatus updates to AppController
        // Read closures capture the observed objects directly, never self, so the tokens do not retain the controller.
        let syncStatus = self.syncStatus
        let powerMonitor = self.powerMonitor
        observationTokens.append(
            observeChanges(
                emitInitial: true, { syncStatus.isSyncing },
                onChange: { [weak self] isSyncing in self?.uiOrchestrator.isSyncing = isSyncing }))
        observationTokens.append(
            observeChanges(
                emitInitial: true, { syncStatus.uploadProgress },
                onChange: { [weak self] progress in self?.uiOrchestrator.uploadProgress = progress }))
        observationTokens.append(
            observeChanges(
                emitInitial: true, { syncStatus.authPauseActive },
                onChange: { [weak self] isActive in
                    self?.authPauseActive = isActive
                    self?.refreshPauseState()
                }))
        observationTokens.append(
            observeChanges(
                emitInitial: true, { syncStatus.engineStalled },
                onChange: { [weak self] isStalled in
                    self?.engineStalledActive = isStalled
                    self?.refreshPauseState()
                }))
        
        wireRescanWhenQueueRoomFrees()

        syncRepo.notifications.publisher
            .receive(on: DispatchQueue.main)
            .throttle(for: .milliseconds(500), scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] in
                self?.refreshState()
            }
            .store(in: &cancellables)
            
        refreshState()

        let networkMonitor = self.networkMonitor
        observationTokens.append(
            observeChanges(
                emitInitial: true, { networkMonitor.pauseReason },
                onChange: { [weak self] _ in self?.refreshPauseState() }))

        observationTokens.append(
            observeChanges(
                emitInitial: true, { (powerMonitor.isLowPowerMode, powerMonitor.isOnBattery) },
                onChange: { [weak self] _ in self?.refreshPauseState() }))

        let powerSettings = self.powerSettings
        observationTokens.append(
            observeChanges(
                emitInitial: true, { (powerSettings.pauseOnLowPowerMode, powerSettings.pauseOnBattery) },
                onChange: { [weak self] _ in self?.refreshPauseState() }))
            
        let monitor = self.monitor
        observationTokens.append(
            observeChanges(
                emitInitial: true, { monitor.hasPermissionError },
                onChange: { [weak self] _ in self?.refreshPauseState() }))
        observationTokens.append(
            observeChanges(
                emitInitial: true, { monitor.streamCreationFailed },
                onChange: { [weak self] _ in self?.refreshPauseState() }))
        
        if !uiOrchestrator.dbOpenFailed { startDatabaseDependentWork() }

        runtimeCoordinator.beginObservingLifecycle(
            onAppTermination: { [weak self] in self?.handleAppTermination() },
            onWorkspaceSleep: { [weak self] in self?.handleWorkspaceSleep() }
        )
        syncSettings.permissionManager.startObservingVolumeMounts()
        refreshPauseState()
    }

    /// Starts the sync loop, watchdog, startup maintenance and monitor restarts; runs once, only with an open database.
    private func startDatabaseDependentWork() {
        guard !databaseDependentWorkStarted, !hasShutDown else { return }
        databaseDependentWorkStarted = true
        syncTask = runtimeCoordinator.startBackgroundTasks(livenessWatchdog: livenessWatchdog)
        guard startBackgroundWork else { return }
        // Exclude patterns are captured once into the FSEvents context at monitor start, same as
        // watchPaths, so both need a restart when they change.
        let syncSettings = self.syncSettings
        observationTokens.append(
            observeChanges(
                emitInitial: true, {
                    WatchConfig(
                        paths: syncSettings.watchPaths, excludes: syncSettings.exclusionRules.matchingKey,
                        unavailable: syncSettings.unavailableWatchPaths)
                },
                onChange: { [weak self] config in self?.scheduleMonitorRestart(for: config) }))
    }

    /// Call after a successful restore or reopen: clears the "database unavailable" banner, then
    /// reloads the counts. Opening the file already migrated it to the current schema.
    func databaseDidReopen() {
        if db.isOpen {
            dbOpenFailureDetail = nil
            uiOrchestrator.databaseDidOpen()
            startDatabaseDependentWork()
        }
        refreshState()
    }

    func refreshState() {
        Logger.trace("AppController.refreshState: Starting")
        refreshTask?.cancel()
        // Captured locally (both are Sendable) so the detached task below never touches `self`
        // and therefore never runs on the main actor.
        let syncRepo = self.syncRepo
        refreshTask = Task { [weak self] in
            Logger.trace("AppController.refreshTask: Running")
            do {
                // DatabaseManager is a synchronous, throwing, queue-serialized class, not an
                // actor — calling it directly from a Task created on @MainActor would run these
                // four synchronous DB reads inline on the main thread. Task.detached hops off
                // the main actor first; only the final assignment below runs on it.
                let snapshot = try await Task.detached(priority: .utility) { () throws -> RefreshSnapshot in
                    let uploads = try syncRepo.getHistory(limit: 50)
                    let pending = try syncRepo.count(status: .pending)
                    let failed = try syncRepo.count(status: .failed)
                    let awaiting = try syncRepo.count(status: .awaitingConfirmation)
                    let lastUploadAt = try? syncRepo.getStats().lastSuccessfulUploadAt
                    let excluded = try syncRepo.getExcludedUploads()
                    return RefreshSnapshot(
                        uploads: uploads, pending: pending, failed: failed, awaiting: awaiting,
                        lastUploadAt: lastUploadAt, excluded: excluded)
                }.value

                guard !Task.isCancelled, let self, !self.uiOrchestrator.isSwappingDatabase else { return }

                self.recentUploads = snapshot.uploads
                self.uiOrchestrator.lastUploadAt = snapshot.lastUploadAt
                self.uiOrchestrator.pendingCount = snapshot.pending
                self.uiOrchestrator.failedCount = snapshot.failed
                self.uiOrchestrator.awaitingConfirmationCount = snapshot.awaiting
                self.uiOrchestrator.excludedUploads = snapshot.excluded
                self.uiOrchestrator.queueFull = self.syncRepo.notifications.capacity.isFull
                Logger.trace(
                    "AppController.refreshTask: Updates Applied (Pending: \(snapshot.pending), Failed: \(snapshot.failed))"
                )
            } catch {
                if !Task.isCancelled {
                    Logger.trace("AppController.refreshTask: Failed: \(error)")
                    Logger.error("Failed to refresh state: \(error)", log: .database)
                }
            }
        }
    }

    func syncNow() {
        Logger.trace("AppController.syncNow: Triggered")
        Task {
            Logger.trace("AppController.syncNow: Calling forceSync")
            await syncEngine.forceSync()
            Logger.trace("AppController.syncNow: Finished")
        }
    }

    func shutdown() {
        guard !hasShutDown else { return }
        hasShutDown = true

        runtimeCoordinator.stopObservingLifecycle()
        syncSettings.permissionManager.stopObservingVolumeMounts()
        refreshTask?.cancel()
        monitorRestartTask?.cancel()
        monitorRestartTask = nil
        pauseCoordinationTask?.cancel()
        observationTokens.removeAll()
        cancellables.removeAll()
        let activeSyncTask = syncTask
        syncTask = nil

        shutdownTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runtimeCoordinator.performShutdown(
                activeSyncTask: activeSyncTask, livenessWatchdog: self.livenessWatchdog
            )
            self.shutdownTask = nil
        }
    }

    /// Starts shutdown (if not already in progress) and waits for it, bounded by `timeout`. Used by
    /// `AppDelegate.applicationShouldTerminate(_:)` so the engine, monitors and database stop and
    /// close before the process exits. Returns `true` if shutdown finished in time; the app
    /// terminates either way. Default is `AppController.defaultShutdownAndWaitTimeoutSeconds`.
    @discardableResult
    func shutdownAndWait(timeout: Duration = .seconds(AppController.defaultShutdownAndWaitTimeoutSeconds)) async -> Bool {
        shutdown()
        guard let task = shutdownTask else { return true }
        return await Self.awaitWithTimeout(task, timeout: timeout)
    }

    /// Races `task` against a `timeout` sleep and returns as soon as either one finishes.
    ///
    /// A `withTaskGroup` over the same two children does NOT do this: the group can only return
    /// once every child has actually finished, and `await task.value` has no cancellation
    /// checkpoint of its own, so a `task` that hangs (e.g. `performShutdown` stuck on a wedged
    /// DB call) would still block the group — and therefore `shutdownAndWait` — forever, timeout
    /// or not. Here `task` and the sleep run as independent unstructured `Task`s racing to call
    /// `resumeOnce` on a shared `withCheckedContinuation`; whichever finishes first wins, and a
    /// hung `task` is simply abandoned (still running, but no longer blocking this call).
    static func awaitWithTimeout(_ task: Task<Void, Never>, timeout: Duration) async -> Bool {
        let alreadyResumed = Mutex(false)

        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            func resumeOnce(_ value: Bool) {
                let shouldResume = alreadyResumed.withLock { resumed -> Bool in
                    guard !resumed else { return false }
                    resumed = true
                    return true
                }
                if shouldResume {
                    continuation.resume(returning: value)
                }
            }

            Task {
                await task.value
                resumeOnce(true)
            }
            Task {
                // SuspendingClock, not the default ContinuousClock: a Mac that sleeps mid-shutdown
                // must not wake to find this budget already spent. It also matches the SIGTERM
                // deadline backstop, which times the same shutdown on SuspendingClock.
                try? await Task.sleep(for: timeout, clock: .suspending)
                resumeOnce(false)
            }
        }
    }

    var isSafeModeEnabled: Bool {
        !startBackgroundWork
    }

    func preview(for item: QueueItem) async throws -> UploadPreview {
        try await monitoringService.preview(for: item)
    }

    func handleAppTermination() {
        runtimeCoordinator.handleAppTermination { [weak self] in
            self?.shutdown()
        }
    }

    func handleWorkspaceSleep() {
        runtimeCoordinator.handleWorkspaceSleep()
    }
}

extension AppController {
    /// Named source of truth for `shutdownAndWait`'s default timeout, so other code that needs to
    /// reason about "how long can a legitimate shutdown take" (specifically, `PaperlessSyncApp`'s
    /// independent SIGTERM deadline backstop, which must never be able to fire while a shutdown is
    /// still within *this* budget) derives from it instead of duplicating the literal. Kept in an
    /// extension, not the class body, to stay under the project's `type_body_length` lint budget.
    nonisolated static let defaultShutdownAndWaitTimeoutSeconds: TimeInterval = 10
}

extension AppController {
    func retry(id: Int64) {
        do {
            try syncRepo.retryItem(id: id)
            refreshState()
            syncNow()
        } catch {
            Logger.error("Failed to retry item \(id): \(error)", log: .database)
        }
    }
}

/// The fields `AppController.refreshState()` reads from the database in one batch, off the main actor.
private struct RefreshSnapshot: Sendable {
    let uploads: [QueueItem]
    let pending: Int
    let failed: Int
    let awaiting: Int
    let lastUploadAt: Date?
    let excluded: [QueueItem]
}
