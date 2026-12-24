// SPDX-License-Identifier: GPL-3.0-only
import CoreLocation
@testable import PaperlessSyncCore
@testable import PaperlessSyncShared
import XCTest

// MARK: - NetworkMonitorTests
//
// NWPathMonitor cannot be injected (it is created directly in NetworkMonitor.init),
// so these tests exercise the observable state and the pause-logic methods that
// are callable without triggering real network traffic.

@MainActor
final class NetworkMonitorTests: XCTestCase {

    // MARK: Helpers

    /// Builds a NetworkMonitor with empty/harmless settings so no real network
    /// calls are made during most tests.
    private func makeMonitor(
        autoPauseEnabled: Bool = false,
        allowedSSID: String = ""
    ) -> NetworkMonitor {
        let permManager = PermissionManager()
        let syncSettings = SyncSettings(permissionManager: permManager)
        syncSettings.autoPauseEnabled = autoPauseEnabled
        syncSettings.allowedNetworkSSID = allowedSSID

        let connectionSettings = ConnectionSettings()
        // Leave URLs empty so isServerReachable returns false immediately.
        connectionSettings.paperlessURL = ""
        connectionSettings.secondaryPaperlessURL = ""

        let deps = NetworkMonitorDependencies(
            connectionSettings: connectionSettings,
            syncSettings: syncSettings
        )
        return NetworkMonitor(dependencies: deps)
    }

    // MARK: - Initial State

    func testInitialConnectedIsTrue() {
        // NetworkMonitor defaults isConnected = true before the first path update.
        let monitor = makeMonitor()
        XCTAssertTrue(monitor.isConnected)
    }

    func testInitialShouldPauseIsFalse() {
        let monitor = makeMonitor()
        XCTAssertFalse(monitor.shouldPause)
    }

    func testInitialPauseReasonIsNil() {
        let monitor = makeMonitor()
        XCTAssertNil(monitor.pauseReason)
    }

    func testInitialNetworkIDIsNil() {
        // Without a real WiFi interface in CI / unit-test sandbox, SSID is nil.
        // This asserts the default; real hardware may return an SSID.
        let monitor = makeMonitor()
        // currentNetworkID starts as nil (no path update has fired yet).
        XCTAssertNil(monitor.currentNetworkID)
    }

    // MARK: - Pause-on-Connectivity-Loss

    func testOfflineTriggersImmediatePause() {
        // Simulate the monitor detecting no network.
        let monitor = makeMonitor()
        monitor.isConnected = false

        monitor.evaluatePauseState()

        XCTAssertTrue(monitor.shouldPause)
        XCTAssertEqual(monitor.pauseReason, .offline)
    }

    func testShouldPauseObservedOnOffline() async {
        let monitor = makeMonitor()
        var receivedValues: [Bool] = []
        let token = observeChanges({ monitor.shouldPause }, onChange: { receivedValues.append($0) })
        defer { token.cancel() }

        monitor.isConnected = false
        monitor.evaluatePauseState()
        await Task.yield()

        XCTAssertEqual(receivedValues, [true])
    }

    func testPauseReasonObservedOnOffline() async {
        let monitor = makeMonitor()
        var receivedReasons: [NetworkPauseReason?] = []
        let token = observeChanges({ monitor.pauseReason }, onChange: { receivedReasons.append($0) })
        defer { token.cancel() }

        monitor.isConnected = false
        monitor.evaluatePauseState()
        await Task.yield()

        XCTAssertEqual(receivedReasons, [.offline])
    }

    // MARK: - autoPauseEnabled = false clears pause

    func testAutoPauseDisabledClearsPauseWhenConnected() async {
        // When autoPauseEnabled = false, evaluatePauseState should eventually
        // set shouldPause = false (after the async reachability check resolves).
        // With empty URLs the async check returns quickly.
        let monitor = makeMonitor(autoPauseEnabled: false)
        monitor.isConnected = true

        let expectation = XCTestExpectation(description: "shouldPause becomes false")
        expectation.assertForOverFulfill = false
        if !monitor.shouldPause { expectation.fulfill() }
        let token = observeChanges({ monitor.shouldPause }, onChange: { if !$0 { expectation.fulfill() } })
        defer { token.cancel() }

        monitor.evaluatePauseState()

        await fulfillment(of: [expectation], timeout: 5)
        XCTAssertFalse(monitor.shouldPause)
        XCTAssertNil(monitor.pauseReason)
    }

    // MARK: - Restricted Network (SSID mismatch)

    func testRestrictedNetworkPauseWhenSSIDMismatch() async throws {
        // autoPauseEnabled = true, allowedSSID = "HomeNet", currentNetworkID = nil
        // -> should pause. Item 15: without Location Services permission decided,
        // CWInterface.ssid() always returns nil on macOS 14+, so checkSSIDPause reports the
        // distinct .locationPermissionNotDetermined reason instead of .restrictedNetwork in that
        // case — this machine's real, undetermined-by-the-test authorization status decides
        // which one actually fires here, so the expectation is derived from it rather than
        // hardcoded, exactly as `checkSSIDPause` itself branches.
        //
        // On a hosted CI runner the very act of calling into checkSSIDPause is itself the first
        // CoreLocation touch in the process, and a command-line binary with no
        // NSLocationUsageDescription flips status from .notDetermined to .restricted the moment
        // that happens -- so `expectedReason`, computed just before, is already stale by the time
        // evaluatePauseState() publishes a reason. That race is specific to a headless CI process;
        // skip there rather than assert on a reason the test itself cannot pin down.
        try XCTSkipIf(
            ProcessInfo.processInfo.environment["CI"] != nil,
            "CoreLocation authorization transitions mid-test on this CI runner; see comment above"
        )
        let expectedReason: NetworkPauseReason =
            CLLocationManager().authorizationStatus == .notDetermined ? .locationPermissionNotDetermined : .restrictedNetwork

        let monitor = makeMonitor(autoPauseEnabled: true, allowedSSID: "HomeNet")
        monitor.isConnected = true
        // currentNetworkID is nil (no real WiFi in test environment)

        let expectation = XCTestExpectation(description: "shouldPause becomes true with \(expectedReason)")
        expectation.assertForOverFulfill = false
        let token = observeChanges(
            emitInitial: true, { monitor.pauseReason },
            onChange: { if $0 == expectedReason { expectation.fulfill() } })
        defer { token.cancel() }

        monitor.evaluatePauseState()

        await fulfillment(of: [expectation], timeout: 5)
        XCTAssertTrue(monitor.shouldPause)
        XCTAssertEqual(monitor.pauseReason, expectedReason)
    }

    /// Pins the actual branch item 15 added: when Location Services authorization has not been
    /// decided yet, checkSSIDPause must report the distinct `.locationPermissionNotDetermined`
    /// reason rather than folding it into `.restrictedNetwork` — the two need different UI copy
    /// (grant Location access vs. switch networks). Skips on a machine where the test runner's
    /// location authorization has already been decided, since that branch is then unreachable.
    func testLocationPermissionNotDeterminedIsReportedDistinctly() async throws {
        // See the comment on testRestrictedNetworkPauseWhenSSIDMismatch: on a hosted CI runner,
        // evaluating the pause state is itself what flips authorization away from
        // .notDetermined, so this branch is unreachable there regardless of the skip below.
        try XCTSkipIf(
            ProcessInfo.processInfo.environment["CI"] != nil,
            "CoreLocation authorization transitions mid-test on this CI runner; see comment above"
        )
        try XCTSkipUnless(
            CLLocationManager().authorizationStatus == .notDetermined,
            "Requires an undetermined Location Services authorization status for this test process."
        )

        let monitor = makeMonitor(autoPauseEnabled: true, allowedSSID: "HomeNet")
        monitor.isConnected = true

        let expectation = XCTestExpectation(description: "pauseReason becomes .locationPermissionNotDetermined")
        expectation.assertForOverFulfill = false
        let token = observeChanges(
            emitInitial: true, { monitor.pauseReason },
            onChange: { if $0 == .locationPermissionNotDetermined { expectation.fulfill() } })
        defer { token.cancel() }

        monitor.evaluatePauseState()

        await fulfillment(of: [expectation], timeout: 5)
        XCTAssertEqual(monitor.pauseReason, .locationPermissionNotDetermined)
    }

    func testNoPauseWhenSSIDMatches() async {
        // autoPauseEnabled = true, allowedSSID matches currentNetworkID
        let monitor = makeMonitor(autoPauseEnabled: true, allowedSSID: "HomeNet")
        monitor.isConnected = true
        monitor.currentNetworkID = "HomeNet"

        let expectation = XCTestExpectation(description: "shouldPause is false")
        expectation.assertForOverFulfill = false
        if !monitor.shouldPause { expectation.fulfill() }
        let token = observeChanges({ monitor.shouldPause }, onChange: { if !$0 { expectation.fulfill() } })
        defer { token.cancel() }

        monitor.evaluatePauseState()

        await fulfillment(of: [expectation], timeout: 5)
        XCTAssertFalse(monitor.shouldPause)
        XCTAssertNil(monitor.pauseReason)
    }

    func testEmptyAllowedSSIDDoesNotPause() async {
        // allowedSSID = "" -> no network restriction, should not pause
        let monitor = makeMonitor(autoPauseEnabled: true, allowedSSID: "")
        monitor.isConnected = true

        let expectation = XCTestExpectation(description: "shouldPause is false")
        expectation.assertForOverFulfill = false
        if !monitor.shouldPause { expectation.fulfill() }
        let token = observeChanges({ monitor.shouldPause }, onChange: { if !$0 { expectation.fulfill() } })
        defer { token.cancel() }

        monitor.evaluatePauseState()

        await fulfillment(of: [expectation], timeout: 5)
        XCTAssertFalse(monitor.shouldPause)
    }

    // MARK: - NetworkPauseReason Equatable

    func testNetworkPauseReasonEquality() {
        XCTAssertEqual(NetworkPauseReason.offline, .offline)
        XCTAssertEqual(NetworkPauseReason.restrictedNetwork, .restrictedNetwork)
        XCTAssertNotEqual(NetworkPauseReason.offline, .restrictedNetwork)
    }

    // MARK: - Debounce (Structural / Documentation)

    // NOTE: The 1-second debounce on pathUpdateSubject is implemented via Combine's
    // .debounce(for: .seconds(1.0), ...) and is applied to the NWPathMonitor callback.
    // Because NWPathMonitor cannot be injected or replaced in the current implementation,
    // the debounce can only be exercised via real network-interface changes on the host.
    // Integration-level debounce coverage would require either:
    //   (a) Refactoring NetworkMonitor to accept a mock NWPathMonitor, or
    //   (b) An XCUITest that toggles Wi-Fi.
    // The tests above exercise the post-debounce behaviour (evaluatePauseState) directly.
}
