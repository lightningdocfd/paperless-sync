// SPDX-License-Identifier: GPL-3.0-only
import Combine
import CoreLocation
import CoreWLAN
import Foundation
import Network
import Observation
import PaperlessSyncShared

enum NetworkPauseReason: Equatable {
    case offline
    case restrictedNetwork
    /// SSID-based auto-pause is configured, but `CWInterface.ssid()` always returns nil on
    /// macOS 14+ without Location Services permission, so "no SSID" here is not necessarily
    /// "wrong network" — the user needs to grant Location access, not switch networks.
    case locationPermissionNotDetermined
}

/// Monitors network connectivity and identifies the current network.
/// Supports WiFi SSID and Ethernet Gateway detection for "Trusted Network" features.
@MainActor
@Observable
class NetworkMonitor: NSObject, CLLocationManagerDelegate {

    var isConnected = true
    /// Current Network Identifier (SSID for WiFi, Gateway MAC for Ethernet)
    var currentNetworkID: String?
    var shouldPause = false
    private(set) var pauseReason: NetworkPauseReason?
    var locationPermissionDenied = false

    private let monitor = NWPathMonitor()
    private let monitorQueue = DispatchQueue(label: "com.paperlesssync.networkmonitor")
    private let locationManager = CLLocationManager()
    private let locationAuthorizationOverride: (@MainActor () -> CLAuthorizationStatus)?
    private let connectionSettings: ConnectionSettings
    private let syncSettings: SyncSettings
    
    // Debounce path updates so brief network flaps do not thrash pause state.
    private let pathUpdateSubject = PassthroughSubject<NWPath, Never>()
    @ObservationIgnored private var cancellables = Set<AnyCancellable>()
    @ObservationIgnored private var observationTokens: [ObservationToken] = []

    /// Reachability probe: URL, custom headers, allow-self-signed, pin. It never carries the API token.
    typealias ReachabilityProbe = @Sendable (String, [String: String], Bool, String) async -> Bool
    @ObservationIgnored private let reachabilityProbe: ReachabilityProbe
    /// Quiet period after a connection-setting edit before re-probing, so half-typed URLs are never probed.
    @ObservationIgnored private let settingsDebounce: Duration
    @ObservationIgnored private var settingsProbeTask: Task<Void, Never>?
    /// Interval between background re-probes while the network is up.
    @ObservationIgnored private let reprobeInterval: Duration
    @ObservationIgnored private var reprobeTask: Task<Void, Never>?

    init(
        dependencies: NetworkMonitorDependencies,
        settingsDebounce: Duration = .milliseconds(1500),
        reprobeInterval: Duration = .seconds(60),
        startsPathMonitor: Bool = true,
        reachabilityProbe: ReachabilityProbe? = nil
    ) {
        self.settingsDebounce = settingsDebounce
        self.reprobeInterval = reprobeInterval
        self.reachabilityProbe =
            reachabilityProbe ?? { url, headers, allowSelfSigned, pin in
                await NetworkMonitor.isServerReachable(
                    url, token: "", extraHeaders: headers, allowSelfSigned: allowSelfSigned, pinnedSHA256: pin)
            }
        self.connectionSettings = dependencies.connectionSettings
        self.syncSettings = dependencies.syncSettings
        self.locationAuthorizationOverride = dependencies.locationAuthorization
        super.init()
        
        monitor.pathUpdateHandler = { [weak self] path in
            // NWPathMonitor invokes this on `monitorQueue`, not the main actor, so hop over
            // before touching `pathUpdateSubject` (a non-Sendable, main-actor-owned property).
            Task { @MainActor [weak self] in
                self?.pathUpdateSubject.send(path)
            }
        }
        
        pathUpdateSubject
            .debounce(for: .seconds(1.0), scheduler: DispatchQueue.main)
            .sink { [weak self] path in
                guard let self else { return }
                self.isConnected = path.status == .satisfied
                self.updateNetworkInfo(path: path)
                self.evaluatePauseState()
            }
            .store(in: &cancellables)
            
        // Tests turn the live path monitor off so only the edits under test can trigger a probe.
        if startsPathMonitor { monitor.start(queue: monitorQueue) }

        locationManager.delegate = self

        // Auto-pause needs the real SSID, which requires location permission on macOS 14+.
        // Nothing else in the app ever called this, so `CWInterface.ssid()` silently returned nil
        // and an allowed-SSID setting paused sync forever with no prompt ever shown.
        if syncSettings.autoPauseEnabled {
            requestLocationPermission()
        }

        // Auto-pause and the allowed SSID can change without a network path update ever firing,
        // so re-evaluate whenever either setting changes rather than waiting for the next flap.
        let syncSettings = self.syncSettings
        observationTokens.append(
            observeChanges(
                { syncSettings.autoPauseEnabled },
                onChange: { [weak self] enabled in
                    guard let self else { return }
                    if enabled { self.requestLocationPermission() }
                    self.evaluatePauseState()
                }))
        observationTokens.append(
            observeChanges(
                { syncSettings.allowedNetworkSSID },
                onChange: { [weak self] _ in self?.evaluatePauseState() }))
        // A server or TLS-policy edit changes what the probe would see, so re-probe on any of them.
        let connectionSettings = self.connectionSettings
        observationTokens.append(
            observeChanges(
                {
                    [
                        connectionSettings.paperlessURL, connectionSettings.secondaryPaperlessURL,
                        String(connectionSettings.useSecondaryURL),
                        String(connectionSettings.allowSelfSignedCertificates),
                        String(connectionSettings.enableCertificatePinning),
                        connectionSettings.pinnedCertificateSHA256,
                        connectionSettings.primaryHeaders.sorted { $0.key < $1.key }.description,
                        connectionSettings.secondaryHeaders.sorted { $0.key < $1.key }.description
                    ]
                },
                onChange: { [weak self] _ in self?.scheduleSettingsProbe() }))
        startPeriodicReprobe()
    }

    /// Re-probes on a fixed interval so a server outage or an early probe verdict never sticks.
    private func startPeriodicReprobe() {
        let interval = reprobeInterval
        reprobeTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                if self.isConnected { self.evaluatePauseState() }
            }
        }
    }

    /// Re-probes once the connection settings have been quiet for `settingsDebounce`.
    private func scheduleSettingsProbe() {
        settingsProbeTask?.cancel()
        let delay = settingsDebounce
        settingsProbeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.evaluatePauseState()
        }
    }

    func requestLocationPermission() {
        if locationManager.authorizationStatus == .notDetermined {
            locationManager.requestWhenInUseAuthorization()
        }
    }

    deinit {
        monitor.cancel()
    }
    
    // MARK: - Network Identification
    
    private func updateNetworkInfo(path: NWPath) {
        // 1. Try WiFi SSID first (Preferred)
        if let ssid = fetchCurrentSSID() {
            self.currentNetworkID = ssid
            return
        }
        
        // 2. If wired/other, try to find a Gateway MAC or generic Interface Name
        if path.usesInterfaceType(.wiredEthernet) {
            // For now, use a generic identifier for Ethernet to support "Allow on Ethernet"
            // Or try to get the router MAC if possible.
            // Getting Gateway MAC in Sandbox is hard.
            // Fallback: "Ethernet" (Generic Trusted)
            // But User wants "specific" network.
            // Best proxy: "Ethernet" implies "Physical security".
            // Let's rely on `CWWiFiClient` failures -> assume Ethernet.
            // BUT, if we are on Ethernet, `currentNetworkID` = "Ethernet".
            self.currentNetworkID = "Ethernet" // Placeholder for now
        } else {
            self.currentNetworkID = nil
        }
    }

    /// Fetches the current WiFi SSID using CoreWLAN when available.
    private func fetchCurrentSSID() -> String? {
        let status = locationManager.authorizationStatus
        locationPermissionDenied = (status == .denied || status == .restricted)
        
        let client = CWWiFiClient()
        guard let interface = client.interface() else {
            return nil
        }
        return interface.ssid()
    }
    
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor in
            locationPermissionDenied = (status == .denied || status == .restricted)
            if let ssid = fetchCurrentSSID() {
                self.currentNetworkID = ssid
            }
            evaluatePauseState()
        }
    }

    // MARK: - Pause Logic

    var isPrimaryReachable = true
    var isSecondaryReachable = false

    /// Prevent overlapping pause-state checks during rapid network changes.
    @ObservationIgnored private var isEvaluatingPause = false
    /// A path update (or setting change) arrived while a probe was already in flight. Its result
    /// is stale by the time the probe returns, so re-run once the in-flight probe finishes rather
    /// than silently dropping it.
    @ObservationIgnored private var needsReEvaluation = false

    /// Evaluates whether uploads should be paused based on network config.
    func evaluatePauseState() {
        // `.offline` must win even while a reachability probe is in flight: an in-flight probe
        // still reflects the network as it was when it started, and a path update reporting
        // "offline" is authoritative regardless of what that stale probe concludes.
        guard isConnected else {
            applyPauseReason(.offline)
            Logger.info("Auto-paused: No network connection", log: .network)
            return
        }

        guard !isEvaluatingPause else {
            needsReEvaluation = true
            return
        }

        // Check reachability of both URLs asynchronously.
        isEvaluatingPause = true
        let primaryURLString = connectionSettings.paperlessURL
        let secondaryURLString = connectionSettings.secondaryPaperlessURL
        let primaryHeaders = connectionSettings.primaryHeaders
        let secondaryHeaders = connectionSettings.secondaryHeaders
        let allowSelfSigned = connectionSettings.allowSelfSignedCertificates
        let pinnedSHA256 = ConnectionSettings.effectivePinnedSHA256(
            enabled: connectionSettings.enableCertificatePinning,
            pin: connectionSettings.pinnedCertificateSHA256
        )

        let probe = reachabilityProbe
        let probeSecondary = connectionSettings.useSecondaryURL && !secondaryURLString.isEmpty

        Task {
            let primary = await probe(primaryURLString, primaryHeaders, allowSelfSigned, pinnedSHA256)
            let secondary =
                probeSecondary
                ? await probe(secondaryURLString, secondaryHeaders, allowSelfSigned, pinnedSHA256)
                : false

            await MainActor.run {
                self.applyReachabilityResult(primary: primary, secondary: secondary, primaryURLString: primaryURLString)
            }
        }
    }

    /// Applies the result of a completed reachability probe, run on `MainActor.run` from
    /// `evaluatePauseState`'s `Task`. Split out to keep `evaluatePauseState` under the
    /// function-length limit.
    private func applyReachabilityResult(primary: Bool, secondary: Bool, primaryURLString: String) {
        self.isEvaluatingPause = false

        // The path can have gone offline while this probe was in flight. `evaluatePauseState`
        // applied `.offline` immediately when that happened (it doesn't wait on a probe), but
        // this completion still runs afterward and — without this check — would unconditionally
        // overwrite that `.offline` reason with a stale reachability verdict computed before
        // the network actually dropped.
        guard self.isConnected else {
            if self.needsReEvaluation {
                self.needsReEvaluation = false
                self.evaluatePauseState()
            }
            return
        }

        self.isPrimaryReachable = primary
        self.isSecondaryReachable = secondary

        let primaryState = primary ? "REACHABLE" : "UNREACHABLE"
        let secondaryState = secondary ? "REACHABLE" : "UNREACHABLE"
        let primaryURL = SyncEngine.safePaperlessURLForLogs(primaryURLString)
        Logger.info(
            "Reachability: Primary (\(primaryURL)) \(primaryState), Secondary \(secondaryState)",
            log: .network
        )

        if syncSettings.autoPauseEnabled {
            self.checkSSIDPause()
        } else {
            self.applyPauseReason(nil)
        }

        if self.needsReEvaluation {
            self.needsReEvaluation = false
            self.evaluatePauseState()
        }
    }
    
    private func checkSSIDPause() {
        let allowedID = syncSettings.allowedNetworkSSID.trimmingCharacters(in: .whitespaces)
        guard !allowedID.isEmpty else {
            applyPauseReason(nil)
            return
        }

        // Without location permission, `CWInterface.ssid()` always returns nil on macOS 14+, so
        // "no SSID" here is not necessarily "wrong network" — surface it distinctly so the UI can
        // tell the user to grant permission instead of implying they are on the wrong Wi-Fi.
        if (locationAuthorizationOverride?() ?? locationManager.authorizationStatus) == .notDetermined {
            applyPauseReason(.locationPermissionNotDetermined)
            Logger.info("Auto-paused: location permission not yet determined; SSID unavailable", log: .network)
            return
        }

        if let current = currentNetworkID, current == allowedID {
            applyPauseReason(nil)
        } else {
            applyPauseReason(.restrictedNetwork)
            Logger.info(
                "Auto-paused: network '\(maskID(currentNetworkID))' does not match allowed '\(maskID(allowedID))'",
                log: .network)
        }
    }

    private func applyPauseReason(_ reason: NetworkPauseReason?) {
        pauseReason = reason
        shouldPause = (reason != nil)
    }

    /// Checks whether a Paperless server is reachable, authenticated with the configured token,
    /// custom headers (needed to pass an SSO-bypass proxy header), and TLS policy.
    ///
    /// This deliberately does *not* require a 200: behind SSO / self-signed TLS the whole point of
    /// the probe is to prove the server itself answers, not that this particular token is valid, so
    /// 401/403 (server answered, auth rejected) still counts as reachable. Only a network-level
    /// failure, a redirect (proxy intercepted the request), or a 5xx marks the server unreachable.
    private nonisolated static func isServerReachable(
        _ urlString: String,
        token: String,
        extraHeaders: [String: String],
        allowSelfSigned: Bool,
        pinnedSHA256: String
    ) async -> Bool {
        let safeURLForLogs = SyncEngine.safePaperlessURLForLogs(urlString)
        guard let url = URL(string: urlString), !urlString.isEmpty else {
            return false
        }

        guard var components = URLComponents(url: url.appendingPathComponent("api/documents/"), resolvingAgainstBaseURL: false) else {
            return false
        }
        components.queryItems = [URLQueryItem(name: "page_size", value: "1")]
        guard let requestURL = components.url else { return false }

        var request = URLRequest(url: requestURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 3
        let sent = probeCredentials(
            url: requestURL, token: token, extraHeaders: extraHeaders, allowInsecure: InsecureHTTPPolicy.isAllowed)
        applyPaperlessHeaders(to: &request, token: sent.token, extraHeaders: sent.extraHeaders)

        let session = makePinnedSession(
            pinnedSHA256: pinnedSHA256,
            allowSelfSigned: allowSelfSigned,
            timeoutRequest: 3,
            timeoutResource: 5
        )
        defer { session.finishTasksAndInvalidate() }

        do {
            let (_, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                Logger.debug("Reachability check for \(safeURLForLogs) failed: invalid response type", log: .network)
                return false
            }
            switch httpResponse.statusCode {
            case 200...299, 401, 403:
                return true
            default:
                Logger.debug("Reachability check for \(safeURLForLogs) failed: HTTP \(httpResponse.statusCode)", log: .network)
                return false
            }
        } catch {
            Logger.debug("Reachability check failed for \(safeURLForLogs): \(error.localizedDescription)", log: .network)
            return false
        }
    }
    
    /// Drops the token and custom headers (SSO bypass secrets) for plain http:// to a remote host unless allowed.
    nonisolated static func probeCredentials(
        url: URL, token: String, extraHeaders: [String: String], allowInsecure: Bool
    ) -> (token: String, extraHeaders: [String: String]) {
        InsecureHTTPPolicy.blocks(url, allowInsecure: allowInsecure) ? ("", [:]) : (token, extraHeaders)
    }

    private func maskID(_ id: String?) -> String {
        guard let id = id, !id.isEmpty else { return "none" }
        if id == "Ethernet" { return id }
        if id.count <= 4 { return "****" }
        return "\(id.prefix(2))***\(id.suffix(1))"
    }
}
