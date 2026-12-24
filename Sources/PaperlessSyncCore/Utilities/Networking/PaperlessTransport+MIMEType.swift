// SPDX-License-Identifier: GPL-3.0-only
//
//  PaperlessTransport+MIMEType.swift
//  MIME-type admission control: allowlist, extension map and executable magic-byte detection.
//  An extension on the same actor, so isolation is unchanged.

import Foundation
import OSLog
import PaperlessSyncShared
import UniformTypeIdentifiers

extension PaperlessTransport {
    /// MIME types Paperless will accept an upload as. Anything not on this list is refused
    /// rather than sent as `application/octet-stream`, which the server rejects anyway.
    static let allowedMIMETypes: Set<String> = [
        "application/pdf",
        "image/jpeg",
        "image/png",
        "image/gif",
        "image/webp",
        "image/tiff",
        "text/plain",
        "application/msword",
        "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
        "application/vnd.ms-excel",
        "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
        // PowerPoint, and the OpenDocument formats — Paperless-ngx parses all of these via its
        // optional Tika add-on, same as the Word/Excel types above.
        "application/vnd.openxmlformats-officedocument.presentationml.presentation",
        "application/vnd.ms-powerpoint",
        "application/vnd.oasis.opendocument.text",
        "application/vnd.oasis.opendocument.spreadsheet",
        "application/vnd.oasis.opendocument.presentation",
        "application/rtf",
        "text/rtf"
    ]

    /// Executable and script content, refused regardless of what the file is named. Detected from
    /// magic bytes, so renaming a binary to `.pdf` does not get it past this check.
    private static let forbiddenExecutableMIMETypes: [String: String] = [
        "application/x-mach-binary": "Mach-O Executable",
        "application/x-executable": "ELF/Linux Executable",
        "application/x-msdownload": "Windows Executable",
        "application/x-sharedlib": "Shared Library",
        "text/x-shellscript": "Script"
    ]

    /// The two-byte "MZ" signature can start prose; it counts as executable content only when the
    /// extension is not a plain-text one.
    private static let weakMagicMIMETypes: Set<String> = ["application/x-msdownload"]

    private static let textExtensions: Set<String> = ["txt", "text", "md", "markdown", "rtf", "csv", "log"]

    private static let extensionMIMEMap: [String: String] = [
        "pdf": "application/pdf",
        "jpg": "image/jpeg",
        "jpeg": "image/jpeg",
        "png": "image/png",
        "gif": "image/gif",
        "webp": "image/webp",
        "tiff": "image/tiff",
        "tif": "image/tiff",
        "txt": "text/plain",
        "doc": "application/msword",
        "docx": "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
        "xls": "application/vnd.ms-excel",
        "xlsx": "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
        "pptx": "application/vnd.openxmlformats-officedocument.presentationml.presentation",
        "ppt": "application/vnd.ms-powerpoint",
        "odt": "application/vnd.oasis.opendocument.text",
        "ods": "application/vnd.oasis.opendocument.spreadsheet",
        "odp": "application/vnd.oasis.opendocument.presentation",
        "rtf": "application/rtf"
    ]

    /// Decides what MIME type to upload a file as, refusing anything not explicitly allowed.
    ///
    /// Content is trusted over the file name: magic bytes decide first, and only if they say
    /// nothing useful does the extension get a vote.
    internal nonisolated func mimeType(for url: URL) throws -> String {
        guard url.isFileURL else { throw NetworkError.badRequest("Invalid file URL") }
        let pathExtension = url.pathExtension.lowercased()

        if let magicMime = try? detectMimeTypeFromMagicBytes(url: url) {
            if !(Self.weakMagicMIMETypes.contains(magicMime) && Self.textExtensions.contains(pathExtension)) {
                try rejectIfExecutable(magicMime, url: url)
            }
            if Self.allowedMIMETypes.contains(magicMime) { return magicMime }
            Logger.info(
                "Detected MIME type '\(magicMime)' from magic bytes, but not in the allowlist. "
                    + "File: \(Logger.fileLabel(url.lastPathComponent))",
                log: .network
            )
        }

        if let mime = UTType(filenameExtension: pathExtension)?.preferredMIMEType {
            if mime == "text/rtf" { return "application/rtf" }
            if Self.allowedMIMETypes.contains(mime) { return mime }
            Logger.info(
                "UTType returned '\(mime)' for extension '.\(pathExtension)', but not in the allowlist. "
                    + "File: \(Logger.fileLabel(url.lastPathComponent))",
                log: .network
            )
        }

        if let fallbackMime = Self.extensionMIMEMap[pathExtension] { return fallbackMime }

        Logger.info(
            "Rejected file with a type that is not on the allowlist. "
                + "Extension: '\(pathExtension)'. File: \(Logger.fileLabel(url.lastPathComponent))",
            log: .network
        )
        throw NetworkError.badRequest("Unsupported file type: .\(pathExtension) (not in whitelist)")
    }

    private nonisolated func rejectIfExecutable(_ magicMime: String, url: URL) throws {
        guard let typeLabel = Self.forbiddenExecutableMIMETypes[magicMime] else { return }
        Logger.fault(
            "SECURITY: Blocked attempt to upload forbidden file: \(url.lastPathComponent) (Type: \(typeLabel))",
            log: .network
        )
        throw NetworkError.badRequest("Unsupported file type: \(typeLabel) (Security Block)")
    }

    nonisolated func detectMimeTypeFromMagicBytes(url: URL) throws -> String? {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        
        let data = try handle.read(upToCount: 8) ?? Data()
        guard data.count >= 2 else { return nil }
        
        let bytes = [UInt8](data)
        
        // PDF: %PDF
        if bytes.starts(with: [0x25, 0x50, 0x44, 0x46]) { return "application/pdf" }
        
        // JPEG: FF D8 FF
        if bytes.starts(with: [0xFF, 0xD8, 0xFF]) { return "image/jpeg" }
        
        // PNG: 89 50 4E 47
        if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "image/png" }
        
        // Mach-O: big-endian FEEDFACE/FEEDFACF, little-endian (native) CEFAEDFE/CFFAEDFE, fat CAFEBABE
        if bytes.starts(with: [0xFE, 0xED, 0xFA, 0xCE]) ||
           bytes.starts(with: [0xFE, 0xED, 0xFA, 0xCF]) ||
           bytes.starts(with: [0xCE, 0xFA, 0xED, 0xFE]) ||
           bytes.starts(with: [0xCF, 0xFA, 0xED, 0xFE]) ||
           bytes.starts(with: [0xCA, 0xFE, 0xBA, 0xBE]) {
            return "application/x-mach-binary"
        }
        
        // ELF: 7F 45 4C 46
        if bytes.starts(with: [0x7F, 0x45, 0x4C, 0x46]) { return "application/x-executable" }
        
        // PE (Windows): 4D 5A
        if bytes.starts(with: [0x4D, 0x5A]) { return "application/x-msdownload" }

        // Shebang (scripts): "#!" followed by "/" or by a space and "/"; prose like "#!note" is not one.
        if bytes.starts(with: [0x23, 0x21, 0x2F]) || bytes.starts(with: [0x23, 0x21, 0x20, 0x2F]) {
            return "text/x-shellscript"
        }

        return nil
    }
}
