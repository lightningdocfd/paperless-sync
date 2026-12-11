// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import XCTest

@testable import PaperlessSync

private final class TriggerCount: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func hit() { lock.lock(); value += 1; lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
}

/// Editing a TLS setting resets retryable failures like any other connection edit, once per real change.
@MainActor
final class ConnectionSettingsTLSRetryTests: XCTestCase {
    private let keychain = KeychainManager(service: "test.tlsretry.\(UUID().uuidString)")
    private let defaults = UserDefaults(suiteName: "test.tlsretry.\(UUID().uuidString)") ?? .standard

    override func tearDown() async throws {
        keychain.delete(key: ConnectionSettings.SecureKeys.connectionVault)
        InsecureHTTPPolicy.isAllowed = false
        try await super.tearDown()
    }

    private func settle(edit: (ConnectionSettings) -> Void) async -> Int {
        let settings = ConnectionSettings(syncRepo: MockQueueRepository(), keychain: keychain, defaults: defaults)
        let counter = TriggerCount()
        settings.syncTrigger = { counter.hit() }
        edit(settings)
        try? await Task.sleep(nanoseconds: 1_600_000_000)
        return counter.count
    }

    func testSelfSignedChangeTriggersOneRetry() async {
        let count = await settle { $0.allowSelfSignedCertificates = true }
        XCTAssertEqual(count, 1)
    }

    func testPinningToggleTriggersOneRetry() async {
        let count = await settle { $0.enableCertificatePinning = true }
        XCTAssertEqual(count, 1)
    }

    func testPinChangeTriggersOneRetry() async {
        let count = await settle { $0.pinnedCertificateSHA256 = String(repeating: "ab", count: 32) }
        XCTAssertEqual(count, 1)
    }

    func testInsecureHTTPChangeTriggersOneRetry() async {
        let count = await settle { $0.allowInsecureHTTP = true }
        XCTAssertEqual(count, 1)
    }

    func testIdenticalValuesDoNotRetry() async {
        let count = await settle {
            $0.allowSelfSignedCertificates = false
            $0.enableCertificatePinning = false
            $0.pinnedCertificateSHA256 = ""
            $0.allowInsecureHTTP = false
        }
        XCTAssertEqual(count, 0)
    }
}
