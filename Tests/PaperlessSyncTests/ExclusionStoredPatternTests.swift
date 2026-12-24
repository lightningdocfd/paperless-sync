// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
import Testing

struct ExclusionStoredPatternTests {
    private static let root = "/Users/Test_User/Scans"

    private func excluded(_ pattern: String, _ path: String) -> Bool {
        let rules = ExclusionRules(customRules: [CustomExclusionRule(kind: .filenamePattern, value: pattern)])
        return ExclusionEvaluator(rules: rules, watchRoots: [Self.root]).shouldExclude(path: path)
    }

    @Test func longRunOfStarsStillExcludes() {
        let pattern = String(repeating: "*", count: 12) + ".bak"
        #expect(excluded(pattern, "\(Self.root)/old.bak"))
        #expect(!excluded(pattern, "\(Self.root)/old.pdf"))
    }

    @Test func patternWithTooManyStarsIsNotUsed() {
        let pattern = (0..<70).map { _ in "a*" }.joined() + ".bak"
        let name = String(repeating: "a", count: 70) + ".bak"
        #expect(!excluded(pattern, "\(Self.root)/\(name)"))
    }
}
