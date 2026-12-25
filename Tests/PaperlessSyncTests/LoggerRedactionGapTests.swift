// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
@testable import PaperlessSyncShared
import Testing

/// Covers the redaction gaps that `LoggerSecurityTests` did not reach: credentials without an
/// `Authorization:` prefix, OAuth-style JSON field names, and the session material that arrives
/// when a proxy answers an API call with an HTML login page.
struct LoggerRedactionGapTests {

    // MARK: - Bare auth schemes

    @Test func bareTokenSchemeIsRedacted() {
        let secret = "Tok\(UUID().uuidString)"
        let result = Logger.redact("retrying with Token \(secret)")
        #expect(!(result.contains(secret)), "A bare 'Token <secret>' must not survive redaction")
        #expect(result.contains("Token [REDACTED]"))
    }

    @Test func bareBearerSchemeIsRedacted() {
        let jwt = "eyJhbGciOiJIUzI1NiJ9.\(UUID().uuidString)"
        let result = Logger.redact("header was Bearer \(jwt)")
        #expect(!result.contains(jwt))
        #expect(result.contains("Bearer [REDACTED]"))
    }

    @Test func bareBasicSchemeIsRedacted() {
        let encoded = Data("alice:hunter2\(UUID().uuidString)".utf8).base64EncodedString()
        let result = Logger.redact("Basic \(encoded)")
        #expect(!result.contains(encoded))
    }

    @Test func authorizationPrefixIsStillPreserved() {
        // The broadened pattern must not change the shape existing tests rely on.
        let result = Logger.redact("Authorization: Token ABCD1234EFGH5678")
        #expect(result == "Authorization: Token [REDACTED]")
    }

    @Test(arguments: ["CF-Access-Client-Secret", "cf-access-token", "Cf-Access-Jwt-Assertion"])
    func cloudflareAccessHeaderIsRedacted(name: String) {
        let secret = "cfs\(UUID().uuidString)"
        let result = Logger.redact("\(name): \(secret)")
        #expect(result == "\(name): [REDACTED]")
    }

    // MARK: - OAuth-style JSON fields

    @Test func accessTokenFieldIsRedacted() {
        let token = "at_\(UUID().uuidString)"
        let result = Logger.redact(#"{"access_token":"\#(token)","expires_in":3600}"#)
        #expect(!result.contains(token))
        #expect(result.contains("expires_in"), "Non-secret fields must survive")
    }

    @Test func refreshTokenFieldIsRedacted() {
        let token = "rt_\(UUID().uuidString)"
        #expect(!Logger.redact(#"{"refresh_token":"\#(token)"}"#).contains(token))
    }

    @Test func clientSecretFieldIsRedacted() {
        let secret = "cs_\(UUID().uuidString)"
        #expect(!Logger.redact(#"{"client_secret":"\#(secret)"}"#).contains(secret))
    }

    @Test func accessTokenQueryParameterIsRedacted() {
        let token = "qat_\(UUID().uuidString)"
        let result = Logger.redact("GET /api?access_token=\(token)&page=2")
        #expect(!result.contains(token))
        #expect(result.contains("page=2"))
    }

    // MARK: - Proxy login page material

    @Test func setCookieHeaderIsRedacted() {
        let session = "sessionid=\(UUID().uuidString)"
        let result = Logger.redact("Set-Cookie: \(session); Path=/; HttpOnly")
        #expect(!result.contains(session))
        #expect(result.contains("Set-Cookie: [REDACTED]"))
    }

    @Test func hTMLHiddenCSRFTokenIsRedacted() {
        let token = "csrf\(UUID().uuidString)"
        let body = #"<input type="hidden" name="csrfmiddlewaretoken" value="\#(token)">"#
        let result = Logger.redact("Expected JSON but got 'text/html'. Body: \(body)")
        #expect(!(result.contains(token)), "A login page's CSRF token must not reach the log")
        #expect(result.contains("text/html"), "The diagnostic context must survive")
    }

    // MARK: - Over-redaction guards

    @Test func ordinaryProseWithSchemeWordsIsUnchanged() {
        let messages = [
            "Token expired, refreshing credentials",
            "Bearer authentication failed for the secondary server",
            "Basic connectivity check succeeded",
            "Uploaded document.pdf in 1.20s"
        ]
        for message in messages {
            #expect(Logger.redact(message) == message, "Redaction must not mangle ordinary log lines")
        }
    }

    @Test func nonSecretURLIsUnchanged() {
        let message = "GET /api/v1/documents?page=1&ordering=-created"
        #expect(Logger.redact(message) == message)
    }

    @Test func bareSchemeWithoutValueIsUnchanged() {
        #expect(Logger.redact("Authorization: Token") == "Authorization: Token")
    }

    // MARK: - Log file permissions

    @Test func supportLogFileIsOwnerReadableOnly() throws {
        Logger.info("permission probe \(UUID().uuidString)")
        Logger.flush()

        let path = try #require(Logger.supportLogFilePathForTesting())
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        let permissions = try #require(attributes[.posixPermissions] as? NSNumber)
        #expect(permissions.int16Value == 0o600, "The support log must never be world-readable")
    }

    /// The rotation path recreates the active log with `createFile`, which honours the umask.
    /// Exercising `FileLogger` directly against a temp directory would need injectable paths, so
    /// this asserts the invariant on the shared instance after forcing a rotation-sized write.
    @Test func logPermissionsSurviveRepeatedWrites() throws {
        for index in 0..<50 {
            Logger.debug("rotation probe \(index) \(UUID().uuidString)")
        }
        Logger.flush()

        let path = try #require(Logger.supportLogFilePathForTesting())
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        let permissions = try #require(attributes[.posixPermissions] as? NSNumber)
        #expect(permissions.int16Value == 0o600)
    }
}
