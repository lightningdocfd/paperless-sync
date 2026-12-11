// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import XCTest

@testable import PaperlessSync

private struct VaultWriteFailure: Error {}

private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    private let flipAfter: Int
    init(flipAfter: Int = Int.max) { self.flipAfter = flipAfter }
    /// Counts a call and reports whether it is past the flip point.
    func hit() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value > flipAfter
    }
    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

/// Vault load/save status, pasted pin normalization, connection-test URL parsing and the periodic re-probe.
@MainActor
final class ConnectionHealthSurfacingTests: XCTestCase {
    private let keychain = KeychainManager(service: "test.health.\(UUID().uuidString)")
    private let defaults = UserDefaults(suiteName: "test.health.\(UUID().uuidString)") ?? .standard

    override func tearDown() async throws {
        keychain.delete(key: ConnectionSettings.SecureKeys.connectionVault)
        keychain.delete(key: ConnectionSettings.SecureKeys.connectionVaultCorruptBackup)
        try await super.tearDown()
    }

    // MARK: Vault status

    func testFailedVaultWriteSetsStatusMessage() {
        let settings = ConnectionSettings(
            keychain: keychain, defaults: defaults, vaultWriter: { _, _ in throw VaultWriteFailure() })
        settings.apiToken = "t"
        XCTAssertNotNil(settings.vaultStatusMessage)
    }

    func testSuccessfulWriteClearsStatusMessage() {
        let flaky = CallCounter(flipAfter: 2)
        let settings = ConnectionSettings(
            keychain: keychain, defaults: defaults,
            vaultWriter: { kc, json in
                if !flaky.hit() { throw VaultWriteFailure() }
                try kc.save(key: ConnectionSettings.SecureKeys.connectionVault, value: json)
            })
        settings.apiToken = "a"
        XCTAssertNotNil(settings.vaultStatusMessage)
        settings.apiToken = "b"
        XCTAssertNil(settings.vaultStatusMessage)
    }

    func testCorruptVaultSetsStatusMessage() throws {
        try keychain.save(key: ConnectionSettings.SecureKeys.connectionVault, value: "{ not json")
        let settings = ConnectionSettings(keychain: keychain, defaults: defaults)
        XCTAssertTrue(settings.vaultLoadFailed)
        XCTAssertNotNil(settings.vaultStatusMessage)
    }

    func testHealthyVaultHasNoStatusMessage() {
        let settings = ConnectionSettings(keychain: keychain, defaults: defaults)
        settings.apiToken = "t"
        XCTAssertNil(settings.vaultStatusMessage)
    }

    // MARK: Pin normalization

    func testPinNormalizationKeepsOnlyTextAfterLastEquals() {
        let hex = String(repeating: "ab", count: 32)
        let colon = stride(from: 0, to: 64, by: 2).map { i -> String in
            let start = hex.index(hex.startIndex, offsetBy: i)
            return String(hex[start..<hex.index(start, offsetBy: 2)])
        }.joined(separator: ":")
        let pasted = "sha256 Fingerprint=\(colon.uppercased())"
        let normalized = ConnectionSettings.normalizePinnedCertificateSHA256(pasted)
        XCTAssertEqual(normalized, hex)
        XCTAssertEqual(normalized.count, 64)
    }

    func testPinNormalizationWithoutEqualsStillStripsSeparators() {
        XCTAssertEqual(ConnectionSettings.normalizePinnedCertificateSHA256("AB:cd 12"), "abcd12")
    }

    // MARK: Connection-test URL

    func testConnectionTestURLTrimsWhitespace() {
        XCTAssertEqual(ConnectionTestInput.url(from: " https://x.example ")?.absoluteString, "https://x.example")
        XCTAssertNil(ConnectionTestInput.url(from: "   "))
    }

    // MARK: Periodic re-probe

    private func makeMonitor(interval: Duration, probe: @escaping NetworkMonitor.ReachabilityProbe) -> NetworkMonitor {
        let settings = ConnectionSettings(keychain: keychain, defaults: defaults)
        let sync = SyncSettings(permissionManager: PermissionManager())
        let monitor = NetworkMonitor(
            dependencies: NetworkMonitorDependencies(connectionSettings: settings, syncSettings: sync),
            settingsDebounce: .milliseconds(300), reprobeInterval: interval, reachabilityProbe: probe)
        monitor.isConnected = true
        return monitor
    }

    func testReprobeRunsWithoutPathChangesAndRecoversReachability() async {
        let counter = CallCounter(flipAfter: 2)
        let monitor = makeMonitor(interval: .milliseconds(100)) { _, _, _, _ in counter.hit() }
        let deadline = Date().addingTimeInterval(5)
        while !monitor.isPrimaryReachable || counter.count < 4, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertGreaterThanOrEqual(counter.count, 4)
        XCTAssertTrue(monitor.isPrimaryReachable)
    }

    func testReprobeSkippedWhileOffline() async {
        let counter = CallCounter()
        let monitor = makeMonitor(interval: .milliseconds(50)) { _, _, _, _ in
            _ = counter.hit()
            return true
        }
        monitor.isConnected = false
        let before = counter.count
        try? await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(counter.count, before)
        _ = monitor
    }
}
