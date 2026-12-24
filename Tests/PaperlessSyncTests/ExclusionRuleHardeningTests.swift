// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing

@testable import PaperlessSyncCore

@Suite struct ExclusionRuleHardeningTests {
    private func evaluator(_ kind: CustomExclusionKind, _ value: String) -> ExclusionEvaluator {
        ExclusionEvaluator(rules: ExclusionRules(customRules: [CustomExclusionRule(kind: kind, value: value)]), watchRoots: [])
    }

    @Test func manySeparatedWildcardsAreRejected() {
        let pattern = String(repeating: "a*", count: 30) + "b"
        #expect(ExclusionEvaluator.editorValidationError(forPattern: pattern) != nil)
        #expect(CustomExclusionKind.filenamePattern.validationError(for: pattern) != nil)
    }

    @Test func realisticWildcardCountsAreAccepted() {
        #expect(ExclusionEvaluator.validationError(forPattern: "*/drafts/*/**/*.pdf") == nil)
        #expect(ExclusionEvaluator.validationError(forPattern: String(repeating: "a*", count: 16)) == nil)
    }

    @Test func storedPatternWithManyWildcardsStillExcludes() {
        let pattern = String(repeating: "a*", count: 20) + ".txt"
        let eval = evaluator(.filenamePattern, pattern)
        let name = String(repeating: "ab", count: 30) + ".txt"
        #expect(eval.shouldExclude(path: "/w/\(name)"))
    }

    @Test func pathologicalPatternFinishesQuickly() {
        let pattern = String(repeating: "a*", count: 30) + "b"
        let filename = String(repeating: "a", count: 200) + ".txt"
        let eval = evaluator(.filenamePattern, pattern)
        let start = Date()
        #expect(!eval.shouldExclude(path: "/w/\(filename)"))
        #expect(Date().timeIntervalSince(start) < 5)
    }

    @Test func tildeSpecificFolderExpandsToHome() {
        let home = NSHomeDirectory()
        let eval = evaluator(.specificFolder, "~/Scans")
        #expect(eval.shouldExclude(path: "\(home)/Scans/a.pdf"))
        #expect(!eval.shouldExclude(path: "\(home)/Other/a.pdf"))
    }

    @Test func starDotExtensionMatchesLikeBareExtension() {
        let eval = evaluator(.fileExtension, "*.pdf")
        #expect(eval.shouldExclude(path: "/w/a.pdf"))
        #expect(!eval.shouldExclude(path: "/w/a.txt"))
    }

    @Test func folderNameWithSlashIsNotStored() {
        let eval = evaluator(.folderName, "a/b")
        #expect(!eval.shouldExclude(path: "/w/a/b/file.txt"))
    }
}
