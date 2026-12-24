// SPDX-License-Identifier: GPL-3.0-only
//
//  PaperlessTransport+UploadScratch.swift
//  The scratch directory multipart bodies are written into, and its stale-file sweep.
//  An extension on the same actor, so isolation is unchanged.

import Foundation
import OSLog
import PaperlessSyncShared
import Synchronization

extension PaperlessTransport {
    // MARK: - Upload Scratch

    /// Test-only override for `uploadScratchDirectory`. Never set outside tests.
    ///
    /// Backed by a lock rather than a bare global `var`: Swift 6 treats nonisolated mutable
    /// global state as a data-race error, and this is read from actor-isolated upload code while
    /// tests may set it from elsewhere.
    private static let uploadScratchDirectoryOverrideStorage = Mutex<URL?>(nil)

    static var uploadScratchDirectoryOverride: URL? {
        get { uploadScratchDirectoryOverrideStorage.withLock { $0 } }
        set { uploadScratchDirectoryOverrideStorage.withLock { $0 = newValue } }
    }

    /// The directory multipart upload bodies are written into.
    ///
    /// A dedicated subdirectory of `NSTemporaryDirectory()` rather than writing loose UUID-named
    /// files straight into TMPDIR: it lets a crash-recovery sweep find and remove stale copies of
    /// uploaded documents without touching anything else that happens to live in TMPDIR.
    static var uploadScratchDirectory: URL {
        if let override = uploadScratchDirectoryOverride {
            return override
        }
        return FileManager.default.temporaryDirectory.appendingPathComponent(
            "PaperlessSyncUploads",
            isDirectory: true
        )
    }

    /// Creates the scratch directory (mode 0700) if it does not already exist, and returns it.
    ///
    /// Also re-asserts 0700 on a directory that already existed: document bytes land in here
    /// between being read off disk and handed to URLSession, so a stale copy of this directory
    /// left over with looser permissions (an older app version, or anything else that happened to
    /// create `PaperlessSyncUploads` first) must not silently keep those permissions forever.
    @discardableResult
    static func ensureUploadScratchDirectoryExists() throws -> URL {
        let directory = uploadScratchDirectory
        try removeUntrustedScratchRoot(directory)
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory)
        if !exists || !isDirectory.boolValue {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } else {
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        }
        return directory
    }

    /// Removes the scratch root itself when it is a symlink or owned by another user, so it is never followed.
    private static func removeUntrustedScratchRoot(_ directory: URL) throws {
        var info = stat()
        guard lstat(directory.path, &info) == 0 else { return }
        let isSymlink = (info.st_mode & S_IFMT) == S_IFLNK
        guard isSymlink || info.st_uid != getuid() else { return }
        Logger.warning("Replacing untrusted upload scratch directory", log: .general)
        try FileManager.default.removeItem(at: directory)
    }

    /// Removes regular files from the upload scratch directory whose modification date is older
    /// than `olderThan` seconds. Best-effort: never follows symlinks, never touches anything
    /// outside the scratch directory, and swallows/logs errors instead of throwing, since a
    /// crash-recovery sweep at startup must never itself be able to fail startup.
    static func purgeStaleUploadScratch(olderThan: TimeInterval = 3600, now: Date = Date()) {
        let directory = uploadScratchDirectory
        let fileManager = FileManager.default
        do { try removeUntrustedScratchRoot(directory) } catch { return }

        let entries: [URL]
        do {
            entries = try fileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey],
                options: [.skipsSubdirectoryDescendants]
            )
        } catch {
            // Most commonly "directory doesn't exist yet" — nothing to purge.
            return
        }

        for url in entries {
            do {
                let values = try url.resourceValues(
                    forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]
                )
                // Skip anything that isn't a plain regular file — in particular, never follow or
                // remove a symlink, even one pointing outside the scratch directory.
                guard values.isSymbolicLink != true, values.isRegularFile == true else { continue }
                guard let modificationDate = values.contentModificationDate else { continue }
                guard now.timeIntervalSince(modificationDate) > olderThan else { continue }
                try fileManager.removeItem(at: url)
            } catch {
                Logger.warning(
                    "Failed to purge stale upload scratch file \(Logger.fileLabel(url.lastPathComponent)): \(error.localizedDescription)",
                    log: .general
                )
            }
        }
    }
}
