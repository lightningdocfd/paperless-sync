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

    /// The two-byte "MZ" signature can start prose; under a plain-text extension it counts as executable
    /// content only when the header also holds a NUL byte.
    private static let weakMagicMIMETypes: Set<String> = ["application/x-msdownload"]

    /// Camera raw files start like a TIFF, so that signature does not count under these extensions.
    private static let rawExtensions: Set<String> = [
        "3fr", "arw", "cr2", "cr3", "crw", "dcr", "dcs", "dng", "erf", "fff", "gpr", "iiq", "k25", "kdc", "mef",
        "mos", "mrw", "nef", "nrw", "orf", "pef", "raf", "raw", "rw2", "rwl", "sr2", "srf", "srw", "x3f"
    ]

    private static let textExtensions: Set<String> = ["txt", "text", "md", "markdown", "rtf", "csv", "log"]

    static func verdict(for url: URL) -> Verdict {
        verdict(header: header(ofFileAt: url.path) ?? [], pathExtension: url.pathExtension.lowercased())
    }

    /// The bytes `verdict` needs; nil when the file cannot be opened.
    static func header(ofFileAt path: String) -> [UInt8]? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: 12)).map { [UInt8]($0) }
    }

    static func verdict(header: [UInt8], pathExtension: String) -> Verdict {
        if let magic = magicMIMEType(of: header) {
            let isProse = weakMagicMIMETypes.contains(magic) && textExtensions.contains(pathExtension) && !header.contains(0)
            if !isProse, let label = executableLabels[magic] { return .executable(label: label) }
        }
        if let mime = contentMIMEType(header: header, pathExtension: pathExtension) { return .supported(mimeType: mime) }
        if let mime = UTType(filenameExtension: pathExtension)?.preferredMIMEType {
            if mime == "text/rtf" { return .supported(mimeType: "application/rtf") }
            if UploadType.allowedMIMETypes.contains(mime) { return .supported(mimeType: mime) }
        }
        return UploadType.mimeType(forExtension: pathExtension).map { .supported(mimeType: $0) } ?? .unsupported
    }

    /// The upload type the magic bytes positively identify; nil when they name none.
    static func contentMIMEType(header: [UInt8], pathExtension: String) -> String? {
        guard let magic = magicMIMEType(of: header), UploadType.allowedMIMETypes.contains(magic),
              !(magic == "image/tiff" && rawExtensions.contains(pathExtension)) else { return nil }
        return magic
    }

    private static func magicMIMEType(of header: [UInt8]) -> String? {
        if let match = signatures.first(where: { header.starts(with: $0.prefix) }) { return match.mimeType }
        guard header.count >= 12 else { return nil }
        // WebP is "RIFF", a size, then "WEBP"; HEIC is a box size, then "ftyp" and its brand.
        if header.starts(with: Array("RIFF".utf8)), header[8..<12].elementsEqual("WEBP".utf8) { return "image/webp" }
        if ["ftypheic", "ftypheix"].contains(where: { header[4..<12].elementsEqual($0.utf8) }) { return "image/heic" }
        // "BM" alone can start prose; a bitmap also has four reserved zero bytes.
        if header.starts(with: Array("BM".utf8)), header[6..<10].allSatisfy({ $0 == 0 }) { return "image/bmp" }
        return nil
    }

    private static let signatures: [(prefix: [UInt8], mimeType: String)] = [
        ([0x25, 0x50, 0x44, 0x46], "application/pdf"),
        ([0xFF, 0xD8, 0xFF], "image/jpeg"),
        ([0x89, 0x50, 0x4E, 0x47], "image/png"),
        ([0x47, 0x49, 0x46, 0x38], "image/gif"),
        // TIFF, little-endian and big-endian
        ([0x49, 0x49, 0x2A, 0x00], "image/tiff"),
        ([0x4D, 0x4D, 0x00, 0x2A], "image/tiff"),
        ([0x7B, 0x5C, 0x72, 0x74, 0x66], "application/rtf"),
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
