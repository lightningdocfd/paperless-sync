// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// Converts the legacy flat `[String]` exclusion list into structured `ExclusionRules`.
enum ExclusionRulesMigration {
    /// Patterns the always-on junk and hidden-file skipping already cover.
    private static let coveredByAlwaysSkipped: Set<String> = [".ds_store", "._*", ".localized", ".*", ".*/", ".*/*"]

    static func migrate(legacyPatterns: [String]?) -> ExclusionRules {
        guard let legacyPatterns, legacyPatterns != ExclusionRules.legacyDefaultPatterns else {
            return ExclusionRules.defaultRules
        }

        var remaining = legacyPatterns
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var categories = Set<ExclusionCategory>()
        for category in ExclusionCategory.allCases {
            let preset = Set(category.legacyPresetPatterns.map { $0.lowercased() })
            guard !preset.isEmpty, preset.isSubset(of: Set(remaining.map { $0.lowercased() })) else { continue }
            categories.insert(category)
            remaining.removeAll { preset.contains($0.lowercased()) }
        }

        let folderWords = Set(ExclusionCategory.allCases.flatMap(\.folderNames).map { $0.lowercased() })
        var custom: [CustomExclusionRule] = []
        var seen = Set<String>()
        for pattern in remaining where !coveredByAlwaysSkipped.contains(pattern.lowercased()) {
            guard let rule = convert(pattern, folderWords: folderWords) else { continue }
            guard seen.insert("\(rule.kind.rawValue)\u{0}\(rule.value.lowercased())").inserted else { continue }
            custom.append(rule)
        }
        return ExclusionRules(categories: categories, customRules: custom)
    }

    private static func convert(_ pattern: String, folderWords: Set<String>) -> CustomExclusionRule? {
        if pattern.contains(where: { "*?[".contains($0) }) { return convertGlob(pattern) }
        if pattern.contains("/") { return convertPath(pattern) }
        if folderWords.contains(pattern.lowercased()) {
            return CustomExclusionRule(kind: .folderName, value: pattern, needsReview: true)
        }
        if pattern.hasPrefix(".") {
            let ext = String(pattern.dropFirst()).lowercased()
            if ext.isEmpty { return nil }
            // A trailing dot would be trimmed into a broader extension, so keep the old suffix match.
            if ext.hasSuffix(".") { return CustomExclusionRule(kind: .filenamePattern, value: "*" + pattern, needsReview: true) }
            return CustomExclusionRule(kind: .fileExtension, value: ext)
        }
        return CustomExclusionRule(kind: .nameContains, value: pattern, needsReview: true)
    }

    /// Old slash-free globs also matched the absolute path, so a leading "*" reached folders too.
    private static func convertGlob(_ pattern: String) -> CustomExclusionRule {
        if pattern.contains("/") { return CustomExclusionRule(kind: .filenamePattern, value: pattern, needsReview: true) }
        let tail = pattern.dropFirst(2)
        let extensionChars = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        if pattern.hasPrefix("*."), !tail.isEmpty, !tail.hasPrefix("."), !tail.hasSuffix("."),
           tail.unicodeScalars.allSatisfy({ extensionChars.contains($0) }) {
            return CustomExclusionRule(kind: .fileExtension, value: tail.lowercased())
        }
        if pattern.hasPrefix("*") {
            return CustomExclusionRule(kind: .filenamePattern, value: "/*" + pattern, needsReview: true)
        }
        return CustomExclusionRule(kind: .filenamePattern, value: pattern)
    }

    private static func convertPath(_ pattern: String) -> CustomExclusionRule? {
        var trimmed = Substring(pattern)
        while trimmed.first == "/" { trimmed = trimmed.dropFirst() }
        while trimmed.last == "/" { trimmed = trimmed.dropLast() }
        let components = trimmed.split(separator: "/", omittingEmptySubsequences: true)
        guard let first = components.first else { return nil }
        // Old path patterns were substring matches; whole-folder rules are narrower, so flag them.
        if components.count == 1 { return CustomExclusionRule(kind: .folderName, value: String(first), needsReview: true) }
        if pattern.hasPrefix("/") {
            return CustomExclusionRule(kind: .specificFolder, value: "/" + components.joined(separator: "/"), needsReview: true)
        }
        return CustomExclusionRule(kind: .filenamePattern, value: "**" + pattern + "**", needsReview: true)
    }
}
