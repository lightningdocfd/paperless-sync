// SPDX-License-Identifier: GPL-3.0-only
import Testing

@testable import PaperlessSyncCore

@Suite struct ExclusionRuleInputTests {
    @Test(arguments: [(".bak", "bak"), ("*.tar.gz", "tar.gz"), ("  ..zip ", "zip")])
    func extensionLosesLeadingDot(input: String, expected: String) {
        #expect(CustomExclusionKind.fileExtension.normalized(input) == expected)
    }

    @Test func validationRejectsBadValuesPerKind() {
        #expect(CustomExclusionKind.fileExtension.validationError(for: " . ") != nil)
        #expect(CustomExclusionKind.folderName.validationError(for: "a/b") != nil)
        #expect(CustomExclusionKind.specificFolder.validationError(for: "relative") != nil)
        #expect(CustomExclusionKind.specificFolder.validationError(for: "/tmp") == nil)
        #expect(CustomExclusionKind.filenamePattern.validationError(for: String(repeating: "*", count: 40)) != nil)
        #expect(CustomExclusionKind.nameContains.validationError(for: "Draft") == nil)
    }

    @MainActor @Test func draftRejectsDuplicatesAndClearsReview() {
        let draft = ExclusionDraft(.init())
        let rule = CustomExclusionRule(kind: .folderName, value: "Build", needsReview: true)
        #expect(draft.addCustomRule(rule))
        #expect(!draft.addCustomRule(CustomExclusionRule(kind: .folderName, value: "build")))
        draft.confirmReview(id: rule.id)
        #expect(draft.exclusionRules.customRules.first?.needsReview == false)
    }
}
