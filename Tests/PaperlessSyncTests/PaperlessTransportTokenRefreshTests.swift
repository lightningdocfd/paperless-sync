// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
@testable import PaperlessSyncShared
import Testing

/// Covers token acquisition and refresh behind an SSO reverse proxy: custom headers must reach
/// `/api/token/`, and `withTokenRefresh` must only treat a real 401 as an auth failure — a
/// non-JSON/redirect "proxy" response is a misconfiguration, not a bad credential.
struct PaperlessTransportTokenRefreshTests {

    private struct NoOpTokenStore: APITokenPersisting {
        func persistAPIToken(_ token: String) async {}
    }

    // MARK: - Token refresh headers (behind SSO, a bare token request never reaches Paperless)

    /// A Traefik router that bypasses SSO for `/api` paths matches on a secret request header.
    /// If `authenticateWithCredentials` doesn't send it, `/api/token/` 302s to the login page and
    /// credential-based auth silently never works behind that kind of proxy.
    @Test func authenticateWithCredentialsSendsCustomHeadersAndUserAgent() async throws {
        let server = try LoopbackTestServer(routes: [
            LoopbackRoute(method: "POST", pathPrefix: "/api/token/", response: LoopbackTestServer.json(#"{"token":"abc123"}"#))
        ])
        server.start()
        defer { server.stop() }

        let transport = PaperlessTransport(tokenStore: NoOpTokenStore())
        let base = try #require(URL(string: server.baseURLString))
        let token = try await transport.authenticateWithCredentials(
            baseURL: base,
            username: "user",
            password: "pass",
            extraHeaders: ["X-Api-Token": "secret-value"]
        )

        #expect(token == "abc123")
        let request = try #require(server.requests.first)
        #expect(request.header("X-Api-Token") == "secret-value", "custom SSO-bypass header must reach the token endpoint")
        #expect(request.header("User-Agent") != nil, "token requests must still identify the client")
    }

    /// A 401/403 from `/api/token/` is a real credential failure and should map to `.unauthorized`.
    @Test func authenticateWithCredentialsMaps401ToUnauthorized() async throws {
        let server = try LoopbackTestServer(routes: [
            LoopbackRoute(method: "POST", pathPrefix: "/api/token/", response: LoopbackTestServer.json(#"{"detail":"bad"}"#, status: 401))
        ])
        server.start()
        defer { server.stop() }

        let transport = PaperlessTransport(tokenStore: NoOpTokenStore())
        let base = try #require(URL(string: server.baseURLString))
        do {
            _ = try await transport.authenticateWithCredentials(baseURL: base, username: "u", password: "p")
            Issue.record("expected unauthorized")
        } catch NetworkError.unauthorized {
            // expected
        }
    }

    /// An SSO proxy answering `/api/token/` with an HTML login page (not JSON) is a
    /// misconfiguration/redirect condition, not a bad credential — it must stay `.badRequest`.
    @Test func authenticateWithCredentialsMapsNonJSONToBadRequest() async throws {
        let server = try LoopbackTestServer(routes: [
            LoopbackRoute(method: "POST", pathPrefix: "/api/token/", response: LoopbackTestServer.html("<html>login</html>"))
        ])
        server.start()
        defer { server.stop() }

        let transport = PaperlessTransport(tokenStore: NoOpTokenStore())
        let base = try #require(URL(string: server.baseURLString))
        do {
            _ = try await transport.authenticateWithCredentials(baseURL: base, username: "u", password: "p")
            Issue.record("expected badRequest")
        } catch NetworkError.badRequest {
            // expected
        }
    }

    // MARK: - withTokenRefresh only refreshes on a real 401

    /// A non-JSON/redirect "proxy" response must not trigger a refresh: refreshing turns a
    /// transient proxy hiccup into a permanent `.unauthorized` for token-only users and trips
    /// the auth circuit breaker for no reason.
    @Test func withTokenRefreshDoesNotRefreshOnNonJSONResponse() async throws {
        let transport = PaperlessTransport(tokenStore: NoOpTokenStore())
        actor Flag {
            var called = false
            func mark() { called = true }
        }
        let flag = Flag()

        do {
            _ = try await transport.withTokenRefresh(
                operation: { throw NetworkError.badRequest("Server returned non-JSON response (likely a login page or proxy redirect)") },
                onUnauthorized: { await flag.mark() }
            )
            Issue.record("expected throw")
        } catch NetworkError.badRequest {
            // expected
        }

        let called = await flag.called
        #expect(!called, "non-JSON proxy response must not trigger a token refresh")
    }

    /// A real 401 from the API must still trigger exactly one refresh-and-retry.
    @Test func withTokenRefreshRefreshesOnRealUnauthorized() async throws {
        let transport = PaperlessTransport(tokenStore: NoOpTokenStore())
        actor Flag {
            var called = false
            func mark() { called = true }
        }
        let flag = Flag()
        actor Counter {
            var count = 0
            func increment() -> Int {
                count += 1
                return count
            }
        }
        let counter = Counter()

        let result = try await transport.withTokenRefresh(
            operation: {
                let n = await counter.increment()
                if n == 1 { throw NetworkError.unauthorized }
                return "ok"
            },
            onUnauthorized: { await flag.mark() }
        )

        #expect(result == "ok")
        let called = await flag.called
        #expect(called, "a real 401 must trigger a token refresh")
    }

}
