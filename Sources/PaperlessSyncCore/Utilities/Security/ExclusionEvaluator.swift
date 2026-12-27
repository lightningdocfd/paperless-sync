// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import PaperlessSyncShared

/// Decides whether a path is excluded by the user's `ExclusionRules`.
///
/// All matching is case-insensitive. Lookups are precomputed in `init`, so a per-path check is a
/// handful of dictionary probes plus fnmatch for pattern rules.
struct ExclusionEvaluator: Sendable {
    private struct SuffixRule: Sendable {
        let value: String
        let reason: ExclusionReason
    }

    private struct PatternRule: Sendable {
        let pattern: String
        let reason: ExclusionReason
        var usesPathname: Bool { pattern.contains("/") }
    }

    private static let maxPatternLength = 1024
    private static let maxConsecutiveBackslashes = 5
    private static let maxConsecutiveWildcards = 10
    private static let maxTotalWildcards = 16
    private static let maxStoredWildcards = 64
    private static let maxBracketNestingDepth = 5

    /// Watch roots, lowercased without a trailing slash, longest first.
    private let roots: [String]
    private let folderNames: [String: ExclusionReason]
    private let extensions: [String: ExclusionReason]
    private let specificFolders: [SuffixRule]
    private let patterns: [PatternRule]
    private let nameContains: [SuffixRule]
    /// Empty means every file type is allowed.
    private let allowedExtensions: Set<String>

    init(rules: ExclusionRules, watchRoots: [String]) {
        var rootSet = Set<String>()
        for root in watchRoots where !root.isEmpty {
            rootSet.insert(Self.normalizedPath(root))
            rootSet.insert(Self.normalizedPath(URL(fileURLWithPath: root).resolvingSymlinksInPath().path))
            for canonical in FileMonitor.canonicalRoots([root]) { rootSet.insert(Self.normalizedPath(canonical)) }
        }
        roots = rootSet.sorted { $0.count > $1.count }

        var builder = Builder()
        for category in ExclusionCategory.allCases where rules.categories.contains(category) {
            builder.add(category)
        }
        for rule in rules.customRules { builder.add(rule) }

        folderNames = builder.folders
        extensions = builder.exts
        specificFolders = builder.folderPaths
        patterns = builder.globs
        nameContains = builder.contains
        allowedExtensions = Set(rules.allowedExtensions)
    }

    /// Accumulates the lookup tables; categories are added before custom rules so they win ties.
    private struct Builder {
        var folders: [String: ExclusionReason] = [:]
        var exts: [String: ExclusionReason] = [:]
        var folderPaths: [SuffixRule] = []
        var globs: [PatternRule] = []
        var contains: [SuffixRule] = []

        mutating func add(_ category: ExclusionCategory) {
            let reason = ExclusionReason.category(category)
            for name in category.folderNames { ExclusionEvaluator.addIfAbsent(&folders, name.lowercased(), reason) }
            for ext in category.extensions { ExclusionEvaluator.addIfAbsent(&exts, ext.lowercased(), reason) }
            for pattern in category.filenamePatterns where ExclusionEvaluator.validationError(forPattern: pattern) == nil {
                globs.append(PatternRule(pattern: ExclusionEvaluator.canonical(pattern.lowercased()), reason: reason))
            }
        }

        mutating func add(_ rule: CustomExclusionRule) {
            let value = rule.value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { return }
            let reason = ExclusionReason.custom(rule)
            switch rule.kind {
            case .fileExtension:
                let ext = ExclusionEvaluator.trimmed(value.hasPrefix("*.") ? String(value.dropFirst()) : value, of: ".")
                    .lowercased()
                if !ext.isEmpty { ExclusionEvaluator.addIfAbsent(&exts, ext, reason) }
            case .folderName:
                let name = ExclusionEvaluator.trimmed(value, of: "/").lowercased()
                if !name.isEmpty, !name.contains("/") { ExclusionEvaluator.addIfAbsent(&folders, name, reason) }
            case .specificFolder:
                addSpecificFolder(value, reason)
            case .filenamePattern:
                let collapsed = ExclusionEvaluator.collapsingStarRuns(value)
                if let error = ExclusionEvaluator.validationError(forPattern: collapsed)
                    ?? ExclusionEvaluator.storedStarCountError(collapsed) {
                    Logger.debug("Invalid glob pattern rejected: \(error)", log: .general)
                } else {
                    globs.append(PatternRule(pattern: ExclusionEvaluator.canonical(collapsed.lowercased()), reason: reason))
                }
            case .nameContains:
                contains.append(SuffixRule(value: value.lowercased(), reason: reason))
            }
        }

        private mutating func addSpecificFolder(_ value: String, _ reason: ExclusionReason) {
            let value = (value as NSString).expandingTildeInPath
            let folder = ExclusionEvaluator.normalizedPath(value)
            guard folder.hasPrefix("/"), folder.count > 1 else { return }
            folderPaths.append(SuffixRule(value: folder, reason: reason))
            let resolved = ExclusionEvaluator.normalizedPath(URL(fileURLWithPath: value).resolvingSymlinksInPath().path)
            if resolved != folder { folderPaths.append(SuffixRule(value: resolved, reason: reason)) }
            for canonical in FileMonitor.canonicalRoots([value]).map(ExclusionEvaluator.normalizedPath)
            where canonical != folder && canonical != resolved {
                folderPaths.append(SuffixRule(value: canonical, reason: reason))
            }
        }
    }

    // MARK: - Public API

    func shouldExclude(path: String) -> Bool {
        reason(forPath: path) != nil
    }

    /// For a directory: the "only upload" list applies to files, so it never hides a folder's contents.
    func shouldExcludeDirectory(path: String) -> Bool {
        reason(forPath: path, isDirectory: true) != nil
    }

    /// nil means the path is not excluded.
    func reason(forPath path: String, isDirectory: Bool = false) -> ExclusionReason? {
        let lower = Self.normalizedPath(path)
        let (relative, components) = split(lower)
        guard let filename = components.last else { return nil }

        if Self.isSystemJunk(filename) || Self.isUnfinishedDownload(lowerName: filename, path: path)
            // The full path is checked, so a watch root at or inside a download bundle is covered too.
            || lower.split(separator: "/").dropLast().contains(where: { $0.hasSuffix(".download") }) { return .systemJunk }

        for component in components.dropLast() {
            if let reason = folderNames[component] { return reason }
        }
        if let reason = specificFolderReason(lower) { return reason }
        if let reason = extensionReason(filename) { return reason }

        for rule in patterns where matches(rule, filename: filename, relative: relative, absolute: lower) {
            return rule.reason
        }
        for rule in nameContains where filename.contains(rule.value) { return rule.reason }
        if !isDirectory, !allowedExtensions.isEmpty,
            !Self.dottedSuffixes(filename).contains(where: allowedExtensions.contains) {
            return .fileTypeNotAllowed
        }
        return nil
    }

    /// True when a folder rule matches the directory itself, so its whole subtree can be skipped.
    func shouldPruneDirectory(path: String) -> Bool {
        let lower = Self.normalizedPath(path)
        let (_, components) = split(lower)
        for component in components where folderNames[component] != nil { return true }
        return specificFolderReason(lower) != nil
    }

    /// True when a rule skips every file with this extension, whatever its name or folder.
    func excludesExtension(_ ext: String) -> Bool {
        let filename = "." + ext.lowercased()
        return extensionReason(filename) != nil || patterns.contains { $0.pattern == "*" + filename }
    }

    /// True when a folder named `name` should not become a folder tag.
    func excludesFolderComponent(_ name: String) -> Bool {
        let lower = name.lowercased()
        guard !lower.isEmpty else { return false }
        if Self.isSystemJunk(lower) || folderNames[lower] != nil { return true }
        for rule in nameContains where lower.contains(rule.value) { return true }
        for rule in patterns where !rule.usesPathname && fnmatch(rule.pattern, Self.canonical(lower), FNM_CASEFOLD) == 0 {
            return true
        }
        return false
    }

    /// Editor-only check: the shared safety checks plus a cap on total wildcards.
    static func editorValidationError(forPattern pattern: String) -> String? {
        if let error = validationError(forPattern: pattern) { return error }
        if pattern.reduce(0, { $1 == "*" ? $0 + 1 : $0 }) > maxTotalWildcards {
            return "Pattern contains more than \(maxTotalWildcards) wildcards"
        }
        return nil
    }

    /// Shortens each run of `*` to at most two (`**` keeps its folder-spanning meaning), matching the same names.
    static func collapsingStarRuns(_ pattern: String) -> String {
        var result = ""
        var run = 0
        for character in pattern {
            run = character == "*" ? run + 1 : 0
            if run <= 2 { result.append(character) }
        }
        return result
    }

    /// Hard cap on `*` in a stored rule (above the editor limit) so fnmatch cannot backtrack exponentially.
    static func storedStarCountError(_ pattern: String) -> String? {
        pattern.reduce(0, { $1 == "*" ? $0 + 1 : $0 }) > maxStoredWildcards ? "Stored pattern has too many wildcards" : nil
    }

    /// Returns nil when `pattern` is safe to hand to fnmatch, or a description of the problem.
    static func validationError(forPattern pattern: String) -> String? {
        if pattern.contains("\0") { return "Pattern contains null byte" }
        if pattern.contains(where: { $0.asciiValue.map { $0 < 32 && $0 != 9 && $0 != 10 && $0 != 13 } == true }) {
            return "Pattern contains control characters"
        }
        if pattern.count > maxPatternLength {
            return "Pattern exceeds maximum length of \(maxPatternLength) characters"
        }
        if maxBracketNesting(pattern) > maxBracketNestingDepth {
            return "Pattern contains excessively nested or malformed brackets"
        }
        if pattern.contains(String(repeating: "*", count: maxConsecutiveWildcards + 1)) {
            return "Pattern contains excessive consecutive wildcards"
        }
        if hasExcessiveBackslashes(pattern) { return "Pattern contains excessive consecutive backslashes" }
        return nil
    }

    // MARK: - Matching

    private func matches(_ rule: PatternRule, filename: String, relative: String, absolute: String) -> Bool {
        guard rule.usesPathname else { return fnmatch(rule.pattern, Self.canonical(filename), FNM_CASEFOLD) == 0 }
        // "**" lets wildcards span folders; otherwise "*" stops at "/".
        let flags = FNM_CASEFOLD | (rule.pattern.contains("**") ? 0 : FNM_PATHNAME)
        let target = Self.canonical(rule.pattern.hasPrefix("/") ? absolute : relative)
        return Self.zeroDirectoryVariants(of: rule.pattern).contains { fnmatch($0, target, flags) == 0 }
    }

    /// The pattern plus the forms where each `**/` matches zero directories (capped at 4 occurrences).
    static func zeroDirectoryVariants(of pattern: String) -> [String] {
        let parts = pattern.components(separatedBy: "**/")
        guard parts.count > 1 else { return [pattern] }
        let optionalCount = min(parts.count - 1, 4)
        var variants: [String] = []
        for mask in 0..<(1 << optionalCount) {
            var result = parts[0]
            for index in 1..<parts.count {
                let dropped = index <= optionalCount && (mask >> (index - 1)) & 1 == 1
                result += (dropped ? "" : "**/") + parts[index]
            }
            variants.append(result)
        }
        return variants
    }

    private func specificFolderReason(_ lowerPath: String) -> ExclusionReason? {
        for rule in specificFolders where lowerPath == rule.value || lowerPath.hasPrefix(rule.value + "/") {
            return rule.reason
        }
        return nil
    }

    private func extensionReason(_ filename: String) -> ExclusionReason? {
        guard !extensions.isEmpty else { return nil }
        return Self.dottedSuffixes(filename).lazy.compactMap { extensions[$0] }.first
    }

    /// Every dotted suffix of the filename, longest first: "a.tar.gz" gives "tar.gz" then "gz".
    private static func dottedSuffixes(_ filename: String) -> [String] {
        var result: [String] = []
        var index = filename.startIndex
        while let dot = filename[index...].firstIndex(of: ".") {
            index = filename.index(after: dot)
            if index < filename.endIndex { result.append(String(filename[index...])) }
        }
        return result
    }

    /// Splits a normalized path into the root-relative string and its components below the longest
    /// matching watch root; a path outside every root keeps all of its components.
    private func split(_ lowerPath: String) -> (relative: String, components: [String]) {
        var relative = lowerPath
        if roots.contains(lowerPath) { return ("", []) }
        for root in roots where lowerPath.hasPrefix(root + "/") {
            relative = String(lowerPath.dropFirst(root.count + 1))
            break
        }
        let components = relative.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        return (relative.hasPrefix("/") ? String(relative.dropFirst()) : relative, components)
    }

    // MARK: - Helpers

    /// Extensions browsers give a file until the download finishes (Chrome/Edge, Opera, Safari).
    private static let unfinishedDownloadSuffixes = [".crdownload", ".opdownload", ".download"]

    private static func isSystemJunk(_ lowerName: String) -> Bool {
        lowerName == ".ds_store" || lowerName == ".localized" || lowerName.hasPrefix("._")
    }

    /// True for a browser's unfinished download: a file with one of the suffixes, or Safari's `.download`
    /// bundle folder. An ordinary folder that merely ends in another suffix is still scanned.
    private static func isUnfinishedDownload(lowerName: String, path: String) -> Bool {
        guard let suffix = unfinishedDownloadSuffixes.first(where: { lowerName.hasSuffix($0) }) else { return false }
        var isDirectory: ObjCBool = false
        let isFolder = FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
        return !isFolder || suffix == ".download"
    }

    private static func addIfAbsent(
        _ dict: inout [String: ExclusionReason], _ key: String, _ reason: ExclusionReason
    ) {
        if dict[key] == nil { dict[key] = reason }
    }

    private static func trimmed(_ value: String, of character: Character) -> String {
        var result = Substring(value)
        while result.first == character { result = result.dropFirst() }
        while result.last == character { result = result.dropLast() }
        return String(result)
    }

    /// Precomposed form, so a decomposed filename (APFS/HFS+ names) matches a typed pattern.
    private static func canonical(_ text: String) -> String {
        text.precomposedStringWithCanonicalMapping
    }

    /// Lowercased, with trailing slashes removed (a lone "/" stays).
    private static func normalizedPath(_ path: String) -> String {
        var result = path.lowercased()
        while result.count > 1 && result.hasSuffix("/") { result.removeLast() }
        return result
    }

    private static func maxBracketNesting(_ pattern: String) -> Int {
        var depth = 0
        var maxDepth = 0
        var inBracket = false
        for char in pattern {
            if char == "[" {
                depth = inBracket ? depth + 1 : 1
                inBracket = true
                maxDepth = max(maxDepth, depth)
            } else if char == "]" && inBracket {
                inBracket = false
                depth = 0
            }
        }
        return maxDepth
    }

    private static func hasExcessiveBackslashes(_ pattern: String) -> Bool {
        var run = 0
        for char in pattern {
            run = char == "\\" ? run + 1 : 0
            if run > maxConsecutiveBackslashes { return true }
        }
        return false
    }
}
