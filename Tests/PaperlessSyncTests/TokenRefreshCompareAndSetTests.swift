// SPDX-License-Identifier: GPL-3.0-only
@testable import PaperlessSyncCore
import XCTest

/// A username/password token exchange must never overwrite an API token the user pasted while it was in flight.
@MainActor
final class TokenRefreshCompareAndSetTests: XCTestCase {

    private func makeSettings() -> ConnectionSettings {
        ConnectionSettings(syncRepo: MockQueueRepository())
    }

    func testReplacementPastedMidFlightSurvivesTheExchange() async throws {
        let settings = makeSettings()
        settings.apiToken = "old-token"
        let server = try LoopbackTestServer(routes: [
            LoopbackRoute(method: "POST", pathPrefix: "/api/token/", responseProvider: {
                // The user pastes a replacement while the exchange is being answered.
                DispatchQueue.main.sync { MainActor.assumeIsolated { settings.apiToken = "pasted-token" } }
                return LoopbackTestServer.json(#"{"token":"exchanged-token"}"#)
            })
        ])
        server.start()
        defer { server.stop() }
        let transport = PaperlessTransport(tokenStore: settings)
        let base = try XCTUnwrap(URL(string: server.baseURLString))

        let returned = try await transport.refreshToken(baseURL: base, username: "u", password: "p", rejectedToken: "old-token")

        XCTAssertEqual(returned, "exchanged-token")
        XCTAssertEqual(settings.apiToken, "pasted-token", "the exchange must not overwrite a token pasted while it ran")
    }

    func testExchangeStillPersistsWhenTokenUnchanged() async throws {
        let settings = makeSettings()
        settings.apiToken = "old-token"
        let server = try LoopbackTestServer(routes: [
            LoopbackRoute(method: "POST", pathPrefix: "/api/token/", response: LoopbackTestServer.json(#"{"token":"exchanged-token"}"#))
        ])
        server.start()
        defer { server.stop() }
        let transport = PaperlessTransport(tokenStore: settings)
        let base = try XCTUnwrap(URL(string: server.baseURLString))

        _ = try await transport.refreshToken(baseURL: base, username: "u", password: "p", rejectedToken: "old-token")

        XCTAssertEqual(settings.apiToken, "exchanged-token")
    }

    func testTokenPastedBeforeALate401SurvivesTheExchange() async throws {
        let settings = makeSettings()
        settings.apiToken = "old-token"
        let server = try LoopbackTestServer(routes: [
            LoopbackRoute(method: "POST", pathPrefix: "/api/token/", response: LoopbackTestServer.json(#"{"token":"exchanged-token"}"#))
        ])
        server.start()
        defer { server.stop() }
        let transport = PaperlessTransport(tokenStore: settings)
        let base = try XCTUnwrap(URL(string: server.baseURLString))
        // The request that got the 401 used "old-token"; the user pasted a new one before that 401 arrived.
        settings.apiToken = "pasted-token"

        _ = try await transport.refreshToken(baseURL: base, username: "u", password: "p", rejectedToken: "old-token")

        XCTAssertEqual(settings.apiToken, "pasted-token")
    }

    func testConditionalPersistSkipsWhenStoredTokenDiffers() async {
        let settings = makeSettings()
        settings.apiToken = "pasted"
        await settings.persistAPIToken("exchanged", ifStoredTokenIs: "old")
        XCTAssertEqual(settings.apiToken, "pasted")
        await settings.persistAPIToken("exchanged", ifStoredTokenIs: "pasted")
        XCTAssertEqual(settings.apiToken, "exchanged")
    }
}
