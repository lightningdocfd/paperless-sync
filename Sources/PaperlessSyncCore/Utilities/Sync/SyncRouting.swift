// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import os
import PaperlessSyncShared

enum PostUploadAction: String, CaseIterable, Sendable {
    case keep
    case moveToArchive
    case trash

    var label: String {
        switch self {
        case .keep: return "Keep Original"
        case .moveToArchive: return "Move to Archive"
        case .trash: return "Move to Trash"
        }
    }
}

struct SyncRoutingDecision: Sendable, Equatable {
    let tags: [String]
    let correspondent: String?
    let documentType: String?
}

enum SyncRouting {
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
        // Computed once and reused for every derivation below. `extractTags`/`folderComponents`/
        // `extractCorrespondent` each independently call `bestMatchingRoot`, which resolves
        // symlinks (a real filesystem stat) for the file path and every watch root -- calling all
        // three per file meant every one of `decide`'s callers (SyncEngine, once per file per
        // sync cycle) paid for that resolution 3-4x over. On a batch of 1000 files this alone
        // pushed rule evaluation past a full second; computing `folderComponents` exactly once
        // here and deriving tags/correspondent from it keeps the result identical while paying
        // for the resolution once per file instead of three times.
        let components = folderComponents(for: filePath, watchPaths: watchPaths)
        let baseTags = applyFolderTags
            ? tagsFromFolderComponents(components, filePath: filePath, watchPaths: watchPaths, exclusions: exclusions)
            : []

        let fileName = URL(fileURLWithPath: filePath).lastPathComponent
        let name = RoutingFileName(fileName)
        let folderCandidates = Set(components.map { $0.lowercased() })

        var tags = baseTags
        for (folder, tagString) in folderTagRules.sorted(by: { $0.key < $1.key })
        where folderCandidates.contains(folder.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) {
            tags.append(contentsOf: parseTags(tagString))
        }

        for (pattern, tagString) in filenameTagRules.sorted(by: { $0.key < $1.key })
        where matches(pattern: pattern, name: name) {
            tags.append(contentsOf: parseTags(tagString))
        }

        var seen = Set<String>()
        tags = tags.filter { seen.insert($0).inserted }

        let correspondent =
            correspondentFromFolderComponents(components, mappings: rootCorrespondentMappings)
            ?? firstMatch(in: filenameCorrespondentRules, for: name)

        let documentType = firstMatch(in: documentTypeRules, for: name)

        return SyncRoutingDecision(tags: tags, correspondent: correspondent, documentType: documentType)
    }

    static func applyPostUploadAction(rawValue: String, archiveFolderPath: String, sourcePath: String) throws {
        let action = PostUploadAction(rawValue: rawValue) ?? .keep
        let sourceURL = URL(fileURLWithPath: sourcePath)
        let fileManager = FileManager.default

        switch action {
        case .keep:
            return
        case .moveToArchive:
            guard let resolvedArchivePath = PostUploadPathValidator.resolvedArchiveFolderPath(archiveFolderPath) else {
                throw NSError(domain: "PaperlessSync", code: 1, userInfo: [NSLocalizedDescriptionKey: "Archive folder is not configured"])
            }

            let archiveFolderURL = URL(fileURLWithPath: resolvedArchivePath, isDirectory: true)
            // Reject symlinks on the archive destination to prevent sandbox escapes
            let archiveResourceValues = try? archiveFolderURL.resourceValues(forKeys: [.isSymbolicLinkKey])
            if archiveResourceValues?.isSymbolicLink == true {
                throw NSError(
                    domain: "PaperlessSync", code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "Archive destination cannot be a symbolic link."]
                )
            }
            try fileManager.createDirectory(at: archiveFolderURL, withIntermediateDirectories: true)

            var destinationURL = archiveFolderURL.appendingPathComponent(sourceURL.lastPathComponent)
            
            // Attempt the move and catch the error rather than checking fileExists (race-prone).
            var attempts = 0
            while attempts < 10 {
                do {
                    try fileManager.moveItem(at: sourceURL, to: destinationURL)
                    return
                } catch {
                    let nsError = error as NSError
                    if nsError.domain == NSCocoaErrorDomain && (nsError.code == 516 || nsError.code == NSFileWriteFileExistsError) {
                        let baseName = sourceURL.deletingPathExtension().lastPathComponent
                        let ext = sourceURL.pathExtension
                        let suffix = String(UUID().uuidString.prefix(8))
                        destinationURL = archiveFolderURL.appendingPathComponent(
                            collisionFileName(baseName: baseName, ext: ext, suffix: suffix)
                        )
                        attempts += 1
                    } else {
                        throw error
                    }
                }
            }
            throw NSError(
                domain: "PaperlessSync", code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Failed to archive file after multiple name collision retries"]
            )
        case .trash:
            var resultingURL: NSURL?
            try fileManager.trashItem(at: sourceURL, resultingItemURL: &resultingURL)
        }
    }

    // MARK: - Helpers

    /// Archive collision name `base-suffix.ext`; no trailing dot when there is no extension.
    static func collisionFileName(baseName: String, ext: String, suffix: String) -> String {
        ext.isEmpty ? "\(baseName)-\(suffix)" : "\(baseName)-\(suffix).\(ext)"
    }

    /// The winning watch root for a file: its original (as-configured) path, its fully resolved
    /// path, and the file's own resolved path -- bundled into a named type rather than a 3-tuple
    /// so `folderComponents` can reuse `standardFilePath` without resolving the file's symlinks a
    /// second time.
    private struct RootMatch {
        let original: String
        let resolvedPath: String
        let standardFilePath: String
    }

    private static func bestMatchingRoot(for filePath: String, watchPaths: [String]) -> RootMatch? {
        // Runs once per file per sync cycle. No per-root debug logging here: `Logger.debug` redacts and
        // appends to the breadcrumb log synchronously, which is real file I/O per routing decision.
        // `extractTags` already logs at `.info` when no watch root matches at all.
        let standardFilePath = URL(fileURLWithPath: filePath).resolvingSymlinksInPath().path
        let lowerStandardFilePath = standardFilePath.lowercased()
        var bestMatch: (original: String, resolvedPath: String)?

        for watchRoot in watchPaths {
            // Pre-resolve the watch root to handle Volumes/System symlinks
            let resolvedRoot = URL(fileURLWithPath: watchRoot).resolvingSymlinksInPath().path
            let lowerRoot = resolvedRoot.lowercased()

            // Check for match with or without trailing slash
            let prefix = lowerRoot.hasSuffix("/") ? lowerRoot : lowerRoot + "/"

            if lowerStandardFilePath.hasPrefix(prefix) || lowerStandardFilePath == lowerRoot {
                if let currentBest = bestMatch {
                    if resolvedRoot.count > currentBest.resolvedPath.count {
                        bestMatch = (watchRoot, resolvedRoot)
                    }
                } else {
                    bestMatch = (watchRoot, resolvedRoot)
                }
            }
        }
        guard let bestMatch else { return nil }
        return RootMatch(original: bestMatch.original, resolvedPath: bestMatch.resolvedPath, standardFilePath: standardFilePath)
    }

    // MARK: - Tag Extraction

    /// Returns the folder-name candidates a folder-tag or correspondent rule may match: the watch
    /// root's own folder name, then the intermediate folders down to the file (not the filename).
    /// Watch-relative: ancestors of the root (e.g. "Users", "Volumes") are never included.
    ///
    /// No exclusion filtering is applied here; `extractTags` applies it to the intermediates only.
    /// Returns an empty list when no watch root contains the file, so no rule fires on an
    /// arbitrary ancestor name.
    static func folderComponents(for filePath: String, watchPaths: [String]) -> [String] {
        guard let match = bestMatchingRoot(for: filePath, watchPaths: watchPaths) else { return [] }

        let standardFilePath = match.standardFilePath
        var standardRoot = match.resolvedPath
        standardRoot = standardRoot.hasSuffix("/") ? standardRoot : standardRoot + "/"

        // Extract the part of the path AFTER the root
        let relativePath: String
        if standardFilePath.lowercased().hasPrefix(standardRoot.lowercased()) {
            relativePath = String(standardFilePath.dropFirst(standardRoot.count))
        } else if standardFilePath.lowercased() == match.resolvedPath.lowercased() {
            relativePath = ""
        } else {
            // Fallback for edge cases
            relativePath = URL(fileURLWithPath: standardFilePath).lastPathComponent
        }

        // The first component is ALWAYS the name of the root folder (e.g. "Scans" or "House")
        let rootURL = URL(fileURLWithPath: match.original)
        var components: [String] = [rootURL.lastPathComponent]

        if !relativePath.isEmpty {
            let intermediates = relativePath.components(separatedBy: "/").dropLast() // Drop the filename itself
            components.append(contentsOf: intermediates.filter { !$0.isEmpty })
        }

        return components
    }

    // periphery:ignore - thin entry point tests use to reach `tagsFromFolderComponents`, the same
    // shared helper `decide()` calls on the production path with an already-computed `components`.
    /// Extracts tags from a file path based on its position relative to watch roots.
    static func extractTags(for filePath: String, watchPaths: [String], exclusions: ExclusionEvaluator) -> [String] {
        let components = folderComponents(for: filePath, watchPaths: watchPaths)
        return tagsFromFolderComponents(components, filePath: filePath, watchPaths: watchPaths, exclusions: exclusions)
    }

    /// `filePath`/`watchPaths` are carried through only for the no-match diagnostic below. Logging
    /// it in this shared helper covers both `extractTags` and `decide` without re-resolving symlinks.
    private static func tagsFromFolderComponents(
        _ components: [String],
        filePath: String,
        watchPaths: [String],
        exclusions: ExclusionEvaluator
    ) -> [String] {
        guard let root = components.first else {
            Logger.info(
                "Tag Extraction: No matching watch root found for \(Logger.maskPath(filePath)). WatchPaths: \(watchPaths)",
                log: .sync)
            return []
        }

        var tags: [String] = [root]
        for folder in components.dropFirst() where !exclusions.excludesFolderComponent(folder) {
            tags.append(folder)
        }

        // Remove duplicates and empty tags preserving order
        var seen = Set<String>()
        return tags.filter { tag in
            !tag.isEmpty && seen.insert(tag).inserted
        }
    }

    // MARK: - Correspondent Extraction

    // periphery:ignore - thin entry point tests use to reach `correspondentFromFolderComponents`,
    // the same shared helper `decide()` calls on the production path.
    /// Extracts the correspondent name for a file based on its watch root folder.
    static func extractCorrespondent(
        for filePath: String,
        watchPaths: [String],
        mappings: [String: String]
    ) -> String? {
        let components = folderComponents(for: filePath, watchPaths: watchPaths)
        return correspondentFromFolderComponents(components, mappings: mappings)
    }

    /// Shared by `extractCorrespondent` and `decide`, which both already have `folderComponents`
    /// computed. `components.first` is always the watch root's own folder name.
    private static func correspondentFromFolderComponents(_ components: [String], mappings: [String: String]) -> String? {
        guard let folderName = components.first else { return nil }

        // Exact match preferred over a case-insensitive one.
        if let mapped = mappings[folderName], !mapped.isEmpty {
            return mapped
        }

        // Every other rule in this file matches folder/pattern names case-insensitively; root
        // correspondent mappings must too, so "scans" configured in Settings still matches a
        // watch root folder actually named "Scans" on disk.
        let lowerFolderName = folderName.lowercased()
        for (key, value) in mappings.sorted(by: { $0.key < $1.key })
        where key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == lowerFolderName {
            if !value.isEmpty { return value }
        }

        // No mapping configured — do not assign a correspondent
        return nil
    }

    private static func parseTags(_ tagString: String) -> [String] {
        tagString
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// Picks the value for the most specific pattern matching `fileName`. Patterns are ordered
    /// longest-first — so, e.g., `abc*` wins over a shorter `a*` that also matches — with ties
    /// broken alphabetically for determinism. Without this, a shorter, more general pattern
    /// could shadow a longer, more specific one purely by sorting first alphabetically.
    private static func firstMatch(in rules: [String: String], for name: RoutingFileName) -> String? {
        // Specificity is measured on the trimmed pattern length: rules saved before the setters
        // trimmed could carry stray whitespace that would otherwise inflate their length. That
        // trim is computed once per rule here, not inside the sort comparator: `decide()` calls
        // this once per file, so a comparator-side trim pays its O(trim) cost on every one of an
        // O(n log n) sort's comparisons -- for 50 rules against 1000 files that was ~600,000
        // redundant `trimmingCharacters` calls instead of 50,000, and was the dominant cost in a
        // 200-rule/1000-file batch taking well over a second.
        let orderedBySpecificity = rules
            .map { (pattern: $0.key, value: $0.value, length: $0.key.trimmingCharacters(in: .whitespacesAndNewlines).count) }
            .sorted { lhs, rhs in
                if lhs.length != rhs.length { return lhs.length > rhs.length }
                return lhs.pattern < rhs.pattern
            }
        for entry in orderedBySpecificity where matches(pattern: entry.pattern, name: name) {
            let trimmed = entry.value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }

    /// A file name, with the folded form globs compare against computed once for all rules.
    private struct RoutingFileName {
        let original: String
        let folded: String

        init(_ name: String) {
            original = name
            folded = SyncRouting.folded(name)
        }
    }

    private enum CompiledPattern: Sendable {
        case never
        case glob(String)
        case substring(String)
    }

    /// Keyed by the pattern as configured, so an edited rule compiles afresh.
    private static let compiledPatterns = OSAllocatedUnfairLock<[String: CompiledPattern]>(initialState: [:])
    private static let maxCompiledPatterns = 4096

    private static func matches(pattern: String, name: RoutingFileName) -> Bool {
        switch compiled(pattern) {
        case .never: return false
        case .glob(let glob): return fnmatch(glob, name.folded, FNM_CASEFOLD) == 0
        case .substring(let text): return name.original.localizedCaseInsensitiveContains(text)
        }
    }

    private static func compiled(_ pattern: String) -> CompiledPattern {
        compiledPatterns.withLock { cache in
            if let known = cache[pattern] { return known }
            if cache.count >= maxCompiledPatterns { cache.removeAll() }
            let result = compile(pattern)
            cache[pattern] = result
            return result
        }
    }

    private static func compile(_ pattern: String) -> CompiledPattern {
        let trimmed = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .never }
        guard trimmed.contains("*") || trimmed.contains("?") else { return .substring(trimmed) }
        // Same bounds and Unicode folding as exclusion patterns; an unsafe pattern matches nothing.
        let glob = ExclusionEvaluator.collapsingStarRuns(trimmed)
        guard ExclusionEvaluator.validationError(forPattern: glob) == nil,
              ExclusionEvaluator.storedStarCountError(glob) == nil else { return .never }
        return .glob(folded(glob))
    }

    /// Lowercased and precomposed, as contiguous UTF-8 so each fnmatch call need not transcode it.
    private static func folded(_ text: String) -> String {
        var result = text.lowercased().precomposedStringWithCanonicalMapping
        result.makeContiguousUTF8()
        return result
    }
}
