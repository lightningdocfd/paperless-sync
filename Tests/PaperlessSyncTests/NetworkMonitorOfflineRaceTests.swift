// SPDX-License-Identifier: GPL-3.0-only
import Combine
@testable import PaperlessSyncCore
import XCTest

/// A reachability probe started while online, but completing after
/// the network already went offline, would unconditionally overwrite the `.offline` pause reason
/// evaluatePauseState had already applied -- silently un-pausing an app that has no network.
@MainActor
final class NetworkMonitorOfflineRaceTests: XCTestCase {

    func testGoingOfflineWhileAProbeIsInFlightIsNotOverwrittenWhenTheProbeCompletes() async throws {
        let server = try LoopbackTestServer(routes: [
            // A slow-to-respond server keeps the probe in flight long enough for the "went
            // offline" transition to land before this route ever answers.
            LoopbackRoute(pathPrefix: "/api/documents/", response: LoopbackTestServer.json("{\"count\":1}"))
        ])
        server.start()
        defer { server.stop() }

        let connectionSettings = ConnectionSettings()
        connectionSettings.paperlessURL = server.baseURLString
        connectionSettings.secondaryPaperlessURL = ""

        let permManager = PermissionManager()
        let syncSettings = SyncSettings(permissionManager: permManager)
        let deps = NetworkMonitorDependencies(connectionSettings: connectionSettings, syncSettings: syncSettings)
        let monitor = NetworkMonitor(dependencies: deps)

        monitor.isConnected = true
        monitor.evaluatePauseState()

        // Immediately transition offline, before the async reachability probe above has resolved.
        monitor.isConnected = false
        monitor.evaluatePauseState()

        XCTAssertEqual(monitor.pauseReason, .offline, "offline must apply immediately")

        // Give the original (started-while-online) probe's completion a chance to run.
        try? await Task.sleep(nanoseconds: 300_000_000)

        XCTAssertEqual(
            monitor.pauseReason, .offline,
            "a stale probe completing after the network went offline must not overwrite the offline reason"
        )
        XCTAssertTrue(monitor.shouldPause)
    }
}
