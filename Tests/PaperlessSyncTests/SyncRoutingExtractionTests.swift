// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
import Testing

/// Tests for `SyncRouting`'s path-derived metadata extraction: folder/tag names and
/// correspondent mappings. Split out of `SyncEngineTests` — these exercise pure static
/// methods and need none of that suite's engine fixtures.
struct SyncRoutingExtractionTests {

    @Test func extractTagsRootFile() {
        let tags: [String] = SyncRouting.extractTags(
            for: "/Users/Test_User/Documents/file.pdf",
            watchPaths: ["/Users/Test_User/Documents"],
            exclusions: .containing("tmp")
        )
        #expect(tags == ["Documents"])
    }

    @Test func extractTagsNestedFile() {
        let tags: [String] = SyncRouting.extractTags(
            for: "/Users/Test_User/Documents/Financial/2023/report.pdf",
            watchPaths: ["/Users/Test_User/Documents"],
            exclusions: .none
        )
        #expect(tags == ["Documents", "Financial", "2023"])
    }

    @Test func extractTagsExcludedFolder() {
        let tags: [String] = SyncRouting.extractTags(
            for: "/Users/Test_User/Documents/tmp/junk.pdf",
            watchPaths: ["/Users/Test_User/Documents"],
            exclusions: .containing("tmp")
        )
        #expect(tags == ["Documents"])
    }

    @Test func extractTagsDeepNesting() {
        let tags: [String] = SyncRouting.extractTags(
            for: "/Users/Test_User/Photos/Vacation/2024/Summer/Beach.jpg",
            watchPaths: ["/Users/Test_User/Photos"],
            exclusions: .none
        )
        #expect(tags == ["Photos", "Vacation", "2024", "Summer"])
    }

    @Test func extractTagsNoFalsePrefixMatch() {
        let tags: [String] = SyncRouting.extractTags(
            for: "/Users/Test_User/DocumentsExtra/foo.pdf",
            watchPaths: ["/Users/Test_User/Documents"],
            exclusions: .none
        )
        #expect(tags == [], "Should not match watch root that is only a prefix of the directory name")
    }

    @Test func extractTagsNoMatchReturnsEmpty() {
        let tags: [String] = SyncRouting.extractTags(
            for: "/completely/different/path/file.pdf",
            watchPaths: ["/Users/Test_User/Documents"],
            exclusions: .none
        )
        #expect(tags == [])
    }

    @Test func extractTagsTrailingSlashInWatchPath() {
        let tags: [String] = SyncRouting.extractTags(
            for: "/Users/Test_User/Documents/file.pdf",
            watchPaths: ["/Users/Test_User/Documents/"],
            exclusions: .none
        )
        #expect(tags == ["Documents"])
    }

    @Test func extractTagsMostSpecificRootWins() {
        let tags: [String] = SyncRouting.extractTags(
            for: "/Users/Test_User/Documents/Financial/report.pdf",
            watchPaths: ["/Users/Test_User", "/Users/Test_User/Documents"],
            exclusions: .none
        )
        #expect(tags == ["Documents", "Financial"])
    }

    @Test func extractTagsMultipleExcludedFolders() {
        let tags: [String] = SyncRouting.extractTags(
            for: "/Users/Test_User/Documents/cache/tmp/file.pdf",
            watchPaths: ["/Users/Test_User/Documents"],
            exclusions: .containing("tmp", "cache")
        )
        #expect(tags == ["Documents"])
    }

    @Test func extractTagsEmptyExcludePatterns() {
        let tags: [String] = SyncRouting.extractTags(
            for: "/Users/Test_User/Documents/tmp/.hidden/file.pdf",
            watchPaths: ["/Users/Test_User/Documents"],
            exclusions: .none
        )
        #expect(tags == ["Documents", "tmp", ".hidden"])
    }

    @Test func extractTagsDeduplicates() {
        // If root folder name appears in intermediate path, should deduplicate
        let tags: [String] = SyncRouting.extractTags(
            for: "/Users/Test_User/Photos/Photos/file.jpg",
            watchPaths: ["/Users/Test_User/Photos"],
            exclusions: .none
        )
        #expect(tags == ["Photos"], "Should deduplicate 'Photos'")
    }

    // MARK: - Phase 7: Correspondent Extraction

    @Test func extractCorrespondentWithMapping() {
        let result = SyncRouting.extractCorrespondent(
            for: "/Users/Test_User/Financial/report.pdf",
            watchPaths: ["/Users/Test_User/Financial"],
            mappings: ["Financial": "AccountantCo"]
        )
        #expect(result == "AccountantCo")
    }

    @Test func extractCorrespondentNoMappingReturnsNil() {
        let result = SyncRouting.extractCorrespondent(
            for: "/Users/Test_User/Medical/labs.pdf",
            watchPaths: ["/Users/Test_User/Medical"],
            mappings: [:]
        )
        #expect(result == nil, "Unmapped folder should not assign a correspondent")
    }

    @Test func extractCorrespondentNoMatch() {
        let result = SyncRouting.extractCorrespondent(
            for: "/completely/different/path/file.pdf",
            watchPaths: ["/Users/Test_User/Documents"],
            mappings: [:]
        )
        #expect(result == nil, "Should return nil when no watch path matches")
    }

    @Test func extractCorrespondentMostSpecificRootWins() {
        let result = SyncRouting.extractCorrespondent(
            for: "/Users/Test_User/Documents/Financial/report.pdf",
            watchPaths: ["/Users/Test_User", "/Users/Test_User/Documents"],
            mappings: ["Documents": "General", "test": "TestCorr"]
        )
        #expect(result == "General", "Most specific watch root wins")
    }

    @Test func extractCorrespondentEmptyMappingReturnsNil() {
        let result = SyncRouting.extractCorrespondent(
            for: "/Users/Test_User/Invoices/jan.pdf",
            watchPaths: ["/Users/Test_User/Invoices"],
            mappings: ["Invoices": ""]  // Empty mapping value
        )
        #expect(result == nil, "Empty mapping value should not assign a correspondent")
    }

    @Test func extractCorrespondentTrailingSlash() {
        let result = SyncRouting.extractCorrespondent(
            for: "/Users/Test_User/Legal/contract.pdf",
            watchPaths: ["/Users/Test_User/Legal/"],
            mappings: ["Legal": "LawFirm LLC"]
        )
        #expect(result == "LawFirm LLC")
    }

    /// Case-insensitive root mapping: "scans" configured in Settings must match a watch root
    /// folder actually named "Scans" on disk.
    @Test func extractCorrespondentRootMappingIsCaseInsensitive() {
        let result = SyncRouting.extractCorrespondent(
            for: "/Users/Test_User/Scans/receipt.pdf",
            watchPaths: ["/Users/Test_User/Scans"],
            mappings: ["scans": "ScanCo"]
        )
        #expect(result == "ScanCo")
    }

    @Test func extractCorrespondentRootMappingExactCasePreferredOverCaseInsensitive() {
        let result = SyncRouting.extractCorrespondent(
            for: "/Users/Test_User/Scans/receipt.pdf",
            watchPaths: ["/Users/Test_User/Scans"],
            mappings: ["Scans": "ExactMatch", "scans": "CaseInsensitiveMatch"]
        )
        #expect(result == "ExactMatch", "An exact-case key must win over a case-insensitive one")
    }

    // MARK: - Folder-tag rule scoping (decide)

    /// A folder-tag rule keyed on an ancestor *outside* the watch root (e.g. the parent of
    /// "Downloads/Scans") must not fire just because that ancestor happens to appear somewhere
    /// in the absolute path.
    @Test func decideFolderTagRuleKeyedOnAncestorOutsideWatchRootDoesNotFire() {
        let decision = SyncRouting.decide(
            filePath: "/Users/Test_User/Downloads/Scans/receipt.pdf",
            watchPaths: ["/Users/Test_User/Downloads/Scans"],
            exclusions: .none,
            applyFolderTags: false,
            rootCorrespondentMappings: [:],
            folderTagRules: ["Downloads": "unwanted"],
            filenameTagRules: [:],
            filenameCorrespondentRules: [:],
            documentTypeRules: [:]
        )
        #expect(decision.tags == [], "A rule keyed on an ancestor of the watch root must not fire")
    }

    @Test func decideFolderTagRuleKeyedOnRootFolderNameFires() {
        let decision = SyncRouting.decide(
            filePath: "/Users/Test_User/Downloads/Scans/receipt.pdf",
            watchPaths: ["/Users/Test_User/Downloads/Scans"],
            exclusions: .none,
            applyFolderTags: false,
            rootCorrespondentMappings: [:],
            folderTagRules: ["scans": "verified"],
            filenameTagRules: [:],
            filenameCorrespondentRules: [:],
            documentTypeRules: [:]
        )
        #expect(decision.tags == ["verified"], "A rule keyed on the watch root's own folder name must fire")
    }

    @Test func decideFolderTagRuleKeyedOnIntermediateFolderFires() {
        let decision = SyncRouting.decide(
            filePath: "/Users/Test_User/Downloads/Scans/2026/receipt.pdf",
            watchPaths: ["/Users/Test_User/Downloads/Scans"],
            exclusions: .none,
            applyFolderTags: false,
            rootCorrespondentMappings: [:],
            folderTagRules: ["2026": "yearly"],
            filenameTagRules: [:],
            filenameCorrespondentRules: [:],
            documentTypeRules: [:]
        )
        #expect(decision.tags == ["yearly"], "A rule keyed on an intermediate folder must fire")
    }

    @Test func decideFolderTagRuleKeyedOnHomeFolderNameDoesNotFire() {
        let decision = SyncRouting.decide(
            filePath: "/Users/Test_User/Downloads/Scans/receipt.pdf",
            watchPaths: ["/Users/Test_User/Downloads/Scans"],
            exclusions: .none,
            applyFolderTags: false,
            rootCorrespondentMappings: [:],
            folderTagRules: ["test": "unwanted", "Users": "unwanted"],
            filenameTagRules: [:],
            filenameCorrespondentRules: [:],
            documentTypeRules: [:]
        )
        #expect(decision.tags == [], "Rules keyed on the home folder or an ancestor like /Users must not fire")
    }

    // MARK: - folderComponents fallback

    @Test func folderComponentsIsEmptyWhenNoWatchRootMatches() {
        let components = SyncRouting.folderComponents(
            for: "/completely/different/path/file.pdf",
            watchPaths: ["/Users/Test_User/Documents"]
        )
        #expect(components.isEmpty, "With no matching watch root, no folder-tag rule may fire")
    }

    /// A queue row whose watch path was since removed must not pick up a folder-tag rule that
    /// happens to be keyed on its parent folder name.
    @Test func decideAppliesNoFolderTagRulesToFileOutsideEveryWatchRoot() {
        let decision = SyncRouting.decide(
            filePath: "/completely/different/Scans/file.pdf",
            watchPaths: ["/Users/Test_User/Documents"],
            exclusions: .none,
            applyFolderTags: true,
            rootCorrespondentMappings: [:],
            folderTagRules: ["Scans": "scanned"],
            filenameTagRules: [:],
            filenameCorrespondentRules: [:],
            documentTypeRules: [:]
        )
        #expect(decision.tags.isEmpty)
    }

    // MARK: - Specific-first pattern matching (firstMatch via filename correspondent rules)

    /// `abc*` is more specific than `a*` and both match "abc_invoice.pdf" — the longer pattern
    /// must win regardless of alphabetical sort order.
    @Test func decideMostSpecificFilenamePatternWins() {
        let decision = SyncRouting.decide(
            filePath: "/Users/Test_User/Documents/abc_invoice.pdf",
            watchPaths: ["/Users/Test_User/Documents"],
            exclusions: .none,
            applyFolderTags: false,
            rootCorrespondentMappings: [:],
            folderTagRules: [:],
            filenameTagRules: [:],
            filenameCorrespondentRules: ["a*": "General", "abc*": "AbcCorp"],
            documentTypeRules: [:]
        )
        #expect(decision.correspondent == "AbcCorp", "The longer, more specific pattern must win over a shorter one")
    }
}
