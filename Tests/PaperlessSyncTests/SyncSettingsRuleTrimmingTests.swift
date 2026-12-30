// SPDX-License-Identifier: GPL-3.0-only
@testable import PaperlessSyncCore
import XCTest

/// Tests for the routing-rule setters in `SyncSettings+Rules.swift`. Before this fix, none of the
/// setters trimmed whitespace: a key typed with a trailing space or newline (easy to do when
/// pasting into a Settings text field) silently created a second, never-matching rule alongside
/// the intended one, and a key that trimmed down to empty was stored as a real (but useless) rule.
@MainActor
final class SyncSettingsRuleTrimmingTests: XCTestCase {
    private struct Fixture {
        let settings: SyncSettings
        let defaults: UserDefaults
        let suiteName: String
    }

    private func makeSettings() throws -> Fixture {
        let suiteName = TestDefaults.suiteName("rule-trimming")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let settings = SyncSettings(permissionManager: PermissionManager(), defaults: defaults)
        return Fixture(settings: settings, defaults: defaults, suiteName: suiteName)
    }

    func testSetCorrespondentMappingTrimsKeyAndValue() throws {
        let fixture = try makeSettings()
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }

        fixture.settings.setCorrespondentMapping(folder: "  Scans \n", correspondent: "  ScanCo  ")

        XCTAssertEqual(fixture.settings.correspondentMappings, ["Scans": "ScanCo"])
    }

    func testSetCorrespondentMappingIgnoresEmptyKeyAfterTrimming() throws {
        let fixture = try makeSettings()
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }

        fixture.settings.setCorrespondentMapping(folder: "   ", correspondent: "ScanCo")

        XCTAssertTrue(fixture.settings.correspondentMappings.isEmpty, "A whitespace-only key must not be stored")
    }

}
