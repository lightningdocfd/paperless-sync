// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
@testable import PaperlessSyncShared
import Testing

/// Every non-2xx response used to collapse into `NetworkError.serverError`, which the sync engine
/// retries — including a 400/413/415/422 that will never succeed no matter how many times the
/// same bytes are resubmitted. These tests cover the classification both `validateAPIResponse`
/// (JSON API calls) and `validateUploadResponse` (the upload path) now apply.
struct ErrorClassificationTests {

    private struct NoOpTokenStore: APITokenPersisting {
        func persistAPIToken(_ token: String) async {}
    }

    /// DRF always answers with JSON; a non-JSON 4xx is an intercepting proxy page and is covered by
    /// `InterceptedPageTests`.
    private func makeResponse(status: Int) throws -> HTTPURLResponse {
        try #require(HTTPURLResponse(url: URL(string: "https://paperless.example.com/api/documents/")!, statusCode: status, httpVersion: nil,
                            headerFields: ["Content-Type": "application/json"]))
    }

    // MARK: - validateAPIResponse (JSON API calls)

    @Test func validateAPIResponse400IsClientError() throws {
        let response = try makeResponse(status: 400)
        let error = try #require(throws: (any Error).self) {
            try PaperlessTransport.validateAPIResponse(response, requestURL: nil)
        }
        guard case NetworkError.clientError(let status, _) = error else {
            Issue.record("Expected clientError, got \(error)")
            return
        }
        #expect(status == 400)
    }

    @Test func validateAPIResponse422IsClientError() throws {
        let response = try makeResponse(status: 422)
        let error = try #require(throws: (any Error).self) {
            try PaperlessTransport.validateAPIResponse(response, requestURL: nil)
        }
        guard case NetworkError.clientError(let status, _) = error else {
            Issue.record("Expected clientError, got \(error)")
            return
        }
        #expect(status == 422)
    }

    @Test func validateAPIResponse403IsForbidden() throws {
        let response = try makeResponse(status: 403)
        let error = try #require(throws: (any Error).self) {
            try PaperlessTransport.validateAPIResponse(response, requestURL: nil)
        }
        guard case NetworkError.forbidden = error else {
            Issue.record("Expected forbidden, got \(error)")
            return
        }
    }

    @Test func validateAPIResponse408And429AreRetryableBadRequest() throws {
        for status in [408, 429] {
            let response = try makeResponse(status: status)
            let error = try #require(throws: (any Error).self) {
                try PaperlessTransport.validateAPIResponse(response, requestURL: nil)
            }
            guard case NetworkError.badRequest = error else {
                Issue.record("Expected badRequest for \(status), got \(error)")
                return
            }
        }
    }

    @Test func validateAPIResponse409StaysBadRequestNotClientError() throws {
        let response = try makeResponse(status: 409)
        let error = try #require(throws: (any Error).self) {
            try PaperlessTransport.validateAPIResponse(response, requestURL: nil)
        }
        guard case NetworkError.badRequest = error else {
            Issue.record("Expected badRequest, got \(error)")
            return
        }
    }

    @Test func validateAPIResponse5xxIsServerError() throws {
        let response = try makeResponse(status: 503)
        let error = try #require(throws: (any Error).self) {
            try PaperlessTransport.validateAPIResponse(response, requestURL: nil)
        }
        guard case NetworkError.serverError(let status) = error else {
            Issue.record("Expected serverError, got \(error)")
            return
        }
        #expect(status == 503)
    }

    // MARK: - validateUploadResponse (upload path)

    @Test func validateUploadResponse413IsClientError() async throws {
        let transport = PaperlessTransport(tokenStore: NoOpTokenStore())
        let response = try makeResponse(status: 413)
        let body = Data(#"{"detail":"file too large"}"#.utf8)

        do {
            _ = try await transport.validateUploadResponse(data: body, response: response, filename: "big.pdf")
            Issue.record("Expected clientError")
        } catch NetworkError.clientError(let status, let message) {
            #expect(status == 413)
            #expect(message.contains("too large"))
        }
    }

    @Test func validateUploadResponse415IsClientError() async throws {
        let transport = PaperlessTransport(tokenStore: NoOpTokenStore())
        let response = try makeResponse(status: 415)
        let body = Data(#"{"detail":"unsupported type"}"#.utf8)

        do {
            _ = try await transport.validateUploadResponse(data: body, response: response, filename: "file.xyz")
            Issue.record("Expected clientError")
        } catch NetworkError.clientError(let status, _) {
            #expect(status == 415)
        }
    }

    @Test func validateUploadResponse500IsServerError() async throws {
        let transport = PaperlessTransport(tokenStore: NoOpTokenStore())
        let response = try makeResponse(status: 500)
        let body = Data(#"{"detail":"internal error"}"#.utf8)

        do {
            _ = try await transport.validateUploadResponse(data: body, response: response, filename: "file.pdf")
            Issue.record("Expected serverError")
        } catch NetworkError.serverError(let status) {
            #expect(status == 500)
        }
    }

    @Test func validateUploadResponse403IsForbidden() async throws {
        let transport = PaperlessTransport(tokenStore: NoOpTokenStore())
        let response = try makeResponse(status: 403)
        let body = Data(#"{"detail":"forbidden"}"#.utf8)

        do {
            _ = try await transport.validateUploadResponse(data: body, response: response, filename: "file.pdf")
            Issue.record("Expected forbidden")
        } catch NetworkError.forbidden {
            // expected
        }
    }
}
