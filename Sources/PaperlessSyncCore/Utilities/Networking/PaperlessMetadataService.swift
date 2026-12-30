// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import OSLog
import PaperlessSyncShared

/// Handles tag, document type, and correspondent lookup and creation.
actor PaperlessMetadataService {
    /// A cached name→id resolution and when it was learned, so a stale entry can be told apart
    /// from a fresh one without a second dictionary to keep in sync.
    private struct CacheEntry {
        let id: Int
        let cachedAt: Date
    }

    /// How long a resolved name→id mapping is trusted before this service re-resolves it by name
    /// instead of serving the cached id. Without this, a tag/correspondent/document type renamed
    /// or deleted on the server keeps its stale id cached for the life of the process.
    static let defaultCacheTTL: TimeInterval = 15 * 60

    private let transport: PaperlessTransport
    private let cacheTTL: TimeInterval
    private let now: () -> Date
    private var tagCache: [String: CacheEntry] = [:]
    private var correspondentCache: [String: CacheEntry] = [:]
    private var documentTypeCache: [String: CacheEntry] = [:]
    private var currentServerURL: URL?
    /// Set once a newer TLS policy replaces this service; no further pages are requested.
    var isRetired = false

    init(
        transport: PaperlessTransport,
        cacheTTL: TimeInterval = PaperlessMetadataService.defaultCacheTTL,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.transport = transport
        self.cacheTTL = cacheTTL
        self.now = now
    }

    private func invalidateCachesIfServerChanged(_ baseURL: URL) {
        guard let current = currentServerURL, current == baseURL else {
            tagCache = [:]
            correspondentCache = [:]
            documentTypeCache = [:]
            inFlightResolutions = [:]
            cacheGeneration += 1
            currentServerURL = baseURL
            return
        }
    }

    /// Verifies the server identity to prevent proxy hijacking mid-sync.
    func verifyServerIdentity(baseURL: URL, config: UploadConfig) async throws {
        guard var components = URLComponents(url: baseURL.appendingPathComponent("api/documents/"), resolvingAgainstBaseURL: false) else {
            throw NetworkError.invalidURL
        }
        components.queryItems = [URLQueryItem(name: "page_size", value: "1")]
        guard let apiURL = components.url else { throw NetworkError.invalidURL }
        
        let (data, response) = try await transport.sendAuthenticatedRequest(url: apiURL, config: config, timeout: 15)
        
        guard let httpResp = response as? HTTPURLResponse else {
            throw NetworkError.badRequest("Server identity verification failed (Invalid response type)")
        }
        
        // sendAuthenticatedRequest handles 401/403 and retries on 401.
        // If it got here, it's either success or a non-401 error.
        
        guard httpResp.statusCode == 200 else {
            throw NetworkError.badRequest("Server identity verification failed (Unexpected status: \(httpResp.statusCode))")
        }
        
        // Verify JSON structure to ensure it's Paperless and not a login page
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["count"] != nil else {
            throw NetworkError.badRequest("Server identity verification failed (Invalid response structure)")
        }
    }

    /// Fetches all document checksums from the server in batches.
    func fetchRemoteManifest(baseURL: URL, config: UploadConfig) async throws -> [String: Int] {
        invalidateCachesIfServerChanged(baseURL)
        var manifest: [String: Int] = [:]
        var nextURL: URL? = baseURL.appendingPathComponent("api/documents/")
        var isFirstPage = true
        var visited: Set<URL> = []
        var pages = 0
        
        while let currentURL = nextURL {
            var components = URLComponents(url: currentURL, resolvingAgainstBaseURL: false)
            if isFirstPage {
                var queryItems = components?.queryItems ?? []
                queryItems.append(URLQueryItem(name: "page_size", value: "1000"))
                components?.queryItems = queryItems
                isFirstPage = false
            }
            
            guard let finalURL = components?.url else { break }
            if visited.isEmpty { visited.insert(finalURL) }
            let (data, response) = try await transport.sendAuthenticatedRequest(url: finalURL, config: config, timeout: 30)
            
            let decoded: DocumentPage = try await transport.decodeJSON(data, response: response)
            for doc in decoded.results {
                for hash in doc.allChecksums {
                    manifest[hash.lowercased()] = doc.id
                }
            }
            
            nextURL = try nextPageURL(decoded.next, baseURL: baseURL, visited: &visited, pages: &pages, what: "manifest")
        }
        
        return manifest
    }

    /// Checks if a document with the given SHA-256 hash already exists on the server.
    ///
    /// `checksum=<hash>` is silently ignored by Paperless-ngx 3.1.3 — it returns every document
    /// regardless of the filter, so a dedup check against it reported every file as a duplicate.
    /// `checksum__iexact=` is the parameter the server actually filters on.
    func checkDocumentExistsByHash(hash: String, baseURL: URL, config: UploadConfig) async throws -> Bool {
        try await findDocumentByHash(hash: hash, baseURL: baseURL, config: config).exists
    }

    /// `checkDocumentExistsByHash` plus the matched document's id; only a row whose checksum matches counts.
    func findDocumentByHash(hash: String, baseURL: URL, config: UploadConfig) async throws -> (exists: Bool, documentID: Int?) {
        let documentsURL = baseURL.appendingPathComponent("api/documents/")
        guard var searchURL = URLComponents(url: documentsURL, resolvingAgainstBaseURL: false) else { return (false, nil) }
        searchURL.queryItems = [URLQueryItem(name: "checksum__iexact", value: hash)]
        guard let requestURL = searchURL.url else { return (false, nil) }

        let (data, response) = try await transport.sendAuthenticatedRequest(url: requestURL, config: config, timeout: 20)

        struct HashResp: Codable {
            let count: Int
            let results: [PaperlessDocumentDTO]?
        }
        let decoded: HashResp = try await transport.decodeJSON(data, response: response)
        guard decoded.count > 0 else { return (false, nil) }

        // Confirmed only when a returned row actually carries the hash (top-level or per version);
        // `count` alone, or a row with no checksum at all, never authorises a destructive action.
        let matched = decoded.results?.first { doc in
            doc.allChecksums.contains { $0.caseInsensitiveCompare(hash) == .orderedSame }
        }
        return (matched != nil, matched?.id)
    }

    // MARK: - Generic create-or-fetch helper

    // Discriminates which of the three in-memory caches to read/write.
    private enum CacheKind {
        case tags, correspondents, documentTypes

        /// The API collection this kind lives at. Derived rather than passed alongside the kind:
        /// as separate parameters the two could disagree, and a lookup against the wrong endpoint
        /// would silently cache an id from another collection.
        var endpoint: String {
            switch self {
            case .tags: return "api/tags/"
            case .correspondents: return "api/correspondents/"
            case .documentTypes: return "api/document_types/"
            }
        }
    }

    /// Folds a name into the key this service caches and coalesces in-flight resolutions under.
    ///
    /// The server matches names with `name__iexact` (see `performGetOrCreate`), so "Invoices" and
    /// "invoices" are the SAME resource there. Keying the local cache and `inFlightResolutions` by
    /// the raw name missed that: two case-variant spellings in the same batch each missed the
    /// cache, each searched, and — since neither's search could see the other's still-in-flight
    /// create — both attempted `POST`, with the loser eating a 400 duplicate-name rejection that
    /// its own 400-recovery path then had to search its way out of. Folding to lowercase (and
    /// nothing else) fixes that while leaving a genuinely different string alone: Paperless does
    /// NOT trim whitespace for uniqueness, so `.lowercased()` alone — no `.trimmingCharacters` —
    /// matches server behavior; a whitespace-padded name must still miss the cache of its trimmed
    /// counterpart. See `MetadataRoutingStressTests.testTagNameMatchingIsCaseInsensitiveButNotWhitespaceNormalized`.
    private static func foldedKey(_ name: String) -> String {
        name.lowercased()
    }

    /// A hit older than `cacheTTL` is treated as a miss so the caller re-resolves by name; it is
    /// not refreshed here — only a fresh `cacheID` call (from a real re-resolution) resets the
    /// timestamp.
    private func cachedID(for name: String, kind: CacheKind) -> Int? {
        let key = Self.foldedKey(name)
        let entry: CacheEntry?
        switch kind {
        case .tags: entry = tagCache[key]
        case .correspondents: entry = correspondentCache[key]
        case .documentTypes: entry = documentTypeCache[key]
        }
        guard let entry, now().timeIntervalSince(entry.cachedAt) < cacheTTL else { return nil }
        return entry.id
    }

    /// Stores a resolution only while `baseURL` is still the active server, so a lookup that
    /// finished after a failover cannot plant the old server's id in the new server's cache.
    private func cacheID(_ id: Int, for name: String, kind: CacheKind, baseURL: URL, generation: Int) {
        guard currentServerURL == baseURL, generation == cacheGeneration else { return }
        let key = Self.foldedKey(name)
        let entry = CacheEntry(id: id, cachedAt: now())
        switch kind {
        case .tags: tagCache[key] = entry
        case .correspondents: correspondentCache[key] = entry
        case .documentTypes: documentTypeCache[key] = entry
        }
    }

    /// Clears every cached name→id mapping, forcing the next resolution of each name back to the
    /// server. Intended for a caller that just learned — e.g. from a 400 on `post_document` naming
    /// an invalid tag/correspondent/document-type id — that a cached id it supplied is stale.
    func invalidateAll() {
        cacheGeneration += 1
        inFlightResolutions = [:]
        tagCache = [:]
        correspondentCache = [:]
        documentTypeCache = [:]
    }

    /// Resolutions currently in flight, keyed by `"<baseURL>\0<endpoint>\0<name>"`, so a batch of concurrent
    /// callers resolving the same not-yet-cached name share one outstanding search/create instead
    /// of each racing their own.
    ///
    /// Without this, a batch of files all needing the same brand-new tag would each hit the
    /// `cachedID(for:kind:) == nil` branch below, since nothing populates the cache until a
    /// resolution actually finishes — and each `await` inside `performGetOrCreate` is a
    /// suspension point at which the actor can service the next queued call. Fifty concurrent
    /// callers therefore each ran their own search-then-create, and every one past the first hit
    /// the server's duplicate-name rejection, not just a hypothetical "another client" as the
    /// 409/400 recovery path above assumed.
    /// Bumped by every invalidation; a resolution started under an older value never writes the cache.
    private var cacheGeneration = 0

    private var inFlightResolutions: [String: Task<Int?, Error>] = [:]

    /// Searches for a named resource at `endpoint`, creates it with `createBody` if absent,
    /// and caches the result. Handles 400/409-race retries. Coalesces concurrent callers
    /// resolving the same name via `inFlightResolutions`.
    private func getOrCreate(
        name: String,
        // `any Sendable` rather than `Any`: this dictionary crosses from this actor to the
        // transport actor. Every current caller passes String/Bool literals, so no race exists
        // today — but `Any` defeats the concurrency checker entirely, and a future caller passing
        // an NSMutableDictionary would create a genuine cross-actor race with no diagnostic.
        createBody: [String: any Sendable],
        kind: CacheKind,
        baseURL: URL,
        config: UploadConfig
    ) async throws -> Int? {
        if let cachedID = cachedID(for: name, kind: kind) { return cachedID }

        // Everything above this point runs with no `await`, so it executes atomically on the
        // actor: whichever concurrent caller reaches here first observes and populates
        // `inFlightResolutions` before any other queued caller can run.
        let inFlightKey = "\(baseURL.absoluteString)\u{0}\(kind.endpoint)\u{0}\(Self.foldedKey(name))"
        if let existing = inFlightResolutions[inFlightKey] {
            return try await existing.value
        }

        let generation = cacheGeneration
        let task = Task { [weak self] () -> Int? in
            guard let self else { throw NetworkError.unknown }
            let resolution = Resolution(
                name: name, createBody: createBody, kind: kind, baseURL: baseURL, generation: generation
            )
            return try await self.performGetOrCreate(resolution, config: config)
        }
        inFlightResolutions[inFlightKey] = task
        defer {
            if inFlightResolutions[inFlightKey] == task { inFlightResolutions[inFlightKey] = nil }
        }
        return try await task.value
    }

    private struct Resolution: Sendable {
        let name: String
        let createBody: [String: any Sendable]
        let kind: CacheKind
        let baseURL: URL
        let generation: Int
    }

    private func performGetOrCreate(_ resolution: Resolution, config: UploadConfig) async throws -> Int? {
        let (name, createBody, kind) = (resolution.name, resolution.createBody, resolution.kind)
        let (baseURL, generation) = (resolution.baseURL, resolution.generation)
        let endpoint = kind.endpoint

        let endpointURL = baseURL.appendingPathComponent(endpoint)
        guard var searchComps = URLComponents(url: endpointURL, resolvingAgainstBaseURL: false) else { return nil }
        searchComps.percentEncodedQuery = "name__iexact=" + percentEncodedQueryValue(name)
        guard let searchURL = searchComps.url else { return nil }

        let (searchData, searchResp) = try await transport.sendAuthenticatedRequest(url: searchURL, config: config)
        let found: NameSearchResponse = try await transport.decodeJSON(searchData, response: searchResp)
        if let id = found.results.first?.id {
            cacheID(id, for: name, kind: kind, baseURL: baseURL, generation: generation)
            return id
        }

        let createURL = baseURL.appendingPathComponent(endpoint)
        do {
            struct CreateResp: Codable { let id: Int }
            let (createData, createResp) = try await transport.sendAuthenticatedRequest(
                url: createURL, method: "POST", jsonBody: createBody, config: config, timeout: 30
            )
            let created: CreateResp = try await transport.decodeJSON(createData, response: createResp)
            cacheID(created.id, for: name, kind: kind, baseURL: baseURL, generation: generation)
            Logger.info("Created \(endpoint): \(name) (ID: \(created.id))", log: .network)
            return created.id
        } catch {
            // Race condition: another client created it between our search and create. Re-search
            // only on an actual conflict -- re-searching on every error (invalid data, a
            // non-JSON proxy response, anything else 4xx) masked those errors behind a second,
            // unrelated request and a misleading "not found" if the retry also came up empty.
            //
            // Paperless-ngx answers a duplicate name with a plain 400 (DRF's `UniqueValidator`,
            // e.g. `{"name":["object with this name already exists."]}`), not a 409 -- `409` is
            // reserved for other DRF conflicts. `throwForErrorStatus` maps a bare 400 to
            // `.clientError(400, _)`, not `.badRequest`, so matching only `.badRequest` with a
            // "409" message never fired for this — the far more common — race outcome, and every
            // upload sharing the losing name in a concurrent batch failed permanently instead of
            // resolving to the id the winning client created.
            let isConflict: Bool
            switch error as? NetworkError {
            case .badRequest(let message):
                isConflict = message.contains("409")
            case .clientError(400, _):
                isConflict = true
            default:
                isConflict = false
            }
            if isConflict {
                let (retryData, retryResp) = try await transport.sendAuthenticatedRequest(url: searchURL, config: config, timeout: 20)
                let retried: NameSearchResponse = try await transport.decodeJSON(retryData, response: retryResp)
                if let id = retried.results.first?.id {
                    cacheID(id, for: name, kind: kind, baseURL: baseURL, generation: generation)
                    return id
                }
            }
            throw error
        }
    }

    // MARK: - Tag Resolution

    func getOrCreateTag(name: String, baseURL: URL, config: UploadConfig) async throws -> Int? {
        invalidateCachesIfServerChanged(baseURL)
        return try await getOrCreate(
            name: name,
            createBody: ["name": name, "colour": "#c0c0c0", "is_inbox_tag": false],
            kind: .tags,
            baseURL: baseURL,
            config: config
        )
    }

    /// Fetches all tags from the server in batches.
    func fetchRemoteTags(baseURL: URL, config: UploadConfig) async throws -> [String: Int] {
        invalidateCachesIfServerChanged(baseURL)
        var tags: [String: Int] = [:]
        let generation = cacheGeneration
        var nextURL: URL? = baseURL.appendingPathComponent("api/tags/")
        var visited: Set<URL> = []
        var pages = 0
        
        while let currentURL = nextURL {
            var components = URLComponents(url: currentURL, resolvingAgainstBaseURL: false)
            var items = components?.queryItems ?? []
            if !items.contains(where: { $0.name == "page_size" }) {
                items.append(URLQueryItem(name: "page_size", value: "1000"))
                components?.queryItems = items
            }
            
            guard let finalURL = components?.url else { break }
            if visited.isEmpty { visited.insert(finalURL) }
            let (data, response) = try await transport.sendAuthenticatedRequest(url: finalURL, config: config, timeout: 30)
            
            let decoded: TagPage = try await transport.decodeJSON(data, response: response)
            for tag in decoded.results {
                tags[tag.name] = tag.id
                if currentServerURL == baseURL, generation == cacheGeneration {
                    tagCache[Self.foldedKey(tag.name)] = CacheEntry(id: tag.id, cachedAt: now())
                }
            }
            
            nextURL = try nextPageURL(decoded.next, baseURL: baseURL, visited: &visited, pages: &pages, what: "tags")
        }
        
        return tags
    }

    // MARK: - Correspondent Resolution

    func getOrCreateCorrespondent(name: String, baseURL: URL, config: UploadConfig) async throws -> Int? {
        invalidateCachesIfServerChanged(baseURL)
        return try await getOrCreate(
            name: name,
            createBody: ["name": name],
            kind: .correspondents,
            baseURL: baseURL,
            config: config
        )
    }

    // MARK: - Document Type Resolution

    func getOrCreateDocumentType(name: String, baseURL: URL, config: UploadConfig) async throws -> Int? {
        invalidateCachesIfServerChanged(baseURL)
        return try await getOrCreate(
            name: name,
            createBody: ["name": name],
            kind: .documentTypes,
            baseURL: baseURL,
            config: config
        )
    }
}

// MARK: - Wire formats
//
// Declared at file scope rather than inside the functions that decode them: nested, a reader
// cannot see the shape of the API response without first finding the function it hides in.

/// One entry of Paperless-ngx 3.x `versions[]`, where the list rows keep their checksums.
private struct PaperlessDocumentVersionDTO: Codable {
    let checksum: String?
    let originalChecksum: String?

    enum CodingKeys: String, CodingKey {
        case checksum
        case originalChecksum = "original_checksum"
    }
}

/// One document as returned by `/api/documents/`, read only for its checksums.
private struct PaperlessDocumentDTO: Codable {
    let id: Int
    let checksum: String?
    let originalChecksum: String?
    let versions: [PaperlessDocumentVersionDTO]?

    enum CodingKeys: String, CodingKey {
        case id
        case checksum
        case originalChecksum = "original_checksum"
        case versions
    }

    /// Every checksum the row reports, top-level and per version.
    var allChecksums: [String] {
        let versionHashes = (versions ?? []).flatMap { [$0.checksum, $0.originalChecksum] }
        return ([checksum, originalChecksum] + versionHashes).compactMap { $0 }
    }
}

/// A page of `/api/documents/`, used to build the local dedup manifest.
private struct DocumentPage: Codable {
    let next: String?
    let results: [PaperlessDocumentDTO]
}

/// One id from a name-exact metadata lookup.
private struct NameSearchResultDTO: Codable {
    let id: Int
}

/// A name-exact lookup against a metadata endpoint (tags, correspondents, document types).
private struct NameSearchResponse: Codable {
    let results: [NameSearchResultDTO]
}

/// One tag as returned by `/api/tags/`.
private struct PaperlessTagDTO: Codable {
    let id: Int
    let name: String

    enum CodingKeys: String, CodingKey { case id, name }
}

/// A page of `/api/tags/`.
private struct TagPage: Codable {
    let next: String?
    let results: [PaperlessTagDTO]

    enum CodingKeys: String, CodingKey { case next, results }
}
