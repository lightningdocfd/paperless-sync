// SPDX-License-Identifier: GPL-3.0-only
import Darwin
import Foundation

/// What a file is, judged by its extension or, when that names no known type, by its contents.
enum FileTypeProbe: Equatable, Sendable {
    case type(ExclusionCategory)
    /// The contents are nothing the app can upload.
    case unsupported
    /// Missing, empty, not a file, not readable or not downloaded; the later steps deal with those.
    case unreadable

    /// Opens the file only when its extension names no known type, and never opens a cloud placeholder,
    /// because reading one downloads it.
    static func probe(path: String) -> FileTypeProbe {
        let url = URL(fileURLWithPath: path)
        if let category = UploadType.category(forFilename: url.lastPathComponent) { return .type(category) }
        // `lstat` does not follow a link, so neither a pipe nor a link to a placeholder is ever opened.
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              !FileMaterialization.isDataless(flags: info.st_flags),
              let header = UploadTypeDetector.header(ofFileAt: path), !header.isEmpty else { return .unreadable }
        let verdict = UploadTypeDetector.verdict(header: header, pathExtension: url.pathExtension.lowercased())
        guard case .supported(let mimeType) = verdict,
              let category = UploadType.category(forMIMEType: mimeType) else { return .unsupported }
        return .type(category)
    }
}

extension ExclusionEvaluator {
    /// Why a file that no path rule excludes still cannot be uploaded, or nil when it can.
    func typeReason(for probe: FileTypeProbe) -> ExclusionReason? {
        switch probe {
        case .type(let category):
            if skippedCategories.contains(category) { return .category(category) }
            return category.group == .notSupportedYet ? .unsupportedType : nil
        case .unsupported: return .unsupportedType
        case .unreadable: return nil
        }
    }

    /// The path rules, then the file's type.
    func reason(forLocalFile path: String) -> ExclusionReason? {
        reason(forPath: path) ?? typeReason(for: .probe(path: path))
    }
}
