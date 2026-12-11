// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// A path together with the rule that excludes it.
struct ExclusionVerdictEntry: Equatable, Sendable {
    let path: String
    let reason: ExclusionReason
}

/// How a proposed rule set changes what is excluded, relative to the current one.
struct ExclusionComparison: Equatable, Sendable {
    /// Excluded by the proposed rules only; reason comes from the proposed rules.
    var newlyExcluded: [ExclusionVerdictEntry] = []
    /// Excluded by the current rules only; reason comes from the current rules.
    var newlyIncluded: [ExclusionVerdictEntry] = []
    /// Excluded by both; reason comes from the proposed rules.
    var stillExcluded: [ExclusionVerdictEntry] = []
    /// Files the proposed rules would upload (not excluded by the proposed rules).
    var includedCount = 0
}

/// Dry-run helpers for comparing exclusion rule sets against files on disk.
enum ExclusionTester {
    static let defaultFileLimit = 50_000

    /// Regular files under the roots, skipping hidden items, package contents and symlinks; exclusions are not applied.
    static func candidateFiles(
        roots: [String], limit: Int = defaultFileLimit
    ) async -> (files: [String], truncated: Bool) {
        var files: [String] = []
        var visited = 0
        for root in roots {
            if Task.isCancelled { return (files, false) }
            let url = URL(fileURLWithPath: root, isDirectory: true)
            guard let enumerator = FileManager.default.enumerator(
                at: url,
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else { continue }
            while let item = enumerator.nextObject() as? URL {
                visited += 1
                if visited % 500 == 0 {
                    if Task.isCancelled { return (files, false) }
                    await Task.yield()
                }
                let values = try? item.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard values?.isSymbolicLink != true, values?.isRegularFile == true else { continue }
                if files.count >= limit { return (files, true) }
                files.append(item.path)
            }
        }
        return (files, false)
    }

    static func compare(
        current: ExclusionRules, proposed: ExclusionRules, files: [String], roots: [String]
    ) -> ExclusionComparison {
        let before = ExclusionEvaluator(rules: current, watchRoots: roots)
        let after = ExclusionEvaluator(rules: proposed, watchRoots: roots)
        var result = ExclusionComparison()
        for path in files {
            if Task.isCancelled { break }
            switch (before.reason(forPath: path), after.reason(forPath: path)) {
            case (nil, nil): result.includedCount += 1
            case (nil, let new?): result.newlyExcluded.append(.init(path: path, reason: new))
            case (let old?, nil):
                result.newlyIncluded.append(.init(path: path, reason: old))
                result.includedCount += 1
            case (_?, let new?): result.stillExcluded.append(.init(path: path, reason: new))
            }
        }
        return result
    }

    static func verdict(for path: String, rules: ExclusionRules, roots: [String]) -> ExclusionReason? {
        ExclusionEvaluator(rules: rules, watchRoots: roots).reason(forPath: path)
    }
}
