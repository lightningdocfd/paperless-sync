// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing

@testable import PaperlessSyncCore
@testable import PaperlessSyncShared

/// Networking: plain 401s, auth breaker expiry, header names, token-refresh coalescing, pagination.
struct NetworkErrorClassificationTests {
    private struct NoOpTokenStore: APITokenPersisting {
        func persistAPIToken(_ token: String) async {}
    }

    private func response(status: Int, contentType: String?, authenticate: String? = nil) throws -> HTTPURLResponse {
        let url = try #require(URL(string: "https://paperless.example.com/api/documents/"))
        var headers: [String: String] = [:]
        if let contentType { headers["Content-Type"] = contentType }
        if let authenticate { headers["WWW-Authenticate"] = authenticate }
        return try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers))
    }

    private func expectUnauthorized(_ error: NetworkError) {
        guard case .unauthorized = error else {
            Issue.record("expected unauthorized, got \(error)")
            return
        }
    }

    private func expectTransient(_ error: NetworkError) {
        guard case .badRequest = error else {
            Issue.record("expected transient badRequest, got \(error)")
            return
        }
    }

    struct ProxyShape: CustomTestStringConvertible {
        let contentType: String?
        let body: String
        let auth: String?
        var testDescription: String { "\(contentType ?? "none")/\(body)/\(auth ?? "none")" }
    }

    private static let shapes = [
        ProxyShape(contentType: nil, body: "", auth: nil),
        ProxyShape(contentType: "text/plain", body: "401 Unauthorized", auth: nil),
        ProxyShape(contentType: "text/plain", body: "", auth: nil),
        ProxyShape(contentType: "text/plain", body: "Unauthorized", auth: "Basic realm=\"x\""),
        ProxyShape(contentType: nil, body: "", auth: "Bearer")
    ]

    // MARK: - Non-JSON 401 without a Token challenge is a proxy in all three validators

    @Test(arguments: shapes)
    func apiValidatorTreatsProxy401AsTransient(shape: ProxyShape) throws {
        let (contentType, auth) = (shape.contentType, shape.auth)
        let resp = try response(status: 401, contentType: contentType, authenticate: auth)
        let error = try #require(throws: NetworkError.self) {
            try PaperlessTransport.validateAPIResponse(resp, requestURL: nil)
        }
        expectTransient(error)
    }

    @Test(arguments: shapes)
    func uploadValidatorTreatsProxy401AsTransient(shape: ProxyShape) async throws {
        let (contentType, body, auth) = (shape.contentType, shape.body, shape.auth)
        let transport = PaperlessTransport(tokenStore: NoOpTokenStore())
        let resp = try response(status: 401, contentType: contentType, authenticate: auth)
        let error = try await #require(throws: NetworkError.self) {
            _ = try await transport.validateUploadResponse(data: Data(body.utf8), response: resp, filename: "a.pdf")
        }
        expectTransient(error)
    }

    @Test(arguments: shapes)
    func binaryValidatorTreatsProxy401AsTransient(shape: ProxyShape) throws {
        let (contentType, auth) = (shape.contentType, shape.auth)
        let resp = try response(status: 401, contentType: contentType, authenticate: auth)
        let error = try #require(throws: NetworkError.self) {
            _ = try PaperlessTransport.validateBinaryResponse(resp, requestURL: nil)
        }
        expectTransient(error)
    }

    // MARK: - Non-JSON 401 with WWW-Authenticate: Token is Paperless auth

    private static let tokenShapes: [(String?, String)] = [(nil, ""), ("text/plain", "Unauthorized")]

    @Test(arguments: tokenShapes)
    func apiValidatorMapsTokenChallenge401ToUnauthorized(contentType: String?, body: String) throws {
        let resp = try response(status: 401, contentType: contentType, authenticate: "Token")
        let error = try #require(throws: NetworkError.self) {
            try PaperlessTransport.validateAPIResponse(resp, requestURL: nil)
        }
        expectUnauthorized(error)
    }

    @Test(arguments: tokenShapes)
    func uploadValidatorMapsTokenChallenge401ToUnauthorized(contentType: String?, body: String) async throws {
        let transport = PaperlessTransport(tokenStore: NoOpTokenStore())
        let resp = try response(status: 401, contentType: contentType, authenticate: "Token")
        let error = try await #require(throws: NetworkError.self) {
            _ = try await transport.validateUploadResponse(data: Data(body.utf8), response: resp, filename: "a.pdf")
        }
        expectUnauthorized(error)
    }

    @Test(arguments: tokenShapes)
    func binaryValidatorMapsTokenChallenge401ToUnauthorized(contentType: String?, body: String) throws {
        let resp = try response(status: 401, contentType: contentType, authenticate: "Token")
        let error = try #require(throws: NetworkError.self) {
            _ = try PaperlessTransport.validateBinaryResponse(resp, requestURL: nil)
        }
        expectUnauthorized(error)
    }

    @Test func htmlPage401WithTokenChallengeStaysTransient() throws {
        let resp = try response(status: 401, contentType: "text/html", authenticate: "Token")
        let error = try #require(throws: NetworkError.self) {
            try PaperlessTransport.validateAPIResponse(resp, requestURL: nil)
        }
        expectTransient(error)
    }

    // MARK: - Non-upload 400 text body stays transient

    @Test func nonUpload400TextBodyNamingDocumentStaysTransient() async throws {
        let body = "bad document"
        let raw = "HTTP/1.1 400 Bad Request\r\nContent-Type: text/plain\r\n"
            + "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
        let server = try LoopbackTestServer(routes: [LoopbackRoute(pathPrefix: "/api/", response: raw)])
        server.start()
        defer { server.stop() }
        let transport = PaperlessTransport(tokenStore: NoOpTokenStore())
        let url = try #require(URL(string: "\(server.baseURLString)/api/tags/"))
        let error = try await #require(throws: NetworkError.self) {
            _ = try await transport.sendAuthenticatedRequest(url: url, config: makeTestUploadConfig(paperlessURL: server.baseURLString))
        }
        expectTransient(error)
    }

    // MARK: - Circuit breaker lockout expiry

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var current = Date(timeIntervalSince1970: 1_000_000)
        var date: Date { lock.withLock { current } }
        func advance(_ seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
    }

    @Test func expiredLockoutDoesNotRetripOnSingleFailure() async {
        let clock = Clock()
        let breaker = CircuitBreaker(now: { clock.date })
        var trips = 0
        for _ in 0..<5 where await breaker.recordAuthFailure().tripped { trips += 1 }
        #expect(trips == 1)
        #expect(await breaker.recordAuthFailure().tripped == false)
        clock.advance(301)
        #expect(await breaker.recordAuthFailure().tripped == false, "one failure after expiry must not re-trip")
        for _ in 0..<3 { _ = await breaker.recordAuthFailure() }
        #expect(await breaker.recordAuthFailure().tripped, "five fresh failures trip again")
    }

    // MARK: - Header names

    @MainActor
    @Test(arguments: ["X-Custom", "X_Api.Token", "a!b#c", "Header123"])
    func tokenNamesAccepted(name: String) {
        #expect(ConnectionSettings.isHTTPTokenName(name))
        #expect(ConnectionSettings.isSafeCustomHeader(key: name, value: "v"))
    }

    @MainActor
    @Test(arguments: ["", "Ünïcode", "X-Ключ", "has space", "a:b", "a\"b", "a(b)"])
    func nonTokenNamesRejected(name: String) {
        #expect(!ConnectionSettings.isHTTPTokenName(name))
        #expect(!ConnectionSettings.isSafeCustomHeader(key: name, value: "v"))
    }

    // MARK: - Concurrent refreshes share one token POST

    @Test func concurrentRefreshesShareOneTokenRequest() async throws {
        let server = try LoopbackTestServer(routes: [
            LoopbackRoute(method: "POST", pathPrefix: "/api/token/", response: LoopbackTestServer.json(#"{"token":"t1"}"#))
        ])
        server.start()
        defer { server.stop() }
        let transport = PaperlessTransport(tokenStore: NoOpTokenStore())
        let base = try #require(URL(string: server.baseURLString))
        let tokens = try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<8 {
                group.addTask { try await transport.refreshToken(baseURL: base, username: "u", password: "p", rejectedToken: "old-token") }
            }
            return try await group.reduce(into: [String]()) { $0.append($1) }
        }
        #expect(tokens.allSatisfy { $0 == "t1" })
        #expect(server.requests.count <= 2, "8 concurrent refreshes made \(server.requests.count) token requests")
    }

    @Test func refreshFailurePropagatesToAllWaiters() async throws {
        let server = try LoopbackTestServer(routes: [
            LoopbackRoute(method: "POST", pathPrefix: "/api/token/", response: LoopbackTestServer.json(#"{"detail":"no"}"#, status: 401))
        ])
        server.start()
        defer { server.stop() }
        let transport = PaperlessTransport(tokenStore: NoOpTokenStore())
        let base = try #require(URL(string: server.baseURLString))
        let failures = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<4 {
                group.addTask {
                    do {
                        _ = try await transport.refreshToken(baseURL: base, username: "u", password: "p", rejectedToken: "old-token")
                        return false
                    } catch { return true }
                }
            }
            return await group.reduce(0) { $0 + ($1 ? 1 : 0) }
        }
        #expect(failures == 4)
    }

    // MARK: - Scheme validation at the transport boundary

    @Test func transportRejectsNonHTTPSchemes() async throws {
        let transport = PaperlessTransport(tokenStore: NoOpTokenStore())
        let ftp = try #require(URL(string: "ftp://example.com"))
        await #expect(throws: NetworkError.self) {
            _ = try await transport.sendAuthenticatedRequest(url: ftp, config: makeTestUploadConfig())
        }
        await #expect(throws: NetworkError.self) {
            _ = try await transport.authenticateWithCredentials(baseURL: ftp, username: "u", password: "p")
        }
        await #expect(throws: NetworkError.self) {
            _ = try await transport.performUpload(
                filePath: "/nonexistent", tagIDs: [], correspondentID: nil, documentTypeID: nil,
                config: makeTestUploadConfig(paperlessURL: "file:///tmp")
            )
        }
    }

    // MARK: - Pagination seeds the first page

    @Test func nextPointingAtFirstPageIsCaughtImmediately() async throws {
        let server = try LoopbackTestServer(routes: [
            LoopbackRoute(method: "GET", pathPrefix: "/api/tags/", responseProvider: {
                LoopbackTestServer.json(#"{"next":"/api/tags/?page_size=1000","results":[]}"#)
            })
        ])
        server.start()
        defer { server.stop() }
        let service = PaperlessMetadataService(transport: PaperlessTransport(tokenStore: NoOpTokenStore()))
        let base = try #require(URL(string: server.baseURLString))
        await #expect(throws: NetworkError.self) {
            _ = try await service.fetchRemoteTags(baseURL: base, config: makeTestUploadConfig(paperlessURL: server.baseURLString))
        }
        #expect(server.requests.count == 1)
    }
}
