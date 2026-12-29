// SPDX-License-Identifier: GPL-3.0-only
//
//  SyncSettings+Rules.swift
//  Watch-path management, routing-rule editing, and the normalization/clamping applied to
//  values loaded from UserDefaults.
//
//  Split out of SyncSettings.swift, which is dominated by its stored-property declarations.

import Foundation
import PaperlessSyncShared

extension SyncSettings {
    /// Pulls every numeric setting back inside its supported range.
    ///
    /// These come from `UserDefaults`, which any process running as the user can rewrite, so a
    /// value read from disk is untrusted input — an out-of-range `maxConcurrentUploads` or a
    /// zero `debounceInterval` would otherwise reach the sync engine directly.
    func clampLoadedValuesToSafeRanges() {
        maxRetries = max(0, min(20, maxRetries))
        debounceInterval = max(0.5, min(300.0, debounceInterval))
        maxFileSizeMB = max(0, min(10_240, maxFileSizeMB))
        maxConcurrentUploads = max(1, min(10, maxConcurrentUploads))
        autoClearDays = max(0, min(3_650, autoClearDays))
        autoClearCount = max(0, min(100_000, autoClearCount))
    }

    /// Stores now minus `safetyMargin` seconds, so events still inside the stream latency are rescanned next launch.
    func updateLastRunTime(safetyMargin: TimeInterval = 0) {
        lastRunTime = Date().addingTimeInterval(-safetyMargin)
    }

    func addWatchPath(_ url: URL) -> Bool {
        // Enrolled before the bookmark is saved, so the scan it triggers already sees the date.
        WatchRootEnrollment.enroll(url.path)
        let saved = permissionManager.saveBookmark(for: url)
        if !saved && !watchPaths.contains(url.path) { WatchRootEnrollment.forget(url.path) }
        if saved {
            setRemovedRoots(removedRoots.subtracting(spellings(of: url.path)))
            recordResolvedSpellings(of: [url.path])
        }
        return saved
    }

    /// Stops watching `path` and drops its queued files that were never sent; files on disk are not touched.
    /// The returned task finishes once those files have left the queue.
    @discardableResult
    func removeWatchPath(_ path: String, queue: any SyncRepositoryProtocol) -> Task<Void, Never> {
        // Resolved before the bookmark goes, and kept: a late scan or a released claim can bring rows back.
        setRemovedRoots(removedRoots.union(spellings(of: path)))
        defaults.set(resolvedSpellings.filter { $0.key != path }, forKey: Keys.watchPathSpellings)
        WatchRootEnrollment.forget(path)
        permissionManager.removeBookmark(for: path)
        return Task { await dropRemovedUploads(from: queue) }
    }

    /// Drops the removed folders' queued files, starting over if the folders change meanwhile.
    func dropRemovedUploads(from queue: any SyncRepositoryProtocol) async {
        while !(await resolvedRemovedFolders().dropQueuedUploads(from: queue)) {}
    }

    func resolvedRemovedFolders() async -> RemovedFolders {
        await RemovedFolders.current { await self.removedFolders }
    }

    /// Makes no file-system calls: the sync engine reads it on the main actor every cycle.
    var removedFolders: RemovedFolders {
        let roots = removedRoots
        guard !roots.isEmpty else { return RemovedFolders() }
        let watched = watchPaths + unavailableWatchPaths
        let recorded = resolvedSpellings
        let keeping = watched + watched.flatMap { recorded[$0] ?? [] }
        return RemovedFolders(roots: roots.sorted(), keeping: keeping, revision: removedFoldersRevision)
    }

    private var removedRoots: Set<String> { Set(defaults.stringArray(forKey: Keys.removedWatchRoots) ?? []) }

    private func setRemovedRoots(_ roots: Set<String>) {
        defaults.set(roots.sorted(), forKey: Keys.removedWatchRoots)
        removedFoldersRevision.advance()
    }

    /// Remembers where each folder really is, since a link to it that breaks can no longer be followed.
    func recordResolvedSpellings(of paths: [String]) {
        var recorded = resolvedSpellings
        for path in paths {
            let resolved = WatchRootEnrollment.canonical(path)
            if resolved != path, recorded[path]?.contains(resolved) != true { recorded[path, default: []].append(resolved) }
        }
        if recorded != resolvedSpellings { defaults.set(recorded, forKey: Keys.watchPathSpellings) }
    }

    /// Saved folder path to every resolved path it has had while watched.
    private var resolvedSpellings: [String: [String]] {
        defaults.dictionary(forKey: Keys.watchPathSpellings) as? [String: [String]] ?? [:]
    }

    /// `path` as saved, as resolved now and as recorded while it was reachable.
    private func spellings(of path: String) -> [String] {
        [path, WatchRootEnrollment.canonical(path)] + (resolvedSpellings[path] ?? [])
    }

    /// Decodes the stored rules, or migrates the legacy pattern list when none are stored yet.
    static func loadExclusionRules(from defaults: UserDefaults) -> (rules: ExclusionRules, needsWrite: Bool) {
        if let data = defaults.data(forKey: Keys.exclusionRules) {
            do {
                let rules = try JSONDecoder().decode(ExclusionRules.self, from: data)
                if let restored = restoringNewCategories(to: rules, stored: data, from: defaults) { return (restored, true) }
                return (rules, false)
            } catch {
                Logger.error("Stored exclusion rules are unreadable; using legacy patterns, not overwriting: \(error)", log: .general)
                return (migratedRules(from: defaults), false)
            }
        }
        return (migratedRules(from: defaults), true)
    }

    /// Categories 1.0.3 does not know.
    private static let newCategories: Set<ExclusionCategory> = [
        .pdf, .wordProcessing, .spreadsheets, .presentations, .text, .otherTypes, .email
    ]

    /// `rules` as an older build rewrote them, with the saved choices for the new categories; else nil.
    /// Starts from the stored list, not the decoded one, which switches off types the older build left on.
    private static func restoringNewCategories(
        to rules: ExclusionRules, stored: Data, from defaults: UserDefaults
    ) -> ExclusionRules? {
        struct Stamp: Decodable { let version: Int?, categories: [String]? }
        guard let stamp = try? JSONDecoder().decode(Stamp.self, from: stored), stamp.version == nil,
              let saved = defaults.stringArray(forKey: Keys.exclusionRulesNewCategories) else { return nil }
        var restored = rules
        restored.categories = Set((stamp.categories ?? []).compactMap(ExclusionCategory.init(rawValue:)))
        restored.categories.subtract(newCategories)
        restored.categories.formUnion(saved.compactMap(ExclusionCategory.init(rawValue:)))
        return restored
    }

    private static func migratedRules(from defaults: UserDefaults) -> ExclusionRules {
        var rules = ExclusionRulesMigration.migrate(legacyPatterns: defaults.stringArray(forKey: Keys.excludePatterns))
        rules.categories.formUnion(ExclusionRules.notSupportedYet)
        return rules
    }

    static func storeExclusionRules(_ rules: ExclusionRules, in defaults: UserDefaults) {
        do {
            defaults.set(try JSONEncoder().encode(rules), forKey: Keys.exclusionRules)
            let skippedNew = rules.categories.intersection(newCategories).map(\.rawValue).sorted()
            defaults.set(skippedNew, forKey: Keys.exclusionRulesNewCategories)
        } catch {
            Logger.error("Failed to persist exclusion rules: \(error)", log: .general)
        }
    }

    func setCategory(_ category: ExclusionCategory, enabled: Bool) {
        if enabled { exclusionRules.categories.insert(category) } else { exclusionRules.categories.remove(category) }
    }

    /// Adds a rule unless the trimmed value is empty or the same kind and value already exists.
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

    /// Replaces the rule with the same id; a trimmed-empty value is rejected.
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
        guard let index = exclusionRules.customRules.firstIndex(where: { $0.id == id }),
              exclusionRules.customRules[index].needsReview else { return }
        exclusionRules.customRules[index].needsReview = false
    }

    func replaceExclusionRules(_ rules: ExclusionRules) {
        exclusionRules = rules
    }

    func setCorrespondentMapping(folder: String, correspondent: String) {
        let key = folder.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        correspondentMappings[key] = correspondent.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func removeCorrespondentMapping(folder: String) {
        correspondentMappings.removeValue(forKey: folder)
    }

    nonisolated static func normalizedPostUploadAction(_ rawValue: String) -> String {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return PostUploadAction(rawValue: trimmed)?.rawValue ?? PostUploadAction.keep.rawValue
    }

    nonisolated static func normalizedArchiveFolderPath(_ rawValue: String) -> String {
        PostUploadPathValidator.normalizedArchiveFolderPath(rawValue)
    }

    nonisolated static func normalizedMapping(_ rawValue: [String: String]) -> [String: String] {
        var normalized: [String: String] = [:]
        for (key, value) in rawValue {
            let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedValue = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedKey.isEmpty, !trimmedValue.isEmpty else { continue }
            normalized[trimmedKey] = trimmedValue
        }
        return normalized
    }

    /// The settings that get normalized on load and written back once, under one schema version.
    struct NormalizedConfig {
        let postUploadAction: String
        let archiveFolderPath: String
        let correspondentMappings: [String: String]
        let folderTagRules: [String: String]
        let filenameTagRules: [String: String]
        let filenameCorrespondentRules: [String: String]
        let documentTypeRules: [String: String]
    }

    /// Writes the normalized values back exactly once, guarded by the config schema version, so a
    /// later launch reads clean values instead of re-normalizing them on every start.
    static func persistNormalizedConfigIfNeeded(defaults: UserDefaults, config: NormalizedConfig) {
        let existingVersion = defaults.integer(forKey: Keys.configSchemaVersion)
        guard existingVersion < currentConfigSchemaVersion else { return }

        defaults.set(config.postUploadAction, forKey: Keys.postUploadAction)
        defaults.set(config.archiveFolderPath, forKey: Keys.archiveFolderPath)
        defaults.set(config.correspondentMappings, forKey: Keys.correspondentMappings)
        defaults.set(config.folderTagRules, forKey: Keys.folderTagRules)
        defaults.set(config.filenameTagRules, forKey: Keys.filenameTagRules)
        defaults.set(config.filenameCorrespondentRules, forKey: Keys.filenameCorrespondentRules)
        defaults.set(config.documentTypeRules, forKey: Keys.documentTypeRules)
        defaults.set(currentConfigSchemaVersion, forKey: Keys.configSchemaVersion)
    }
}
