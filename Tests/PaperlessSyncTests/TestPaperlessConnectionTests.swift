// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
import Testing

/// `testPaperlessConnection` backs the Settings "Test Connection" button. It used to try only a
/// bare token, so a user who configured only username/password (no token) always saw
/// "unauthorized" even on a perfectly reachable server. It now obtains a token through the
/// transport's credential path first when no token is configured.
struct TestPaperlessConnectionTests {

    @Test func fallsBackToCredentialsWhenTokenIsEmpty() async throws {
        let server = try LoopbackTestServer(routes: [
            LoopbackRoute(method: "POST", pathPrefix: "/api/token/", response: LoopbackTestServer.json(#"{"token":"issued-token"}"#)),
            LoopbackRoute(pathPrefix: "/api/documents/", response: LoopbackTestServer.json("{\"count\":3}"))
        ])
        server.start()
        defer { server.stop() }

        let base = try #require(URL(string: server.baseURLString))
        let result = try await testPaperlessConnection(
            url: base,
            token: "",
            extraHeaders: ["X-Api-Token": "sso-secret"],
            username: "user",
            password: "pass"
        )

        #expect(result.contains("3"))

        let tokenRequest = try #require(server.requests(matching: { $0.path.hasPrefix("/api/token/") }).first)
        #expect(tokenRequest.header("X-Api-Token") == "sso-secret", "credential exchange must carry the custom headers")

        let docsRequest = try #require(server.requests(matching: { $0.path.hasPrefix("/api/documents/") }).first)
        #expect(docsRequest.header("Authorization") == "Token issued-token", "must use the token obtained via credentials")
    }

    @Test func doesNotAttemptCredentialsWhenTokenIsPresent() async throws {
        let server = try LoopbackTestServer(routes: [
            LoopbackRoute(method: "POST", pathPrefix: "/api/token/", response: LoopbackTestServer.json(#"{"token":"should-not-be-used"}"#)),
            LoopbackRoute(pathPrefix: "/api/documents/", response: LoopbackTestServer.json("{\"count\":1}"))
        ])
        server.start()
        defer { server.stop() }

        let base = try #require(URL(string: server.baseURLString))
        _ = try await testPaperlessConnection(
            url: base,
            token: "existing-token",
            extraHeaders: [:],
            username: "user",
            password: "pass"
        )

        #expect(server.requests(matching: { $0.path.hasPrefix("/api/token/") }).isEmpty,
            "must not exchange credentials when a token is already configured")
    }
}
