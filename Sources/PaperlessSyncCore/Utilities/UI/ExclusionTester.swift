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
    /// Files already uploaded; no rule change affects them, so they are in none of the lists above.
    var uploadedCount = 0
    /// How many of `newlyExcluded` are in the queue now and would be skipped.
    var newlyExcludedInQueue = 0

    /// How many entries share each reason, most common first.
    static func reasonCounts(_ entries: [ExclusionVerdictEntry]) -> [(reason: String, count: Int)] {
        Dictionary(grouping: entries, by: \.reason.displayText)
            .map { (reason: $0.key, count: $0.value.count) }
            .sorted { ($1.count, $0.reason) < ($0.count, $1.reason) }
    }
}

/// What a scan learned about the files besides their paths.
struct ExclusionScanFacts: Sendable {
    /// The type of each file whose name does not tell it.
    var probes: [String: FileTypeProbe] = [:]
    var uploaded: Set<String> = []
    var queued: Set<String> = []

    /// Reads the first bytes of the files whose names do not tell their type, and looks up what the queue holds.
    static func gather(files: [String], repository: any SyncRepositoryProtocol) -> ExclusionScanFacts {
        var facts = ExclusionScanFacts()
        for path in files where UploadType.category(forFilename: (path as NSString).lastPathComponent) == nil {
            if Task.isCancelled { return facts }
            facts.probes[path] = FileTypeProbe.probe(path: path)
        }
        facts.uploaded = Set(((try? repository.getDoneFilesLookup()) ?? [:]).keys)
        let rows = (try? repository.getHistoryIncludingHidden(limit: Int(Int32.max))) ?? []
        facts.queued = Set(rows.filter { $0.status == .pending }.map(\.filePath))
        return facts
    }

    func probe(_ path: String) -> FileTypeProbe {
        if let probe = probes[path] { return probe }
        return UploadType.category(forFilename: (path as NSString).lastPathComponent).map { .type($0) } ?? .unreadable
    }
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
            let old = before.reason(forPath: path) ?? before.typeReason(for: probe)
            let new = after.reason(forPath: path) ?? after.typeReason(for: probe)
            switch (old, new) {
            case (nil, nil): result.includedCount += 1
            case (nil, let new?):
                result.newlyExcluded.append(.init(path: path, reason: new))
                if facts.queued.contains(path) { result.newlyExcludedInQueue += 1 }
            case (let old?, nil):
                result.newlyIncluded.append(.init(path: path, reason: old))
                result.includedCount += 1
            case (_?, let new?): result.stillExcluded.append(.init(path: path, reason: new))
            }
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
