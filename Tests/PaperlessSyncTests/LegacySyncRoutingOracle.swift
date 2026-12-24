// SPDX-License-Identifier: GPL-3.0-only
import Foundation

@testable import PaperlessSyncCore

/// A verbatim copy of `SyncRouting` as it existed immediately before `ad0fd7c` (the
/// "cut redundant symlink resolution and chatty debug logging" refactor), reconstructed from
/// `git show ad0fd7c^:Sources/PaperlessSyncCore/Utilities/Sync/SyncRouting.swift`.
///
/// This exists purely as a test oracle: `MetadataRoutingVerificationTests` runs a generated
/// corpus of rule sets and paths through both this type's `decide()` and the current
/// `SyncRouting.decide()` and asserts identical output, so the refactor's claim that "the result
/// [is] identical while paying for the resolution once per file instead of three times" is
/// checked rather than trusted.
///
/// Deliberately NOT kept in sync with `SyncRouting.swift` going forward -- it is a frozen
/// snapshot of the pre-refactor behavior, not a second implementation to maintain.
enum LegacySyncRoutingOracle {
    // swiftlint:disable:next function_parameter_count
    static func decide(
        filePath: String,
        watchPaths: [String],
        exclusions: ExclusionEvaluator,
        applyFolderTags: Bool,
        rootCorrespondentMappings: [String: String],
        folderTagRules: [String: String],
        filenameTagRules: [String: String],
        filenameCorrespondentRules: [String: String],
        documentTypeRules: [String: String]
    ) -> SyncRoutingDecision {
        let baseTags =
            applyFolderTags
            ? extractTags(for: filePath, watchPaths: watchPaths, exclusions: exclusions)
            : []

        let fileName = URL(fileURLWithPath: filePath).lastPathComponent
        let folderCandidates = Set(folderComponents(for: filePath, watchPaths: watchPaths).map { $0.lowercased() })

        var tags = baseTags
        for (folder, tagString) in folderTagRules.sorted(by: { $0.key < $1.key })
        where folderCandidates.contains(folder.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) {
            tags.append(contentsOf: parseTags(tagString))
        }

        for (pattern, tagString) in filenameTagRules.sorted(by: { $0.key < $1.key })
        where matches(pattern: pattern, value: fileName) {
            tags.append(contentsOf: parseTags(tagString))
        }

        var seen = Set<String>()
        tags = tags.filter { seen.insert($0).inserted }

        let correspondent =
            extractCorrespondent(for: filePath, watchPaths: watchPaths, mappings: rootCorrespondentMappings)
            ?? firstMatch(in: filenameCorrespondentRules, for: fileName)

        let documentType = firstMatch(in: documentTypeRules, for: fileName)

        return SyncRoutingDecision(tags: tags, correspondent: correspondent, documentType: documentType)
    }

    // MARK: - Helpers

    private static func bestMatchingRoot(
        for filePath: String, watchPaths: [String]
    ) -> (original: String, resolvedPath: String)? {
        let standardFilePath = URL(fileURLWithPath: filePath).resolvingSymlinksInPath().path.lowercased()
        var bestMatch: (original: String, resolvedPath: String)?

        for watchRoot in watchPaths {
            let resolvedRoot = URL(fileURLWithPath: watchRoot).resolvingSymlinksInPath().path
            let lowerRoot = resolvedRoot.lowercased()

            let prefix = lowerRoot.hasSuffix("/") ? lowerRoot : lowerRoot + "/"

            if standardFilePath.hasPrefix(prefix) || standardFilePath == lowerRoot {
                if let currentBest = bestMatch {
                    if resolvedRoot.count > currentBest.resolvedPath.count {
                        bestMatch = (watchRoot, resolvedRoot)
                    }
                } else {
                    bestMatch = (watchRoot, resolvedRoot)
                }
            }
        }
        return bestMatch
    }

    static func folderComponents(for filePath: String, watchPaths: [String]) -> [String] {
        guard let match = bestMatchingRoot(for: filePath, watchPaths: watchPaths) else { return [] }

        let standardFilePath = URL(fileURLWithPath: filePath).resolvingSymlinksInPath().path
        var standardRoot = match.resolvedPath
        standardRoot = standardRoot.hasSuffix("/") ? standardRoot : standardRoot + "/"

        let relativePath: String
        if standardFilePath.lowercased().hasPrefix(standardRoot.lowercased()) {
            relativePath = String(standardFilePath.dropFirst(standardRoot.count))
        } else if standardFilePath.lowercased() == match.resolvedPath.lowercased() {
            relativePath = ""
        } else {
            relativePath = URL(fileURLWithPath: standardFilePath).lastPathComponent
        }

        let rootURL = URL(fileURLWithPath: match.original)
        var components: [String] = [rootURL.lastPathComponent]

        if !relativePath.isEmpty {
            let intermediates = relativePath.components(separatedBy: "/").dropLast()
            components.append(contentsOf: intermediates.filter { !$0.isEmpty })
        }

        return components
    }

    static func extractTags(for filePath: String, watchPaths: [String], exclusions: ExclusionEvaluator) -> [String] {
        guard bestMatchingRoot(for: filePath, watchPaths: watchPaths) != nil else {
            return []
        }

        let components = folderComponents(for: filePath, watchPaths: watchPaths)
        guard let root = components.first else { return [] }

        var tags: [String] = [root]
        for folder in components.dropFirst()
        where !exclusions.excludesFolderComponent(folder) {
            tags.append(folder)
        }

        var seen = Set<String>()
        return tags.filter { tag in
            !tag.isEmpty && seen.insert(tag).inserted
        }
    }

    static func extractCorrespondent(
        for filePath: String,
        watchPaths: [String],
        mappings: [String: String]
    ) -> String? {
        guard let match = bestMatchingRoot(for: filePath, watchPaths: watchPaths) else { return nil }

        let folderName = URL(fileURLWithPath: match.original).lastPathComponent

        if let mapped = mappings[folderName], !mapped.isEmpty {
            return mapped
        }

        let lowerFolderName = folderName.lowercased()
        for (key, value) in mappings.sorted(by: { $0.key < $1.key })
        where key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == lowerFolderName {
            if !value.isEmpty { return value }
        }

        return nil
    }

    private static func parseTags(_ tagString: String) -> [String] {
        tagString
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func firstMatch(in rules: [String: String], for fileName: String) -> String? {
        let orderedBySpecificity = rules.sorted { lhs, rhs in
            let lhsLength = lhs.key.trimmingCharacters(in: .whitespacesAndNewlines).count
            let rhsLength = rhs.key.trimmingCharacters(in: .whitespacesAndNewlines).count
            if lhsLength != rhsLength { return lhsLength > rhsLength }
            return lhs.key < rhs.key
        }
        for (pattern, value) in orderedBySpecificity where matches(pattern: pattern, value: fileName) {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }

    private static func matches(pattern: String, value: String) -> Bool {
        let normalizedPattern = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedPattern.isEmpty else { return false }

        if normalizedPattern.contains("*") || normalizedPattern.contains("?") {
            return fnmatch(normalizedPattern, value, FNM_CASEFOLD) == 0
        }

        return value.localizedCaseInsensitiveContains(normalizedPattern)
    }
}
