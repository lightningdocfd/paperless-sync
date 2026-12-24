// SPDX-License-Identifier: GPL-3.0-only
@testable import PaperlessSyncCore
@testable import PaperlessSyncShared
import XCTest

/// Covers the authenticated reachability probe (a bare, unauthenticated `GET /api/` behind SSO or
/// self-signed TLS can never succeed, which would leave primary/secondary failover dead) and
/// re-evaluating pause state when auto-pause settings change rather than only on a path update.
@MainActor
final class NetworkMonitorReachabilityTests: XCTestCase {

    private func makeMonitor(
        connectionSettings: ConnectionSettings,
        autoPauseEnabled: Bool = false,
        allowedSSID: String = ""
    ) -> NetworkMonitor {
        let permManager = PermissionManager()
        let syncSettings = SyncSettings(permissionManager: permManager)
        syncSettings.autoPauseEnabled = autoPauseEnabled
        syncSettings.allowedNetworkSSID = allowedSSID

        let deps = NetworkMonitorDependencies(connectionSettings: connectionSettings, syncSettings: syncSettings)
        return NetworkMonitor(dependencies: deps)
    }

    /// A server behind SSO/self-signed TLS answers the token in use with 401/403 rather than
    /// timing out or refusing the connection. That still proves the server itself is up, so the
    /// probe must treat it as reachable -- demanding a bare 200 JSON (the old behaviour) made
    /// primary/secondary failover permanently dead for exactly this deployment shape.
    func testReachabilityProbeTreats401AsReachableAndSendsCustomHeader() async throws {
        let server = try LoopbackTestServer(routes: [
            LoopbackRoute(
                pathPrefix: "/api/documents/",
                response: LoopbackTestServer.json(#"{"detail":"Authentication credentials were not provided."}"#, status: 401)
            )
        ])
        server.start()
        defer { server.stop() }

        let connectionSettings = ConnectionSettings()
        // ConnectionSettings persists to the single shared "connectionVault" Keychain item
        // (SettingsStore.testKeychainService) every test process reads from; without this, the
        // header set below leaks into whatever test next constructs a ConnectionSettings.
        defer { connectionSettings.primaryHeaders = [:] }
        connectionSettings.paperlessURL = server.baseURLString
        connectionSettings.secondaryPaperlessURL = ""
        connectionSettings.apiToken = "test-token"
        connectionSettings.primaryHeaders = ["X-Api-Token": "sso-secret"]

        let monitor = makeMonitor(connectionSettings: connectionSettings)
        monitor.isConnected = true
        // Starts unreachable so the probe flipping it to true is an observable change.
        monitor.isPrimaryReachable = false

        let expectation = XCTestExpectation(description: "primary reachability resolved")
        expectation.assertForOverFulfill = false
        let token = observeChanges({ monitor.isPrimaryReachable }, onChange: { _ in expectation.fulfill() })
        defer { token.cancel() }

        monitor.evaluatePauseState()
        await fulfillment(of: [expectation], timeout: 5)

        XCTAssertTrue(monitor.isPrimaryReachable, "a 401 from the server itself must count as reachable")
        let request = try XCTUnwrap(server.requests.first)
        XCTAssertEqual(request.header("X-Api-Token"), "sso-secret", "the probe must send the configured SSO-bypass header")
        XCTAssertNil(request.header("Authorization"), "the probe must not send the API token")
        XCTAssertTrue(request.path.hasPrefix("/api/documents/"), "must probe the documents endpoint, not the removed /api/ index")
    }

    /// Auto-pause and the allowed SSID can change without any network path update ever firing
    /// (the user just edits the setting). Pause state must re-evaluate on that change alone.
    func testTogglingAutoPauseReEvaluatesPauseState() async {
        let connectionSettings = ConnectionSettings()
        connectionSettings.paperlessURL = ""
        connectionSettings.secondaryPaperlessURL = ""

        let permManager = PermissionManager()
        let syncSettings = SyncSettings(permissionManager: permManager)
        syncSettings.autoPauseEnabled = false
        syncSettings.allowedNetworkSSID = "HomeNet"

        let deps = NetworkMonitorDependencies(connectionSettings: connectionSettings, syncSettings: syncSettings)
        let monitor = NetworkMonitor(dependencies: deps)
        monitor.isConnected = true
        monitor.currentNetworkID = "SomeOtherNetwork"

        let expectation = XCTestExpectation(description: "pause reason becomes non-nil")
        expectation.assertForOverFulfill = false
        let token = observeChanges(
            emitInitial: true, { monitor.pauseReason },
            onChange: { if $0 != nil { expectation.fulfill() } })
        defer { token.cancel() }

        // Flipping autoPauseEnabled after construction, with no path update in between, must be
        // enough to trigger re-evaluation on its own.
        syncSettings.autoPauseEnabled = true

        await fulfillment(of: [expectation], timeout: 5)
        XCTAssertTrue(monitor.shouldPause)
        // Item 15: whichever of .restrictedNetwork / .locationPermissionNotDetermined actually
        // fires here depends on this machine's real, undetermined-by-the-test Location Services
        // authorization status — this test is about re-evaluation firing at all, not about which
        // of the two SSID-mismatch reasons applies (NetworkMonitorTests covers that distinction).
        XCTAssertTrue(monitor.pauseReason == .restrictedNetwork || monitor.pauseReason == .locationPermissionNotDetermined)
    }
}
