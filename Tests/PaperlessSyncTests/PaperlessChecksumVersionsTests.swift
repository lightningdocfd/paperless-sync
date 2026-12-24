import Foundation
import Testing

@testable import PaperlessSyncCore

/// Paperless-ngx 3.x list rows carry checksums only under `versions[]`; hash confirmation and the
/// manifest must read them and must never confirm on an unmatched row.
struct PaperlessChecksumVersionsTests {
    private struct NoOpTokenStore: APITokenPersisting {
        func persistAPIToken(_ token: String) async {}
    }

    private static func row(id: Int, checksum: String) -> String {
        """
        {"id":\(id),"title":"Scan","correspondent":null,"tags":[],"created":"2026-01-02",
         "versions":[{"id":\(id),"checksum":"\(checksum)","is_root":true,"version_label":null}]}
        """
    }

    private static func page(count: Int, rows: [String]) -> String {
        "{\"count\":\(count),\"next\":null,\"previous\":null,\"all\":[],\"results\":[\(rows.joined(separator: ","))]}"
    }

    private func lookup(body: String, hash: String) async throws -> (exists: Bool, documentID: Int?) {
        let server = try LoopbackTestServer(routes: [
            LoopbackRoute(pathPrefix: "/api/documents/", response: LoopbackTestServer.json(body))
        ])
        server.start()
        defer { server.stop() }
        let base = try #require(URL(string: server.baseURLString))
        let client: any PaperlessUploading = PaperlessClient(tokenStore: NoOpTokenStore())
        return try await client.findDocumentByHash(
            hash: hash, baseURL: base, credentials: PaperlessCredentials(apiToken: "t"), extraHeaders: [:]
        )
    }

    @Test func versionChecksumMatchesCaseInsensitively() async throws {
        let body = Self.page(count: 1, rows: [Self.row(id: 31, checksum: "DEADBEEF")])
        let found = try await lookup(body: body, hash: "deadbeef")
        #expect(found.exists)
        #expect(found.documentID == 31)
    }

    @Test func versionChecksumMismatchIsNotConfirmed() async throws {
        let body = Self.page(count: 1, rows: [Self.row(id: 31, checksum: "other")])
        let found = try await lookup(body: body, hash: "deadbeef")
        #expect(!found.exists)
        #expect(found.documentID == nil)
    }

    @Test func rowsWithoutAnyChecksumAreNeverConfirmed() async throws {
        let found = try await lookup(body: "{\"count\":1,\"results\":[{\"id\":5}]}", hash: "deadbeef")
        #expect(!found.exists, "a single unlabelled row must not authorise a destructive action")
        #expect(found.documentID == nil)
    }

    @Test func manifestReadsVersionChecksums() async throws {
        let body = Self.page(count: 2, rows: [Self.row(id: 11, checksum: "AAA"), Self.row(id: 12, checksum: "bbb")])
        let server = try LoopbackTestServer(routes: [
            LoopbackRoute(pathPrefix: "/api/documents/", response: LoopbackTestServer.json(body))
        ])
        server.start()
        defer { server.stop() }
        let base = try #require(URL(string: server.baseURLString))
        let client = PaperlessClient(tokenStore: NoOpTokenStore())
        let manifest = try await client.fetchRemoteManifest(
            baseURL: base, credentials: PaperlessCredentials(apiToken: "t"), extraHeaders: [:]
        )
        #expect(manifest["aaa"] == 11)
        #expect(manifest["bbb"] == 12)
    }
}
