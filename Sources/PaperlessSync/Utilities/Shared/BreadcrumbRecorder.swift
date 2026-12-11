// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// Always-on recorder for `Logger.warning`/`.error`/`.fault` (and `.sync`/`.upload` `.info`)
/// lines, independent of the "Verbose Logging" toggle that gates `FileLogger`. Feeds Export
/// Diagnostics' "breadcrumbs" section via `DiagnosticsExporter.recentBreadcrumbs`.
///
/// Bounded to roughly the last `maxLines` (300) lines: writes are counted since the file was
/// opened, and once that count exceeds `rewriteThreshold` (600) the file is rewritten down to its
/// last `maxLines` lines and the counter restarts at `maxLines`, so the next rewrite comes after
/// another `rewriteThreshold - maxLines` (300) writes rather than on every write.
///
/// Follows the same concurrency shape as `FileLogger` in this file: a `final class ...
/// @unchecked Sendable` guarded by a private serial `DispatchQueue`, synchronous file I/O
/// confined to that queue so callers (`Logger.warning` etc.) never block on disk.
final class BreadcrumbRecorder: @unchecked Sendable {
    static let maxLines = 300
    static let rewriteThreshold = 600
    static let truncateOnOpenSizeThreshold: UInt64 = 256 * 1024

    private let queue = DispatchQueue(label: "com.paperlesssync.breadcrumbs")
    private var fileURL: URL
    private var fileHandle: FileHandle?
    private var linesWrittenSinceOpen = 0
    private var disabled = false
    private var rewriteAttempts = 0
    private var rewriteSucceeded = false
    private var rewriteFailed = false
    private var consecutiveFailures = 0
    private var writesToSkip = 0

    private nonisolated(unsafe) static let dateFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.timeZone = TimeZone.current
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    var currentURL: URL {
        queue.sync { fileURL }
    }

    // periphery:ignore - test hook: path accessor for tests asserting on the recorder's location
    var currentFilePathForTesting: String {
        currentURL.path
    }

    convenience init() {
        self.init(url: Logger.breadcrumbLogURL())
    }

    init(url: URL) {
        self.fileURL = url
        queue.sync { openIfNeeded() }
    }

    // periphery:ignore - test hook: number of rewrite attempts so far
    var rewriteAttemptsForTesting: Int {
        queue.sync { rewriteAttempts }
    }

    // periphery:ignore - test hook: points the open descriptor at /dev/null so writes and syncs fail
    func invalidateDescriptorForTesting() {
        queue.sync {
            guard let handle = fileHandle else { return }
            let null = open("/dev/null", O_RDONLY)
            dup2(null, handle.fileDescriptor)
            close(null)
        }
    }

    // periphery:ignore - test hook: redirects the singleton recorder away from the real log file
    /// Points the recorder at a different file and resets its state. Test-only: production code
    /// always uses the `Application Support` location from `Logger.breadcrumbLogURL()`.
    func reconfigureForTesting(url: URL) {
        queue.sync {
            try? fileHandle?.close()
            fileHandle = nil
            fileURL = url
            disabled = false
            rewriteFailed = false
            consecutiveFailures = 0
            writesToSkip = 0
            linesWrittenSinceOpen = 0
            openIfNeeded()
        }
    }

    /// Enqueues a write. Never blocks the caller on disk I/O — the actual write happens on
    /// `queue`.
    func record(level: String, category: String, message: String) {
        queue.async { [weak self] in
            self?.write(level: level, category: category, message: message)
        }
    }

    /// Synchronous flush for tests (and `Logger.flush()`): drains any writes still queued and
    /// syncs the handle to disk.
    func flush() {
        queue.sync {
            try? fileHandle?.synchronize()
        }
    }

    // MARK: - Queue-confined

    /// Opens the file handle, refusing to follow a symlink at the destination — a symlink there
    /// would let another local process redirect these writes anywhere on disk. Callers must
    /// already be on `queue`.
    private func openIfNeeded() {
        guard fileHandle == nil, !disabled else { return }

        if isSymlink(at: fileURL) {
            disabled = true
            return
        }

        let logDir = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)

            if FileManager.default.fileExists(atPath: fileURL.path) {
                // Re-check right before touching an existing path: the symlink could have been
                // created between the guard above and here.
                if isSymlink(at: fileURL) {
                    disabled = true
                    return
                }
                if let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
                   let size = attrs[.size] as? UInt64,
                   size > Self.truncateOnOpenSizeThreshold, !rewriteFailed {
                    rewriteToLastLines(Self.maxLines)
                }
            } else {
                FileManager.default.createFile(atPath: fileURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
            }

            guard !disabled else { return }
            // A rewrite above may already have left a fresh handle open.
            guard fileHandle == nil else { return }
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            let handle = try FileHandle(forWritingTo: fileURL)
            _ = try? handle.seekToEnd()
            fileHandle = handle
        } catch {
            noteTransientFailure()
        }
    }

    /// Records a recoverable I/O failure and skips a growing number of writes before retrying.
    private func noteTransientFailure() {
        consecutiveFailures += 1
        writesToSkip = min(max(consecutiveFailures - 2, 0), 32)
    }

    private func isSymlink(at url: URL) -> Bool {
        if let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey]), values.isSymbolicLink == true {
            return true
        }
        // `resourceValues` can return false for a dangling symlink (the target doesn't exist),
        // so also check via lstat-backed attributesOfItem, which reports on the link itself.
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           attrs[.type] as? FileAttributeType == .typeSymbolicLink {
            return true
        }
        return false
    }

    private func write(level: String, category: String, message: String) {
        guard !disabled else { return }
        if writesToSkip > 0 {
            writesToSkip -= 1
            return
        }
        openIfNeeded()
        guard let handle = fileHandle else { return }

        let masked = Logger.maskPathsInText(message)
        let timestamp = Self.dateFormatter.string(from: Date())
        let line = "\(timestamp) \(level) [\(category)] \(masked)\n"
        guard let data = line.data(using: .utf8) else { return }

        do {
            try handle.write(contentsOf: data)
        } catch {
            try? fileHandle?.close()
            fileHandle = nil
            noteTransientFailure()
            return
        }
        consecutiveFailures = 0

        linesWrittenSinceOpen += 1
        if linesWrittenSinceOpen > Self.rewriteThreshold {
            rewriteToLastLines(Self.maxLines)
        }
    }

    /// Atomically rewrites the file, keeping only its last `count` lines. Callers must already be
    /// on `queue`.
    private func rewriteToLastLines(_ count: Int) {
        rewriteAttempts += 1
        rewriteSucceeded = false
        performRewrite(count)
        rewriteFailed = !rewriteSucceeded
        // A failed rewrite waits another `maxLines` writes before the next attempt.
        if rewriteFailed && !disabled { linesWrittenSinceOpen = Self.maxLines }
    }

    private func performRewrite(_ count: Int) {
        try? fileHandle?.close()
        fileHandle = nil

        guard let data = try? Data(contentsOf: fileURL) else {
            noteTransientFailure()
            return
        }
        let text = String(decoding: data, as: UTF8.self) // swiftlint:disable:this optional_data_string_conversion

        let kept = text.split(separator: "\n", omittingEmptySubsequences: true).suffix(count)
        let newContent = kept.isEmpty ? "" : kept.joined(separator: "\n") + "\n"

        // Sibling temp created 0600 (O_EXCL), then renamed over the log; never wider than 0600.
        let temp = fileURL.deletingLastPathComponent()
            .appendingPathComponent(".\(fileURL.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = open(temp.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        guard fd >= 0 else {
            noteTransientFailure()
            return
        }
        do {
            try FileHandle(fileDescriptor: fd, closeOnDealloc: true).write(contentsOf: Data(newContent.utf8))
        } catch {
            unlink(temp.path)
            noteTransientFailure()
            return
        }
        if isSymlink(at: fileURL) {
            unlink(temp.path)
            disabled = true
            return
        }
        if rename(temp.path, fileURL.path) != 0 {
            unlink(temp.path)
            noteTransientFailure()
            return
        }
        linesWrittenSinceOpen = count
        rewriteSucceeded = true

        if let handle = try? FileHandle(forWritingTo: fileURL) {
            _ = try? handle.seekToEnd()
            fileHandle = handle
        } else {
            noteTransientFailure()
        }
    }
}
