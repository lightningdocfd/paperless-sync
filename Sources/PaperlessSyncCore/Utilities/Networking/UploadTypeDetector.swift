// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import UniformTypeIdentifiers

/// Decides what a file would be uploaded as. Content is trusted over the file name: magic bytes decide
/// first, and only if they say nothing useful does the extension get a vote.
enum UploadTypeDetector {
    enum Verdict: Equatable, Sendable {
        case supported(mimeType: String)
        /// Executable or script content, refused whatever the file is named.
        case executable(label: String)
        case unsupported
    }

    private static let executableLabels: [String: String] = [
        "application/x-mach-binary": "Mach-O Executable",
        "application/x-executable": "ELF/Linux Executable",
        "application/x-msdownload": "Windows Executable",
        "text/x-shellscript": "Script"
    ]

    /// The two-byte "MZ" signature can start prose; it counts as executable content only when the
    /// extension is not a plain-text one.
    private static let weakMagicMIMETypes: Set<String> = ["application/x-msdownload"]

    private static let textExtensions: Set<String> = ["txt", "text", "md", "markdown", "rtf", "csv", "log"]

    static func verdict(for url: URL) -> Verdict {
        let pathExtension = url.pathExtension.lowercased()
        if let magic = try? magicMIMEType(of: url) {
            let isWeak = weakMagicMIMETypes.contains(magic) && textExtensions.contains(pathExtension)
            if !isWeak, let label = executableLabels[magic] { return .executable(label: label) }
            if UploadType.allowedMIMETypes.contains(magic) { return .supported(mimeType: magic) }
        }
        if let mime = UTType(filenameExtension: pathExtension)?.preferredMIMEType {
            if mime == "text/rtf" { return .supported(mimeType: "application/rtf") }
            if UploadType.allowedMIMETypes.contains(mime) { return .supported(mimeType: mime) }
        }
        return UploadType.mimeType(forExtension: pathExtension).map { .supported(mimeType: $0) } ?? .unsupported
    }

    private static func magicMIMEType(of url: URL) throws -> String? {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        let data = try handle.read(upToCount: 8) ?? Data()
        guard data.count >= 2 else { return nil }
        let bytes = [UInt8](data)
        return signatures.first { bytes.starts(with: $0.prefix) }?.mimeType
    }

    private static let signatures: [(prefix: [UInt8], mimeType: String)] = [
        ([0x25, 0x50, 0x44, 0x46], "application/pdf"),
        ([0xFF, 0xD8, 0xFF], "image/jpeg"),
        ([0x89, 0x50, 0x4E, 0x47], "image/png"),
        // Mach-O: big-endian FEEDFACE/FEEDFACF, little-endian (native) CEFAEDFE/CFFAEDFE, fat CAFEBABE
        ([0xFE, 0xED, 0xFA, 0xCE], "application/x-mach-binary"),
        ([0xFE, 0xED, 0xFA, 0xCF], "application/x-mach-binary"),
        ([0xCE, 0xFA, 0xED, 0xFE], "application/x-mach-binary"),
        ([0xCF, 0xFA, 0xED, 0xFE], "application/x-mach-binary"),
        ([0xCA, 0xFE, 0xBA, 0xBE], "application/x-mach-binary"),
        ([0x7F, 0x45, 0x4C, 0x46], "application/x-executable"),
        ([0x4D, 0x5A], "application/x-msdownload"),
        // "#!" followed by "/" or by a space and "/"; prose like "#!note" is not a script.
        ([0x23, 0x21, 0x2F], "text/x-shellscript"),
        ([0x23, 0x21, 0x20, 0x2F], "text/x-shellscript")
    ]
}
