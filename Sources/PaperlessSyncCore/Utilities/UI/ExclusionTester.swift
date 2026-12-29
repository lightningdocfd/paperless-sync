// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// A path together with the rule that excludes it.
struct ExclusionVerdictEntry: Equatable, Sendable {
    let path: String
    let reason: ExclusionReason
}

/// How a proposed rule set changes what is uploaded, relative to the current one.
struct ExclusionComparison: Equatable, Sendable {
    /// Excluded by the proposed rules only; reason comes from the proposed rules.
    var newlyExcluded: [ExclusionVerdictEntry] = []
    /// Excluded by the current rules only; reason comes from the current rules.
    var newlyIncluded: [ExclusionVerdictEntry] = []
    /// Excluded by both, or by the proposed rules when the file would not have uploaded anyway.
    var stillExcluded: [ExclusionVerdictEntry] = []
    /// Files the proposed rules allow and nothing else holds back.
    var includedCount = 0
    /// Unchanged files that are already uploaded; no rule change affects them, so they are in no other count.
    var uploadedCount = 0
    /// How many of `newlyExcluded` are in the queue now and would be skipped.
    var newlyExcludedInQueue = 0
    /// How many of `newlyExcluded` are older than the cutoff, so only a scan the user starts would have uploaded them.
    var newlyExcludedOlder = 0
    /// How many of `newlyIncluded` are older than the cutoff and wait for a scan the user starts.
    var newlyIncludedOlder = 0
    /// Files the proposed rules allow but that would not upload, counted by reason.
    var blocked: [String: Int] = [:]

    mutating func add(_ path: String, old: ExclusionReason?, new: ExclusionReason?, facts: ExclusionScanFacts) {
        let blocker = facts.blocked[path]
        switch (old, new) {
        case (nil, let new?) where blocker == nil:
            newlyExcluded.append(.init(path: path, reason: new))
            if facts.queued.contains(path) { newlyExcludedInQueue += 1 }
            if facts.older.contains(path) { newlyExcludedOlder += 1 }
        case (_, let new?):
            stillExcluded.append(.init(path: path, reason: new))
        case (_, nil):
            if let blocker { blocked[blocker, default: 0] += 1; return }
            includedCount += 1
            guard let old else { return }
            newlyIncluded.append(.init(path: path, reason: old))
            if facts.older.contains(path) { newlyIncludedOlder += 1 }
        }
    }

    /// "Images turned off: 12 · Unsupported file type: 3", most common first.
    static func summary(_ entries: [ExclusionVerdictEntry]) -> String {
        summary(entries.reduce(into: [:]) { $0[$1.reason.displayText, default: 0] += 1 })
    }

    static func summary(_ counts: [String: Int]) -> String {
        counts.sorted { ($1.value, $0.key) < ($0.value, $1.key) }.map { "\($0.key): \($0.value)" }.joined(separator: " · ")
    }
}

/// Dry-run helpers for comparing exclusion rule sets against files on disk.
enum ExclusionTester {
    static let defaultFileLimit = 50_000

    /// Regular files under the roots, skipping hidden items, package contents and symlinks; exclusions are not applied.
    static func candidateFiles(
        roots: [String], limit: Int = defaultFileLimit,
        enrolledAt: @Sendable (String) -> Date = { WatchRootEnrollment.date(for: $0) }
    ) async -> ExclusionCandidates {
        let keys: Set<URLResourceKey> = [
            .isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey,
            .creationDateKey, .contentModificationDateKey, .addedToDirectoryDateKey
        ]
        var found = ExclusionCandidates()
        var visited = 0
        for root in roots {
            if Task.isCancelled { return found }
            guard let enumerator = FileManager.default.enumerator(
                at: URL(fileURLWithPath: root, isDirectory: true), includingPropertiesForKeys: Array(keys),
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else { continue }
            let enrolled = enrolledAt(root)
            var folders = FolderArrivals(since: enrolled)
            // Below this, a scan of this root leaves a file alone even after a restore lowered the cutoff.
            let floor = WatchRootEnrollment.bounded(.distantPast, enrolled: enrolled)
            while let item = enumerator.nextObject() as? URL {
                visited += 1
                if visited % 500 == 0 {
                    if Task.isCancelled { return found }
                    await Task.yield()
                }
                folders.visit(level: enumerator.level)
                let values = try? item.resourceValues(forKeys: keys)
                if values?.isDirectory == true { folders.enter(level: enumerator.level, added: values?.addedToDirectoryDate) }
                guard values?.isSymbolicLink != true, values?.isRegularFile == true else { continue }
                let dates = [values?.contentModificationDate, values?.creationDate, values?.addedToDirectoryDate]
                let newest = dates.compactMap { $0 }.reduce(folders.arrival(above: enumerator.level), max)
                guard found.add(item.path, newest: newest < floor ? .distantPast : newest, limit: limit) else { return found }
            }
        }
        return found
    }

    static func compare(
        current: ExclusionRules, proposed: ExclusionRules, files: [String], roots: [String],
        facts: ExclusionScanFacts = ExclusionScanFacts()
    ) -> ExclusionComparison {
        let before = ExclusionEvaluator(rules: current, watchRoots: roots)
        let after = ExclusionEvaluator(rules: proposed, watchRoots: roots)
        var result = ExclusionComparison()
        for path in files {
            if Task.isCancelled { break }
            if facts.uploaded.contains(path) { result.uploadedCount += 1; continue }
            let probe = facts.probe(path)
            result.add(
                path, old: before.reason(forPath: path) ?? before.typeReason(for: probe),
                new: after.reason(forPath: path) ?? after.typeReason(for: probe), facts: facts)
        }
        return result
    }

    static func verdict(for path: String, rules: ExclusionRules, roots: [String]) -> ExclusionReason? {
        let evaluator = ExclusionEvaluator(rules: rules, watchRoots: roots)
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue {
            return evaluator.reason(forPath: path, isDirectory: true)
        }
        return evaluator.reason(forLocalFile: path)
    }
}
