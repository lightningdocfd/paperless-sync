// SPDX-License-Identifier: GPL-3.0-only
@testable import PaperlessSyncCore
import XCTest

/// Covers the TLS settings that no view exposed
/// (allowSelfSignedCertificates / enableCertificatePinning / pinnedCertificateSHA256): pin
/// normalization on set, and that PaperlessClient rebuilds its transport when the TLS policy
/// changes rather than requiring an app restart.
final class TLSSettingsTests: XCTestCase {

    // MARK: - Pin normalization

    func testNormalizePinnedCertificateSHA256StripsColonsAndWhitespace() {
        let normalized = ConnectionSettings.normalizePinnedCertificateSHA256("AB:CD:EF:01 23 45\n67")
        XCTAssertEqual(normalized, "abcdef01234567")
    }

    func testNormalizePinnedCertificateSHA256Lowercases() {
        XCTAssertEqual(ConnectionSettings.normalizePinnedCertificateSHA256("ABCDEF"), "abcdef")
    }

    func testNormalizePinnedCertificateSHA256RejectsNonHexCharacters() {
        let normalized = ConnectionSettings.normalizePinnedCertificateSHA256("ab:cd:zz:!!:01")
        XCTAssertEqual(normalized, "abcd01", "non-hex characters must be dropped, not kept verbatim")
    }

    func testNormalizePinnedCertificateSHA256OfEmptyStringIsEmpty() {
        XCTAssertEqual(ConnectionSettings.normalizePinnedCertificateSHA256(""), "")
    }

    @MainActor
    func testSettingPinnedCertificateSHA256NormalizesInPlace() {
        let settings = ConnectionSettings(syncRepo: MockQueueRepository())
        settings.pinnedCertificateSHA256 = "AB:CD:EF"
        XCTAssertEqual(settings.pinnedCertificateSHA256, "abcdef")
    }

    // MARK: - PaperlessClient transport rebuild

    /// The client is built once from a snapshot at launch; this proves `updateTLSPolicy` produces
    /// a client that is still fully functional afterward (not merely that it doesn't crash) by
    /// exercising a real request through the rebuilt transport.
    func testUpdateTLSPolicyProducesAFunctioningTransport() async throws {
        let server = try LoopbackTestServer(routes: [
            LoopbackRoute(pathPrefix: "/api/documents/", response: LoopbackTestServer.json("{\"count\":7}"))
        ])
        server.start()
        defer { server.stop() }

        let client = PaperlessClient(tokenStore: NoOpClientTokenStore())
        await client.updateTLSPolicy(pinnedSHA256: "", selfSignedURL: URL(string: server.baseURLString))

        let base = try XCTUnwrap(URL(string: server.baseURLString))
        try await client.verifyServerIdentity(baseURL: base, credentials: PaperlessCredentials(apiToken: "tok"), extraHeaders: [:])

        let request = try XCTUnwrap(server.requests.first)
        XCTAssertTrue(request.path.hasPrefix("/api/documents/"))
    }
}

private struct NoOpClientTokenStore: APITokenPersisting {
    func persistAPIToken(_ token: String) async {}
}
