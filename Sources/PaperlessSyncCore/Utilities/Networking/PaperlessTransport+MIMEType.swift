// SPDX-License-Identifier: GPL-3.0-only
//
//  PaperlessTransport+MIMEType.swift
//  MIME-type admission control for uploads. An extension on the same actor, so isolation is unchanged.

import Foundation
import OSLog
import PaperlessSyncShared

extension PaperlessTransport {
    /// Decides what MIME type to upload a file as, refusing anything not explicitly allowed.
    internal nonisolated func mimeType(for url: URL) throws -> String {
        guard url.isFileURL else { throw NetworkError.badRequest("Invalid file URL") }
        switch UploadTypeDetector.verdict(for: url) {
        case .supported(let mimeType):
            return mimeType
        case .executable(let label):
            Logger.fault(
                "SECURITY: Blocked attempt to upload forbidden file: \(url.lastPathComponent) (Type: \(label))",
                log: .network
            )
            throw NetworkError.badRequest("Unsupported file type: \(label) (Security Block)")
        case .unsupported:
            let pathExtension = url.pathExtension.lowercased()
            Logger.info(
                "Rejected file with a type that is not on the allowlist. "
                    + "Extension: '\(pathExtension)'. File: \(Logger.fileLabel(url.lastPathComponent))",
                log: .network
            )
            throw NetworkError.badRequest("Unsupported file type: .\(pathExtension) (not in whitelist)")
        }
    }
}
