// SPDX-License-Identifier: GPL-3.0-only
import Foundation

enum PostUploadPathValidator {
  // MARK: - Private Helpers

  /// Returns true when any "/"-separated component of the path is exactly "..".
  /// A ".." inside a longer name (e.g. `Archive..2026`) is an ordinary folder name.
  private static func containsTraversalAttempt(_ path: String) -> Bool {
    let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return false }
    return trimmed.split(separator: "/", omittingEmptySubsequences: true).contains("..")
  }

  /// Checks if the given path is a symbolic link.
  /// Returns true if the path exists and is a symlink, false otherwise.
  private static func isSymbolicLink(_ path: String) -> Bool {
    let fileManager = FileManager.default
    do {
      let attributes = try fileManager.attributesOfItem(atPath: path)
      if let type = attributes[.type] as? FileAttributeType {
        return type == .typeSymbolicLink
      }
    } catch {
      // File may not exist yet (during validation), or permission denied.
      // Return false to allow non-existent paths; symlink check is best-effort.
    }
    return false
  }

  /// Reduces a path to a form suitable for containment comparison on macOS volumes: symlinks
  /// resolved (including intermediate ones), canonical precomposed Unicode, and case folded
  /// (APFS is case-insensitive by default). On a case-sensitive volume this over-matches, which
  /// fails closed, the right direction for a check guarding against an infinite re-ingest loop.
  private static func comparablePath(_ path: String) -> String {
    URL(fileURLWithPath: path, isDirectory: true)
      .standardizedFileURL
      .resolvingSymlinksInPath()
      .path
      .precomposedStringWithCanonicalMapping
      .lowercased()
  }

  // MARK: - Public API

  static func normalizedArchiveFolderPath(_ path: String) -> String {
    let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "" }

    // Block directory traversal attempts
    if containsTraversalAttempt(trimmed) {
      return ""
    }

    let expanded = expandedPath(trimmed)
    // Relative paths stay relative so validationError can reject them.
    guard expanded.hasPrefix("/") else { return expanded }
    return URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL.path
  }

  /// Expands a leading `~` / `~/` to the user's home directory, after trimming whitespace.
  /// A relative archive folder path (e.g. `Archive`) resolves against the process's current
  /// working directory, which for a LaunchAgent-launched app is `/` — so `~` expansion has to
  /// happen before any other check, turning `~/Archive` into a legitimate absolute path.
  private static func expandedPath(_ path: String) -> String {
    (path.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
  }

  /// Resolves a user-entered archive-folder path to an absolute, standardized path suitable for
  /// filesystem operations: expands a leading `~`, rejects directory-traversal attempts, and
  /// requires the result to be absolute. Returns `nil` when the path is empty, contains a
  /// traversal attempt, or is still relative after tilde expansion — callers should treat `nil`
  /// the same as "archive folder not configured". This is the single normalization path shared
  /// by `validationError` and `SyncRouting.applyPostUploadAction`, so both agree on what a
  /// configured archive folder means.
  static func resolvedArchiveFolderPath(_ path: String) -> String? {
    let expanded = expandedPath(path)
    guard !expanded.isEmpty else { return nil }
    guard !containsTraversalAttempt(expanded) else { return nil }
    guard expanded.hasPrefix("/") else { return nil }
    return URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL.path
  }

  static func validationError(
    actionRawValue: String,
    archiveFolderPath: String,
    watchPaths: [String]
  ) -> String? {
    let action = PostUploadAction(rawValue: actionRawValue) ?? .keep
    guard action == .moveToArchive else { return nil }

    // Expand ~ before any other check
    let expanded = expandedPath(archiveFolderPath)

    guard !expanded.isEmpty else {
      return "Archive folder is not configured or contains invalid characters"
    }

    // Detect traversal attempts using URL standardization
    if containsTraversalAttempt(expanded) {
      return "Archive folder path contains invalid traversal characters (..)"
    }

    guard expanded.hasPrefix("/") else {
      return "Archive folder must be an absolute path (e.g. /Users/Test_User/Archive)"
    }

    guard let normalizedArchivePath = resolvedArchiveFolderPath(archiveFolderPath) else {
      return "Archive folder is not configured or contains invalid characters"
    }

    // Reject symbolic links
    if isSymbolicLink(normalizedArchivePath) {
      return "Archive folder cannot be a symbolic link"
    }

    // Validate archive is not inside any watched folder. An archive inside the watched tree
    // means every moved file is immediately re-detected by FSEvents and re-queued.
    let comparableArchivePath = comparablePath(normalizedArchivePath)
    for watchPath in watchPaths {
      let comparableWatchPath = comparablePath(watchPath)
      if comparableArchivePath == comparableWatchPath
        || comparableArchivePath.hasPrefix(comparableWatchPath + "/") {
        return "Archive folder cannot be inside a watched folder"
      }
    }

    return nil
  }
}
