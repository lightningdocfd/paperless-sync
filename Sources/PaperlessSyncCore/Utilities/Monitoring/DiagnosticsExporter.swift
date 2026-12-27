// SPDX-License-Identifier: GPL-3.0-only
import CryptoKit
import Foundation
import PaperlessSyncShared

struct DiagnosticsAppSnapshot {
    let isSyncing: Bool
    let isPaused: Bool
    let pauseReason: String?
    let pendingCount: Int
    let failedCount: Int
    let currentNetworkID: String?
    let networkConnected: Bool
    let networkPauseReason: String?
    let secondaryReachable: Bool
    let lowPowerMode: Bool
    let onBattery: Bool
}

enum DiagnosticsExporter {
    struct Bundle: Codable {
        let generatedAt: String
        let app: AppInfo
        let runtime: RuntimeState
        let config: ConfigSummary
        let queueHealth: QueueHealth
        let recentItems: [RecentItem]
        let breadcrumbs: [String]
    }

    struct AppInfo: Codable {
        let version: String
        let build: String
    }

    struct RuntimeState: Codable {
        let isSyncing: Bool
        let isPaused: Bool
        let pauseReason: String?
        let pendingCount: Int
        let failedCount: Int
        let networkConnected: Bool
        let currentNetworkID: String?
        let networkPauseReason: String?
        let secondaryReachable: Bool
        let lowPowerMode: Bool
        let onBattery: Bool
    }

    struct ConfigSummary: Codable {
        let paperlessURL: String
        let secondaryPaperlessURL: String?
        let useSecondaryURL: Bool
        let hasAPIToken: Bool
        let hasUsername: Bool
        let hasPassword: Bool
        let primaryHeaderKeys: [String]
        let secondaryHeaderKeys: [String]
        let watchPaths: [String]
        let enabledExclusionCategories: [String]
        let customExclusionRules: [String]
        let allowedExtensions: [String]
        let maxRetries: Int
        let debounceInterval: Double
        let maxConcurrentUploads: Int
        let maxFileSizeMB: Int
        let skipDuplicates: Bool
        let enableHashDedup: Bool
        let enableServerSideDedup: Bool
        let postUploadAction: String
        let archiveFolderPath: String?
        let archivePathIssue: String?
        let correspondentMappings: RuleSetSummary
        let folderTagRules: RuleSetSummary
        let filenameTagRules: RuleSetSummary
        let filenameCorrespondentRules: RuleSetSummary
        let documentTypeRules: RuleSetSummary
        let notificationsEnabled: Bool
        let notificationMode: String
        let autoPauseEnabled: Bool
        let allowedNetworkSSIDConfigured: Bool
        let pauseOnLowPowerMode: Bool
        let pauseOnBattery: Bool
    }

    /// Content-free description of a user-authored routing-rule set.
    ///
    /// Rule keys (folder names, filename patterns) and values (correspondents, tags, document
    /// types) are typed by the user and routinely name their employer or their clients, so the
    /// bundle carries only the shape of the configuration rather than any of its text. Counts,
    /// wildcard usage, empty values and key/value lengths are enough to diagnose what support
    /// actually sees — no rules configured, a rule with a blank value, a rule too short or too
    /// long to ever match — without shipping a single character the user wrote.
    struct RuleSetSummary: Codable {
        let count: Int
        let wildcardKeys: Int
        let emptyValues: Int
        let keyLengths: [Int]
        let valueLengths: [Int]
    }

    struct QueueHealth: Codable {
        let totalUploaded: Int
        let totalFailed: Int
        let totalSkipped: Int
        let totalPending: Int
        let totalBytes: Int64
        let avgRetries: Double
        let retryBacklog: Int
        let oldestPendingAgeSeconds: Double?
        let lastSuccessfulUploadAt: String?
    }

    struct RecentItem: Codable {
        let id: Int64
        let filePath: String
        let status: String
        let retries: Int
        let lastError: String?
        let skippedReason: String?
        let updatedAt: String
        let fileSize: Int64
        let hasFileHash: Bool
    }

    // periphery:ignore - entry points used by the settings UI and tests
    @MainActor
    static func export(
        to url: URL,
        settings: DiagnosticsSettingsSources,
        db: any SyncRepositoryProtocol,
        appSnapshot: DiagnosticsAppSnapshot,
        breadcrumbLines: Int = 80
    ) throws {
        // Reject symlinks to prevent sandbox escapes
        let resourceValues = try? url.resourceValues(forKeys: [.isSymbolicLinkKey])
        if resourceValues?.isSymbolicLink == true {
            throw NSError(
                domain: "DiagnosticsExporter", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Export destination cannot be a symbolic link."]
            )
        }

        let bundle = try makeBundle(
            settings: settings,
            db: db,
            appSnapshot: appSnapshot,
            breadcrumbLines: breadcrumbLines
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(bundle)

        try writeOwnerOnly(data, to: url)
    }

    /// Writes via a sibling temp file created 0600 (O_EXCL) and renames it into place, so the data is never visible wider than owner-only.
    static func writeOwnerOnly(_ data: Data, to url: URL) throws {
        let temp = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = open(temp.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        do {
            try FileHandle(fileDescriptor: fd, closeOnDealloc: true).write(contentsOf: data)
            guard rename(temp.path, url.path) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        } catch {
            unlink(temp.path)
            throw error
        }
    }

    // periphery:ignore - bundle builder exercised by tests
    @MainActor
    static func makeBundle(
        settings: DiagnosticsSettingsSources,
        db: any SyncRepositoryProtocol,
        appSnapshot: DiagnosticsAppSnapshot,
        breadcrumbLines: Int = 80
    ) throws -> Bundle {
        makeBundle(
            settings: settings, stats: try db.getStats(), history: try db.getHistory(limit: Self.namedHistoryLimit),
            nameSource: try db.getHistoryIncludingHidden(limit: Self.namedHistoryLimit),
            appSnapshot: appSnapshot, breadcrumbLines: breadcrumbLines)
    }

    /// Hashes the configured server hosts into the redactor so a bare mention of one in free text is masked.
    @MainActor
    static func makeRedactor(settings: DiagnosticsSettingsSources) -> DiagnosticsRedactor {
        let urls = [settings.connection.paperlessURL, settings.connection.secondaryPaperlessURL]
        let hosts = urls.compactMap {
            URLComponents(string: $0.trimmingCharacters(in: .whitespacesAndNewlines))?.host
        }
        let folders = settings.sync.watchPaths + [settings.sync.archiveFolderPath]
        let names = folders.map { ($0 as NSString).lastPathComponent }
        return DiagnosticsRedactor(knownHosts: hosts, knownNames: names)
    }

    /// Rows read to learn which file and folder names to mask; only the newest `shownHistoryCount` are exported.
    static let namedHistoryLimit = 500
    static let shownHistoryCount = 20

    /// Each row's filename, its stem and its folder name.
    static func knownNames(in history: [QueueItem]) -> [String] {
        history.flatMap { item -> [String] in
            let url = URL(fileURLWithPath: item.filePath)
            return [url.lastPathComponent, url.deletingPathExtension().lastPathComponent, url.deletingLastPathComponent().lastPathComponent]
        }
    }

    // periphery:ignore - bundle builder exercised by tests
    @MainActor
    static func makeBundle(
        settings: DiagnosticsSettingsSources,
        stats: UploadStats,
        history: [QueueItem],
        nameSource: [QueueItem] = [],
        appSnapshot: DiagnosticsAppSnapshot,
        breadcrumbLines: Int = 80
    ) -> Bundle {
        let redactor = makeRedactor(settings: settings)
        return makeBundle(
            config: makeConfigSummary(settings: settings, redactor: redactor), stats: stats, history: history,
            nameSource: nameSource, appSnapshot: appSnapshot, breadcrumbLines: breadcrumbLines, redactor: redactor)
    }

    /// Builds the bundle from already-captured values, so it can run off the main actor.
    static func makeBundle(
        config: ConfigSummary,
        stats: UploadStats,
        history: [QueueItem],
        nameSource: [QueueItem] = [],
        appSnapshot: DiagnosticsAppSnapshot,
        breadcrumbLines: Int = 80,
        redactor baseRedactor: DiagnosticsRedactor
    ) -> Bundle {
        // Names come from hidden rows too, so Clear History never un-masks a filename.
        let redactor = baseRedactor.addingKnownNames(knownNames(in: history + nameSource))
        return Bundle(
            generatedAt: iso8601(Date()),
            app: AppInfo(
                version: Foundation.Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev",
                build: Foundation.Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "dev"
            ),
            runtime: RuntimeState(
                isSyncing: appSnapshot.isSyncing,
                isPaused: appSnapshot.isPaused,
                pauseReason: appSnapshot.pauseReason.map(redactor.text),
                pendingCount: appSnapshot.pendingCount,
                failedCount: appSnapshot.failedCount,
                networkConnected: appSnapshot.networkConnected,
                currentNetworkID: maskedNetworkID(appSnapshot.currentNetworkID),
                networkPauseReason: appSnapshot.networkPauseReason.map(redactor.text),
                secondaryReachable: appSnapshot.secondaryReachable,
                lowPowerMode: appSnapshot.lowPowerMode,
                onBattery: appSnapshot.onBattery
            ),
            config: config,
            queueHealth: QueueHealth(
                totalUploaded: stats.totalUploaded,
                totalFailed: stats.totalFailed,
                totalSkipped: stats.totalSkipped,
                totalPending: stats.totalPending,
                totalBytes: stats.totalBytes,
                avgRetries: stats.avgRetries,
                retryBacklog: stats.retryBacklog,
                oldestPendingAgeSeconds: stats.oldestPendingAgeSeconds,
                lastSuccessfulUploadAt: stats.lastSuccessfulUploadAt.map(iso8601)
            ),
            recentItems: history.prefix(shownHistoryCount).map {
                RecentItem(
                    id: $0.id,
                    filePath: redactor.filePath($0.filePath),
                    status: $0.status.rawValue,
                    retries: $0.retries,
                    lastError: $0.lastError.map(redactor.text),
                    skippedReason: $0.skippedReason.map(redactor.text),
                    updatedAt: iso8601(Date(timeIntervalSince1970: $0.updatedAt)),
                    fileSize: $0.fileSize,
                    hasFileHash: $0.fileHash != nil
                )
            },
            breadcrumbs: recentBreadcrumbs(maxLines: breadcrumbLines, redactor: redactor)
        )
    }

    /// "kind (N characters)": the rule's text never leaves the machine.
    static func exclusionRuleSummary(_ rule: CustomExclusionRule) -> String {
        "\(rule.kind.rawValue) (\(rule.value.count) characters)"
    }

    @MainActor
    static func makeConfigSummary(
        settings: DiagnosticsSettingsSources, redactor: DiagnosticsRedactor? = nil
    ) -> ConfigSummary {
        let redactor = redactor ?? makeRedactor(settings: settings)
        let archivePath = PostUploadPathValidator.normalizedArchiveFolderPath(settings.sync.archiveFolderPath)

        return ConfigSummary(
            paperlessURL: redactor.serverURL(settings.connection.paperlessURL),
            secondaryPaperlessURL: settings.connection.secondaryPaperlessURL.isEmpty
                ? nil : redactor.serverURL(settings.connection.secondaryPaperlessURL),
            useSecondaryURL: settings.connection.useSecondaryURL,
            hasAPIToken: !settings.connection.apiToken.isEmpty,
            hasUsername: !settings.connection.username.isEmpty,
            hasPassword: !settings.connection.password.isEmpty,
            primaryHeaderKeys: settings.connection.primaryHeaders.keys.sorted(),
            secondaryHeaderKeys: settings.connection.secondaryHeaders.keys.sorted(),
            watchPaths: settings.sync.watchPaths.map(redactor.folderPath).sorted(),
            enabledExclusionCategories: settings.sync.exclusionRules.categories.map(\.displayName).sorted(),
            customExclusionRules: settings.sync.exclusionRules.customRules.map(exclusionRuleSummary),
            allowedExtensions: settings.sync.exclusionRules.allowedExtensions,
            maxRetries: settings.sync.maxRetries,
            debounceInterval: settings.sync.debounceInterval,
            maxConcurrentUploads: settings.sync.maxConcurrentUploads,
            maxFileSizeMB: settings.sync.maxFileSizeMB,
            skipDuplicates: settings.sync.skipDuplicates,
            enableHashDedup: settings.sync.enableHashDedup,
            enableServerSideDedup: settings.sync.enableServerSideDedup,
            postUploadAction: settings.sync.postUploadAction,
            archiveFolderPath: archivePath.isEmpty ? nil : redactor.folderPath(archivePath),
            archivePathIssue: PostUploadPathValidator.validationError(
                actionRawValue: settings.sync.postUploadAction,
                archiveFolderPath: archivePath,
                watchPaths: settings.sync.watchPaths
            ).map(redactor.text),
            correspondentMappings: summarizeRules(settings.sync.correspondentMappings),
            folderTagRules: summarizeRules(settings.sync.folderTagRules),
            filenameTagRules: summarizeRules(settings.sync.filenameTagRules),
            filenameCorrespondentRules: summarizeRules(settings.sync.filenameCorrespondentRules),
            documentTypeRules: summarizeRules(settings.sync.documentTypeRules),
            notificationsEnabled: settings.notification.notificationsEnabled,
            notificationMode: settings.notification.notificationMode,
            autoPauseEnabled: settings.sync.autoPauseEnabled,
            allowedNetworkSSIDConfigured: !settings.sync.allowedNetworkSSID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            pauseOnLowPowerMode: settings.power.pauseOnLowPowerMode,
            pauseOnBattery: settings.power.pauseOnBattery
        )
    }

}

extension DiagnosticsExporter {
    /// Shows credentials as [REDACTED] but keeps host and path; for on-screen display only, never the diagnostics bundle.
    static func redactedURL(_ rawURL: String) -> String {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed) else {
            return trimmed.isEmpty ? trimmed : "[UNPARSEABLE URL]"
        }

        var result = ""
        if let scheme = components.scheme {
            result += scheme + "://"
        }

        if components.user != nil || components.password != nil {
            let redactedUser = components.user != nil ? "[REDACTED]" : ""
            let redactedPassword = components.password != nil ? ":[REDACTED]" : ""
            result += redactedUser + redactedPassword + "@"
        }

        if let host = components.host {
            result += host
        }
        if let port = components.port {
            result += ":\(port)"
        }

        let path = components.percentEncodedPath.isEmpty ? components.path : components.percentEncodedPath
        result += path
        return result.isEmpty && !trimmed.isEmpty ? "[UNPARSEABLE URL]" : result
    }

    static func recentBreadcrumbs(maxLines: Int, redactor: DiagnosticsRedactor = DiagnosticsRedactor()) -> [String] {
        guard maxLines > 0 else { return [] }
        // Drain any breadcrumb writes still sitting on the recorder's background queue so a
        // just-logged warning/error shows up in the export rather than being lost to timing.
        Logger.flush()
        let url = Logger.currentBreadcrumbLogURL()

        // Reject symlinks
        if let resourceValues = try? url.resourceValues(forKeys: [.isSymbolicLinkKey]),
           resourceValues.isSymbolicLink == true {
            return []
        }

        guard let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8) else {
            return []
        }

        // The crash trace is a plain file in Application Support that any local process can write,
        // so its contents are untrusted free text on their way into a bundle the user believes is
        // redacted. Apply the same filter the log uses rather than embedding the lines verbatim.
        return Array(
            text
                .split(separator: "\n", omittingEmptySubsequences: true)
                .suffix(maxLines)
                .map { redactor.text(String($0)) }
        )
    }

    // periphery:ignore - test hook: lets tests locate the breadcrumb log DiagnosticsExporter reads
    /// Delegates to `Logger.breadcrumbLogURL()` — the recorder that writes this file and the
    /// exporter that reads it back must agree on exactly one location.
    static func breadcrumbLogURL() -> URL {
        Logger.breadcrumbLogURL()
    }

    static func iso8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

}

// MARK: - Redaction helpers

extension DiagnosticsExporter {
    /// Replaces a Wi-Fi SSID with a stable digest.
    ///
    /// An SSID is geolocation-grade PII — public databases map network names to street addresses —
    /// and NetworkMonitor already masks it before logging. A digest still answers the only question
    /// support needs from this field ("is the current network the configured one, and did it change
    /// between reports?") without naming the network. "Ethernet" is a fixed placeholder, not user data.
    static func maskedNetworkID(_ networkID: String?) -> String? {
        guard let networkID, !networkID.isEmpty else { return nil }
        if networkID == "Ethernet" { return networkID }
        let digest = SHA256.hash(data: Data(networkID.utf8)).map { String(format: "%02x", $0) }.joined()
        return "sha256:\(digest.prefix(12))"
    }

    /// Reduces a routing-rule dictionary to counts and shapes. See `RuleSetSummary`.
    static func summarizeRules(_ rules: [String: String]) -> RuleSetSummary {
        RuleSetSummary(
            count: rules.count,
            wildcardKeys: rules.keys.filter { $0.contains("*") || $0.contains("?") }.count,
            emptyValues: rules.values.filter { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.count,
            keyLengths: rules.keys.map(\.count).sorted(),
            valueLengths: rules.values.map(\.count).sorted()
        )
    }
}

/// The five settings objects a diagnostics export reads.
///
/// Grouped because they are always passed together and are all `any`-typed protocol existentials:
/// as five separate arguments, two of them could be swapped at a call site and still compile.
@MainActor
struct DiagnosticsSettingsSources {
    let connection: any ConnectionSettingsProtocol
    let sync: any SyncSettingsProtocol
    let notification: any NotificationSettingsProtocol
    let power: any PowerSettingsProtocol
}

extension DiagnosticsExporter {
    /// Same output as `export`; the settings are read on the main actor, everything else runs on a background thread.
    @MainActor
    static func exportOffMain(
        to url: URL,
        settings: DiagnosticsSettingsSources,
        db: any SyncRepositoryProtocol,
        appSnapshot: DiagnosticsAppSnapshot,
        breadcrumbLines: Int = 80
    ) async throws {
        let redactor = makeRedactor(settings: settings)
        let config = makeConfigSummary(settings: settings, redactor: redactor)
        try await Task.detached(priority: .userInitiated) {
            let bundle = makeBundle(
                config: config, stats: try db.getStats(), history: try db.getHistory(limit: Self.namedHistoryLimit),
                nameSource: try db.getHistoryIncludingHidden(limit: Self.namedHistoryLimit),
                appSnapshot: appSnapshot, breadcrumbLines: breadcrumbLines, redactor: redactor)
            try write(bundle, to: url)
        }.value
    }

    private static func write(_ bundle: Bundle, to url: URL) throws {
        let resourceValues = try? url.resourceValues(forKeys: [.isSymbolicLinkKey])
        if resourceValues?.isSymbolicLink == true {
            throw NSError(
                domain: "DiagnosticsExporter", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Export destination cannot be a symbolic link."]
            )
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try writeOwnerOnly(try encoder.encode(bundle), to: url)
    }
}
