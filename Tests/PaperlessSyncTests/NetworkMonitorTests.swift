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
        allowedSSID: String = "",
        locationStatus: CLAuthorizationStatus = .authorizedAlways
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
            syncSettings: syncSettings,
            locationAuthorization: { locationStatus }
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

    func testRestrictedNetworkPauseWhenSSIDMismatch() async {
        // Location access is granted but the Wi-Fi name is unknown, so the network cannot match.
        let monitor = makeMonitor(autoPauseEnabled: true, allowedSSID: "HomeNet", locationStatus: .authorizedAlways)
        monitor.isConnected = true
        await assertPauseReason(.restrictedNetwork, on: monitor)
    }

    /// When Location Services has not been decided, the distinct reason is reported so the UI can
    /// ask for access instead of implying the wrong network.
    func testLocationPermissionNotDeterminedIsReportedDistinctly() async {
        let monitor = makeMonitor(autoPauseEnabled: true, allowedSSID: "HomeNet", locationStatus: .notDetermined)
        monitor.isConnected = true
        await assertPauseReason(.locationPermissionNotDetermined, on: monitor)
    }

    private func assertPauseReason(
        _ expected: NetworkPauseReason, on monitor: NetworkMonitor, file: StaticString = #filePath, line: UInt = #line
    ) async {
        let expectation = XCTestExpectation(description: "pauseReason becomes \(expected)")
        expectation.assertForOverFulfill = false
        let token = observeChanges(
            emitInitial: true, { monitor.pauseReason },
            onChange: { if $0 == expected { expectation.fulfill() } })
        defer { token.cancel() }

        monitor.evaluatePauseState()

        await fulfillment(of: [expectation], timeout: 10)
        XCTAssertTrue(monitor.shouldPause, file: file, line: line)
        XCTAssertEqual(monitor.pauseReason, expected, file: file, line: line)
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
