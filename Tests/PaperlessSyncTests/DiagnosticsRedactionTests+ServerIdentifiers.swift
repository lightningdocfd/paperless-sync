// SPDX-License-Identifier: GPL-3.0-only
@testable import PaperlessSyncCore
@testable import PaperlessSyncShared
import XCTest

extension DiagnosticsRedactionTests {
    // MARK: - Server identifiers

    func testCertificateFingerprintsAreHashedInFreeText() {
        let pin = String(repeating: "a1b2c3d4", count: 8)
        let got = String(repeating: "0F9E8D7C", count: 8)
        let shown = DiagnosticsRedactor().text("Certificate pinning mismatch: expected \(pin), got \(got) — cancelling.")

        XCTAssertFalse(shown.contains(pin), shown)
        XCTAssertFalse(shown.contains(got), shown)
        XCTAssertTrue(shown.contains("Certificate pinning mismatch"), shown)
    }

    func testKnownNamesAndHostsCannotSplitAFingerprint() {
        let digest = "9f3c001" + String(repeating: "a1b2c3d4", count: 7) + "e"
        let redactor = DiagnosticsRedactor(knownHosts: ["a1b2"], knownNames: ["001", "256", "sha256"])
        let token = DiagnosticsRedactor(salt: Data([1])).text(digest)

        for input in ["expected \(digest), got none", "expected \"\(digest)\""] {
            let shown = redactor.text(input)
            XCTAssertFalse(shown.contains("9f3c"), shown)
            XCTAssertFalse(shown.contains("c3d4"), shown)
            XCTAssertNotNil(shown.range(of: "sha256-[0-9a-f]{6}", options: .regularExpression), shown)
        }
        XCTAssertEqual(DiagnosticsRedactor(knownNames: ["256"], salt: Data([1])).text(digest), token)
    }

    func testNetworkDigestIsSaltedPerExport() throws {
        let harness = try makeHarness()

        let first = try encodedBundle(harness, snapshot: makeSnapshot(networkID: "Office WiFi"))
        let second = try encodedBundle(harness, snapshot: makeSnapshot(networkID: "Office WiFi"))

        XCTAssertNotEqual(first.bundle.runtime.currentNetworkID, second.bundle.runtime.currentNetworkID,
                          "An unsalted digest can be recovered with a dictionary of network names")
    }

    func testCustomHeaderNamesAreNotExported() throws {
        let harness = try makeHarness()
        defer {
            harness.connectionSettings.primaryHeaders = [:]
            harness.connectionSettings.secondaryHeaders = [:]
        }
        harness.connectionSettings.primaryHeaders = ["X-Acmecorp-Gate": "value"]
        harness.connectionSettings.secondaryHeaders = ["X-Initech-Key": "value"]

        let result = try encodedBundle(harness, snapshot: makeSnapshot())

        XCTAssertFalse(result.json.lowercased().contains("acmecorp"), result.json)
        XCTAssertFalse(result.json.lowercased().contains("initech"), result.json)
        XCTAssertEqual(result.bundle.config.primaryHeaderKeys.count, 1)
        XCTAssertEqual(result.bundle.config.secondaryHeaderKeys.count, 1)
    }

    func testMaskedNetworkIDIsStableAndDistinguishesNetworks() {
        let redactor = DiagnosticsRedactor()
        func masked(_ id: String?) -> String? { DiagnosticsExporter.maskedNetworkID(id, redactor: redactor) }

        XCTAssertEqual(masked("Office WiFi"), masked("Office WiFi"), "Digest must be stable within one report")
        XCTAssertNotEqual(masked("Office WiFi"), masked("Cafe WiFi"), "Different networks must stay distinguishable")
        XCTAssertNil(masked(nil))
        XCTAssertNil(masked(""))
        XCTAssertEqual(masked("Ethernet"), "Ethernet", "Fixed placeholder is not user data")
    }
}
