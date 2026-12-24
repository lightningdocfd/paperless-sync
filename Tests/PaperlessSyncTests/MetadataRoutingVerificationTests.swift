// SPDX-License-Identifier: GPL-3.0-only
import XCTest

@testable import PaperlessSyncCore

/// Adversarial verification of two commits:
///
/// - `ec848d0` (`PaperlessMetadataService.getOrCreate`): per-name in-flight `Task` coalescing
///   plus retrying the conflict-recovery search on a bare 400, not just a "409"-tagged
///   `.badRequest`.
/// - `ad0fd7c` (`SyncRouting.decide`): computing `folderComponents` once per file instead of
///   resolving symlinks up to 4x, with the per-watch-root debug logging removed.
///
/// `testConcurrentBatchCreatesNewTagOnceAndRecoversFromDuplicate400` in
/// `MetadataRoutingStressTests.swift` already covers coalescing under a 50-way race plus 400
/// recovery. This file covers what that test does not: in-flight cancellation, a genuinely
/// invalid (non-conflict) 400 not looping, and a fuzzed pre/post-refactor `decide()` diff.
final class MetadataRoutingVerificationTests: XCTestCase {

    // MARK: - Metadata helpers

    private func makeService() -> PaperlessMetadataService {
        PaperlessMetadataService(transport: PaperlessTransport(tokenStore: VerificationNoOpTokenStore()))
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

    // MARK: - Q2: cancelling the initiating caller does not orphan or fail the shared task

    /// The first caller's `Task` (the one that inserts into `inFlightResolutions` and actually
    /// drives the network call) is unstructured: `Task { [weak self] in ... }` is not a child of
    /// the calling context, so cancelling the caller that *triggered* the resolution must not
    /// cancel the shared in-flight task, and every other waiter (including the cancelled caller,
    /// if it is re-awaited) must still resolve to the id the request actually got.
    func testCancellingInitiatingCallerDoesNotFailOtherWaiters() async throws {
        let server = try LoopbackTestServer(routes: [
            LoopbackRoute(
                method: "GET", pathPrefix: "/api/tags/?name__iexact",
                response: LoopbackTestServer.json(#"{"results":[]}"#)
            ),
            LoopbackRoute(
                method: "POST", pathPrefix: "/api/tags/",
                response: LoopbackTestServer.json(#"{"id":77}"#, status: 201)
            )
        ])
        server.start()
        defer { server.stop() }

        let service = makeService()
        let base = try XCTUnwrap(URL(string: server.baseURLString))
        let cfg = config(for: server)

        // First caller: this is the one whose call to getOrCreateTag creates and registers the
        // shared in-flight Task.
        let firstTask = Task {
            try await service.getOrCreateTag(name: "CancelRace", baseURL: base, config: cfg)
        }
        // Give the first caller a moment to actually register the in-flight task before we
        // start the second waiter and cancel the first.
        try await Task.sleep(nanoseconds: 20_000_000)

        let secondTask = Task {
            try await service.getOrCreateTag(name: "CancelRace", baseURL: base, config: cfg)
        }

        firstTask.cancel()

        // The second waiter, which never asked to be cancelled, must still get a real id -- the
        // shared resolution must not have been torn down by the first caller's cancellation.
        let secondResult = try await secondTask.value
        XCTAssertEqual(
            secondResult, 77, "an uninvolved waiter must still resolve the shared id after another caller cancels")

        // The first caller's own outcome is allowed to be either the resolved id (if it observed
        // completion before its cancellation was noticed) or a CancellationError -- Swift makes
        // no promise about exactly when cancellation is observed relative to an unrelated Task's
        // completion. What it must NOT do is hang forever or crash.
        do {
            let firstResult = try await firstTask.value
            XCTAssertEqual(firstResult, 77)
        } catch is CancellationError {
            // Acceptable outcome.
        }
    }

    // MARK: - Q4: a genuine (non-conflict) 400 must fail cleanly, not loop or double-POST

    /// A server that always answers creation with a 400 that has nothing to do with a duplicate
    /// name (e.g. "this field may not be blank") still matches the broad `.clientError(400, _)`
    /// conflict check, since that check does not inspect the message. The retry path must still
    /// be bounded to exactly one extra GET and must surface the original error -- never loop, and
    /// never fire a second POST.
    func testAlwaysConflictingCreateBodyFailsCleanlyWithoutLoopingOrDoublePosting() async throws {
        let server = try LoopbackTestServer(routes: [
            LoopbackRoute(
                method: "GET", pathPrefix: "/api/correspondents/?name__iexact",
                response: LoopbackTestServer.json(#"{"results":[]}"#)
            ),
            LoopbackRoute(
                method: "POST", pathPrefix: "/api/correspondents/",
                response: LoopbackTestServer.json(#"{"name":["This field may not be blank."]}"#, status: 400)
            )
        ])
        server.start()
        defer { server.stop() }

        let service = makeService()
        let base = try XCTUnwrap(URL(string: server.baseURLString))
        let cfg = config(for: server)

        do {
            _ = try await service.getOrCreateCorrespondent(name: "InvalidName", baseURL: base, config: cfg)
            XCTFail("a create that always 400s with a non-conflict reason must not resolve to an id")
        } catch {
            // Expected: the original error propagates rather than being swallowed.
        }

        let posts = server.requests(matching: { $0.method == "POST" })
        XCTAssertEqual(posts.count, 1, "a non-conflict 400 must not trigger a second POST")

        let searches = server.requests(matching: { $0.method == "GET" })
        XCTAssertEqual(
            searches.count, 2, "bounded to exactly one initial search plus one conflict-recovery retry, never more")
    }

    // MARK: - Q5: differing case does not coalesce, but does not fail permanently either

    /// `inFlightResolutions` is keyed on the raw, non-lowercased name (consistent with the
    /// pre-existing `tagCache`/`correspondentCache`, which were never case-folded either), so
    /// "Invoices" and "invoices" requested concurrently do NOT share one in-flight task and will
    /// both reach the server. Documented here as a known limitation rather than "fixed": the
    /// 400-conflict retry (this same commit) recovers the loser via the case-insensitive
    /// `name__iexact` search, so both calls still resolve to the SAME id -- just at the cost of
    /// an extra POST attempt instead of true coalescing.
    /// `PaperlessMetadataService`'s in-flight coalescing key (like its cache key) is folded to
    /// lowercase, matching the server's own `name__iexact` uniqueness — see
    /// `MetadataRoutingStressTests.testConcurrentCaseVariantsOfANewTagCoalesceIntoOneCreate_NoDuplicate400`.
    /// So two differing-case callers for the SAME brand-new name no longer each race their own
    /// search-then-create (with the loser recovering from a 400): they share ONE resolution, and
    /// exactly one GET and one POST reach the server.
    func testDifferentCaseNamesCoalesceIntoOneResolution() async throws {
        let searchResponses = SequencedResponses([
            LoopbackTestServer.json(#"{"results":[]}"#)
        ])
        let server = try LoopbackTestServer(routes: [
            LoopbackRoute(
                method: "GET", pathPrefix: "/api/tags/?name__iexact", responseProvider: { searchResponses.next() }),
            LoopbackRoute(
                method: "POST", pathPrefix: "/api/tags/",
                response: LoopbackTestServer.json(#"{"id":99}"#, status: 201)
            )
        ])
        server.start()
        defer { server.stop() }

        let service = makeService()
        let base = try XCTUnwrap(URL(string: server.baseURLString))
        let cfg = config(for: server)

        async let lower = service.getOrCreateTag(name: "invoices", baseURL: base, config: cfg)
        async let upper = service.getOrCreateTag(name: "Invoices", baseURL: base, config: cfg)

        let (lowerID, upperID) = try await (lower, upper)
        XCTAssertEqual(lowerID, 99)
        XCTAssertEqual(upperID, 99, "differing-case callers for the same new name must converge on one id")
        XCTAssertEqual(
            server.requests.filter { $0.method == "GET" }.count, 1,
            "coalesced callers must share a single search, not one each"
        )
        XCTAssertEqual(
            server.requests.filter { $0.method == "POST" }.count, 1,
            "coalesced callers must share a single create, never racing into a duplicate-400"
        )
    }

    // MARK: - Q6: pre/post-refactor `SyncRouting.decide()` fuzz-equivalence

    /// Deterministic pseudo-random generator (avoids `SystemRandomNumberGenerator` so a failing
    /// seed can be reproduced).
    private struct SeededGenerator: RandomNumberGenerator {
        private var state: UInt64
        init(seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }
        mutating func next() -> UInt64 {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return state
        }
    }

    private static let rootNames = ["Scans", "House", "Invoices", "receipts", "Tax Docs", "A", "b"]
    private static let folderNames = ["2024", "Q1", "sub folder", "Draft", "final", "x", "空文件夹", "a b", "UPPER"]
    private static let fileNames = ["doc.pdf", "Report.PDF", "scan 1.jpg", "invoice.PDF", "a.txt", "receipt (1).pdf"]
    private static let patternPool = ["*.pdf", "scan*", "*", "invoice", "a?.txt", "  *.pdf  ", "Report.pdf"]

    private func randomPath(
        using generator: inout SeededGenerator, roots: [String]
    ) -> (path: String, watchPaths: [String]) {
        let root = roots.randomElement(using: &generator) ?? "Scans"
        var components: [String] = [root]
        let depth = Int.random(in: 0...3, using: &generator)
        for _ in 0..<depth {
            components.append(Self.folderNames.randomElement(using: &generator) ?? "sub")
        }
        let file = Self.fileNames.randomElement(using: &generator) ?? "doc.pdf"
        let relPath = (components + [file]).joined(separator: "/")
        let base = "/tmp/paperlesssync-fuzz-\(abs(root.hashValue % 5))"
        let watchPaths = roots.map { "\(base)/\($0)" }
        let filePath = "\(base)/\(relPath)"
        return (filePath, watchPaths)
    }

    private func randomRules(using generator: inout SeededGenerator, keys: [String]) -> [String: String] {
        var rules: [String: String] = [:]
        let count = Int.random(in: 0...4, using: &generator)
        for _ in 0..<count {
            guard let key = keys.randomElement(using: &generator) else { continue }
            let padded = Bool.random(using: &generator) ? key : "  \(key)  "
            rules[padded] = "tagA, tagB"
        }
        return rules
    }

    /// 100 random rule sets x 100 random paths through both the legacy (pre-`ad0fd7c`) and
    /// current `SyncRouting.decide()`, asserting identical `SyncRoutingDecision` output. Paths
    /// vary root/nesting depth/case/unicode/trailing content; rule keys vary trimmed vs
    /// untrimmed and case. Files outside every watch root and files directly at a watch root
    /// (depth 0) are both represented since `randomPath` includes depth 0.
    func testDecideMatchesLegacyOracleAcrossGeneratedCorpus() throws {
        var generator = SeededGenerator(seed: 0xC0FFEE)
        var mismatches: [String] = []
        let roots = Self.rootNames

        for ruleSetIndex in 0..<100 {
            let folderTagRules = randomRules(using: &generator, keys: roots + Self.folderNames)
            let filenameTagRules = randomRules(using: &generator, keys: Self.patternPool)
            let filenameCorrespondentRules = randomRules(using: &generator, keys: Self.patternPool)
            let documentTypeRules = randomRules(using: &generator, keys: Self.patternPool)
            var correspondentMappings: [String: String] = [:]
            for root in roots where Bool.random(using: &generator) {
                correspondentMappings[root] = "Correspondent-\(root)"
            }
            let applyFolderTags = Bool.random(using: &generator)
            let exclusions = Bool.random(using: &generator)
                ? ExclusionEvaluator(
                    rules: ExclusionRules(customRules: [
                        CustomExclusionRule(kind: .nameContains, value: "Draft"),
                        CustomExclusionRule(kind: .filenamePattern, value: "*.tmp")
                    ]),
                    watchRoots: [])
                : ExclusionEvaluator.none

            for pathIndex in 0..<100 {
                let (filePath, watchPaths) = randomPath(using: &generator, roots: roots)
                // Occasionally exercise a file entirely outside every watch root.
                let effectiveWatchPaths = (pathIndex % 37 == 0) ? [] : watchPaths

                let legacy = LegacySyncRoutingOracle.decide(
                    filePath: filePath,
                    watchPaths: effectiveWatchPaths,
                    exclusions: exclusions,
                    applyFolderTags: applyFolderTags,
                    rootCorrespondentMappings: correspondentMappings,
                    folderTagRules: folderTagRules,
                    filenameTagRules: filenameTagRules,
                    filenameCorrespondentRules: filenameCorrespondentRules,
                    documentTypeRules: documentTypeRules
                )
                let current = SyncRouting.decide(
                    filePath: filePath,
                    watchPaths: effectiveWatchPaths,
                    exclusions: exclusions,
                    applyFolderTags: applyFolderTags,
                    rootCorrespondentMappings: correspondentMappings,
                    folderTagRules: folderTagRules,
                    filenameTagRules: filenameTagRules,
                    filenameCorrespondentRules: filenameCorrespondentRules,
                    documentTypeRules: documentTypeRules
                )

                if legacy != current {
                    mismatches.append(
                        "ruleSet \(ruleSetIndex) path \(pathIndex): \(filePath) watchPaths=\(effectiveWatchPaths) "
                            + "legacy=\(legacy) current=\(current)"
                    )
                }
            }
        }

        XCTAssertTrue(
            mismatches.isEmpty,
            "found \(mismatches.count) divergence(s) between legacy and current decide():\n"
                + mismatches.prefix(10).joined(separator: "\n")
        )
    }
}

/// Token store with nothing to persist into, local to this file (each test file that needs one
/// declares its own private copy -- see `MetadataRoutingStressTests.swift`).
private struct VerificationNoOpTokenStore: APITokenPersisting {
    func persistAPIToken(_ token: String) async {}
}
