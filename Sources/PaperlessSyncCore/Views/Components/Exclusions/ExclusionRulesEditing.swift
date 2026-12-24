// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Observation

/// What the exclusion editors need from their backing store: live settings or a draft copy.
@MainActor
protocol ExclusionRulesEditing: AnyObject {
    var exclusionRules: ExclusionRules { get }
    func setCategory(_ category: ExclusionCategory, enabled: Bool)
    @discardableResult func addCustomRule(_ rule: CustomExclusionRule) -> Bool
    func removeCustomRule(id: UUID)
    func updateCustomRule(_ rule: CustomExclusionRule)
    func confirmReview(id: UUID)
}

extension SyncSettings: ExclusionRulesEditing {}

/// An editable copy of the rules that is applied only when the user confirms.
@MainActor
@Observable
final class ExclusionDraft: ExclusionRulesEditing {
    var exclusionRules: ExclusionRules

    init(_ rules: ExclusionRules) { exclusionRules = rules }

    func setCategory(_ category: ExclusionCategory, enabled: Bool) {
        if enabled { exclusionRules.categories.insert(category) } else { exclusionRules.categories.remove(category) }
    }

    @discardableResult
    func addCustomRule(_ rule: CustomExclusionRule) -> Bool {
        var rule = rule
        rule.value = rule.value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rule.value.isEmpty else { return false }
        let duplicate = exclusionRules.customRules.contains {
            $0.kind == rule.kind && $0.value.caseInsensitiveCompare(rule.value) == .orderedSame
        }
        guard !duplicate else { return false }
        exclusionRules.customRules.append(rule)
        return true
    }

    func removeCustomRule(id: UUID) {
        exclusionRules.customRules.removeAll { $0.id == id }
    }

    func updateCustomRule(_ rule: CustomExclusionRule) {
        var rule = rule
        rule.value = rule.value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rule.value.isEmpty,
              let index = exclusionRules.customRules.firstIndex(where: { $0.id == rule.id }) else { return }
        let isDuplicate = exclusionRules.customRules.contains {
            $0.id != rule.id && $0.kind == rule.kind && $0.value.lowercased() == rule.value.lowercased()
        }
        if isDuplicate { exclusionRules.customRules.remove(at: index) } else { exclusionRules.customRules[index] = rule }
    }

    func confirmReview(id: UUID) {
        guard let index = exclusionRules.customRules.firstIndex(where: { $0.id == id }) else { return }
        exclusionRules.customRules[index].needsReview = false
    }
}
