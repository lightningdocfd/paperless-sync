// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing

@testable import PaperlessSyncCore
@testable import PaperlessSyncShared

/// A 4xx carrying HTML did not come from Paperless — it is a bot challenge, an SSO login page, or a
/// proxy error page. Seen live when DNS resolved the server hostname to Cloudflare instead of the
/// LAN: every request got a 403 "Just a moment…" page. That must stay a transient failure, never a
/// permanent auth failure or a terminal client error.
struct InterceptedPageTests {

    private struct NoOpTokenStore: APITokenPersisting {
        func persistAPIToken(_ token: String) async {}
    }

    private func response(status: Int, contentType: String) throws -> HTTPURLResponse {
        let url = try #require(URL(string: "https://paperless.example.com/api/documents/"))
        return try #require(HTTPURLResponse(
            url: url,
            statusCode: status, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": contentType]
        ))
    }

    private func assertTransient(_ error: Error) {
        guard case NetworkError.badRequest(let message) = error else {
            Issue.record("expected transient badRequest, got \(error)")
            return
        }
        #expect(message.contains("bot-challenge"), Comment(rawValue: message))
    }

    @Test func HTML403IsTransientNotForbidden() throws {
        let error = try #require(throws: (any Error).self) {
            try PaperlessTransport.validateAPIResponse(response(status: 403, contentType: "text/html; charset=utf-8"), requestURL: nil)
        }
        assertTransient(error)
    }

    @Test func HTML401IsTransientNotUnauthorized() throws {
        let error = try #require(throws: (any Error).self) {
            try PaperlessTransport.validateAPIResponse(response(status: 401, contentType: "text/html"), requestURL: nil)
        }
        assertTransient(error)
    }

    @Test func HTML400IsTransientNotClientError() throws {
        let error = try #require(throws: (any Error).self) {
            try PaperlessTransport.validateAPIResponse(response(status: 400, contentType: "text/html"), requestURL: nil)
        }
        assertTransient(error)
    }

    @Test func JSON401StillMapsToUnauthorized() throws {
        let error = try #require(throws: (any Error).self) {
            try PaperlessTransport.validateAPIResponse(response(status: 401, contentType: "application/json"), requestURL: nil)
        }
        guard case NetworkError.unauthorized = error else { Issue.record("got \(error)"); return }
    }

    @Test func JSON403StillMapsToForbidden() throws {
        let error = try #require(throws: (any Error).self) {
            try PaperlessTransport.validateAPIResponse(response(status: 403, contentType: "application/json"), requestURL: nil)
        }
        guard case NetworkError.forbidden = error else { Issue.record("got \(error)"); return }
    }

    @Test func uploadHTML403IsTransient() async throws {
        let transport = PaperlessTransport(tokenStore: NoOpTokenStore())
        let page = Data("<!DOCTYPE html><title>Just a moment...</title>".utf8)
        let resp = try response(status: 403, contentType: "text/html; charset=UTF-8")
        do {
            _ = try await transport.validateUploadResponse(data: page, response: resp, filename: "scan.pdf")
            Issue.record("expected a throw")
        } catch {
            assertTransient(error)
        }
    }

    @Test func uploadPlainText400IsTerminalClientErrorWithServerMessage() async throws {
        let transport = PaperlessTransport(tokenStore: NoOpTokenStore())
        let body = Data(#"{"document":["File type application/octet-stream not supported"]}"#.utf8)
        let resp = try response(status: 400, contentType: "text/plain")
        do {
            _ = try await transport.validateUploadResponse(data: body, response: resp, filename: "note.txt")
            Issue.record("expected a throw")
        } catch NetworkError.clientError(let code, let message) {
            #expect(code == 400)
            #expect(message.contains("application/octet-stream not supported"), Comment(rawValue: message))
        } catch {
            Issue.record("expected clientError, got \(error)")
        }
    }

    @Test func uploadHTML400WithProxyMarkerStaysTransient() async throws {
        let transport = PaperlessTransport(tokenStore: NoOpTokenStore())
        let page = Data("<html><body>authentik: request denied</body></html>".utf8)
        let resp = try response(status: 400, contentType: "text/plain")
        do {
            _ = try await transport.validateUploadResponse(data: page, response: resp, filename: "scan.pdf")
            Issue.record("expected a throw")
        } catch {
            assertTransient(error)
        }
    }

    @Test func upload403PlainTextStaysTransient() async throws {
        let transport = PaperlessTransport(tokenStore: NoOpTokenStore())
        let resp = try response(status: 403, contentType: "text/plain")
        do {
            _ = try await transport.validateUploadResponse(data: Data("denied".utf8), response: resp, filename: "a.pdf")
            Issue.record("expected a throw")
        } catch {
            assertTransient(error)
        }
    }

    @Test(arguments: [
        (400, "Bad Request"),
        (400, "400 Bad Request: Request Header Or Cookie Too Large"),
        (413, "Request Entity Too Large"),
        (415, "Unsupported Media Type from traefik"),
        (422, "forbidden")
    ])
    func uploadPlainTextProxyRejectionStaysTransient(status: Int, text: String) async throws {
        let transport = PaperlessTransport(tokenStore: NoOpTokenStore())
        let resp = try response(status: status, contentType: "text/plain")
        do {
            _ = try await transport.validateUploadResponse(data: Data(text.utf8), response: resp, filename: "a.pdf")
            Issue.record("expected a throw")
        } catch {
            assertTransient(error)
        }
    }
}
