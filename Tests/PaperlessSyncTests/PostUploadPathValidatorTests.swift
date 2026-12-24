// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing

@testable import PaperlessSyncCore

struct PostUploadPathValidatorTests {

  // MARK: - Valid Path Normalization Tests

  @Test func normalizedSimpleRelativePath() {
    let path = "Documents/Archive"
    let normalized = PostUploadPathValidator.normalizedArchiveFolderPath(path)

    #expect(!normalized.isEmpty, "Valid relative path should be normalized")
    #expect(normalized.hasSuffix("Documents/Archive") || normalized.hasSuffix("Documents\\Archive"),
        "Normalized path should contain folder components")
  }

  @Test func normalizedAbsolutePath() {
    let path = "/tmp/archive"
    let normalized = PostUploadPathValidator.normalizedArchiveFolderPath(path)

    #expect(normalized == "/tmp/archive", "Absolute path should be normalized")
  }

  @Test func normalizedPathWithWhitespace() {
    let path = "  Documents/Archive  "
    let normalized = PostUploadPathValidator.normalizedArchiveFolderPath(path)

    #expect(!normalized.isEmpty, "Path with whitespace should be trimmed and normalized")
    #expect(normalized.hasSuffix("Documents/Archive") || normalized.hasSuffix("Documents\\Archive"), "Whitespace should be trimmed")
  }

  @Test func normalizedPathWithNewlines() {
    let path = "\n\t/tmp/test\n\t"
    let normalized = PostUploadPathValidator.normalizedArchiveFolderPath(path)

    #expect(normalized == "/tmp/test", "Newlines and tabs should be trimmed")
  }

  // MARK: - Directory Traversal Rejection Tests

  @Test func rejectDirectoryTraversalParentRef() {
    let path = "/archive/../sensitive"
    let normalized = PostUploadPathValidator.normalizedArchiveFolderPath(path)

    #expect(normalized.isEmpty, "Path containing '..' should be rejected")
  }

  @Test func rejectDirectoryTraversalDoubleParentRef() {
    let path = "archive/../../outside"
    let normalized = PostUploadPathValidator.normalizedArchiveFolderPath(path)

    #expect(normalized.isEmpty, "Path with multiple '..' should be rejected")
  }

  @Test func rejectDirectoryTraversalAtStart() {
    let path = "../../../etc/passwd"
    let normalized = PostUploadPathValidator.normalizedArchiveFolderPath(path)

    #expect(normalized.isEmpty, "Path starting with '..' should be rejected")
  }

  @Test func rejectDirectoryTraversalInMiddle() {
    let path = "/var/www/../../../etc"
    let normalized = PostUploadPathValidator.normalizedArchiveFolderPath(path)

    #expect(normalized.isEmpty, "Path with '..' in middle should be rejected")
  }

  @Test func acceptCurrentDirectory() {
    // "." is current directory reference, not traversal
    let path = "./archive"
    let normalized = PostUploadPathValidator.normalizedArchiveFolderPath(path)

    #expect(!normalized.isEmpty, "Path with '.' (current directory) should be allowed")
  }

  // MARK: - Edge Cases

  @Test func emptyPath() {
    let path = ""
    let normalized = PostUploadPathValidator.normalizedArchiveFolderPath(path)

    #expect(normalized.isEmpty, "Empty path should return empty string")
  }

  @Test func onlyWhitespacePath() {
    let path = "   \t\n   "
    let normalized = PostUploadPathValidator.normalizedArchiveFolderPath(path)

    #expect(normalized.isEmpty, "Whitespace-only path should return empty string")
  }

  @Test func rootPath() {
    let path = "/"
    let normalized = PostUploadPathValidator.normalizedArchiveFolderPath(path)

    #expect(normalized == "/", "Root path should be normalized to '/'")
  }

  @Test func homeDirectoryPath() {
    let path = "~/Documents"
    let normalized = PostUploadPathValidator.normalizedArchiveFolderPath(path)

    #expect(!normalized.isEmpty, "Home directory path should be normalized")
  }

  // MARK: - Special Characters in Paths

  @Test func pathWithSpaces() {
    let path = "/Users/Test_User Doe/My Archive"
    let normalized = PostUploadPathValidator.normalizedArchiveFolderPath(path)

    #expect(normalized == "/Users/Test_User Doe/My Archive", "Spaces in path should be preserved")
  }

  @Test func pathWithUnicodeCharacters() {
    let path = "/Users/日本語/Archive"
    let normalized = PostUploadPathValidator.normalizedArchiveFolderPath(path)

    #expect(!normalized.isEmpty, "Unicode characters in path should be handled")
  }

  @Test func pathWithSpecialCharacters() {
    let path = "/archive-2024_v1.0"
    let normalized = PostUploadPathValidator.normalizedArchiveFolderPath(path)

    #expect(normalized == "/archive-2024_v1.0", "Special characters should be preserved")
  }

  // MARK: - Validation Error Tests

  @Test func validationErrorForTraversalInArchivePath() {
    let archivePath = "/tmp/../sensitive"
    let watchPaths = ["/Users/Documents"]
    let action = PostUploadAction.moveToArchive.rawValue

    let error = PostUploadPathValidator.validationError(
      actionRawValue: action,
      archiveFolderPath: archivePath,
      watchPaths: watchPaths
    )

    #expect(error != nil, "Should return error for traversal in archive path")
    #expect(error?.contains("invalid traversal") ?? false, "Error should mention traversal characters")
  }

  @Test func validationErrorForEmptyArchivePath() {
    let archivePath = "   "
    let watchPaths = ["/Users/Documents"]
    let action = PostUploadAction.moveToArchive.rawValue

    let error = PostUploadPathValidator.validationError(
      actionRawValue: action,
      archiveFolderPath: archivePath,
      watchPaths: watchPaths
    )

    #expect(error != nil, "Should return error for empty/unconfigured archive path")
    #expect(error?.contains("not configured") ?? false, "Error should mention archive not configured")
  }

  @Test func validationErrorForArchiveInsideWatchFolder() {
    let watchPaths = ["/Users/Documents"]
    let archivePath = "/Users/Documents/Archive"
    let action = PostUploadAction.moveToArchive.rawValue

    let error = PostUploadPathValidator.validationError(
      actionRawValue: action,
      archiveFolderPath: archivePath,
      watchPaths: watchPaths
    )

    #expect(error != nil, "Should return error when archive is inside watched folder")
    #expect(error?.contains("inside a watched folder") ?? false, "Error should explain archive cannot be inside watched folder")
  }

  @Test func validationErrorForArchiveAsSubfolderOfWatchFolder() {
    let watchPaths = ["/Users/Documents/Important"]
    let archivePath = "/Users/Documents/Important/old-files"
    let action = PostUploadAction.moveToArchive.rawValue

    let error = PostUploadPathValidator.validationError(
      actionRawValue: action,
      archiveFolderPath: archivePath,
      watchPaths: watchPaths
    )

    #expect(error != nil, "Should detect archive nested under watched folder")
  }

  @Test func noValidationErrorForValidArchivePath() {
    let watchPaths = ["/Users/Documents", "/Users/Pictures"]
    let archivePath = "/Users/Archive"
    let action = PostUploadAction.moveToArchive.rawValue

    let error = PostUploadPathValidator.validationError(
      actionRawValue: action,
      archiveFolderPath: archivePath,
      watchPaths: watchPaths
    )

    #expect(error == nil, "Should not return error for valid archive path outside watched folders")
  }

  @Test func noValidationErrorForKeepAction() {
    let watchPaths = ["/Users/Documents"]
    let archivePath = "/Users/Documents/Archive"  // Invalid location
    let action = PostUploadAction.keep.rawValue

    let error = PostUploadPathValidator.validationError(
      actionRawValue: action,
      archiveFolderPath: archivePath,
      watchPaths: watchPaths
    )

    #expect(error == nil, "Should not validate archive path for 'keep' action")
  }

  @Test func validationErrorWithMultipleWatchPaths() {
    let watchPaths = ["/Users/Documents", "/Users/Downloads", "/Users/Desktop"]
    let archivePath = "/Users/Downloads/OldFiles"
    let action = PostUploadAction.moveToArchive.rawValue

    let error = PostUploadPathValidator.validationError(
      actionRawValue: action,
      archiveFolderPath: archivePath,
      watchPaths: watchPaths
    )

    #expect(error != nil, "Should detect archive inside any of the watched folders")
  }

  @Test func validArchiveWithMultipleWatchPaths() {
    let watchPaths = ["/Users/Documents", "/Users/Downloads"]
    let archivePath = "/External/Archive"
    let action = PostUploadAction.moveToArchive.rawValue

    let error = PostUploadPathValidator.validationError(
      actionRawValue: action,
      archiveFolderPath: archivePath,
      watchPaths: watchPaths
    )

    #expect(error == nil, "Should allow archive outside all watched folders")
  }

  @Test func validationErrorForTraversalInArchivePathWithMultipleWatches() {
    let watchPaths = ["/Users/Documents", "/Users/Downloads"]
    let archivePath = "/Users/Documents/../../sensitive"
    let action = PostUploadAction.moveToArchive.rawValue

    let error = PostUploadPathValidator.validationError(
      actionRawValue: action,
      archiveFolderPath: archivePath,
      watchPaths: watchPaths
    )

    #expect(error != nil, "Should detect traversal even with multiple watch paths")
    #expect(error?.contains("invalid traversal") ?? false, "Error should mention traversal characters")
  }

  // MARK: - Path Normalization Edge Cases

  @Test func normalizePathWithDoubleSlashes() {
    let path = "/var//archive///files"
    let normalized = PostUploadPathValidator.normalizedArchiveFolderPath(path)

    #expect(!normalized.isEmpty, "Path with double slashes should be normalized")
    // macOS URL standardization should clean this up
  }

  @Test func normalizePathWithTrailingSlash() {
    let path = "/var/archive/"
    let normalized = PostUploadPathValidator.normalizedArchiveFolderPath(path)

    #expect(!normalized.isEmpty, "Path with trailing slash should be normalized")
  }

  // MARK: - resolvedArchiveFolderPath: relative paths must resolve against the process cwd

  @Test func resolvedRejectsRelativePath() {
    #expect(PostUploadPathValidator.resolvedArchiveFolderPath("Archive") == nil,
        "A relative path must not resolve — it would silently anchor to the process cwd")
  }

  @Test func resolvedRejectsRelativePathWithSubfolders() {
    #expect(PostUploadPathValidator.resolvedArchiveFolderPath("Documents/Archive") == nil)
  }

  @Test func resolvedExpandsHomeDirectoryTilde() {
    let resolved = PostUploadPathValidator.resolvedArchiveFolderPath("~/Archive")
    let expectedPrefix = NSHomeDirectory()

    #expect(resolved != nil, "A ~-prefixed path should expand to an absolute path")
    #expect(resolved == expectedPrefix + "/Archive")
  }

  @Test func resolvedExpandsBareTilde() {
    let resolved = PostUploadPathValidator.resolvedArchiveFolderPath("~")

    #expect(resolved == NSHomeDirectory())
  }

  @Test func resolvedLeavesAbsolutePathUnchanged() {
    #expect(PostUploadPathValidator.resolvedArchiveFolderPath("/tmp/archive") == "/tmp/archive")
  }

  @Test func resolvedRejectsEmptyPath() {
    #expect(PostUploadPathValidator.resolvedArchiveFolderPath("   ") == nil)
  }

  @Test func resolvedRejectsTraversal() {
    #expect(PostUploadPathValidator.resolvedArchiveFolderPath("/tmp/../sensitive") == nil)
  }

  // MARK: - validationError: relative paths and tilde expansion

  @Test func validationErrorForRelativeArchivePath() {
    let error = PostUploadPathValidator.validationError(
      actionRawValue: PostUploadAction.moveToArchive.rawValue,
      archiveFolderPath: "Archive",
      watchPaths: ["/Users/Documents"]
    )

    #expect(error == "Archive folder must be an absolute path (e.g. /Users/Test_User/Archive)")
  }

  @Test func validationErrorForRelativeArchivePathWithSubfolders() {
    let error = PostUploadPathValidator.validationError(
      actionRawValue: PostUploadAction.moveToArchive.rawValue,
      archiveFolderPath: "Documents/Archive",
      watchPaths: ["/Users/Documents"]
    )

    #expect(error == "Archive folder must be an absolute path (e.g. /Users/Test_User/Archive)")
  }

  @Test func validationErrorAcceptsTildeExpandedArchiveOutsideWatchFolder() {
    let error = PostUploadPathValidator.validationError(
      actionRawValue: PostUploadAction.moveToArchive.rawValue,
      archiveFolderPath: "~/PaperlessSyncTestArchiveOutsideWatch",
      watchPaths: ["/Users/Documents"]
    )

    #expect(error == nil, "A ~-expanded archive path outside every watched folder must be accepted")
  }

  @Test func validationErrorRejectsTildeExpandedArchiveInsideWatchFolder() {
    let home = NSHomeDirectory()
    let error = PostUploadPathValidator.validationError(
      actionRawValue: PostUploadAction.moveToArchive.rawValue,
      archiveFolderPath: "~/Watched/Archive",
      watchPaths: [home + "/Watched"]
    )

    #expect(error == "Archive folder cannot be inside a watched folder")
  }
}
