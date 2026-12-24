// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing

@testable import PaperlessSyncCore

struct PaperlessMetadataServiceTests {
  let baseURL = URL(string: "http://localhost:8000")!

  // MARK: - Helpers

  private func makeService() -> PaperlessMetadataService {
    PaperlessMetadataService(transport: PaperlessTransport(tokenStore: MockTokenStoreForMetadata()))
  }

  /// A service with an injectable clock and TTL, so cache-expiry tests never have to sleep for
  /// real wall-clock time.
  private func makeService(cacheTTL: TimeInterval, now: @escaping @Sendable () -> Date) -> PaperlessMetadataService {
    PaperlessMetadataService(
      transport: PaperlessTransport(tokenStore: MockTokenStoreForMetadata()),
      cacheTTL: cacheTTL,
      now: now
    )
  }

  /// An `UploadConfig` pointed at a loopback server. Only the URL and token matter here.
  private func config(for server: LoopbackTestServer) -> UploadConfig {
    UploadConfig(
      paperlessURL: server.baseURLString,
      apiToken: "test-token",
      username: "",
      password: "",
      applyFolderTags: false,
      skipDuplicates: false,
      correspondentMappings: [:],
      folderTagRules: [:],
      filenameTagRules: [:],
      filenameCorrespondentRules: [:],
      documentTypeRules: [:],
      postUploadAction: "keep",
      archiveFolderPath: "",
      extraHeaders: [:]
    )
  }

  /// Routes for a metadata collection: a name-exact lookup and a create.
  private func metadataRoutes(
    endpoint: String,
    lookupResults: String,
    createdID: Int
  ) -> [LoopbackRoute] {
    [
      LoopbackRoute(
        method: "GET",
        pathPrefix: "\(endpoint)?name__iexact",
        response: LoopbackTestServer.json("{\"results\":\(lookupResults)}")
      ),
      LoopbackRoute(
        method: "POST",
        pathPrefix: endpoint,
        response: LoopbackTestServer.json("{\"id\":\(createdID)}", status: 201)
      )
    ]
  }

  // MARK: - Document type resolution
  //
  // `PaperlessClient` does not expose `getOrCreateDocumentType`, so this is the only layer
  // at which the document-type branch of `getOrCreate` can be exercised. It is also the only
  // place the `api/document_types/` endpoint mapping is checked.

  @Test func getOrCreateDocumentTypeReturnsExistingIDWithoutCreating() async throws {
    let server = try LoopbackTestServer(routes: metadataRoutes(
      endpoint: "/api/document_types/", lookupResults: "[{\"id\":5}]", createdID: 999
    ))
    server.start()
    defer { server.stop() }

    let service = makeService()
    let base = try #require(URL(string: server.baseURLString))
    let id = try await service.getOrCreateDocumentType(name: "Invoice", baseURL: base, config: config(for: server))

    #expect(id == 5)
    #expect(server.requests(matching: { $0.method == "POST" }).isEmpty, "An existing document type must not be re-created")
    #expect(
        server.requests.first?.path.hasPrefix("/api/document_types/") == true,
        "Document types must be looked up at api/document_types/, got: \(server.requests.first?.path ?? "<none>")"
    )
  }

  @Test func getOrCreateDocumentTypeCreatesWhenMissing() async throws {
    let server = try LoopbackTestServer(routes: metadataRoutes(
      endpoint: "/api/document_types/", lookupResults: "[]", createdID: 42
    ))
    server.start()
    defer { server.stop() }

    let service = makeService()
    let base = try #require(URL(string: server.baseURLString))
    let id = try await service.getOrCreateDocumentType(name: "Receipt", baseURL: base, config: config(for: server))

    #expect(id == 42)
    let creates = server.requests(matching: { $0.method == "POST" })
    #expect(creates.count == 1, "Exactly one create request is expected")
    #expect(
        creates.first?.path.hasPrefix("/api/document_types/") == true,
        "The create must target api/document_types/, got: \(creates.first?.path ?? "<none>")"
    )
    #expect(
        creates.first?.body.contains("Receipt") == true,
        "The create body must carry the requested name, got: \(creates.first?.body ?? "<none>")"
    )
  }

  // MARK: - Metadata cache

  /// A repeat resolution of the same name must be served from `tagCache` rather than costing
  /// another round trip. Without the cache every tagged upload re-queries the server.
  @Test func getOrCreateTagServesRepeatLookupFromCache() async throws {
    let server = try LoopbackTestServer(routes: metadataRoutes(
      endpoint: "/api/tags/", lookupResults: "[{\"id\":7}]", createdID: 999
    ))
    server.start()
    defer { server.stop() }

    let service = makeService()
    let base = try #require(URL(string: server.baseURLString))
    let cfg = config(for: server)

    let first = try await service.getOrCreateTag(name: "Invoices", baseURL: base, config: cfg)
    let second = try await service.getOrCreateTag(name: "Invoices", baseURL: base, config: cfg)

    #expect(first == 7)
    #expect(second == 7)
    #expect(
        server.requests(matching: { $0.path.hasPrefix("/api/tags/") }).count == 1,
        "The second resolution must be served from the cache, not the network"
    )
  }

  /// A cache entry older than the TTL must be treated as a miss and re-resolved from the server,
  /// rather than served forever — otherwise a tag renamed or deleted on the server keeps its
  /// stale id cached for the life of the process.
  @Test func getOrCreateTagReResolvesAfterCacheEntryExpires() async throws {
    let server = try LoopbackTestServer(routes: metadataRoutes(
      endpoint: "/api/tags/", lookupResults: "[{\"id\":7}]", createdID: 999
    ))
    server.start()
    defer { server.stop() }

    let clock = MutableClock(start: Date(timeIntervalSince1970: 1_000_000))
    let service = makeService(cacheTTL: 900, now: { clock.now })
    let base = try #require(URL(string: server.baseURLString))
    let cfg = config(for: server)

    let first = try await service.getOrCreateTag(name: "Invoices", baseURL: base, config: cfg)
    #expect(first == 7)
    #expect(server.requests(matching: { $0.path.hasPrefix("/api/tags/") }).count == 1)

    // Still within the TTL: served from cache, no second request.
    clock.advance(by: 899)
    let stillCached = try await service.getOrCreateTag(name: "Invoices", baseURL: base, config: cfg)
    #expect(stillCached == 7)
    #expect(server.requests(matching: { $0.path.hasPrefix("/api/tags/") }).count == 1)

    // Past the TTL: the entry is stale, so this must re-resolve by name against the server.
    clock.advance(by: 2)
    let afterExpiry = try await service.getOrCreateTag(name: "Invoices", baseURL: base, config: cfg)
    #expect(afterExpiry == 7)
    #expect(
        server.requests(matching: { $0.path.hasPrefix("/api/tags/") }).count == 2,
        "An expired cache entry must trigger a fresh server lookup"
    )
  }

  /// The regression test for the cross-server cache-poisoning defect: a tag id learned from
  /// server A must never be applied to a document destined for server B. Removing
  /// `invalidateCachesIfServerChanged` makes this return server A's id and go red.
  @Test func switchingServerInvalidatesTagCache() async throws {
    let serverA = try LoopbackTestServer(routes: metadataRoutes(
      endpoint: "/api/tags/", lookupResults: "[{\"id\":7}]", createdID: 998
    ))
    serverA.start()
    defer { serverA.stop() }

    let serverB = try LoopbackTestServer(routes: metadataRoutes(
      endpoint: "/api/tags/", lookupResults: "[{\"id\":88}]", createdID: 999
    ))
    serverB.start()
    defer { serverB.stop() }

    let service = makeService()
    let baseA = try #require(URL(string: serverA.baseURLString))
    let baseB = try #require(URL(string: serverB.baseURLString))

    let idA = try await service.getOrCreateTag(name: "Invoices", baseURL: baseA, config: config(for: serverA))
    let idB = try await service.getOrCreateTag(name: "Invoices", baseURL: baseB, config: config(for: serverB))

    #expect(idA == 7)
    #expect(idB == 88, "Server B's own id must be used, not server A's cached id")
    #expect(
        serverB.requests(matching: { $0.path.hasPrefix("/api/tags/") }).count == 1,
        "Changing the base URL must force a fresh lookup against the new server"
    )
  }

  /// The correspondent cache is a separate dictionary, so it needs its own proof that the
  /// invalidation clears it too.
  @Test func switchingServerInvalidatesCorrespondentCache() async throws {
    let serverA = try LoopbackTestServer(routes: metadataRoutes(
      endpoint: "/api/correspondents/", lookupResults: "[{\"id\":11}]", createdID: 998
    ))
    serverA.start()
    defer { serverA.stop() }

    let serverB = try LoopbackTestServer(routes: metadataRoutes(
      endpoint: "/api/correspondents/", lookupResults: "[{\"id\":22}]", createdID: 999
    ))
    serverB.start()
    defer { serverB.stop() }

    let service = makeService()
    let baseA = try #require(URL(string: serverA.baseURLString))
    let baseB = try #require(URL(string: serverB.baseURLString))

    let idA = try await service.getOrCreateCorrespondent(
      name: "Acme", baseURL: baseA, config: config(for: serverA)
    )
    let idB = try await service.getOrCreateCorrespondent(
      name: "Acme", baseURL: baseB, config: config(for: serverB)
    )

    #expect(idA == 11)
    #expect(idB == 22, "Server B's own correspondent id must be used")
  }

  /// And the document-type cache, which no other suite can reach at all.
  @Test func switchingServerInvalidatesDocumentTypeCache() async throws {
    let serverA = try LoopbackTestServer(routes: metadataRoutes(
      endpoint: "/api/document_types/", lookupResults: "[{\"id\":3}]", createdID: 998
    ))
    serverA.start()
    defer { serverA.stop() }

    let serverB = try LoopbackTestServer(routes: metadataRoutes(
      endpoint: "/api/document_types/", lookupResults: "[{\"id\":64}]", createdID: 999
    ))
    serverB.start()
    defer { serverB.stop() }

    let service = makeService()
    let baseA = try #require(URL(string: serverA.baseURLString))
    let baseB = try #require(URL(string: serverB.baseURLString))

    let idA = try await service.getOrCreateDocumentType(
      name: "Invoice", baseURL: baseA, config: config(for: serverA)
    )
    let idB = try await service.getOrCreateDocumentType(
      name: "Invoice", baseURL: baseB, config: config(for: serverB)
    )

    #expect(idA == 3)
    #expect(idB == 64, "Server B's own document type id must be used")
  }

  /// `fetchRemoteTags` populates `tagCache` wholesale, which is the other way a stale id can
  /// be carried across a server switch.
  @Test func fetchRemoteTagsCachePrimingIsInvalidatedOnServerChange() async throws {
    let serverA = try LoopbackTestServer(routes: [
      LoopbackRoute(
        method: "GET",
        pathPrefix: "/api/tags/",
        response: LoopbackTestServer.json("{\"next\":null,\"results\":[{\"id\":7,\"name\":\"Invoices\"}]}")
      )
    ])
    serverA.start()
    defer { serverA.stop() }

    let serverB = try LoopbackTestServer(routes: metadataRoutes(
      endpoint: "/api/tags/", lookupResults: "[{\"id\":88}]", createdID: 999
    ))
    serverB.start()
    defer { serverB.stop() }

    let service = makeService()
    let baseA = try #require(URL(string: serverA.baseURLString))
    let baseB = try #require(URL(string: serverB.baseURLString))

    let tags = try await service.fetchRemoteTags(baseURL: baseA, config: config(for: serverA))
    #expect(tags["Invoices"] == 7)

    let idB = try await service.getOrCreateTag(name: "Invoices", baseURL: baseB, config: config(for: serverB))
    #expect(idB == 88, "A tag cached from server A's manifest must not be reused for server B")
  }

  @Test func resolvePaginationURL_acceptsRelativeURLOnSameOrigin() async throws {
    let mockTokenStore = MockTokenStoreForMetadata()
    let transport = PaperlessTransport(tokenStore: mockTokenStore)
    let service = PaperlessMetadataService(transport: transport)

    let resolved = try await service.resolvePaginationURL("/api/documents/?page=2", baseURL: baseURL)
    #expect(resolved?.absoluteString == "http://localhost:8000/api/documents/?page=2")
  }

  @Test func resolvePaginationURL_acceptsAbsoluteURLOnSameOrigin() async throws {
    let mockTokenStore = MockTokenStoreForMetadata()
    let transport = PaperlessTransport(tokenStore: mockTokenStore)
    let service = PaperlessMetadataService(transport: transport)

    let resolved = try await service.resolvePaginationURL("http://localhost:8000/api/documents/?page=3", baseURL: baseURL)
    #expect(resolved?.absoluteString == "http://localhost:8000/api/documents/?page=3")
  }

  /// DRF pagination behind a reverse proxy commonly names the server's own internal host in
  /// `next` (a Docker service name, an internal-only hostname) — a plain cross-origin rejection
  /// broke pagination entirely for that common deployment shape. It must now be rebuilt against
  /// the configured origin instead of rejected.
  @Test func resolvePaginationURL_rebuildsCrossOriginHostAgainstConfiguredOrigin() async throws {
    let mockTokenStore = MockTokenStoreForMetadata()
    let transport = PaperlessTransport(tokenStore: mockTokenStore)
    let service = PaperlessMetadataService(transport: transport)

    let resolved = try await service.resolvePaginationURL(
      "http://paperless-internal:8000/api/documents/?page=2&page_size=25",
      baseURL: baseURL
    )

    #expect(
        resolved?.absoluteString == "http://localhost:8000/api/documents/?page=2&page_size=25",
        "the follow-up request must go to the configured origin, not the internal host DRF named"
    )
  }

  @Test func resolvePaginationURL_rebuildsCrossOriginSchemeAgainstConfiguredOrigin() async throws {
    let mockTokenStore = MockTokenStoreForMetadata()
    let transport = PaperlessTransport(tokenStore: mockTokenStore)
    let service = PaperlessMetadataService(transport: transport)

    let resolved = try await service.resolvePaginationURL("https://localhost:8000/api/documents/?page=2", baseURL: baseURL)

    #expect(resolved?.scheme == "http", "the configured scheme must win, not the one DRF's next link used")
  }

  /// Only `page`/`page_size` survive the rebuild — a compromised or misbehaving `next` value must
  /// not be able to smuggle in arbitrary extra query parameters.
  @Test func resolvePaginationURL_dropsQueryItemsOtherThanPageAndPageSize() async throws {
    let mockTokenStore = MockTokenStoreForMetadata()
    let transport = PaperlessTransport(tokenStore: mockTokenStore)
    let service = PaperlessMetadataService(transport: transport)

    let resolved = try await service.resolvePaginationURL(
      "http://localhost:8000/api/documents/?page=2&page_size=25&ordering=-created&injected=1",
      baseURL: baseURL
    )

    let queryString = resolved?.query ?? ""
    #expect(queryString.contains("page=2"))
    #expect(queryString.contains("page_size=25"))
    #expect(!(queryString.contains("ordering")))
    #expect(!(queryString.contains("injected")))
  }
}

// MARK: - Mock Token Store Helper

/// Mock token store for use with real PaperlessTransport
/// Stateless mock handed to the `PaperlessTransport` actor; having no mutable state
/// makes the `Sendable` conformance safe on its own.
private final class MockTokenStoreForMetadata: APITokenPersisting, @unchecked Sendable {
  func persistAPIToken(_ token: String) async {}
}

/// A test-controlled clock for cache-TTL tests. `PaperlessMetadataService` reads its `now`
/// closure across an actor boundary on every cache lookup, so this must genuinely be safe to
/// share: both the getter and the mutator take the same lock.
private final class MutableClock: @unchecked Sendable {
  private let lock = NSLock()
  private var current: Date

  init(start: Date) {
    current = start
  }

  var now: Date {
    lock.lock()
    defer { lock.unlock() }
    return current
  }

  func advance(by seconds: TimeInterval) {
    lock.lock()
    defer { lock.unlock() }
    current = current.addingTimeInterval(seconds)
  }
}
