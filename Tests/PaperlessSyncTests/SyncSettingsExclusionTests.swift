// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import XCTest

@testable import PaperlessSync

@MainActor
final class SyncSettingsExclusionTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "com.paperlesssync.macos.tests.exclusions.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        try await super.tearDown()
    }

    private func makeSettings() -> SyncSettings {
        SyncSettings(permissionManager: PermissionManager(), defaults: defaults)
    }

    private func storedRules() throws -> ExclusionRules? {
        guard let data = defaults.data(forKey: SyncSettings.Keys.exclusionRules) else { return nil }
        return try JSONDecoder().decode(ExclusionRules.self, from: data)
    }

    func testFreshInstallGetsDefaultRulesAndWritesThemOnce() throws {
        let settings = makeSettings()
        XCTAssertEqual(settings.exclusionRules, ExclusionRules.defaultRules)
        XCTAssertEqual(try storedRules(), ExclusionRules.defaultRules)
    }

    func testLegacyPatternsMigrateAndLegacyKeyIsLeftUntouched() throws {
        let legacy = ["*.bak", "Draft", ".DS_Store"]
        defaults.set(legacy, forKey: SyncSettings.Keys.excludePatterns)

        let settings = makeSettings()

        XCTAssertEqual(settings.exclusionRules.customRules.map(\.value), ["bak", "Draft"])
        XCTAssertEqual(try storedRules(), settings.exclusionRules)
        XCTAssertEqual(defaults.stringArray(forKey: SyncSettings.Keys.excludePatterns), legacy)

        settings.setCategory(.images, enabled: true)
        XCTAssertEqual(defaults.stringArray(forKey: SyncSettings.Keys.excludePatterns), legacy)
    }

    func testStoredRulesWinOverLegacyPatterns() throws {
        defaults.set(["Draft"], forKey: SyncSettings.Keys.excludePatterns)
        let stored = ExclusionRules(categories: [.images], customRules: [CustomExclusionRule(kind: .folderName, value: "x")])
        defaults.set(try JSONEncoder().encode(stored), forKey: SyncSettings.Keys.exclusionRules)

        XCTAssertEqual(makeSettings().exclusionRules, stored)
    }

    func testUndecodableStoredRulesFallBackToLegacyWithoutOverwriting() throws {
        let unreadable = Data("not json".utf8)
        defaults.set(unreadable, forKey: SyncSettings.Keys.exclusionRules)
        defaults.set(["Draft"], forKey: SyncSettings.Keys.excludePatterns)

        let settings = makeSettings()

        XCTAssertEqual(settings.exclusionRules.customRules.map(\.value), ["Draft"])
        XCTAssertEqual(defaults.data(forKey: SyncSettings.Keys.exclusionRules), unreadable)
    }

    func testRoundTripPersistsEveryMutation() throws {
        let settings = makeSettings()
        settings.setCategory(.archives, enabled: true)
        let rule = CustomExclusionRule(kind: .specificFolder, value: "/Users/Test_User/Private", needsReview: true)
        XCTAssertTrue(settings.addCustomRule(rule))

        let reloaded = makeSettings()
        XCTAssertEqual(reloaded.exclusionRules, settings.exclusionRules)
        XCTAssertTrue(reloaded.exclusionRules.categories.contains(.archives))

        settings.setCategory(.archives, enabled: false)
        XCTAssertFalse(makeSettings().exclusionRules.categories.contains(.archives))
    }

    func testAddCustomRuleTrimsRejectsEmptyAndDedupes() {
        let settings = makeSettings()
        XCTAssertFalse(settings.addCustomRule(CustomExclusionRule(kind: .nameContains, value: "   ")))
        XCTAssertTrue(settings.addCustomRule(CustomExclusionRule(kind: .nameContains, value: "  Draft ")))
        XCTAssertFalse(settings.addCustomRule(CustomExclusionRule(kind: .nameContains, value: "DRAFT")))
        XCTAssertTrue(settings.addCustomRule(CustomExclusionRule(kind: .folderName, value: "draft")))
        XCTAssertEqual(settings.exclusionRules.customRules.map(\.value), ["Draft", "draft"])
    }

    func testRemoveUpdateAndConfirmReview() throws {
        let settings = makeSettings()
        let rule = CustomExclusionRule(kind: .nameContains, value: "tmp", needsReview: true)
        settings.addCustomRule(rule)
        settings.addCustomRule(CustomExclusionRule(kind: .fileExtension, value: "bak"))

        settings.confirmReview(id: rule.id)
        XCTAssertEqual(settings.exclusionRules.customRules.first?.needsReview, false)

        var edited = rule
        edited.kind = .folderName
        edited.value = " cache "
        settings.updateCustomRule(edited)
        XCTAssertEqual(settings.exclusionRules.customRules.first?.kind, .folderName)
        XCTAssertEqual(settings.exclusionRules.customRules.first?.value, "cache")

        edited.value = " "
        settings.updateCustomRule(edited)
        XCTAssertEqual(settings.exclusionRules.customRules.first?.value, "cache")

        settings.removeCustomRule(id: rule.id)
        XCTAssertEqual(settings.exclusionRules.customRules.map(\.value), ["bak"])
        XCTAssertEqual(makeSettings().exclusionRules.customRules.map(\.value), ["bak"])
    }

    func testReplaceExclusionRulesPersists() {
        let settings = makeSettings()
        let replacement = ExclusionRules(categories: [.audioVideo])
        settings.replaceExclusionRules(replacement)
        XCTAssertEqual(makeSettings().exclusionRules, replacement)
    }
}
