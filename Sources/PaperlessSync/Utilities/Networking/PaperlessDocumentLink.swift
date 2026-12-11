// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// URLs for one Paperless-ngx document: its page in the web UI and its preview rendition.
enum PaperlessDocumentLink {
    /// The document's details page in the Paperless web UI, keeping any base-URL subpath.
    static func webURL(baseURL: URL, documentID: Int) -> URL {
        directoryURL(baseURL).appendingPathComponent("documents/\(documentID)/details")
    }

    /// The archived PDF (or the original when no archive exists) served by the API.
    static func previewURL(baseURL: URL, documentID: Int) -> URL {
        directoryURL(baseURL).appendingPathComponent("api/documents/\(documentID)/preview/")
    }

    /// Drops query and fragment so path appending cannot land inside them.
    private static func directoryURL(_ baseURL: URL) -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else { return baseURL }
        components.query = nil
        components.fragment = nil
        return components.url ?? baseURL
    }
}

/// A fetched document preview, decoded only as far as the viewer needs.
struct DocumentPreviewContent: Sendable, Equatable {
    enum Kind: Sendable, Equatable {
        case pdf
        case image
        case unsupported(String)
    }

    let data: Data
    let kind: Kind

    init(data: Data, mimeType: String?) {
        self.data = data
        let mime = mimeType?.lowercased() ?? ""
        if mime == "application/pdf" || data.starts(with: Array("%PDF".utf8)) {
            kind = .pdf
        } else if mime.hasPrefix("image/") {
            kind = .image
        } else {
            kind = .unsupported(mime.isEmpty ? "unknown" : mime)
        }
    }
}

extension PaperlessClient {
    /// Downloads a document's preview into memory; nothing is written to disk.
    func fetchDocumentPreview(documentID: Int, context: PaperlessServerContext) async throws -> DocumentPreviewContent {
        let baseURL = try context.validatedBaseURL()
        let url = PaperlessDocumentLink.previewURL(baseURL: baseURL, documentID: documentID)
        let response = try await transport.fetchBinary(url: url, config: context.asUploadConfig())
        return DocumentPreviewContent(data: response.data, mimeType: response.mimeType)
    }
}
