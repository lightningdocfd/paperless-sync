// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
@testable import PaperlessSyncShared
import Testing

/// Links from History to a Paperless document and the in-memory preview download.
struct DocumentPreviewTests {

    private struct NoOpTokenStore: APITokenPersisting {
        func persistAPIToken(_ token: String) async {}
    }

    // MARK: - URLs

    @Test(arguments: [
        ("https://paperless.example.com", "https://paperless.example.com/documents/42/details"),
        ("https://paperless.example.com/", "https://paperless.example.com/documents/42/details"),
        ("https://example.com/paperless", "https://example.com/paperless/documents/42/details"),
        ("https://example.com/paperless/", "https://example.com/paperless/documents/42/details"),
        ("https://example.com/paperless?x=1#frag", "https://example.com/paperless/documents/42/details")
    ])
    func webURLKeepsSubpathAndDropsQuery(base: String, expected: String) throws {
        let baseURL = try #require(URL(string: base))
        let url = PaperlessDocumentLink.webURL(baseURL: baseURL, documentID: 42)
        #expect(url.absoluteString == expected)
    }

    @Test func previewURLTargetsPreviewEndpointUnderSubpath() throws {
        let base = try #require(URL(string: "https://example.com/paperless/"))
        let url = PaperlessDocumentLink.previewURL(baseURL: base, documentID: 7)
        #expect(url.absoluteString == "https://example.com/paperless/api/documents/7/preview/")
    }

    // MARK: - Content kind

    @Test func contentKindFromMimeOrMagic() {
        #expect(DocumentPreviewContent(data: Data("x".utf8), mimeType: "application/pdf").kind == .pdf)
        #expect(DocumentPreviewContent(data: Data("%PDF-1.7".utf8), mimeType: "application/octet-stream").kind == .pdf)
        #expect(DocumentPreviewContent(data: Data([0xFF, 0xD8]), mimeType: "image/jpeg").kind == .image)
        #expect(DocumentPreviewContent(data: Data("hi".utf8), mimeType: "text/plain").kind == .unsupported("text/plain"))
        #expect(DocumentPreviewContent(data: Data("hi".utf8), mimeType: nil).kind == .unsupported("unknown"))
    }

    // MARK: - Response validation

    private func response(status: Int, contentType: String?) throws -> HTTPURLResponse {
        var headers: [String: String] = [:]
        if let contentType { headers["Content-Type"] = contentType }
        let url = try #require(URL(string: "https://p.example/api/documents/1/preview/"))
        return try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers))
    }

    @Test func acceptsPDFAndImageBodies() throws {
        _ = try PaperlessTransport.validateBinaryResponse(try response(status: 200, contentType: "application/pdf"), requestURL: nil)
        _ = try PaperlessTransport.validateBinaryResponse(try response(status: 200, contentType: "image/webp"), requestURL: nil)
    }

    @Test func rejectsLoginPageServedAs200() throws {
        #expect(throws: NetworkError.self) {
            _ = try PaperlessTransport.validateBinaryResponse(
                try response(status: 200, contentType: "text/html; charset=utf-8"), requestURL: nil
            )
        }
    }

    @Test func mapsRealUnauthorizedAndRedirects() throws {
        let unauthorized = try #require(throws: NetworkError.self) {
            _ = try PaperlessTransport.validateBinaryResponse(try response(status: 401, contentType: "application/json"), requestURL: nil)
        }
        guard case .unauthorized = unauthorized else {
            Issue.record("401 JSON must map to unauthorized, got \(unauthorized)")
            return
        }
        let redirect = try #require(throws: NetworkError.self) {
            _ = try PaperlessTransport.validateBinaryResponse(try response(status: 302, contentType: nil), requestURL: nil)
        }
        guard case .badRequest = redirect else {
            Issue.record("redirect must map to badRequest, got \(redirect)")
            return
        }
    }

    @Test func proxyPageWith401IsNotAnAuthFailure() throws {
        let error = try #require(throws: NetworkError.self) {
            _ = try PaperlessTransport.validateBinaryResponse(try response(status: 401, contentType: "text/html"), requestURL: nil)
        }
        guard case .badRequest = error else {
            Issue.record("an HTML 401 is a proxy page, not a credential failure; got \(error)")
            return
        }
    }

    @Test func missingDocumentIsAnError() throws {
        #expect(throws: NetworkError.self) {
            _ = try PaperlessTransport.validateBinaryResponse(try response(status: 404, contentType: "application/json"), requestURL: nil)
        }
    }

    // MARK: - Live loopback

    private static func binaryResponse(_ body: String, contentType: String) -> String {
        "HTTP/1.1 200 OK\r\nContent-Type: \(contentType)\r\n"
            + "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
    }

    @Test func fetchesPreviewWithTokenAndCustomHeaders() async throws {
        let server = try LoopbackTestServer(routes: [
            LoopbackRoute(
                method: "GET", pathPrefix: "/api/documents/9/preview/",
                response: Self.binaryResponse("%PDF-1.4 fake", contentType: "application/pdf")
            )
        ])
        server.start()
        defer { server.stop() }

        let client = PaperlessClient(tokenStore: NoOpTokenStore())
        let context = PaperlessServerContext(
            paperlessURL: server.baseURLString, apiToken: "tok123", extraHeaders: ["X-Api-Token": "bypass"]
        )
        let content = try await client.fetchDocumentPreview(documentID: 9, context: context)

        #expect(content.kind == .pdf)
        #expect(String(data: content.data, encoding: .utf8) == "%PDF-1.4 fake")
        let request = try #require(server.requests.first)
        #expect(request.header("Authorization") == "Token tok123")
        #expect(request.header("X-Api-Token") == "bypass")
    }

    @Test func refreshesTokenOnceOn401() async throws {
        let previews = SequencedResponses([
            LoopbackTestServer.json(#"{"detail":"Invalid token."}"#, status: 401),
            Self.binaryResponse("%PDF-1.4 ok", contentType: "application/pdf")
        ])
        let server = try LoopbackTestServer(routes: [
            LoopbackRoute(method: "POST", pathPrefix: "/api/token/", response: LoopbackTestServer.json(#"{"token":"fresh"}"#)),
            LoopbackRoute(method: "GET", pathPrefix: "/api/documents/3/preview/", responseProvider: { previews.next() })
        ])
        server.start()
        defer { server.stop() }

        let client = PaperlessClient(tokenStore: NoOpTokenStore())
        let context = PaperlessServerContext(
            paperlessURL: server.baseURLString, apiToken: "stale", username: "u", password: "p"
        )
        let content = try await client.fetchDocumentPreview(documentID: 3, context: context)

        #expect(content.kind == .pdf)
        let previewRequests = server.requests(matching: { $0.path.hasPrefix("/api/documents/3/preview/") })
        #expect(previewRequests.map { $0.header("Authorization") } == ["Token stale", "Token fresh"])
    }

    // MARK: - Body cap

    private func fetchWithCap(_ response: String, maxBytes: Int) async throws -> PaperlessTransport.BinaryResponse {
        let server = try LoopbackTestServer(routes: [LoopbackRoute(pathPrefix: "/big", response: response)])
        server.start()
        defer { server.stop() }
        let transport = PaperlessTransport(tokenStore: NoOpTokenStore())
        let config = UploadConfig(
            paperlessURL: server.baseURLString, apiToken: "t", username: "", password: "",
            applyFolderTags: false, skipDuplicates: false, correspondentMappings: [:],
            folderTagRules: [:], filenameTagRules: [:], filenameCorrespondentRules: [:],
            documentTypeRules: [:], postUploadAction: "keep", archiveFolderPath: ""
        )
        let url = try #require(URL(string: server.baseURLString + "/big"))
        return try await transport.fetchBinary(url: url, config: config, maxBytes: maxBytes)
    }

    @Test func rejectsOversizeBodyDeclaredInContentLength() async throws {
        let response = Self.binaryResponse(String(repeating: "a", count: 64), contentType: "application/pdf")
        await #expect(throws: NetworkError.self) { try await fetchWithCap(response, maxBytes: 16) }
    }

    @Test func rejectsOversizeChunkedBody() async throws {
        let chunk = String(repeating: "a", count: 16)
        let response = "HTTP/1.1 200 OK\r\nContent-Type: application/pdf\r\nTransfer-Encoding: chunked\r\n"
            + "Connection: close\r\n\r\n"
            + String(repeating: "10\r\n\(chunk)\r\n", count: 4) + "0\r\n\r\n"
        await #expect(throws: NetworkError.self) { try await fetchWithCap(response, maxBytes: 32) }
    }

    @Test func acceptsBodyWithinCap() async throws {
        let response = Self.binaryResponse("%PDF-1.4 fake", contentType: "application/pdf")
        let result = try await fetchWithCap(response, maxBytes: 64)
        #expect(result.data.count == 13)
    }
}
