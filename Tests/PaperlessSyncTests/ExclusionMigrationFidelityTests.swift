// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing

@testable import PaperlessSyncCore

/// Migrated and decoded rules must keep excluding what the old flat pattern list excluded.
struct ExclusionMigrationFidelityTests {
    private static let root = "/Users/Test_User/Scans"

    private static func excluded(_ path: String, legacy: [String]) -> Bool {
        let rules = ExclusionRulesMigration.migrate(legacyPatterns: legacy)
        return ExclusionEvaluator(rules: rules, watchRoots: [root]).shouldExclude(path: path)
    }

    @Test func leadingStarGlobStillExcludesMatchingFolders() {
        let rules = ExclusionRulesMigration.migrate(legacyPatterns: ["*backup*"])
        #expect(rules.customRules.first?.needsReview == true)
        #expect(Self.excluded("/Users/Test_User/Scans/backups/x.pdf", legacy: ["*backup*"]))
        #expect(Self.excluded("/Users/Test_User/Scans/my_backup.pdf", legacy: ["*backup*"]))
        #expect(!Self.excluded("/Users/Test_User/Scans/report.pdf", legacy: ["*backup*"]))
    }

    @Test(arguments: [("*.bak", "bak"), ("*.tar.gz", "tar.gz"), ("*.BAK", "bak")])
    func starDotExtensionBecomesExtensionRule(pattern: String, ext: String) {
        let rule = ExclusionRulesMigration.migrate(legacyPatterns: [pattern]).customRules.first
        #expect(rule?.kind == .fileExtension)
        #expect(rule?.value == ext)
        #expect(rule?.needsReview == false)
    }

    @Test func anchoredGlobStaysFilenameOnly() {
        let rule = ExclusionRulesMigration.migrate(legacyPatterns: ["temp_*"]).customRules.first
        #expect(rule?.kind == .filenamePattern)
        #expect(rule?.value == "temp_*")
        #expect(rule?.needsReview == false)
    }

    /// "Other Types" is left out because skipping every unknown extension is what it is for.
    @Test(arguments: ["song.part", "pkg.tgz"])
    func categoriesDoNotExcludeMoreThanTheOldPresets(_ name: String) {
        let rules = ExclusionRules(categories: Set(ExclusionCategory.allCases).subtracting([.otherTypes]))
        #expect(!ExclusionEvaluator(rules: rules, watchRoots: [Self.root]).shouldExclude(path: "\(Self.root)/\(name)"))
    }

    @Test(arguments: ["СЧЕТ1.pdf", "счет1.pdf"])
    func nonASCIIPatternsMatchCaseInsensitively(_ name: String) {
        #expect(Self.excluded("\(Self.root)/\(name)", legacy: ["СЧЕТ*"]))
    }

    @Test func decodingDropsUnknownCategoriesAndKinds() throws {
        let json = """
        {"categories":["archives","fromTheFuture"],
         "customRules":[{"id":"\(UUID().uuidString)","kind":"fileExtension","value":"bak","needsReview":false},
                        {"id":"\(UUID().uuidString)","kind":"regex","value":"x","needsReview":false}]}
        """
        let rules = try JSONDecoder().decode(ExclusionRules.self, from: Data(json.utf8))
        #expect(rules.categories == [.archives, .audioVideo, .email])
        #expect(rules.customRules.map(\.value) == ["bak"])
    }

    @Test func matchingKeyIgnoresIdsAndReviewFlags() {
        let a = ExclusionRules(customRules: [CustomExclusionRule(kind: .nameContains, value: "Draft", needsReview: true)])
        let b = ExclusionRules(customRules: [CustomExclusionRule(kind: .nameContains, value: "draft")])
        #expect(a != b)
        #expect(a.matchingKey == b.matchingKey)
    }

    @MainActor @Test func unreadableStoredRulesAreNotOverwritten() throws {
        let suite = TestDefaults.suiteName("exclusion-fidelity")
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Data("not json".utf8), forKey: "exclusionRules")
        defaults.set(["*.bak"], forKey: "excludePatterns")
        let loaded = SyncSettings.loadExclusionRules(from: defaults)
        #expect(loaded.needsWrite == false)
        #expect(loaded.rules.customRules.first?.value == "bak")
    }

    @Test(arguments: ["*.pdf.", ".pdf."])
    func trailingDotDoesNotWidenIntoAnExtension(_ legacy: String) {
        #expect(!Self.excluded("\(Self.root)/report.pdf", legacy: [legacy]))
        #expect(Self.excluded("\(Self.root)/x.pdf.", legacy: [legacy]))
    }

    @Test(arguments: ["/tmp", "Archive/", "/Users/Test_User/Inbox/tmp"])
    func narrowedPathRulesAreFlaggedForReview(_ legacy: String) {
        #expect(ExclusionRulesMigration.migrate(legacyPatterns: [legacy]).customRules.first?.needsReview == true)
    }

    @Test func ruleMissingIdAndReviewFlagStillDecodes() throws {
        let json = #"{"categories":[],"customRules":[{"kind":"folderName","value":"x"}]}"#
        let rules = try JSONDecoder().decode(ExclusionRules.self, from: Data(json.utf8))
        #expect(rules.customRules.map(\.value) == ["x"])
        #expect(rules.customRules.first?.needsReview == false)
    }

    @Test(arguments: ["pdf.", "a/b", "p*", "two words"])
    func invalidExtensionsAreRejected(_ value: String) {
        #expect(CustomExclusionKind.fileExtension.validationError(for: value) != nil)
    }

    @MainActor @Test func editingARuleIntoADuplicateLeavesOneCopy() {
        let draft = ExclusionDraft(ExclusionRules(customRules: [
            CustomExclusionRule(kind: .folderName, value: "a"), CustomExclusionRule(kind: .folderName, value: "b")
        ]))
        var edited = draft.exclusionRules.customRules[1]
        edited.value = "A"
        draft.updateCustomRule(edited)
        #expect(draft.exclusionRules.customRules.map(\.value) == ["a"])
    }

    @MainActor @Test func scanComparesAgainstADraftEditedWhileScanning() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("scan-draft-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("x".utf8).write(to: dir.appendingPathComponent("photo.jpg"))
        let model = ExclusionTestModel(roots: [dir.path], current: ExclusionRules())
        model.scan(draft: ExclusionRules())
        model.draftChanged(ExclusionRules(categories: [.images]))
        for _ in 0..<200 where model.phase != .done { try await Task.sleep(for: .milliseconds(25)) }
        #expect(model.comparison?.newlyExcluded.count == 1)
    }
}
