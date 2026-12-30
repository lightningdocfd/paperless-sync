// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
import XCTest

private final class ProbeLog: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [String] = []
    func add(_ url: String) { lock.lock(); urls.append(url); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return urls }
}

/// Connection-setting edits re-probe once after a quiet period; the probe never carries the API token.
@MainActor
final class NetworkMonitorSettingsProbeTests: XCTestCase {
    private func makeMonitor(
        _ settings: ConnectionSettings, log: ProbeLog,
        debounce: Duration = .milliseconds(300),
        pathMonitor: Bool = true,
        probe: NetworkMonitor.ReachabilityProbe? = nil
    ) -> NetworkMonitor {
        let sync = SyncSettings(permissionManager: PermissionManager())
        let monitor = NetworkMonitor(
            dependencies: NetworkMonitorDependencies(connectionSettings: settings, syncSettings: sync),
            settingsDebounce: debounce,
            startsPathMonitor: pathMonitor,
            reachabilityProbe: probe ?? { url, _, _, _ in log.add(url); return true })
        monitor.isConnected = true
        return monitor
    }

    private func waitUntil(timeout: Double = 5, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(25)) }
    }

    /// Lets any initial path-driven probe land first so only the setting edit can add one.
    private func settle(_ log: ProbeLog) async {
        await waitUntil(timeout: 3) { !log.all.isEmpty }
    }

    func testSecondaryURLChangeTriggersReProbe() async {
        let settings = ConnectionSettings()
        settings.paperlessURL = "https://primary.example"
        settings.secondaryPaperlessURL = ""
        settings.useSecondaryURL = true
        defer { settings.secondaryPaperlessURL = ""; settings.useSecondaryURL = false; settings.paperlessURL = "" }
        let log = ProbeLog()
        let monitor = makeMonitor(settings, log: log)
        await settle(log)
        settings.secondaryPaperlessURL = "https://secondary.example"
        await waitUntil { log.all.contains("https://secondary.example") }
        XCTAssertTrue(log.all.contains("https://secondary.example"))
        _ = monitor
    }

    func testRapidURLEditsNeverProbeIntermediateValues() async {
        let settings = ConnectionSettings()
        settings.paperlessURL = "https://primary.example"
        defer { settings.paperlessURL = "" }
        let log = ProbeLog()
        // A debounce well above the edit cadence so a briefly stalled runner never lets one expire mid-burst.
        // No live path monitor: a path update on a hosted runner would otherwise probe a half-typed URL.
        let monitor = makeMonitor(settings, log: log, debounce: .seconds(1), pathMonitor: false)
        // The probe started by marking the monitor connected must land before editing, or it reads a half-typed URL.
        await waitUntil(timeout: 10) { !log.all.isEmpty }
        let target = "https://paperless.example.com"
        for end in target.indices.dropFirst(10) {
            settings.paperlessURL = String(target[...end])
            try? await Task.sleep(for: .milliseconds(30))
        }
        // Any half-typed probe would land before the final one, so no extra wait is needed.
        await waitUntil(timeout: 15) { log.all.contains(target) }
        let intermediates = log.all.filter { $0.hasPrefix("https://p") && $0 != target && $0 != "https://primary.example" }
        XCTAssertEqual(intermediates, [], "half-typed URLs must never be probed")
        XCTAssertTrue(log.all.contains(target))
        _ = monitor
    }

    func testHeaderChangeReProbesOnceWithFinalHeaders() async {
        let settings = ConnectionSettings()
        settings.paperlessURL = "https://primary.example"
        defer { settings.primaryHeaders = [:]; settings.paperlessURL = "" }
        let log = ProbeLog()
        let monitor = makeMonitor(settings, log: log) { url, headers, _, _ in
            log.add("\(url)|\(headers["X-Api-Token"] ?? "")")
            return true
        }
        await settle(log)
        try? await Task.sleep(for: .milliseconds(1500))  // past the 1 s path-update debounce
        settings.primaryHeaders = ["X-Api-Token": "a"]
        try? await Task.sleep(for: .milliseconds(30))
        settings.primaryHeaders = ["X-Api-Token": "ab"]
        await waitUntil { log.all.contains("https://primary.example|ab") }
        try? await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(log.all.filter { $0.hasSuffix("|ab") }.count, 1)
        XCTAssertFalse(log.all.contains("https://primary.example|a"))
        _ = monitor
    }

    func testSelfSignedAllowanceIsNotPassedToSecondaryProbe() async {
        let settings = ConnectionSettings()
        let original = (settings.paperlessURL, settings.secondaryPaperlessURL,
                        settings.useSecondaryURL, settings.allowSelfSignedCertificates)
        defer {
            (settings.paperlessURL, settings.secondaryPaperlessURL,
             settings.useSecondaryURL, settings.allowSelfSignedCertificates) = original
        }
        settings.paperlessURL = "https://primary.example"
        settings.secondaryPaperlessURL = "https://secondary.example"
        settings.useSecondaryURL = true
        settings.allowSelfSignedCertificates = true
        let log = ProbeLog()
        let monitor = makeMonitor(settings, log: log, pathMonitor: false) { url, _, allowSelfSigned, _ in
            log.add("\(url)|\(allowSelfSigned)")
            return true
        }
        await waitUntil { log.all.contains { $0.hasPrefix("https://secondary.example|") } }
        XCTAssertEqual(Set(log.all), ["https://primary.example|true", "https://secondary.example|false"])
        _ = monitor
    }

    func testSecondaryOnPrimaryHostAndPortSharesSelfSignedAllowance() async {
        let settings = ConnectionSettings()
        let original = (settings.paperlessURL, settings.secondaryPaperlessURL,
                        settings.useSecondaryURL, settings.allowSelfSignedCertificates)
        defer {
            (settings.paperlessURL, settings.secondaryPaperlessURL,
             settings.useSecondaryURL, settings.allowSelfSignedCertificates) = original
        }
        settings.paperlessURL = "https://primary.example"
        settings.secondaryPaperlessURL = "https://Primary.example:443/paperless"
        settings.useSecondaryURL = true
        settings.allowSelfSignedCertificates = true
        let log = ProbeLog()
        let monitor = makeMonitor(settings, log: log, pathMonitor: false) { url, _, allowSelfSigned, _ in
            log.add("\(url)|\(allowSelfSigned)")
            return true
        }
        await waitUntil { log.all.contains { $0.hasPrefix("https://Primary.example:443/") } }
        XCTAssertEqual(Set(log.all), ["https://primary.example|true", "https://Primary.example:443/paperless|true"])
        _ = monitor
    }

    func testSecondaryNotProbedWhenDisabled() async {
        let settings = ConnectionSettings()
        settings.paperlessURL = "https://primary.example"
        settings.secondaryPaperlessURL = "https://secondary.example"
        settings.useSecondaryURL = false
        defer { settings.secondaryPaperlessURL = ""; settings.paperlessURL = "" }
        let log = ProbeLog()
        let monitor = makeMonitor(settings, log: log)
        monitor.evaluatePauseState()
        await waitUntil { !log.all.isEmpty }
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(log.all.contains("https://secondary.example"))
    }

    func testDefaultProbeSendsNoAuthorizationButKeepsBypassHeader() async throws {
        let server = try LoopbackTestServer(routes: [
            LoopbackRoute(pathPrefix: "/api/documents/", response: LoopbackTestServer.json("{}", status: 401))
        ])
        server.start()
        defer { server.stop() }
        let settings = ConnectionSettings()
        settings.paperlessURL = server.baseURLString
        settings.apiToken = "secret-token"
        settings.primaryHeaders = ["X-Api-Token": "bypass"]
        defer { settings.primaryHeaders = [:]; settings.apiToken = ""; settings.paperlessURL = "" }
        let sync = SyncSettings(permissionManager: PermissionManager())
        let monitor = NetworkMonitor(dependencies: NetworkMonitorDependencies(connectionSettings: settings, syncSettings: sync))
        monitor.isConnected = true
        monitor.isPrimaryReachable = false
        monitor.evaluatePauseState()
        await waitUntil { !server.requests.isEmpty && monitor.isPrimaryReachable }
        let request = try XCTUnwrap(server.requests.first)
        XCTAssertNil(request.header("Authorization"))
        XCTAssertEqual(request.header("X-Api-Token"), "bypass")
        XCTAssertTrue(monitor.isPrimaryReachable)
    }
}
