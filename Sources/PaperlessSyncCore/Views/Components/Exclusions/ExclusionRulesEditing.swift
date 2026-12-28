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

/// An editable copy of the rules that is applied only when the user confirms. `SyncSettings` owns the one the
/// What to Upload pane edits, so changes that are not applied yet survive leaving the pane.
@MainActor
@Observable
final class ExclusionDraft: ExclusionRulesEditing {
    var exclusionRules: ExclusionRules
    /// The saved rules the edits started from.
    @ObservationIgnored private var base: ExclusionRules

    init(_ rules: ExclusionRules) {
        exclusionRules = rules
        base = rules
    }

    /// Carries the edits over to rules that were just saved, here or from somewhere else.
    func rebase(onto saved: ExclusionRules) {
        var merged = saved
        for category in exclusionRules.categories.symmetricDifference(base.categories) {
            if exclusionRules.categories.contains(category) {
                merged.categories.insert(category)
            } else {
                merged.categories.remove(category)
            }
        }
        let removed = Set(base.customRules.map(\.id)).subtracting(exclusionRules.customRules.map(\.id))
        merged.customRules.removeAll { removed.contains($0.id) }
        for rule in exclusionRules.customRules where !base.customRules.contains(rule) {
            if let index = merged.customRules.firstIndex(where: { $0.id == rule.id }) {
                merged.customRules[index] = rule
            } else if !merged.customRules.contains(where: {
                $0.kind == rule.kind && $0.value.caseInsensitiveCompare(rule.value) == .orderedSame
            }) {
                merged.customRules.append(rule)
            }
        }
        base = saved
        exclusionRules = merged
    }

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
