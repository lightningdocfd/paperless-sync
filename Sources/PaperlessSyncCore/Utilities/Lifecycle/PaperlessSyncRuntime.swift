// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import PaperlessSyncShared

@MainActor
class PaperlessSyncRuntime {
    let connectionSettings: ConnectionSettings
    let syncSettings: SyncSettings
    let notificationSettings: NotificationSettings
    let powerSettings: PowerSettings
    let generalSettings: GeneralSettings
    let networkMonitor: NetworkMonitor
    let powerMonitor: PowerMonitor
    let monitor: FileMonitor
    let db: DatabaseManager
    let syncRepo: any SyncRepositoryProtocol
    let cacheRepo: any CacheRepositoryProtocol
    let notificationManager: NotificationManager
    let paperlessClient: PaperlessClient
    let uiOrchestrator: UIOrchestrator
    
    // The controller is initialized later to avoid circular dependency
    weak var controller: AppController?
    /// Keeps `paperlessClient`'s transport in sync with TLS policy changes. See `wireTLSPolicy`.
    private var observationTokens: [ObservationToken] = []
    private var tlsPolicyTask: Task<Void, Never>?

    init(
        connectionSettings: ConnectionSettings,
        syncSettings: SyncSettings,
        notificationSettings: NotificationSettings,
        powerSettings: PowerSettings,
        generalSettings: GeneralSettings,
        networkMonitor: NetworkMonitor,
        powerMonitor: PowerMonitor,
        monitor: FileMonitor,
        db: DatabaseManager,
        syncRepo: any SyncRepositoryProtocol,
        cacheRepo: any CacheRepositoryProtocol,
        notificationManager: NotificationManager,
        paperlessClient: PaperlessClient,
        uiOrchestrator: UIOrchestrator
    ) {
        self.connectionSettings = connectionSettings
        self.syncSettings = syncSettings
        self.notificationSettings = notificationSettings
        self.powerSettings = powerSettings
        self.generalSettings = generalSettings
        self.networkMonitor = networkMonitor
        self.powerMonitor = powerMonitor
        self.monitor = monitor
        self.db = db
        self.syncRepo = syncRepo
        self.cacheRepo = cacheRepo
        self.notificationManager = notificationManager
        self.paperlessClient = paperlessClient
        self.uiOrchestrator = uiOrchestrator
    }

    /// - Parameter databasePath: Overrides the database location. The default is the real
    ///   `Application Support/PaperlessSync/paperlesssync.db`, so tests that build a live runtime must pass
    ///   a temporary path — otherwise their synthetic queue rows land in the user's own queue and
    ///   the app then tries, and fails, to upload files that never existed.
    static func makeLive(databasePath: String? = nil) -> PaperlessSyncRuntime {
        let permissionManager = PermissionManager()
        let db = DatabaseManager(path: databasePath)
        let syncRepository = CompositeSyncRepository(dbManager: db)
        let cacheRepository = CacheRepository(dbManager: db)
        let connectionSettings = ConnectionSettings(syncRepo: syncRepository)
        let syncSettings = SyncSettings(permissionManager: permissionManager)
        let notificationSettings = NotificationSettings()
        let powerSettings = PowerSettings()
        let generalSettings = GeneralSettings()
        let powerMonitor = PowerMonitor()
        let notificationManager = NotificationManager()
        
        let fileScanner = FileScanner()
        
        let networkMonitor = NetworkMonitor(
            dependencies: NetworkMonitorDependencies(
                connectionSettings: connectionSettings,
                syncSettings: syncSettings
            )
        )
        let fileMonitor = FileMonitor(
            dependencies: FileMonitorDependencies(
                syncSettings: syncSettings,
                syncRepo: syncRepository,
                permissionManager: permissionManager,
                fileScanner: fileScanner
            )
        )
        let pinnedSHA256 = ConnectionSettings.effectivePinnedSHA256(
            enabled: connectionSettings.enableCertificatePinning,
            pin: connectionSettings.pinnedCertificateSHA256
        )
        let allowSelfSigned = connectionSettings.allowSelfSignedCertificates
        let paperlessClient = PaperlessClient(
            tokenStore: connectionSettings,
            pinnedSHA256: pinnedSHA256,
            allowSelfSigned: allowSelfSigned
        )
        let windowCoordinator = WindowCoordinator()
        let uiOrchestrator = UIOrchestrator(windowCoordinator: windowCoordinator)

        let runtime = PaperlessSyncRuntime(
            connectionSettings: connectionSettings,
            syncSettings: syncSettings,
            notificationSettings: notificationSettings,
            powerSettings: powerSettings,
            generalSettings: generalSettings,
            networkMonitor: networkMonitor,
            powerMonitor: powerMonitor,
            monitor: fileMonitor,
            db: db,
            syncRepo: syncRepository,
            cacheRepo: cacheRepository,
            notificationManager: notificationManager,
            paperlessClient: paperlessClient,
            uiOrchestrator: uiOrchestrator
        )
        
        Self.wireSyncTrigger(connectionSettings: connectionSettings, runtime: runtime)
        runtime.wireTLSPolicy(connectionSettings: connectionSettings, paperlessClient: paperlessClient)

        return runtime
    }

    /// Rebuilds `paperlessClient`'s transport whenever the TLS policy changes, so a change in
    /// Settings takes effect immediately rather than only after an app restart.
    private func wireTLSPolicy(connectionSettings: ConnectionSettings, paperlessClient: PaperlessClient) {
        observationTokens.append(
            observeChanges(
                {
                    (
                        connectionSettings.allowSelfSignedCertificates,
                        connectionSettings.enableCertificatePinning,
                        connectionSettings.pinnedCertificateSHA256
                    )
                },
                onChange: { [weak self] allowSelfSigned, enablePinning, pinnedSHA256 in
                    guard let self else { return }
                    let effectivePin = ConnectionSettings.effectivePinnedSHA256(enabled: enablePinning, pin: pinnedSHA256)
                    let previous = tlsPolicyTask
                    tlsPolicyTask = Task {
                        await previous?.value
                        await paperlessClient.updateTLSPolicy(pinnedSHA256: effectivePin, allowSelfSigned: allowSelfSigned)
                    }
                }))
    }

    /// A connection-settings change should both reset the auth circuit breaker the *old* value
    /// may have tripped and force an immediate sync with the corrected value, rather than only
    /// the latter — otherwise a fixed token/URL still waits out the old lockout window.
    private static func wireSyncTrigger(connectionSettings: ConnectionSettings, runtime: PaperlessSyncRuntime) {
        connectionSettings.syncTrigger = { [weak runtime] in
            let engine = runtime?.controller?.syncEngine
            Task { @MainActor [weak runtime] in
                await engine?.resetCircuitBreaker()
                runtime?.triggerSync()
            }
        }
    }

    func makeAppControllerDependencies(startBackgroundWork: Bool = true) -> AppControllerDependencies {
        AppControllerDependencies(
            monitor: monitor,
            db: db,
            syncRepo: syncRepo,
            connectionSettings: connectionSettings,
            syncSettings: syncSettings,
            notificationSettings: notificationSettings,
            powerSettings: powerSettings,
            generalSettings: generalSettings,
            networkMonitor: networkMonitor,
            powerMonitor: powerMonitor,
            notificationManager: notificationManager,
            uiOrchestrator: uiOrchestrator,
            makeSyncEngine: { [self] status in
                SyncEngine(
                    client: self.paperlessClient,
                    syncRepo: self.syncRepo,
                    cacheRepo: self.cacheRepo,
                    isOpenProvider: { [weak self] in
                        self?.db.isOpen ?? false
                    },
                    notifier: self.notificationManager,
                    runtimeConfigProvider: DefaultSyncRuntimeConfigProvider(
                        dependencies: SyncRuntimeConfigProviderDependencies(
                            connectionSettings: self.connectionSettings,
                            syncSettings: self.syncSettings,
                            notificationSettings: self.notificationSettings,
                            powerSettings: self.powerSettings,
                            generalSettings: self.generalSettings,
                            networkMonitor: self.networkMonitor,
                            powerMonitor: self.powerMonitor
                        )
                    ),
                    progressReporter: AppControllerProgressReporter(
                        dependencies: SyncProgressReporterDependencies(status: status)
                    ),
                    circuitBreaker: CircuitBreaker()
                )
            },
            startBackgroundWork: startBackgroundWork,
            paperlessClient: paperlessClient
        )
    }
    
    /// Triggers an immediate sync cycle, clearing any circuit breakers.
    func triggerSync() {
        controller?.syncNow()
    }
}
