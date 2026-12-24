// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import OSLog

extension OSLog {
    private static let subsystem = "com.paperlesssync.macos"
    
    package static let general =         OSLog(subsystem: subsystem, category: "General")
    package static let fileMonitor =     OSLog(subsystem: subsystem, category: "FileMonitor")
    package static let database =        OSLog(subsystem: subsystem, category: "Database")
    package static let network =         OSLog(subsystem: subsystem, category: "Network")
    package static let sync =            OSLog(subsystem: subsystem, category: "Sync")
    package static let secureStorage =   OSLog(subsystem: subsystem, category: "SecureStorage")
    package static let upload =          OSLog(subsystem: subsystem, category: "Upload")
}

package enum Logger {
    private static let fileLogger = FileLogger()
    private static let breadcrumbRecorder = BreadcrumbRecorder()
    // Credentials following an auth-scheme keyword. The "Authorization:" prefix is optional because
    // request dumps and proxy responses frequently carry a bare "Token <secret>" or "Bearer <jwt>".
    // The value must be 8+ characters and contain at least one non-lowercase-letter character, so
    // ordinary prose ("Token expired", "Bearer authentication failed") survives untouched.
    private static let authHeaderRegex = try? NSRegularExpression(
        pattern: #"((?:(?i:authorization)\s*:\s*)?\b(?i:basic|token|bearer)\s+)((?=[^\s"']*[0-9A-Z_./+=~-])[^\s"']{8,})"#,
        options: []
    )
    // Header-style secrets that carry a bare value after a colon (X-Api-Token, X-Api-Key, ...).
    private static let secretHeaderRegex = try? NSRegularExpression(
        pattern: #"((?:x-api-token|x-api-key|x-auth-token|api-key|proxy-authorization)\s*:\s*)([^\r\n]+)"#,
        options: [.caseInsensitive]
    )
    private static let urlCredentialRegex = try? NSRegularExpression(pattern: "://([^/@:]+)(?::[^/@]+)?@", options: [])
    // Query parameters whose name *contains* a secret word, so access_token and refresh_token match too.
    private static let urlQuerySecretRegex = try? NSRegularExpression(
        pattern: #"([?&][A-Za-z0-9_.-]*(?:token|secret|api[_-]?key|key|password|credential)[A-Za-z0-9_.-]*=)([^&#\s]+)"#,
        options: [.caseInsensitive]
    )
    // JSON field redaction: "password":"value", "access_token":"value", "client_secret":"value", etc.
    private static let jsonFieldRegex = try? NSRegularExpression(
        pattern: #"("[A-Za-z0-9_-]*(?:password|passwd|token|secret|api[_-]?key|apikey|credential)[A-Za-z0-9_-]*"\s*:\s*")([^"]+)(")"#,
        options: [.caseInsensitive]
    )
    // Cookie headers are secrets in their entirety; a proxy that answers with a login page also
    // hands back the session cookie in the same exchange.
    private static let cookieHeaderRegex = try? NSRegularExpression(
        pattern: #"((?:set-)?cookie\s*:\s*)([^\r\n]+)"#,
        options: [.caseInsensitive]
    )
    // Login pages embed CSRF/session tokens in hidden inputs, and PaperlessTransport logs the first
    // 200 bytes of a non-JSON response body verbatim when it detects a proxy.
    private static let htmlTokenInputRegex = try? NSRegularExpression(
        pattern: #"(name\s*=\s*["'][^"']*(?:token|csrf|session|password)[^"']*["'][^>]{0,120}?value\s*=\s*["'])([^"']+)"#,
        options: [.caseInsensitive]
    )

    /// Strips credentials from a message before it is persisted or exported.
    ///
    /// Internal rather than private so the diagnostics bundle can reuse the same rules for the
    /// free-text it embeds — a bundle advertised as redacted must not use a weaker filter than the log.
    package static func redact(_ message: String) -> String {
        var redacted = message
        let range = NSRange(redacted.startIndex..., in: redacted)
        if let regex = authHeaderRegex {
            redacted = regex.stringByReplacingMatches(
                in: redacted, options: [], range: range, withTemplate: "$1[REDACTED]"
            )
        }

        if let regex = secretHeaderRegex {
            redacted = regex.stringByReplacingMatches(
                in: redacted, options: [], range: NSRange(redacted.startIndex..., in: redacted),
                withTemplate: "$1[REDACTED]"
            )
        }

        let credentialRange = NSRange(redacted.startIndex..., in: redacted)
        if let regex = urlCredentialRegex {
            redacted = regex.stringByReplacingMatches(
                in: redacted, options: [], range: credentialRange,
                withTemplate: "://[REDACTED]:[REDACTED]@"
            )
        }

        let queryRange = NSRange(redacted.startIndex..., in: redacted)
        if let regex = urlQuerySecretRegex {
            redacted = regex.stringByReplacingMatches(in: redacted, options: [], range: queryRange, withTemplate: "$1[REDACTED]")
        }

        let jsonRange = NSRange(redacted.startIndex..., in: redacted)
        if let regex = jsonFieldRegex {
            redacted = regex.stringByReplacingMatches(in: redacted, options: [], range: jsonRange, withTemplate: "$1[REDACTED]$3")
        }

        let cookieRange = NSRange(redacted.startIndex..., in: redacted)
        if let regex = cookieHeaderRegex {
            redacted = regex.stringByReplacingMatches(in: redacted, options: [], range: cookieRange, withTemplate: "$1[REDACTED]")
        }

        let htmlRange = NSRange(redacted.startIndex..., in: redacted)
        if let regex = htmlTokenInputRegex {
            redacted = regex.stringByReplacingMatches(in: redacted, options: [], range: htmlRange, withTemplate: "$1[REDACTED]")
        }
        return redacted
    }

    package static func safeURLString(_ rawURL: String) -> String {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed) else {
            return redact(trimmed)
        }

        var safe = ""
        if let scheme = components.scheme {
            safe += scheme + "://"
        }

        if components.user != nil || components.password != nil {
            let redactedUser = components.user != nil ? "[REDACTED]" : ""
            let redactedPassword = components.password != nil ? ":[REDACTED]" : ""
            safe += redactedUser + redactedPassword + "@"
        }

        if let host = components.host {
            safe += host
        }

        if let port = components.port {
            safe += ":\(port)"
        }

        let path = components.percentEncodedPath.isEmpty ? components.path : components.percentEncodedPath
        safe += path

        if let queryItems = components.queryItems, !queryItems.isEmpty {
            let redactedQuery = queryItems.map { item in
                let lowercased = item.name.lowercased()
                let shouldRedact = ["token", "secret", "api_key", "apikey", "key", "password"].contains(lowercased)
                return "\(item.name)=\(shouldRedact ? "[REDACTED]" : (item.value ?? ""))"
            }.joined(separator: "&")
            safe += "?\(redactedQuery)"
        }

        return redact(safe.isEmpty ? trimmed : safe)
    }

    package static func safeURLString(_ url: URL) -> String {
        safeURLString(url.absoluteString)
    }

    /// Mask file paths in logs by showing only the filename and masking the directory structure.
    package static func maskPath(_ path: String) -> String {
        guard !path.isEmpty else { return "" }
        let url = URL(fileURLWithPath: path)
        let filename = url.lastPathComponent
        if filename == "/" { return "/" }
        return ".../\(filename)"
    }

    // Start of an absolute local path in free text, anchored to the macOS top-level directories.
    private static let localPathAnchorRegex = try? NSRegularExpression(
        pattern: #"(?:(?<=file://)|(?<![A-Za-z0-9_.:/-]))/(?:Users|Volumes|private|tmp|var|Library|System|opt)/|(?<![A-Za-z0-9_.:/~-])~/"#,
        options: []
    )
    // Where a path's text ends: a quote or newline, a "]" before whitespace, a second path, or a URL.
    // The lookbehind lets each whitespace run start a match once, keeping the scan linear.
    private static let localPathBoundaryRegex = try? NSRegularExpression(
        pattern: #"["\x{201C}\x{201D}\n\r]|\](?=\s|$)|(?<![ \t])[ \t]+(?=/|\S*://)"#,
        options: []
    )

    /// Masks the directory portion of any local file path embedded in free text. Everything up to
    /// the last "/" before the path's end is replaced, so spaces and punctuation in folder names
    /// cannot leak; the text after that slash (the filename) is kept.
    package static func maskPathsInText(_ text: String) -> String {
        guard let anchors = localPathAnchorRegex, let boundaries = localPathBoundaryRegex else { return text }
        let source = text as NSString
        var output = ""
        var cursor = 0
        var searchFrom = 0
        while searchFrom < source.length {
            let searchRange = NSRange(location: searchFrom, length: source.length - searchFrom)
            guard let anchor = anchors.firstMatch(in: text, options: [], range: searchRange) else { break }
            let bodyStart = anchor.range.location + anchor.range.length
            let bodyRange = NSRange(location: bodyStart, length: source.length - bodyStart)
            let end = boundaries.firstMatch(in: text, options: [], range: bodyRange)?.range.location ?? source.length
            let region = NSRange(location: anchor.range.location, length: end - anchor.range.location)
            let lastSlash = source.range(of: "/", options: .backwards, range: region)
            output += source.substring(with: NSRange(location: cursor, length: anchor.range.location - cursor))
            output += ".../"
            cursor = lastSlash.location + 1
            searchFrom = max(end, cursor)
        }
        output += source.substring(from: cursor)
        return output
    }

    /// Writes an already-redacted message to the unified log.
    ///
    /// Dynamic strings are `<private>` by default; `%{public}@` opts out, leaving `redact()` as the
    /// only barrier between user documents and the system-wide log store. Debug builds keep the
    /// public marker for a readable Console; release builds keep the OS default. The full copy
    /// support receives is the 0600 file log. `alwaysPublic` overrides the release default for
    /// `.fault` only: faults describe engine state, not user documents, and stay triageable.
    private static func emit(
        _ type: OSLogType,
        _ log: OSLog,
        _ safeMessage: String,
        alwaysPublic: Bool = false
    ) {
        #if DEBUG
        os_log(type, log: log, "%{public}@", safeMessage)
        #else
        if alwaysPublic {
            os_log(type, log: log, "%{public}@", safeMessage)
        } else {
            os_log(type, log: log, "%@", safeMessage)
        }
        #endif
    }

    package static func debug(_ message: String, log: OSLog = .general) {
        let safeMessage = redact(message)
        emit(.debug, log, safeMessage)
        fileLogger.log("DEBUG", message: safeMessage)
    }

    package static func info(_ message: String, log: OSLog = .general) {
        let safeMessage = redact(message)
        emit(.info, log, safeMessage)
        fileLogger.log("INFO", message: safeMessage)
        // Info is chatty, so only .sync/.upload info lines are breadcrumb-worthy — they capture
        // the normal upload lifecycle a crash report needs, without the noise of every other
        // category logged at .info.
        if log === OSLog.sync || log === OSLog.upload {
            breadcrumbRecorder.record(level: "INFO", category: categoryName(for: log), message: safeMessage)
        }
    }

    package static func warning(_ message: String, log: OSLog = .general) {
        let safeMessage = redact(message)
        emit(.default, log, safeMessage)
        fileLogger.log("WARNING", message: safeMessage)
        breadcrumbRecorder.record(level: "WARNING", category: categoryName(for: log), message: safeMessage)
    }

    package static func error(_ message: String, log: OSLog = .general) {
        let safeMessage = redact(message)
        emit(.error, log, safeMessage)
        fileLogger.log("ERROR", message: safeMessage)
        breadcrumbRecorder.record(level: "ERROR", category: categoryName(for: log), message: safeMessage)
    }

    package static func fault(_ message: String, log: OSLog = .general) {
        let safeMessage = redact(message)
        emit(.fault, log, safeMessage, alwaysPublic: true)
        fileLogger.log("FAULT", message: safeMessage)
        breadcrumbRecorder.record(level: "FAULT", category: categoryName(for: log), message: safeMessage)
    }

    /// Maps a known `OSLog` static instance back to its display name for the breadcrumb line.
    /// `OSLog` exposes no public accessor for the category string it was created with, so this
    /// compares by reference identity against the fixed set of statics declared above — every
    /// call site passes one of those statics (the `log:` parameter default is `.general`).
    private static func categoryName(for log: OSLog) -> String {
        if log === OSLog.sync { return "Sync" }
        if log === OSLog.upload { return "Upload" }
        if log === OSLog.network { return "Network" }
        if log === OSLog.database { return "Database" }
        if log === OSLog.fileMonitor { return "FileMonitor" }
        if log === OSLog.secureStorage { return "SecureStorage" }
        return "General"
    }

    /// Traces crashes to the crash log for debugging.
    package static func trace(_ message: String, file: String = #file, line: Int = #line) {
        let filename = (file as NSString).lastPathComponent
        let logMessage = "[\(filename):\(line)] \(redact(message))"
        fileLogger.log("TRACE", message: logMessage)
    }

    package static func logSyncEvent(_ event: SyncEvent) {
        info(event.message, log: .sync)
    }

    /// A short salted hash (the diagnostics redactor's random, unstored salt) that labels a file in log lines without its name.
    package static func fileLabel(_ filename: String) -> String {
        "file-" + fileLabelRedactor.shortHash(filename)
    }

    private static let fileLabelRedactor = DiagnosticsRedactor()

    package static func flush() {
        fileLogger.flush()
        breadcrumbRecorder.flush()
    }

    package static func readRecentLogs(limit: Int = 1000) -> [String] {
        return fileLogger.readRecentLogs(limit: limit)
    }

    // periphery:ignore - test hook: path accessor for tests asserting on the active log file
    static func supportLogFilePathForTesting() -> String? {
        fileLogger.currentLogFilePath
    }

    /// The always-on breadcrumb trail location: `Application Support/PaperlessSync/paperlesssync_crash_trace.log`.
    /// Single source of truth for both the recorder (this file) and `DiagnosticsExporter`, which
    /// reads the file back for Export Diagnostics.
    package static func breadcrumbLogURL() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return appSupport
            .appendingPathComponent("PaperlessSync", isDirectory: true)
            .appendingPathComponent("paperlesssync_crash_trace.log")
    }

    // periphery:ignore - test hook: path accessor for tests asserting on the breadcrumb file
    static func breadcrumbLogFilePathForTesting() -> String {
        breadcrumbRecorder.currentFilePathForTesting
    }

    /// The location the recorder is *currently* writing to — the production
    /// `Application Support` path unless a test has redirected it via
    /// `configureBreadcrumbRecorderForTesting`. `DiagnosticsExporter.recentBreadcrumbs` reads
    /// from here (rather than the fixed `breadcrumbLogURL()`) so a test-redirected recorder and
    /// the export it feeds always agree on where the file lives.
    package static func currentBreadcrumbLogURL() -> URL {
        breadcrumbRecorder.currentURL
    }

    // periphery:ignore - test hook: redirects the breadcrumb recorder away from the real log file
    /// Redirects the breadcrumb recorder to a temporary file so tests never touch the real
    /// crash-trace log shared with the installed app. Mirrors the pattern `FileLogger` tests use
    /// by constructing their own instance with a `directory:` override — `breadcrumbRecorder` is
    /// a fixed `Logger` singleton, so redirection is a reconfigure call instead of a fresh init.
    static func configureBreadcrumbRecorderForTesting(url: URL) {
        breadcrumbRecorder.reconfigureForTesting(url: url)
    }

    // periphery:ignore - test hook: forces a synchronous flush so tests can assert on file content
    static func flushBreadcrumbsForTesting() {
        breadcrumbRecorder.flush()
    }
}

// Simplified SyncEvent enum for Logger
package enum SyncEvent {
    case cycleStart(id: UUID)
    case cycleEnd(id: UUID, successCount: Int, failedCount: Int, skippedCount: Int, duration: TimeInterval)
    case itemStarted(id: Int64, path: String)
    case itemFinished(id: Int64, path: String, duration: TimeInterval)
    case itemFailed(id: Int64, path: String, error: String)
    case itemSkipped(id: Int64, path: String, reason: String)
    case circuitBreakerTripped(reason: String, lockoutSeconds: Int)
    case circuitBreakerReset
    case snapshotRefresh(itemCount: Int)

    package var message: String {
        switch self {
        case .cycleStart(let id):
            return "SYNC_CYCLE_START [ID: \(id.uuidString.prefix(8))]"
        case .cycleEnd(let id, let succeeded, let failed, let skipped, let duration):
            let elapsed = String(format: "%.2fs", duration)
            return "SYNC_CYCLE_END [ID: \(id.uuidString.prefix(8))] [Success: \(succeeded)] "
                + "[Failed: \(failed)] [Skipped: \(skipped)] [Duration: \(elapsed)]"
        case .itemStarted(let id, let path):
            return "ITEM_START [ID: \(id)] [Path: \(Logger.maskPath(path))]"
        case .itemFinished(let id, let path, let duration):
            return "ITEM_SUCCESS [ID: \(id)] [Path: \(Logger.maskPath(path))] [Duration: \(String(format: "%.2fs", duration))]"
        case .itemFailed(let id, let path, let err):
            return "ITEM_FAILED [ID: \(id)] [Path: \(Logger.maskPath(path))] [Error: \(err)]"
        case .itemSkipped(let id, let path, let reason):
            return "ITEM_SKIPPED [ID: \(id)] [Path: \(Logger.maskPath(path))] [Reason: \(reason)]"
        case .circuitBreakerTripped(let reason, let lockout):
            return "CIRCUIT_BREAKER_TRIPPED [Reason: \(reason)] [Lockout: \(lockout)s]"
        case .circuitBreakerReset:
            return "CIRCUIT_BREAKER_RESET"
        case .snapshotRefresh(let count):
            return "SNAPSHOT_REFRESH [Items: \(count)]"
        }
    }
}

final class FileLogger: @unchecked Sendable {
    /// The single UserDefaults key that gates verbose file logging. `SyncSettings` (the
    /// "Verbose Logging" toggle in Logs view) persists to this exact key so the two agree.
    static let enableSupportLoggingKey = "enableSupportLogging"

    private var fileHandle: FileHandle?
    private let queue = DispatchQueue(label: "com.paperlesssync.filelogger")
    /// Set once a symlink is found where the log belongs; file logging stays off for the run.
    private var fileLoggingRefused = false
    private var logFileURL: URL?
    private let testOverrideEnabled: Bool
    private let debugDefault: Bool
    private let environmentEnabled: Bool

    /// Read live on every check (not cached) so toggling "Verbose Logging" takes effect
    /// immediately, without an app restart. `UserDefaults` reads are thread-safe, so this is
    /// safe to call from `queue` as well as from the main actor.
    private var isEnabled: Bool {
        testOverrideEnabled || debugDefault || environmentEnabled
            || SettingsStore.defaults.bool(forKey: FileLogger.enableSupportLoggingKey)
    }

    private nonisolated(unsafe) static let dateFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.timeZone = TimeZone.current
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    
    static let defaultMaxLogSize: UInt64 = 5 * 1024 * 1024

    /// Size at which the active log is rotated. Instance-level so tests can drive rotation
    /// against a small threshold instead of writing 5 MB into the user's real log.
    private let maxLogSize: UInt64

    // periphery:ignore - path accessor used by supportLogFilePathForTesting() and directly by tests
    var currentLogFilePath: String? { logFileURL?.path }

    convenience init() {
        self.init(directory: nil, maxLogSize: FileLogger.defaultMaxLogSize)
    }

    /// - Parameters:
    ///   - directory: Where to write the log. `nil` uses Application Support — the production
    ///     path. Tests pass a temporary directory so they neither read nor rotate the shared log
    ///     that other tests assert against.
    ///   - maxLogSize: Rotation threshold in bytes.
    init(directory: URL?, maxLogSize: UInt64 = FileLogger.defaultMaxLogSize) {
        self.maxLogSize = maxLogSize

        #if DEBUG
        self.debugDefault = true
        #else
        self.debugDefault = false
        #endif

        self.environmentEnabled = ProcessInfo.processInfo.environment["PAPERLESSSYNC_ENABLE_SUPPORT_LOGGING"] == "1"
        // An explicit directory means a caller (a test) is driving this deliberately; honour it
        // regardless of the ambient support-logging setting.
        self.testOverrideEnabled = directory != nil

        let logDir: URL
        if let directory {
            logDir = directory
        } else {
            let supportDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            logDir = supportDirectory
                .appendingPathComponent("PaperlessSync", isDirectory: true)
                .appendingPathComponent("Logs", isDirectory: true)
        }
        self.logFileURL = logDir.appendingPathComponent("paperlesssync.log")

        // Open eagerly when already enabled at construction time (debug builds, the env var, or
        // a test's directory override). If logging is only enabled *later* — the common release
        // build case, where the user flips "Verbose Logging" on mid-run — `openFileHandleIfNeeded()`
        // opens it lazily on the first subsequent `log()` call instead of requiring a restart.
        if isEnabled {
            openFileHandleIfNeeded()
        }
    }

    /// Creates the log directory/file and opens the handle if not already open. Safe to call
    /// repeatedly; only does work once. Callers must already be on `queue`, or (as in `init`)
    /// be certain nothing else can be concurrently accessing this instance yet.
    private func openFileHandleIfNeeded() {
        guard fileHandle == nil, !fileLoggingRefused, let logFile = logFileURL else { return }
        let logDir = logFile.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
            if Self.isSymlink(logDir) || Self.isSymlink(logFile) {
                refuseFileLogging(); return
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: logDir.path)
            if !FileManager.default.fileExists(atPath: logFile.path) {
                FileManager.default.createFile(atPath: logFile.path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            // Applied unconditionally: a log left behind by an earlier build (or by a rotation that
            // did not set a mode) keeps its 0644 permissions for the rest of its life otherwise.
            if Self.isSymlink(logFile) { refuseFileLogging(); return }
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: logFile.path)
            let handle = try FileHandle(forWritingTo: logFile)
            _ = try? handle.seekToEnd()
            self.fileHandle = handle
            os_log(.info, "FileLogger: Logging to %{public}@", logFile.path)
        } catch {
            os_log(.error, "Failed to initialize file logger: %{public}@", error.localizedDescription)
        }
    }
    
    /// True when `url` itself (not its target) is a symbolic link, judged with lstat.
    private static func isSymlink(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFLNK
    }

    /// Stops file logging for this run after finding a symlink where the log or its directory belongs.
    private func refuseFileLogging() {
        fileLoggingRefused = true
        try? fileHandle?.close()
        fileHandle = nil
        os_log(.error, "FileLogger: log path is a symlink; file logging disabled")
    }

    deinit {
        try? fileHandle?.close()
    }
    
    func log(_ level: String, message: String) {
        guard isEnabled else { return }
        queue.async { [weak self] in
            guard let self = self else { return }
            // Lazily opens the handle the first time logging is enabled mid-run (e.g. the user
            // just flipped "Verbose Logging" on), rather than requiring a restart.
            self.openFileHandleIfNeeded()
            guard self.fileHandle != nil else { return }

            let timestamp = FileLogger.dateFormatter.string(from: Date())
            let logMessage = "[\(timestamp)] [\(level)] \(message)\n"

            guard let data = logMessage.data(using: .utf8) else { return }

            self.rotateIfNeeded()

            // Read `fileHandle` *after* rotating. Rotation closes the current handle and installs
            // a new one, so a handle captured before this line would be closed by the time we
            // write — and `FileHandle.write(_:)` signals that by raising an Objective-C exception,
            // which Swift cannot catch, crashing the app the first time a log crossed 5 MB.
            // `write(contentsOf:)` is the throwing variant, so a failure here degrades to a lost
            // log line instead of taking the process down.
            guard let handle = self.fileHandle else { return }
            do {
                try handle.write(contentsOf: data)
            } catch {
                os_log(.error, "FileLogger: failed to write log line: %{public}@", error.localizedDescription)
            }
        }
    }

    func flush() {
        guard isEnabled else { return }
        queue.sync {
            try? fileHandle?.synchronize()
        }
    }
    
    private func rotateIfNeeded() {
        guard let url = logFileURL else { return }
        if Self.isSymlink(url) { return refuseFileLogging() }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? UInt64,
              size > maxLogSize else { return }
        
        try? fileHandle?.close()
        
        let rotatedURL = url.deletingPathExtension().appendingPathExtension("1.log")
        try? FileManager.default.removeItem(at: rotatedURL)
        do {
            try FileManager.default.moveItem(at: url, to: rotatedURL)
        } catch {
            // Rotation failed: keep appending to the existing log instead of recreating it.
            fileHandle = try? FileHandle(forWritingTo: url)
            _ = try? fileHandle?.seekToEnd()
            return
        }

        // Re-apply the 0600 mode set at init: createFile honours the process umask, so a rotated
        // log would otherwise come back as 0644 and expose every subsequent line to other users.
        FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: rotatedURL.path)
        if Self.isSymlink(url) { return refuseFileLogging() }
        fileHandle = try? FileHandle(forWritingTo: url)
        _ = try? fileHandle?.seekToEnd()
    }

    func readRecentLogs(limit: Int) -> [String] {
        guard isEnabled else { return [] }
        guard let url = logFileURL else { return [] }
        return readLines(at: url, limit: limit)
    }

    private func readLines(at url: URL, limit: Int) -> [String] {
        if Self.isSymlink(url) { return ["<Failed to read log file>"] }
        guard let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8) else {
            return ["<Failed to read log file>"]
        }

        return Array(
            text.split(separator: "\n", omittingEmptySubsequences: true)
                .suffix(limit)
                .map(String.init)
        )
    }
}
