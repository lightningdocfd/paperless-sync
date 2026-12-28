// SPDX-License-Identifier: GPL-3.0-only
import Darwin
import Foundation

/// What a file is sent as: the kind its magic bytes identify, else the kind its extension names.
enum FileTypeProbe: Equatable, Sendable {
    case type(ExclusionCategory)
    /// The contents are nothing the app can upload.
    case unsupported
    /// Missing, empty, not a file, not readable or not downloaded; the later steps deal with those.
    case unreadable

    /// Never opens a cloud placeholder, because reading one downloads it.
    static func probe(path: String) -> FileTypeProbe {
        let url = URL(fileURLWithPath: path)
        let named = UploadType.category(forFilename: url.lastPathComponent)
        // A type the app cannot send is judged by its name alone.
        if let named, named.group == .notSupportedYet { return .type(named) }
        let unopened = named.map(FileTypeProbe.type) ?? .unreadable
        // `lstat` does not follow a link, so neither a pipe nor a link to a placeholder is ever opened.
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              !FileMaterialization.isDataless(flags: info.st_flags),
              let header = UploadTypeDetector.header(ofFileAt: path), !header.isEmpty else { return unopened }
        let ext = url.pathExtension.lowercased()
        if named != nil {
            let sent = UploadTypeDetector.contentMIMEType(header: header, pathExtension: ext)
            return sent.flatMap(UploadType.category(forMIMEType:)).map(FileTypeProbe.type) ?? unopened
        }
        guard case .supported(let mimeType) = UploadTypeDetector.verdict(header: header, pathExtension: ext),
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

    /// Reads the contents only when a kind that can be sent is off, or the name does not say what the file is.
    func probe(path: String) -> FileTypeProbe {
        if !skippedCategories.contains(where: { $0.group == .upload }),
           let named = UploadType.category(forFilename: (path as NSString).lastPathComponent) {
            return .type(named)
        }
        return .probe(path: path)
    }

    /// The path rules, then the file's type.
    func reason(forLocalFile path: String) -> ExclusionReason? {
        reason(forPath: path) ?? typeReason(for: probe(path: path))
    }
}
