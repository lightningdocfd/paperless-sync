// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import PaperlessSyncShared

extension SyncEngine {
    /// What a successful consume task proves about the uploaded file.
    struct SuccessProof {
        var documentID: Int?
        /// Why the original must not be moved or trashed; nil when the action may run.
        var keepReason: String?
    }

    static let originalKeptReason = "Original kept: the server finished without confirming a document for this file"

    /// Split or collated scans end as SUCCESS with no document, and the documents made from them can
    /// still fail, so a move or trash needs the server to hold this file's checksum.
    func successProof(item: QueueItem, documentID: Int?, uploadCfg: UploadConfig) async throws -> SuccessProof {
        let action = PostUploadAction(rawValue: uploadCfg.postUploadAction) ?? .keep
        guard documentID == nil, action != .keep else { return SuccessProof(documentID: documentID) }
        let kept = SuccessProof(keepReason: Self.originalKeptReason)
        // A file that changed or cannot be read is judged by the finalize step, never hashed here.
        guard uploadedIdentityState(item) == .matches,
              let hash = try? await resolvedFileHash(for: item), !hash.isEmpty else { return kept }
        guard let baseURL = URL(string: uploadCfg.paperlessURL) else { throw NetworkError.invalidURL }
        try validateURLScheme(baseURL)
        let found = try await client.findDocumentByHash(
            hash: hash, baseURL: baseURL, credentials: uploadCfg.credentials, extraHeaders: uploadCfg.extraHeaders
        )
        return found.exists ? SuccessProof(documentID: found.documentID) : kept
    }
}
