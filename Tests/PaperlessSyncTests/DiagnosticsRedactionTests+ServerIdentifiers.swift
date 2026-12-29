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
        let redactor = DiagnosticsRedactor(knownHosts: ["a1b2"], knownNames: ["001", "256", "sha256"], salt: Data([1]))
        let token = DiagnosticsRedactor(salt: Data([1])).text(digest)

        for input in ["expected \(digest), got none", "expected \"\(digest)\""] {
            let shown = redactor.text(input)
            XCTAssertFalse(shown.contains("9f3c"), shown)
            XCTAssertFalse(shown.contains("c3d4"), shown)
            XCTAssertNotNil(shown.range(of: "(sha256|name)-[0-9a-f]{6}", options: .regularExpression), shown)
        }
        XCTAssertEqual(DiagnosticsRedactor(knownNames: ["256"], salt: Data([1])).text(digest), token)
    }

    func testNamesHoldingADigestAreHashedWhole() {
        let digest = String(repeating: "a1b2c3d4", count: 8)
        let stem = "Divorce_\(digest)_Smith"
        let redactor = DiagnosticsRedactor(knownNames: ["\(stem).pdf", stem])

        for input in ["Could not move \(stem).pdf today", "Could not move \(stem) today", "Could not move \"\(stem)\"",
                      "Could not move '\(stem).pdf'", "Could not move /Users/x/Scans/\(stem).pdf"] {
            let shown = redactor.text(input)
            XCTAssertFalse(shown.contains("Divorce"), shown)
            XCTAssertFalse(shown.contains("Smith"), shown)
            XCTAssertFalse(shown.contains("a1b2"), shown)
        }
    }

    func testNamesThatLookLikeADigestTokenAreStillHashed() {
        let redactor = DiagnosticsRedactor(knownNames: ["sha256-1a2b3c.pdf"])

        for input in ["Could not move sha256-1a2b3c.pdf now", "\"sha256-1a2b3c\"", "\"sha256-1a2b3c.Smith\""] {
            let shown = redactor.text(input)
            XCTAssertFalse(shown.contains("1a2b3c"), shown)
            XCTAssertFalse(shown.contains("Smith"), shown)
        }
    }

    func testADigestRightAfterAKnownNameOrHostIsStillHashed() {
        let digest = "9f3c001" + String(repeating: "a1b2c3d4", count: 7) + "e"
        let redactor = DiagnosticsRedactor(knownHosts: ["nas", "a1b2"], knownNames: ["Smith", "001"], salt: Data([1]))

        for input in ["Smith\(digest)", "xSmith\(digest)", "nas\(digest)"] {
            let shown = redactor.text(input)
            XCTAssertFalse(shown.contains("9f3c"), shown)
            XCTAssertFalse(shown.contains("c3d4"), shown)
        }
    }

    func testADigestIsStillHashedWhenALaterRuleRewritesTheTokenBeforeIt() {
        let digest = "9f3c001" + String(repeating: "a1b2c3d4", count: 7) + "e"
        let cases = [
            (DiagnosticsRedactor(knownHosts: ["nas", "a1b2"], knownNames: ["host"], salt: Data([1])), "nas\(digest)"),
            (DiagnosticsRedactor(knownHosts: ["nas", "a1b2"], knownNames: ["host"], salt: Data([1])), "xnas\(digest)"),
            (DiagnosticsRedactor(knownHosts: ["cafe", "host"], salt: Data([1])), "cafe\(digest)")
        ]

        for (redactor, input) in cases {
            let shown = redactor.text(input)
            XCTAssertFalse(shown.contains("9f3c"), shown)
            XCTAssertFalse(shown.contains("c3d4"), shown)
        }
    }

    func testANameRunningIntoADigestDoesNotShieldTheNamesInsideIt() {
        let digest = "9f3c001" + String(repeating: "a1b2c3d4", count: 7) + "e"
        let redactor = DiagnosticsRedactor(knownHosts: ["a1b2"], knownNames: ["invoice 9f", "001"], salt: Data([1]))

        let shown = redactor.text("Could not move invoice \(digest) now")

        XCTAssertFalse(shown.contains("001"), shown)
        XCTAssertFalse(shown.contains("a1b2"), shown)
    }

    func testPathHoldingADigestGetsTheSameTokenAsItsFilePath() {
        let path = "/Users/x/Scans/scan_\(String(repeating: "a1b2c3d4", count: 8)).pdf"
        let redactor = DiagnosticsRedactor()

        XCTAssertEqual(redactor.text("Could not move \(path)"), "Could not move \(redactor.filePath(path))")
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
