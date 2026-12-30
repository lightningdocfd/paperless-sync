// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// One kind of file and how it is sent to Paperless-ngx. `all` is the only place a type is declared:
/// the upload allowlist, the extension lookup and the rows in the What to Upload pane derive from it.
struct UploadType: Sendable {
    let category: ExclusionCategory
    let extensions: [String]
    /// nil for a type the app cannot upload yet.
    let mimeType: String?
    /// Other names macOS or the server may use for the same type.
    let aliases: [String]

    init(_ category: ExclusionCategory, _ extensions: [String], _ mimeType: String?, aliases: [String] = []) {
        self.category = category
        self.extensions = extensions
        self.mimeType = mimeType
        self.aliases = aliases
    }

    static let all: [UploadType] = [
        .init(.pdf, ["pdf"], "application/pdf"),
        .init(.images, ["jpg", "jpeg"], "image/jpeg"),
        .init(.images, ["png"], "image/png"),
        .init(.images, ["gif"], "image/gif"),
        .init(.images, ["tif", "tiff"], "image/tiff"),
        .init(.images, ["webp"], "image/webp"),
        .init(.images, ["bmp"], "image/bmp"),
        .init(.images, ["heic"], "image/heic"),
        .init(.wordProcessing, ["doc"], "application/msword"),
        .init(.wordProcessing, ["docx"], "application/vnd.openxmlformats-officedocument.wordprocessingml.document"),
        .init(.wordProcessing, ["odt"], "application/vnd.oasis.opendocument.text"),
        .init(.wordProcessing, ["rtf"], "application/rtf", aliases: ["text/rtf"]),
        .init(.spreadsheets, ["csv"], "text/csv"),
        .init(.spreadsheets, ["xls"], "application/vnd.ms-excel"),
        .init(.spreadsheets, ["xlsx"], "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"),
        .init(.spreadsheets, ["ods"], "application/vnd.oasis.opendocument.spreadsheet"),
        .init(.presentations, ["ppt"], "application/vnd.ms-powerpoint"),
        .init(.presentations, ["pptx"], "application/vnd.openxmlformats-officedocument.presentationml.presentation"),
        .init(.presentations, ["odp"], "application/vnd.oasis.opendocument.presentation"),
        // Paperless-ngx has no Markdown type; it stores Markdown as plain text.
        .init(.text, ["txt", "text", "md", "markdown"], "text/plain"),
        .init(.archives, ["zip", "tar", "gz", "rar", "7z", "bz2"], nil),
        .init(.audioVideo, ["mp3", "wav", "aac", "flac", "m4a", "mp4", "mov", "avi", "mkv", "wmv", "m4v"], nil),
        .init(.email, ["eml"], nil)
    ]

    /// MIME types the app sends. Anything else is refused rather than sent as `application/octet-stream`.
    static let allowedMIMETypes = Set(all.flatMap { type in type.mimeType.map { [$0] + type.aliases } ?? [] })

    private static let byExtension: [String: UploadType] = Dictionary(
        all.flatMap { type in type.extensions.map { ($0, type) } }, uniquingKeysWith: { first, _ in first })

    static func extensions(of category: ExclusionCategory) -> [String] {
        all.filter { $0.category == category }.flatMap(\.extensions)
    }

    static func mimeType(forExtension ext: String) -> String? { byExtension[ext]?.mimeType }

    static func category(forMIMEType mime: String) -> ExclusionCategory? {
        all.first { $0.mimeType == mime || $0.aliases.contains(mime) }?.category
    }

    /// The category the last extension names; nil for a missing or unknown extension.
    static func category(forFilename filename: String) -> ExclusionCategory? {
        guard let dot = filename.lastIndex(of: ".") else { return nil }
        return byExtension[filename[filename.index(after: dot)...].lowercased()]?.category
    }
}
