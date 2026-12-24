// SPDX-License-Identifier: GPL-3.0-only
@testable import PaperlessSyncCore
import XCTest

/// Stress: metadata resolution (tag/correspondent/document-type create-or-fetch) and
/// routing-rule evaluation, driven by `LoopbackTestServer` wherever a real HTTP round trip is the
/// thing under test. Failover and auth-pause scoping live in
/// `MetadataFailoverStressTests.swift` since they need `NetworkMonitor`/`ConnectionSettings`
/// rather than a loopback server.
final class MetadataRoutingStressTests: XCTestCase {

    // MARK: - Shared helpers

    private func makeService() -> PaperlessMetadataService {
        PaperlessMetadataService(transport: PaperlessTransport(tokenStore: NoOpTokenStore()))
    }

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

    // MARK: - (a) Concurrent batch, one new tag, duplicate-400 recovery

    /// 50 concurrent uploads all need the same brand-new tag. Two things must both hold:
    /// - Only ONE `POST /api/tags/` may reach the server, no matter how many callers race in --
    ///   `PaperlessMetadataService.getOrCreate` coordinates concurrent callers resolving the same
    ///   not-yet-cached name, so they do not each search and create independently.
    /// - When the create nonetheless comes back 400 "already exists" (a second, unmodeled client
    ///   won the actual race), every one of the 50 uploads must still resolve the SAME id via the
    ///   conflict-retry search, not fail.
    func testConcurrentBatchCreatesNewTagOnceAndRecoversFromDuplicate400() async throws {
        let searchResponses = SequencedResponses([
            LoopbackTestServer.json(#"{"results":[]}"#),
            LoopbackTestServer.json(#"{"results":[{"id":42}]}"#)
        ])
        let server = try LoopbackTestServer(routes: [
            LoopbackRoute(method: "GET", pathPrefix: "/api/tags/?name__iexact", responseProvider: { searchResponses.next() }),
            LoopbackRoute(
                method: "POST", pathPrefix: "/api/tags/",
                response: LoopbackTestServer.json(#"{"name":["object with this name already exists."]}"#, status: 400)
            )
        ])
        server.start()
        defer { server.stop() }

        let service = makeService()
        let base = try XCTUnwrap(URL(string: server.baseURLString))
        let cfg = config(for: server)

        let ids = try await withThrowingTaskGroup(of: Int?.self) { group in
            for _ in 0..<50 {
                group.addTask { try await service.getOrCreateTag(name: "BrandNewTag", baseURL: base, config: cfg) }
            }
            var collected: [Int?] = []
            for try await id in group { collected.append(id) }
            return collected
        }

        XCTAssertEqual(ids.count, 50)
        XCTAssertEqual(ids.compactMap { $0 }.count, 50, "every one of the 50 uploads must resolve an id")
        XCTAssertEqual(Set(ids.compactMap { $0 }), [42], "all 50 files must end up referencing the same tag id")

        let posts = server.requests(matching: { $0.method == "POST" })
        XCTAssertEqual(posts.count, 1, "no creation race across the concurrent batch")

        let searches = server.requests(matching: { $0.method == "GET" })
        XCTAssertEqual(searches.count, 2, "one initial search plus exactly one conflict-recovery retry")
    }

    // MARK: - (b) Pagination: cross-origin next, 502 mid-way, no partial-as-complete

    /// A `next` link naming a different host must be rebuilt against the configured origin (proved
    /// indirectly here: if the raw cross-host URL were dialed, the request would never reach this
    /// loopback server and the test would hang/timeout rather than observe page 2). A page that
    /// 502s must fail the whole fetch rather than silently return -- and it must not press on to
    /// a phantom later page.
    func testFetchRemoteTagsRebuildsCrossOriginNextAndFailsCleanlyOn502() async throws {
        let pageCounter = PageCounter()
        let server = try LoopbackTestServer(routes: [])
        server.setRoutes([
            LoopbackRoute(method: "GET", pathPrefix: "/api/tags/", responseProvider: {
                switch pageCounter.next() {
                case 1:
                    return LoopbackTestServer.json(
                        #"{"next":"http://evil.invalid:9999/api/tags/?page=2&page_size=1000","results":[{"id":1,"name":"Tag1"}]}"#
                    )
                case 2:
                    return LoopbackTestServer.json(#"{"detail":"bad gateway"}"#, status: 502)
                default:
                    return LoopbackTestServer.json(#"{"next":null,"results":[{"id":999,"name":"NeverReached"}]}"#)
                }
            })
        ])
        server.start()
        defer { server.stop() }

        let service = makeService()
        let base = try XCTUnwrap(URL(string: server.baseURLString))
        let cfg = config(for: server)

        do {
            _ = try await service.fetchRemoteTags(baseURL: base, config: cfg)
            XCTFail("a 502 mid-pagination must fail the lookup rather than return a partial list as complete")
        } catch {
            // Expected: the caller gets a thrown error, never a silently-truncated dictionary.
        }

        XCTAssertEqual(pageCounter.count, 2, "must stop at the failing page, never press on to a later page")
    }

    // MARK: - (c) Server renames a tag: cache invalidation, one successful retry

    /// A tag id cached from an earlier lookup is renamed/deleted server-side before an upload that
    /// still carries it. `post_document` answering with Paperless's "Invalid pk ... does not
    /// exist" shape for `tags` must invalidate every cached id (see
    /// `PaperlessClient.mentionsStaleMetadataID`/`invalidateAll`) so the *next* attempt re-resolves
    /// by name instead of repeating the same stale id forever.
    func testStaleTagIDInvalidatesCacheAndRetryReResolvesByName() async throws {
        let server = try LoopbackTestServer(routes: [
            LoopbackRoute(
                method: "GET", pathPrefix: "/api/tags/?name__iexact",
                response: LoopbackTestServer.json(#"{"results":[{"id":5}]}"#)
            ),
            LoopbackRoute(
                method: "POST", pathPrefix: "/api/documents/post_document/",
                response: LoopbackTestServer.json(#"{"tags":["Invalid pk \"5\" - object does not exist."]}"#, status: 400)
            )
        ])
        server.start()
        defer { server.stop() }

        let client = PaperlessClient(tokenStore: NoOpTokenStore())
        let pdfURL = try makeTempFile(content: "%PDF-1.4 stale-tag")
        defer { try? FileManager.default.removeItem(at: pdfURL) }

        let cfg = config(for: server)
        let routing = SyncRoutingDecision(tags: ["Renamed"], correspondent: nil, documentType: nil)

        do {
            _ = try await client.upload(filePath: pdfURL.path, routing: routing, uploadConfig: cfg)
            XCTFail("expected the stale tag id to be rejected by the server")
        } catch {
            // Expected: the 400 propagates so SyncEngine's normal retry path re-attempts later.
        }
        XCTAssertEqual(
            server.requests(matching: { $0.path.hasPrefix("/api/tags/") }).count, 2,
            "the first upload resolves the tag, then re-resolves it once after the stale-id 400"
        )

        _ = try? await client.upload(filePath: pdfURL.path, routing: routing, uploadConfig: cfg)
        XCTAssertEqual(
            server.requests(matching: { $0.path.hasPrefix("/api/tags/") }).count, 3,
            "cache invalidation on the stale-id 400 must force a fresh by-name lookup on retry, " +
            "not a permanent failure that keeps repeating the invalidated id"
        )
    }

    // MARK: - (d) Case / whitespace / non-ASCII tag-name matching policy

    /// Pins the app's actual policy, which matches Paperless-ngx's own: names are matched
    /// case-insensitively (`name__iexact`) but NOT whitespace- or otherwise normalized, so a
    /// padded or differently-cased variant of an existing name resolves to the SAME server id
    /// without ever attempting a colliding create, while a genuinely different string (extra
    /// whitespace, a different script, an emoji) is a distinct tag the server has no reason to
    /// reject.
    func testTagNameMatchingIsCaseInsensitiveButNotWhitespaceNormalized() async throws {
        let store = FakeTagStore()
        let server = try LoopbackTestServer(routes: [])
        server.setRoutes(fakeTagRoutes(store: store, server: server))
        server.start()
        defer { server.stop() }

        let service = makeService()
        let base = try XCTUnwrap(URL(string: server.baseURLString))
        let cfg = config(for: server)

        let canonical = try await service.getOrCreateTag(name: "Invoices", baseURL: base, config: cfg)
        let lower = try await service.getOrCreateTag(name: "invoices", baseURL: base, config: cfg)
        XCTAssertEqual(
            canonical, lower,
            "a case-variant name must resolve to the same server tag, matching Paperless's case-insensitive uniqueness"
        )

        let padded = try await service.getOrCreateTag(name: " Invoices ", baseURL: base, config: cfg)
        XCTAssertNotEqual(
            padded, canonical,
            "a whitespace-padded name is a genuinely different string and must not collide with the trimmed one"
        )

        let german = try await service.getOrCreateTag(name: "Rechnungen ä", baseURL: base, config: cfg)
        let emoji = try await service.getOrCreateTag(name: "📎 Invoices", baseURL: base, config: cfg)
        XCTAssertNotNil(german)
        XCTAssertNotNil(emoji)

        XCTAssertEqual(
            store.createCount, 4,
            "four genuinely distinct names, each created exactly once -- no duplicate-name rejection should ever occur here"
        )
    }

    /// Regression: `PaperlessMetadataService`'s local cache used to be keyed by the raw name, so
    /// a case-variant spelling of an ALREADY-cached tag still missed the cache and cost a full
    /// `GET /api/tags/` round trip to re-discover what the first call already learned. Folding the
    /// cache key to lowercase (`PaperlessMetadataService.foldedKey`) means the second call is a
    /// pure in-memory hit: no network request at all.
    func testCachedTagResolutionCoalescesCaseVariants_NoRoundTripOnCacheHit() async throws {
        let store = FakeTagStore()
        let server = try LoopbackTestServer(routes: [])
        server.setRoutes(fakeTagRoutes(store: store, server: server))
        server.start()
        defer { server.stop() }

        let service = makeService()
        let base = try XCTUnwrap(URL(string: server.baseURLString))
        let cfg = config(for: server)

        let canonical = try await service.getOrCreateTag(name: "Invoices", baseURL: base, config: cfg)
        let requestsAfterFirstCall = server.requests.count
        XCTAssertGreaterThan(requestsAfterFirstCall, 0, "precondition: the first resolution must actually hit the server")

        let lower = try await service.getOrCreateTag(name: "invoices", baseURL: base, config: cfg)
        XCTAssertEqual(canonical, lower)
        XCTAssertEqual(
            server.requests.count, requestsAfterFirstCall,
            "a case-variant of an already-cached name must be a pure cache hit -- no GET or POST"
        )
        XCTAssertEqual(store.createCount, 1)
    }

    /// Regression: two case-variant spellings of the SAME brand-new tag, resolved concurrently in
    /// one batch, used to each miss the (raw-name-keyed) cache and each miss `inFlightResolutions`
    /// coalescing too -- both searched, found nothing, and both raced to `POST`, so the loser ate a
    /// 400 duplicate-name rejection that its own 400-recovery path then had to search its way out
    /// of. Folding both the cache key and the `inFlightResolutions` key to lowercase means the two
    /// concurrent callers share ONE outstanding resolution, so only one `POST` (and no 400) ever
    /// reaches the server.
    func testConcurrentCaseVariantsOfANewTagCoalesceIntoOneCreate_NoDuplicate400() async throws {
        let store = FakeTagStore()
        let server = try LoopbackTestServer(routes: [])
        server.setRoutes(fakeTagRoutes(store: store, server: server))
        server.start()
        defer { server.stop() }

        let service = makeService()
        let base = try XCTUnwrap(URL(string: server.baseURLString))
        let cfg = config(for: server)

        async let first = service.getOrCreateTag(name: "Report", baseURL: base, config: cfg)
        async let second = service.getOrCreateTag(name: "REPORT", baseURL: base, config: cfg)
        let (id1, id2) = try await (first, second)

        XCTAssertEqual(id1, id2, "both spellings of the same new tag must resolve to the same id")
        XCTAssertEqual(
            store.createCount, 1,
            "concurrent case-variant callers must coalesce into one create, never a duplicate-400 round trip"
        )
    }

    // MARK: - (e) 200 routing rules: precedence, isolation, performance

    /// Exercises 200 overlapping folder/filename rules at once: a folder-tag rule keyed on the
    /// watch root's OWN name, an 8-level-deep nested file, a bare `*` and an empty pattern, and a
    /// rule for a folder that is never a component of any watched path.
    func testTwoHundredRulesDeterministicPrecedenceAndOutsideRootIsolation() {
        let watchPaths = ["/Watch/RootA", "/Watch/RootB"]

        var folderTagRules: [String: String] = [:]
        for i in 0..<190 { folderTagRules["Filler\(i)"] = "filler-tag-\(i)" }
        folderTagRules["RootA"] = "root-tag" // collides with a watch root's own folder name
        folderTagRules["L3"] = "level3-tag"
        folderTagRules["OutsideRoot"] = "leaked-tag" // never a component of any watched path

        var filenameTagRules: [String: String] = [:]
        filenameTagRules["invoice-*"] = "invoice-tag"
        filenameTagRules["*"] = "catchall-tag"
        filenameTagRules[""] = "empty-tag"

        var filenameCorrespondentRules: [String: String] = [:]
        for i in 0..<190 { filenameCorrespondentRules["filler-\(i)-*"] = "FillerCorp\(i)" }
        filenameCorrespondentRules["invoice-2024*"] = "SpecificCorp"
        filenameCorrespondentRules["invoice-*"] = "GenericCorp"
        filenameCorrespondentRules["*"] = "CatchallCorp"

        let deepPath = "/Watch/RootA/L1/L2/L3/L4/L5/L6/L7/invoice-2024.pdf"
        let decision = SyncRouting.decide(
            filePath: deepPath, watchPaths: watchPaths, exclusions: .none, applyFolderTags: true,
            rootCorrespondentMappings: [:], folderTagRules: folderTagRules, filenameTagRules: filenameTagRules,
            filenameCorrespondentRules: filenameCorrespondentRules, documentTypeRules: [:]
        )

        XCTAssertTrue(decision.tags.contains("root-tag"), "a rule keyed on the watch root's own name must still fire for it")
        XCTAssertTrue(decision.tags.contains("level3-tag"), "an intermediate folder 3 levels down must match")
        XCTAssertTrue(decision.tags.contains("invoice-tag"))
        XCTAssertTrue(decision.tags.contains("catchall-tag"), "a bare '*' rule must match every filename")
        XCTAssertFalse(decision.tags.contains("empty-tag"), "an empty pattern must never match")
        XCTAssertFalse(decision.tags.contains("leaked-tag"), "a rule for a folder outside every watch root must never fire")
        XCTAssertEqual(decision.correspondent, "SpecificCorp", "the most specific overlapping pattern must win, deterministically")

        let outsidePath = "/Somewhere/Else/OutsideRoot/random.pdf"
        let outsideDecision = SyncRouting.decide(
            filePath: outsidePath, watchPaths: watchPaths, exclusions: .none, applyFolderTags: true,
            rootCorrespondentMappings: [:], folderTagRules: folderTagRules, filenameTagRules: [:],
            filenameCorrespondentRules: [:], documentTypeRules: [:]
        )
        XCTAssertTrue(outsideDecision.tags.isEmpty, "no folder-tag rule may fire for a file outside every watch root")
    }

    /// 1000 files against 200 rules (50 in each of the four rule maps) must stay well under a
    /// second -- SyncEngine calls `SyncRouting.decide` per file on every sync cycle.
    func testRoutingRuleEvaluationForOneThousandFilesStaysUnderOneSecond() {
        let watchPaths = ["/Watch/RootA"]
        var folderTagRules: [String: String] = [:]
        var filenameTagRules: [String: String] = [:]
        var filenameCorrespondentRules: [String: String] = [:]
        var documentTypeRules: [String: String] = [:]
        for i in 0..<50 {
            folderTagRules["Folder\(i)"] = "tag-\(i)"
            filenameTagRules["pattern-\(i)-*"] = "tag-\(i)"
            filenameCorrespondentRules["corp-\(i)-*"] = "Corp\(i)"
            documentTypeRules["type-\(i)-*"] = "Type\(i)"
        }

        let files = (0..<1000).map { i in
            "/Watch/RootA/Folder\(i % 50)/Sub/pattern-\(i % 50)-\(i).pdf"
        }

        let clock = ContinuousClock()
        let elapsed = clock.measure {
            for path in files {
                _ = SyncRouting.decide(
                    filePath: path, watchPaths: watchPaths, exclusions: .none, applyFolderTags: true,
                    rootCorrespondentMappings: [:], folderTagRules: folderTagRules, filenameTagRules: filenameTagRules,
                    filenameCorrespondentRules: filenameCorrespondentRules, documentTypeRules: documentTypeRules
                )
            }
        }
        let budget: Duration = .seconds(1 * IsolatedRuntime.perfBudgetMultiplier)
        XCTAssertLessThan(elapsed, budget, "routing 1000 files against 200 rules must stay under \(budget)")
    }

    // MARK: - Test helpers

    private func makeTempFile(content: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("stress_\(UUID().uuidString)")
            .appendingPathExtension("pdf")
        try content.write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}

// MARK: - Fake tag server

/// A tiny in-process fake for Paperless's tag endpoint that mimics its real case-insensitive name
/// uniqueness: `name__iexact` matches case-insensitively but not whitespace- or otherwise
/// normalized, and a `POST` whose name case-insensitively collides with an existing tag is
/// rejected the way Paperless-ngx's DRF `UniqueValidator` actually answers: a plain HTTP 400.
final class FakeTagStore: @unchecked Sendable {
    private let lock = NSLock()
    private var idsByName: [String: Int] = [:]
    private var nextID = 1
    private(set) var createCount = 0

    func find(_ name: String) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        return idsByName.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    enum CreateOutcome { case created(Int), duplicate }

    func create(_ name: String) -> CreateOutcome {
        lock.lock()
        defer { lock.unlock() }
        createCount += 1
        if idsByName.contains(where: { $0.key.caseInsensitiveCompare(name) == .orderedSame }) {
            return .duplicate
        }
        let id = nextID
        nextID += 1
        idsByName[name] = id
        return .created(id)
    }
}

/// Builds the GET/POST routes for `FakeTagStore`, reading the just-recorded request off `server`
/// from inside each response provider (the provider closure itself receives no arguments).
func fakeTagRoutes(store: FakeTagStore, server: LoopbackTestServer) -> [LoopbackRoute] {
    [
        LoopbackRoute(method: "GET", pathPrefix: "/api/tags/", responseProvider: {
            guard let last = server.requests.last, last.method == "GET" else {
                return LoopbackTestServer.json(#"{"results":[]}"#)
            }
            let name = queryValue(fromPath: last.path, key: "name__iexact") ?? ""
            if let id = store.find(name) {
                return LoopbackTestServer.json("{\"results\":[{\"id\":\(id)}]}")
            }
            return LoopbackTestServer.json(#"{"results":[]}"#)
        }),
        LoopbackRoute(method: "POST", pathPrefix: "/api/tags/", responseProvider: {
            guard let last = server.requests.last, last.method == "POST" else {
                return LoopbackTestServer.json(#"{"detail":"bad"}"#, status: 400)
            }
            let name = jsonStringField(fromBody: last.body, key: "name") ?? ""
            switch store.create(name) {
            case .created(let id):
                return LoopbackTestServer.json("{\"id\":\(id)}", status: 201)
            case .duplicate:
                return LoopbackTestServer.json(#"{"name":["object with this name already exists."]}"#, status: 400)
            }
        })
    ]
}

private func queryValue(fromPath path: String, key: String) -> String? {
    guard let components = URLComponents(string: "http://placeholder\(path)") else { return nil }
    return components.queryItems?.first(where: { $0.name == key })?.value
}

private func jsonStringField(fromBody body: String, key: String) -> String? {
    guard let data = body.data(using: .utf8),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return nil }
    return json[key] as? String
}

/// A thread-safe monotonic page counter for pagination tests that need to answer differently
/// page to page.
final class PageCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }
}

/// A token store with nothing to persist into, shared by every test in this file.
private struct NoOpTokenStore: APITokenPersisting {
    func persistAPIToken(_ token: String) async {}
}
