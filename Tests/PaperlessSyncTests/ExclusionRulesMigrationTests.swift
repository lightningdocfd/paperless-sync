// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing

@testable import PaperlessSyncCore

struct ExclusionRulesMigrationTests {
    @Test func nilMigratesToDefaults() {
        #expect(ExclusionRulesMigration.migrate(legacyPatterns: nil) == ExclusionRules.defaultRules)
    }

    @Test func legacyDefaultListMigratesToDefaults() {
        let rules = ExclusionRulesMigration.migrate(legacyPatterns: [".DS_Store", "tmp"])
        #expect(rules == ExclusionRules.defaultRules)
    }

    @Test func emptyListMigratesToNothing() {
        let rules = ExclusionRulesMigration.migrate(legacyPatterns: [])
        #expect(rules.categories.isEmpty && rules.customRules.isEmpty)
    }

    @Test(arguments: ExclusionCategory.allCases.filter { !$0.legacyPresetPatterns.isEmpty })
    func fullPresetSetBecomesTheCategory(_ category: ExclusionCategory) {
        let rules = ExclusionRulesMigration.migrate(legacyPatterns: category.legacyPresetPatterns)
        #expect(rules.categories == [category])
        #expect(rules.customRules.isEmpty)
    }

    @Test func partialPresetSetStaysCustom() {
        let rules = ExclusionRulesMigration.migrate(legacyPatterns: ["*.zip", "*.tar"])
        #expect(rules.categories.isEmpty)
        #expect(rules.customRules.map(\.kind) == [.fileExtension, .fileExtension])
    }

    @Test func presetPlusExtraKeepsOnlyTheExtraAsCustom() {
        let rules = ExclusionRulesMigration.migrate(legacyPatterns: ExclusionCategory.archives.legacyPresetPatterns + [".bak"])
        #expect(rules.categories == [.archives])
        #expect(rules.customRules.map(\.value) == ["bak"])
    }

    @Test(arguments: [".DS_Store", "._*", ".localized", ".ds_store", ".*", ".*/"])
    func patternsCoveredByAlwaysSkippedAreDropped(_ pattern: String) {
        #expect(ExclusionRulesMigration.migrate(legacyPatterns: [pattern, "foo"]).customRules.map(\.value) == ["foo"])
    }

    struct ConversionCase: Sendable, CustomTestStringConvertible {
        let legacy: String
        let kind: CustomExclusionKind
        let value: String
        let needsReview: Bool
        var testDescription: String { legacy }
    }

    static let conversions: [ConversionCase] = [
        .init(legacy: ".bak", kind: .fileExtension, value: "bak", needsReview: false),
        .init(legacy: ".TAR.GZ", kind: .fileExtension, value: "tar.gz", needsReview: false),
        .init(legacy: "*.bak", kind: .fileExtension, value: "bak", needsReview: false),
        .init(legacy: "temp_?", kind: .filenamePattern, value: "temp_?", needsReview: false),
        .init(legacy: "img[0-9]", kind: .filenamePattern, value: "img[0-9]", needsReview: false),
        .init(legacy: "docs/*.txt", kind: .filenamePattern, value: "docs/*.txt", needsReview: true),
        .init(legacy: "node_modules/", kind: .folderName, value: "node_modules", needsReview: true),
        .init(legacy: "/Drafts/", kind: .folderName, value: "Drafts", needsReview: true),
        .init(legacy: "/Users/Test_User/Private", kind: .specificFolder, value: "/Users/Test_User/Private", needsReview: true),
        .init(legacy: "/Volumes/NAS/Scans/", kind: .specificFolder, value: "/Volumes/NAS/Scans", needsReview: true),
        .init(legacy: "Personal/Secret", kind: .filenamePattern, value: "**Personal/Secret**", needsReview: true),
        .init(legacy: "node_modules", kind: .folderName, value: "node_modules", needsReview: true),
        .init(legacy: "Build", kind: .folderName, value: "Build", needsReview: true),
        .init(legacy: ".git", kind: .folderName, value: ".git", needsReview: true),
        .init(legacy: "Draft", kind: .nameContains, value: "Draft", needsReview: true),
        .init(legacy: "  spaced  ", kind: .nameContains, value: "spaced", needsReview: true)
    ]

    @Test(arguments: conversions)
    func singlePatternConversion(_ testCase: ConversionCase) throws {
        let rules = ExclusionRulesMigration.migrate(legacyPatterns: [testCase.legacy])
        let rule = try #require(rules.customRules.first)
        #expect(rules.customRules.count == 1)
        #expect(rule.kind == testCase.kind)
        #expect(rule.value == testCase.value)
        #expect(rule.needsReview == testCase.needsReview)
    }

    @Test func duplicatesAreDroppedCaseInsensitively() {
        let rules = ExclusionRulesMigration.migrate(legacyPatterns: ["Draft", "draft", ".bak", ".BAK", "*.x", "*.x"])
        #expect(rules.customRules.map(\.value) == ["Draft", "bak", "x"])
    }

    @Test func blankEntriesAreIgnored() {
        #expect(ExclusionRulesMigration.migrate(legacyPatterns: ["", "   ", ".", "/"]).customRules.isEmpty)
    }

    @Test func realisticMixedListKeepsOrderAndFlags() {
        let legacy = ["tmp", "*.zip", "*.tar", "*.gz", "*.rar", "*.7z", "*.bz2", ".DS_Store", "._*",
                      "/Users/Test_User/Taxes", "backup", "*.bak", ".old", "node_modules"]
        let rules = ExclusionRulesMigration.migrate(legacyPatterns: legacy)
        #expect(rules.categories == [.archives])
        let kinds = rules.customRules
        #expect(kinds.map(\.value) == ["tmp", "/Users/Test_User/Taxes", "backup", "bak", "old", "node_modules"])
        #expect(kinds.map(\.kind) == [.nameContains, .specificFolder, .nameContains, .fileExtension, .fileExtension, .folderName])
        #expect(kinds.map(\.needsReview) == [true, true, true, false, false, true])
    }
}
