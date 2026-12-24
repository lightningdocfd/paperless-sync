// SPDX-License-Identifier: GPL-3.0-only
import CryptoKit
import Foundation
@testable import PaperlessSyncCore

// Support types for `SoakTests.swift`: a seeded PRNG, a fake Paperless server that plays the same
// dedup/task-confirmation game the real server does, and the small bookkeeping the driver needs to
// know what it created without re-deriving it from the database on every action.

// MARK: - Seeded PRNG

/// xorshift64*, seeded so a failing soak run can be reproduced exactly from its logged seed.
/// `SystemRandomNumberGenerator` cannot be seeded, which is the entire point here.
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed == 0 ? 0x9E3779B97F4A7C15 : seed
    }

    mutating func next() -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state &* 0x2545F4914F6CDD1D
    }
}

// MARK: - Tracked file model

/// One file the driver has created, as the driver itself understands it — not a re-read of the
/// database. Filenames change under rename, so entries are keyed by a stable synthetic id.
final class SoakTrackedFile {
    let trackID: String
    var directory: URL
    var filename: String
    /// The exact bytes last written, kept in memory (files are a few KB) so a byte-copy or an
    /// invariant check never has to depend on the file still existing on disk.
    var content: Data
    var contentHash: String
    /// When the current content last became stable (created or last rewritten). The 30s
    /// "settled" invariant window is measured from here.
    var settledAt: Date
    var deleted = false
    /// Set once an invariant scan has observed this row `done` on the server, so future scans
    /// don't need to keep re-deriving it.
    var confirmedDoneHash: String?

    var path: String { directory.appendingPathComponent(filename).path }

    init(trackID: String, directory: URL, filename: String, content: Data, contentHash: String, settledAt: Date) {
        self.trackID = trackID
        self.directory = directory
        self.filename = filename
        self.content = content
        self.contentHash = contentHash
        self.settledAt = settledAt
    }
}

// MARK: - Fake Paperless server

/// A synthetic document as the fake server "stored" it.
struct SoakDocument {
    let id: Int
    let hash: String
}

enum SoakFault: String {
    case none
    case serverError500
    case timeout
    case droppedBody
    case unauthorizedOnce
    case htmlBody
}

/// Plays Paperless-ngx closely enough for the soak test: `post_document` always answers with a
/// task id; a later `/api/tasks/` poll goes PENDING for 1-3 polls and then resolves. Content is
/// deduplicated server-side by SHA-256 of the bytes actually received (mirroring the real
/// server's checksum uniqueness), so two uploads of identical content — whether from the driver's
/// intentional byte-copies or from a genuine race between local dedup and an in-flight upload —
/// collapse into one stored document and the second resolves as a task FAILURE carrying a
/// "duplicate" message, exactly as `PaperlessTransport+Confirmation.swift` expects.
///
/// Deliberately NOT modeled: a synthetic "duplicate verdict" fault that forces a duplicate result
/// for content that was never actually stored. That would desync this server's bookkeeping from
/// what a real server does (a duplicate verdict always references content that genuinely already
/// exists), and would make the harness itself produce false invariant violations. Real duplicate
/// verdicts are exercised plenty by the "byte-copy of an earlier file" driver action instead.
final class SoakPaperlessServer: @unchecked Sendable {
    let server: LoopbackTestServer
    private let lock = NSLock()

    private var nextDocID = 1
    /// hash -> stored document. The authoritative "what's really on the server" ledger; invariant
    /// checks read this directly rather than round-tripping through HTTP.
    private(set) var documentsByHash: [String: SoakDocument] = [:]
    /// task id -> outcome, resolved lazily as `/api/tasks/` is polled.
    private var tasks: [String: TaskRecord] = [:]

    private var fault: SoakFault = .none
    private var unauthorizedRemaining = 0

    /// Per-endpoint (tags/correspondents/document_types) name -> id, backing `handleMetaEndpoint`.
    private var metaIDsByEndpoint: [String: [String: Int]] = [:]
    private var nextMetaID = 1

    private struct TaskRecord {
        let hash: String
        var pollsRemaining: Int
        /// nil until the task resolves; then fixed for every future poll.
        var resolvedDocumentID: Int?
        var resolvedDuplicateOfID: Int?
    }

    init() throws {
        server = try LoopbackTestServer(routes: [])
        server.setRoutes(makeRoutes())
    }

    func start() { server.start() }
    func stop() { server.stop() }
    var baseURLString: String { server.baseURLString }

    // MARK: Fault control

    func setFault(_ fault: SoakFault) {
        lock.lock()
        self.fault = fault
        if fault == .unauthorizedOnce { unauthorizedRemaining = 1 }
        lock.unlock()
    }

    func clearFault() {
        lock.lock()
        fault = .none
        unauthorizedRemaining = 0
        lock.unlock()
    }

    /// True once every distinct hash the server holds has a resolved document id — used only for
    /// diagnostics in failure dumps.
    var documentCount: Int {
        lock.lock(); defer { lock.unlock() }
        return documentsByHash.count
    }

    // MARK: Routing

    private func makeRoutes() -> [LoopbackRoute] {
        [
            LoopbackRoute(method: "POST", pathPrefix: "/api/documents/post_document/", responseProvider: { [weak self] in
                self?.handlePostDocument() ?? LoopbackTestServer.json("{}", status: 500)
            }),
            LoopbackRoute(method: "GET", pathPrefix: "/api/tasks/", responseProvider: { [weak self] in
                self?.handleTaskPoll() ?? LoopbackTestServer.json("[]")
            }),
            LoopbackRoute(method: "GET", pathPrefix: "/api/documents/", responseProvider: { [weak self] in
                self?.handleChecksumLookup() ?? LoopbackTestServer.json("{\"count\":0,\"results\":[]}")
            }),
            LoopbackRoute(pathPrefix: "/api/tags/", responseProvider: { [weak self] in
                self?.handleMetaEndpoint("/api/tags/") ?? LoopbackTestServer.json("{\"count\":0,\"results\":[]}")
            }),
            LoopbackRoute(pathPrefix: "/api/correspondents/", responseProvider: { [weak self] in
                self?.handleMetaEndpoint("/api/correspondents/") ?? LoopbackTestServer.json("{\"count\":0,\"results\":[]}")
            }),
            LoopbackRoute(pathPrefix: "/api/document_types/", responseProvider: { [weak self] in
                self?.handleMetaEndpoint("/api/document_types/") ?? LoopbackTestServer.json("{\"count\":0,\"results\":[]}")
            })
        ]
    }

    /// Tags/correspondents/document types all follow the same "resolve by exact name, create if
    /// missing" protocol (`PaperlessMetadataService.performGetOrCreate`): a bare GET lists
    /// everything (used by the periodic snapshot refresh), a GET with `name__iexact=` looks up one
    /// name, and a POST creates one and must answer with `{"id": <int>}` — the shape
    /// `performGetOrCreate`'s `CreateResp` actually decodes. Answering POST with the same static
    /// list stub every other test file uses (fine for those, since they never call
    /// `applyFolderTags`'s default-on folder-as-tag path) is what silently failed every soak
    /// upload: the client's `Int`-decode of the list stub threw, and every item became a `failed`
    /// row on its very first attempt with no document ever reaching `post_document`.
    private func handleMetaEndpoint(_ endpoint: String) -> String {
        if let intercepted = interceptForFault() { return intercepted }
        guard let request = server.requests(matching: { $0.path.hasPrefix(endpoint) }).last else {
            return LoopbackTestServer.json("{\"count\":0,\"results\":[]}")
        }

        if request.method.uppercased() == "POST" {
            let name = SoakPaperlessServer.jsonStringField(request.body, key: "name") ?? "unnamed"
            lock.lock()
            var table = metaIDsByEndpoint[endpoint] ?? [:]
            let id: Int
            if let existing = table[name] {
                id = existing
            } else {
                id = nextMetaID
                nextMetaID += 1
                table[name] = id
                metaIDsByEndpoint[endpoint] = table
            }
            lock.unlock()
            return LoopbackTestServer.json("{\"id\":\(id),\"name\":\"\(name)\"}", status: 201)
        }

        if let name = SoakPaperlessServer.lastQueryValue(from: server, pathPrefix: endpoint, key: "name__iexact") {
            lock.lock()
            let id = metaIDsByEndpoint[endpoint]?[name]
            lock.unlock()
            guard let id else { return LoopbackTestServer.json("{\"count\":0,\"results\":[]}") }
            return LoopbackTestServer.json("{\"count\":1,\"results\":[{\"id\":\(id),\"name\":\"\(name)\"}]}")
        }

        // A bare list request (the periodic snapshot refresh's `fetchRemoteTags`).
        lock.lock()
        let table = metaIDsByEndpoint[endpoint] ?? [:]
        lock.unlock()
        let results = table.map { "{\"id\":\($0.value),\"name\":\"\($0.key.jsonEscaped)\"}" }.joined(separator: ",")
        return LoopbackTestServer.json("{\"next\":null,\"results\":[\(results)]}")
    }

    /// Whether the currently-armed fault (a one-shot HTTP-layer override) should intercept this
    /// request instead of normal handling. Consumes the one-shot fault on the way out.
    private func interceptForFault() -> String? {
        lock.lock()
        defer { lock.unlock() }
        switch fault {
        case .none:
            return nil
        case .serverError500:
            return LoopbackTestServer.json("{\"detail\":\"internal error\"}", status: 500)
        case .timeout:
            // Blocks this connection's own thread, not the fault window's clock — a slow
            // upstream, not a literal client-side timeout.
            Thread.sleep(forTimeInterval: 3)
            return nil
        case .droppedBody:
            // Handled entirely by `armPartialBodyDrops`; nothing to intercept here.
            return nil
        case .unauthorizedOnce:
            guard unauthorizedRemaining > 0 else { return nil }
            unauthorizedRemaining -= 1
            return LoopbackTestServer.json("{\"detail\":\"Invalid token\"}", status: 401)
        case .htmlBody:
            return nil // handled per-endpoint since only post_document's body shape matters
        }
    }

    private func handlePostDocument() -> String {
        if let intercepted = interceptForFault() { return intercepted }

        let isHTMLFault: Bool = {
            lock.lock(); defer { lock.unlock() }
            return fault == .htmlBody
        }()

        guard let bytes = SoakPaperlessServer.extractLastDocumentBytes(from: server) else {
            return LoopbackTestServer.json("{\"detail\":\"no document part\"}", status: 400)
        }
        let hash = ChecksumUtility.sha256(of: bytes)

        lock.lock()
        let taskID = UUID().uuidString
        let polls = Int.random(in: 1...3)
        if let existing = documentsByHash[hash] {
            tasks[taskID] = TaskRecord(hash: hash, pollsRemaining: polls, resolvedDocumentID: nil, resolvedDuplicateOfID: existing.id)
        } else {
            let doc = SoakDocument(id: nextDocID, hash: hash)
            nextDocID += 1
            documentsByHash[hash] = doc
            tasks[taskID] = TaskRecord(hash: hash, pollsRemaining: polls, resolvedDocumentID: doc.id, resolvedDuplicateOfID: nil)
        }
        lock.unlock()

        if isHTMLFault {
            // A 2xx that does not carry a task id at all — the content is genuinely stored (the
            // ledger update above already ran), but the caller must fall back to checksum
            // confirmation, exactly like a proxy that mangles the response body.
            return LoopbackTestServer.html("<html><body>ok</body></html>")
        }
        return LoopbackTestServer.json("\"\(taskID)\"")
    }

    private func handleTaskPoll() -> String {
        if let intercepted = interceptForFault() { return intercepted }

        // The loopback server doesn't hand the query string to the route matcher, so recover the
        // task id from the most recently recorded matching request instead.
        guard let taskID = SoakPaperlessServer.lastQueryValue(from: server, pathPrefix: "/api/tasks/", key: "task_id") else {
            return LoopbackTestServer.json("[]")
        }

        lock.lock()
        defer { lock.unlock() }
        guard var record = tasks[taskID] else { return LoopbackTestServer.json("[]") }
        defer { tasks[taskID] = record }

        if record.pollsRemaining > 0 {
            record.pollsRemaining -= 1
            return LoopbackTestServer.json(
                "[{\"task_id\":\"\(taskID)\",\"status\":\"PENDING\"}]"
            )
        }
        if let duplicateOf = record.resolvedDuplicateOfID {
            return LoopbackTestServer.json(
                "[{\"task_id\":\"\(taskID)\",\"status\":\"FAILURE\",\"result_data\":{\"duplicate_of\":\(duplicateOf)}}]"
            )
        }
        let docID = record.resolvedDocumentID ?? -1
        return LoopbackTestServer.json(
            "[{\"task_id\":\"\(taskID)\",\"status\":\"SUCCESS\",\"result_data\":{\"document_id\":\(docID)}}]"
        )
    }

    private func handleChecksumLookup() -> String {
        if let intercepted = interceptForFault() { return intercepted }
        guard let hash = SoakPaperlessServer.lastQueryValue(from: server, pathPrefix: "/api/documents/", key: "checksum__iexact") else {
            return LoopbackTestServer.json("{\"count\":0,\"results\":[]}")
        }
        lock.lock()
        let doc = documentsByHash[hash]
        lock.unlock()
        guard let doc else { return LoopbackTestServer.json("{\"count\":0,\"results\":[]}") }
        return LoopbackTestServer.json(
            "{\"count\":1,\"results\":[{\"id\":\(doc.id),\"checksum\":\"\(doc.hash)\"}]}"
        )
    }

    // MARK: - Request inspection helpers

    /// Extracts the raw bytes of the `document` multipart part from the most recently recorded
    /// `post_document` request.
    ///
    /// `RecordedRequest.body` was built by `LoopbackTestServer.parse` as
    /// `String(bytes: body, encoding: .utf8) ?? String(bytes: body, encoding: .isoLatin1)` —
    /// UTF-8 *first*. Random file content is unlikely but not guaranteed to be invalid UTF-8, so
    /// assuming the isoLatin1 branch unconditionally re-encodes the wrong bytes whenever the
    /// original happened to be valid UTF-8, silently hashing and storing the wrong content. The
    /// client's own `Content-Length` header disambiguates which encoding actually round-trips.
    ///
    /// Every further search then happens at the byte level (`Data.range(of:)`), never by slicing
    /// on `String.Index`/`Character` offsets: if the UTF-8 branch was used and the file content
    /// contains multi-byte sequences, a character-counted offset silently under-counts the byte
    /// offset, slicing out the wrong range even once the encoding itself is chosen correctly.
    private static func extractLastDocumentBytes(from server: LoopbackTestServer) -> Data? {
        guard let request = server.requests(matching: { $0.path.hasPrefix("/api/documents/post_document/") }).last,
              let contentType = request.header("content-type"),
              let boundaryRange = contentType.range(of: "boundary="),
              let contentLengthString = request.header("content-length"),
              let contentLength = Int(contentLengthString)
        else { return nil }
        let boundaryMarker = Data(("--" + contentType[boundaryRange.upperBound...]).utf8)

        let utf8Bytes = request.body.data(using: .utf8)
        let latin1Bytes = request.body.data(using: .isoLatin1)
        let bodyBytes: Data
        if let utf8Bytes, utf8Bytes.count == contentLength {
            bodyBytes = utf8Bytes
        } else if let latin1Bytes, latin1Bytes.count == contentLength {
            bodyBytes = latin1Bytes
        } else {
            return nil
        }

        let namePart = Data("name=\"document\"".utf8)
        let headerBlankLine = Data("\r\n\r\n".utf8)
        let boundaryWithPrefix = Data("\r\n".utf8) + boundaryMarker

        guard let nameRange = bodyBytes.range(of: namePart),
              let headerEnd = bodyBytes.range(of: headerBlankLine, in: nameRange.upperBound..<bodyBytes.endIndex)
        else { return nil }

        let contentStart = headerEnd.upperBound
        guard let boundaryStart = bodyBytes.range(of: boundaryWithPrefix, in: contentStart..<bodyBytes.endIndex) else {
            return nil
        }

        guard boundaryStart.lowerBound >= contentStart else { return nil }
        return bodyBytes.subdata(in: contentStart..<boundaryStart.lowerBound)
    }

    /// Recovers a query-string value from the most recent recorded request whose path starts with
    /// `pathPrefix` — `LoopbackTestServer` matches routes on path prefix only and strips nothing,
    /// so the full path (with query string) is still in `RecordedRequest.path`.
    private static func lastQueryValue(from server: LoopbackTestServer, pathPrefix: String, key: String) -> String? {
        guard let request = server.requests(matching: { $0.path.hasPrefix(pathPrefix) }).last else { return nil }
        guard let queryStart = request.path.firstIndex(of: "?") else { return nil }
        let query = request.path[request.path.index(after: queryStart)...]
        for pair in query.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1)
            guard parts.count == 2, parts[0] == key else { continue }
            return parts[1].removingPercentEncoding ?? String(parts[1])
        }
        return nil
    }

    /// Extracts a top-level string field from a JSON request body (e.g. the `name` field of a
    /// tag/correspondent/document-type create request).
    private static func jsonStringField(_ body: String, key: String) -> String? {
        guard let data = body.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return object[key] as? String
    }
}

private extension String {
    /// Minimal JSON string escaping for names embedded in hand-built response bodies.
    var jsonEscaped: String {
        replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }
}

extension ChecksumUtility {
    /// SHA-256 of an in-memory buffer, matching `computeSHA256(url:)`'s output format (lowercase
    /// hex) so hashes computed by the driver and by the fake server are directly comparable.
    static func sha256(of data: Data) -> String {
        var hasher = SHA256()
        hasher.update(data: data)
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Diagnostics & memory

/// Split out of `SoakTests.swift` purely for SwiftLint's `file_length` budget.
@MainActor
extension SoakTests {

    func diagnosticsDump(violations: [String]) -> String {
        var lines: [String] = []
        lines.append("SoakTests FAILED — seed=\(seed)")
        lines.append("Violations:")
        for violation in violations { lines.append("  - \(violation)") }
        lines.append("Last \(recentActions.count) driver actions:")
        for action in recentActions { lines.append("  \(action)") }
        lines.append("Server document count: \(soakServer.documentCount)")
        lines.append("Server documentsByHash: \(soakServer.documentsByHash)")
        lines.append("Tracked file count: \(tracked.count) (alive: \(aliveTracked().count))")
        lines.append("Tracked hashes: \(tracked.values.map { ($0.filename, $0.contentHash) })")
        lines.append("Last 20 server requests: \(soakServer.server.requests.suffix(20).map { "\($0.method) \($0.path)" })")
        return lines.joined(separator: "\n")
    }

    func residentMemoryBytes() -> UInt64? {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let result: kern_return_t = withUnsafeMutablePointer(to: &info) { pointer -> kern_return_t in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { reboundPointer in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), reboundPointer, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return info.resident_size
    }
}
