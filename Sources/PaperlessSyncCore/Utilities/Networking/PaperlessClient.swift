// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import OSLog
import PaperlessSyncShared

/// Client for Paperless-ngx API. 
/// High-level facade delegating to PaperlessMetadataService and PaperlessTransport.
actor PaperlessClient {
    private let tokenStore: any APITokenPersisting
    private(set) var transport: PaperlessTransport
    private var metadataService: PaperlessMetadataService

    init(
        tokenStore: any APITokenPersisting,
        pinnedSHA256: String = "",
        selfSignedURL: URL? = nil
    ) {
        let transport = PaperlessTransport(
            tokenStore: tokenStore,
            pinnedSHA256: pinnedSHA256,
            selfSignedURL: selfSignedURL
        )
        self.tokenStore = tokenStore
        self.transport = transport
        self.metadataService = PaperlessMetadataService(transport: transport)
    }

    /// Rebuilds the transport (and the metadata service on top of it) with a new TLS policy.
    ///
    /// `PaperlessSyncRuntime` builds this client once from a snapshot of the connection settings at
    /// launch. Without this, changing `allowSelfSignedCertificates`/`enableCertificatePinning`/
    /// `pinnedCertificateSHA256` in Settings had no effect until the app was restarted — the old
    /// `PaperlessTransport`, with its own `URLSession` and `PinningSessionDelegate` captured at
    /// construction time, kept enforcing whatever policy was active at launch.
    func updateTLSPolicy(pinnedSHA256: String, selfSignedURL: URL?) async {
        let retired = metadataService
        let newTransport = PaperlessTransport(
            tokenStore: tokenStore,
            pinnedSHA256: pinnedSHA256,
            selfSignedURL: selfSignedURL
        )
        transport = newTransport
        metadataService = PaperlessMetadataService(transport: newTransport)
        await retired.retire()
    }

    /// Verifies the server identity to prevent proxy hijacking mid-sync.
    func verifyServerIdentity(baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]) async throws {
        // Construct a temporary config for this operation
        let config = UploadConfig(
            paperlessURL: baseURL.absoluteString,
            apiToken: credentials.apiToken,
            username: credentials.username,
            password: credentials.password,
            applyFolderTags: false,
            skipDuplicates: false,
            correspondentMappings: [:],
            folderTagRules: [:],
            filenameTagRules: [:],
            filenameCorrespondentRules: [:],
            documentTypeRules: [:],
            postUploadAction: "",
            archiveFolderPath: "",
            extraHeaders: extraHeaders
        )
        try await metadataService.verifyServerIdentity(baseURL: baseURL, config: config)
    }

    /// Fetches all document checksums from the server in batches.
    func fetchRemoteManifest(
        baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]
    ) async throws -> [String: Int] {
        let config = createConfig(baseURL: baseURL, credentials: credentials, extraHeaders: extraHeaders)
        return try await metadataService.fetchRemoteManifest(baseURL: baseURL, config: config)
    }

    /// Fetches all tags from the server in batches.
    func fetchRemoteTags(
        baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]
    ) async throws -> [String: Int] {
        let config = createConfig(baseURL: baseURL, credentials: credentials, extraHeaders: extraHeaders)
        return try await metadataService.fetchRemoteTags(baseURL: baseURL, config: config)
    }

    /// Checks if a document with the given SHA-256 hash already exists on the server.
    func checkDocumentExistsByHash(
        hash: String, baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]
    ) async throws -> Bool {
        let config = createConfig(baseURL: baseURL, credentials: credentials, extraHeaders: extraHeaders)
        return try await metadataService.checkDocumentExistsByHash(hash: hash, baseURL: baseURL, config: config)
    }

    /// Hash lookup that also returns the matching document's id when it is unambiguous.
    func findDocumentByHash(
        hash: String, baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]
    ) async throws -> (exists: Bool, documentID: Int?) {
        try validateURLScheme(baseURL)
        let config = createConfig(baseURL: baseURL, credentials: credentials, extraHeaders: extraHeaders)
        return try await metadataService.findDocumentByHash(hash: hash, baseURL: baseURL, config: config)
    }

    /// Uploads a file to Paperless-ngx with automatic retry on auth failure.
    ///
    /// The returned receipt says whether the server actually stored the document. It is only
    /// resolved to `.confirmed`/`.duplicate` when the configured post-upload action would destroy
    /// the original — see `UploadConfirmationPolicy` for why confirmation is not always paid for.
    @discardableResult
    func upload(
        filePath: String,
        routing: SyncRoutingDecision = SyncRoutingDecision(tags: [], correspondent: nil, documentType: nil),
        uploadConfig: UploadConfig,
        timeout: TimeInterval? = nil,
        progressHandler: (@Sendable (UploadProgress) -> Void)? = nil
    ) async throws -> UploadReceipt {
        guard let baseURL = URL(string: uploadConfig.paperlessURL) else { throw NetworkError.invalidURL }
        try validateURLScheme(baseURL)
        
        // 1-2. Resolve metadata names to ids and upload. A 400 naming a stale id means nothing was
        //      stored, so one retry after dropping the cached ids re-resolves by name; a second failure throws.
        let taskID: String?
        do {
            taskID = try await resolveAndUpload(
                filePath: filePath, routing: routing, uploadConfig: uploadConfig,
                timeout: timeout, progressHandler: progressHandler
            )
        } catch let error as NetworkError {
            guard case .clientError(_, let message) = error, Self.mentionsStaleMetadataID(message) else { throw error }
            await metadataService.invalidateAll()
            taskID = try await resolveAndUpload(
                filePath: filePath, routing: routing, uploadConfig: uploadConfig,
                timeout: timeout, progressHandler: progressHandler
            )
        }

        // 3. Return as soon as the bytes are accepted. Confirmation, where it is needed at all, is
        //    the caller's job on a later cycle: waiting here would hold an upload slot for the
        //    whole of the server's OCR run and starve the rest of the queue.
        guard UploadConfirmationPolicy.requiresConfirmation(postUploadAction: uploadConfig.postUploadAction) else {
            return .unverified("the post-upload action keeps the original, so storage was not verified", taskID: taskID)
        }
        guard let taskID else {
            return .unverified("the server returned no consume-task identifier to check")
        }
        return .unverified("the consume task has not been polled yet", taskID: taskID)
    }

    /// Resolves routing names to ids and posts the document once.
    private func resolveAndUpload(
        filePath: String,
        routing: SyncRoutingDecision,
        uploadConfig: UploadConfig,
        timeout: TimeInterval?,
        progressHandler: (@Sendable (UploadProgress) -> Void)?
    ) async throws -> String? {
        guard let baseURL = URL(string: uploadConfig.paperlessURL) else { throw NetworkError.invalidURL }
        var tagIDs: [Int] = []
        for tagName in routing.tags {
            if let tagID = try await metadataService.getOrCreateTag(name: tagName, baseURL: baseURL, config: uploadConfig) {
                tagIDs.append(tagID)
            }
        }
        var correspondentID: Int?
        if let name = routing.correspondent {
            correspondentID = try await metadataService.getOrCreateCorrespondent(
                name: name, baseURL: baseURL, config: uploadConfig
            )
        }
        var documentTypeID: Int?
        if let name = routing.documentType {
            documentTypeID = try await metadataService.getOrCreateDocumentType(
                name: name, baseURL: baseURL, config: uploadConfig
            )
        }
        return try await transport.upload(
            filePath: filePath,
            tagIDs: tagIDs,
            correspondentID: correspondentID,
            documentTypeID: documentTypeID,
            config: uploadConfig,
            timeout: timeout,
            progressHandler: progressHandler
        )
    }

    /// Looks up a consume task once, without waiting for it to settle.
    func taskState(taskID: String, uploadConfig: UploadConfig) async throws -> PaperlessTaskState {
        if let baseURL = URL(string: uploadConfig.paperlessURL) { try validateURLScheme(baseURL) }
        return try await transport.fetchTaskState(taskID: taskID, config: uploadConfig)
    }

    /// Computes the SHA-256 hash of a file at the given URL (matching Paperless-ngx checksum).
    nonisolated func computeSHA256(url: URL) throws -> String {
        return try ChecksumUtility.computeSHA256(url: url)
    }

    // MARK: - Private Helpers

    /// Whether a 400 body from `post_document` names a tag/correspondent/document-type id this
    /// client resolved moments earlier — i.e. the cache is already stale (the entity was renamed
    /// or deleted on the server). Matches Paperless-ngx's DRF-style validation error, e.g.
    /// `{"tags":["Invalid pk \"12\" - object does not exist."]}`.
    private static func mentionsStaleMetadataID(_ message: String) -> Bool {
        let lower = message.lowercased()
        guard lower.contains("does not exist") || lower.contains("invalid pk") else { return false }
        return lower.contains("\"tags\"") || lower.contains("\"correspondent\"") || lower.contains("\"document_type\"")
    }

    private func createConfig(baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]) -> UploadConfig {
        return UploadConfig(
            paperlessURL: baseURL.absoluteString,
            apiToken: credentials.apiToken,
            username: credentials.username,
            password: credentials.password,
            applyFolderTags: false,
            skipDuplicates: false,
            correspondentMappings: [:],
            folderTagRules: [:],
            filenameTagRules: [:],
            filenameCorrespondentRules: [:],
            documentTypeRules: [:],
            postUploadAction: "",
            archiveFolderPath: "",
            extraHeaders: extraHeaders
        )
    }
}
