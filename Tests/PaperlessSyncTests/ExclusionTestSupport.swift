// SPDX-License-Identifier: GPL-3.0-only
import Foundation

@testable import PaperlessSyncCore

extension ExclusionEvaluator {
    /// An evaluator with no rules and no watch roots (only always-skipped junk is excluded).
    static let none = ExclusionEvaluator(rules: ExclusionRules(), watchRoots: [])

    /// An evaluator whose only rule is one filename pattern.
    static func filenamePattern(_ pattern: String) -> ExclusionEvaluator {
        ExclusionEvaluator(
            rules: ExclusionRules(customRules: [CustomExclusionRule(kind: .filenamePattern, value: pattern)]),
            watchRoots: [])
    }

    /// An evaluator whose only rules are "name contains" for each word.
    static func containing(_ words: String...) -> ExclusionEvaluator {
        ExclusionEvaluator(
            rules: ExclusionRules(customRules: words.map { CustomExclusionRule(kind: .nameContains, value: $0) }),
            watchRoots: [])
    }
}
