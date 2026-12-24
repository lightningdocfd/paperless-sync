// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
@testable import PaperlessSyncShared
import Testing

/// Tests that Logger.redact() strips secrets from log messages before they are written.
///
/// Because `redact` is `private`, we exercise it indirectly through the public logging
/// path by capturing what reaches the FileLogger via `Logger.readRecentLogs()`.
/// Each test writes a unique sentinel so results can be isolated even when the log
/// file already contains earlier content.
struct LoggerSecurityTests {

    // MARK: - Helpers

    /// Flushes pending writes and returns the last `n` log lines.
    private func recentLines(_ n: Int = 50) -> [String] {
        Logger.flush()
        return Logger.readRecentLogs(limit: n)
    }

    /// Returns `true` when any recent line contains `needle`.
    private func logContains(_ needle: String, in lines: [String]) -> Bool {
        lines.contains { $0.contains(needle) }
    }

    // MARK: - Authorization: Token

    @Test func tokenAuthHeaderIsRedacted() {
        let secret = "tokenSecret_\(UUID().uuidString)"
        Logger.info("Request sent with Authorization: Token \(secret)")
        let lines = recentLines()
        #expect(!(logContains(secret, in: lines)), "Raw token must not appear in logs")
        #expect(logContains("[REDACTED]", in: lines), "Redaction placeholder must be present")
    }

    @Test func tokenAuthHeaderLabelIsPreserved() {
        let secret = "tok\(UUID().uuidString.prefix(8))"
        Logger.info("Authorization: Token \(secret)")
        let lines = recentLines()
        #expect(logContains("Authorization: Token [REDACTED]", in: lines), "Label prefix should be kept intact")
    }

    // MARK: - Authorization: Basic

    @Test func basicAuthHeaderIsRedacted() {
        let encoded = "dXNlcjpwYXNz" // base64 of user:pass
        Logger.info("Authorization: Basic \(encoded)")
        let lines = recentLines()
        #expect(!logContains(encoded, in: lines))
        #expect(logContains("Authorization: Basic [REDACTED]", in: lines))
    }

    // MARK: - Authorization: Bearer

    @Test func bearerAuthHeaderIsRedacted() {
        let jwt = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.\(UUID().uuidString)"
        Logger.info("Sending Authorization: Bearer \(jwt)")
        let lines = recentLines()
        #expect(!(logContains(jwt, in: lines)), "JWT bearer token must not appear in logs")
        #expect(logContains("Authorization: Bearer [REDACTED]", in: lines))
    }

    // MARK: - JSON body field redaction

    @Test func jsonPasswordFieldIsRedacted() {
        let password = "sup3rS3cret\(UUID().uuidString.prefix(6))"
        Logger.info(#"POST body: {"username":"alice","password":"\#(password)"}"#)
        let lines = recentLines()
        #expect(!logContains(password, in: lines))
        #expect(logContains(#""password":"[REDACTED]""#, in: lines))
    }

    @Test func jsonTokenFieldIsRedacted() {
        let token = "tok_\(UUID().uuidString)"
        Logger.info(#"{"token":"\#(token)","user":1}"#)
        let lines = recentLines()
        #expect(!logContains(token, in: lines))
    }

    @Test func jsonApiKeyFieldIsRedacted() {
        let key = "ak_live_\(UUID().uuidString)"
        Logger.info(#"{"api_key":"\#(key)"}"#)
        let lines = recentLines()
        #expect(!logContains(key, in: lines))
    }

    @Test func jsonSecretFieldIsRedacted() {
        let secret = "mysecret_\(UUID().uuidString)"
        Logger.info(#"{"secret":"\#(secret)","other":"safe"}"#)
        let lines = recentLines()
        #expect(!logContains(secret, in: lines))
    }

    @Test func jsonApiTokenFieldIsRedacted() {
        let token = "at_\(UUID().uuidString)"
        Logger.info(#"{"apiToken":"\#(token)"}"#)
        let lines = recentLines()
        #expect(!logContains(token, in: lines))
    }

    // MARK: - Query-string param redaction

    @Test func queryStringPasswordIsRedacted() {
        let pass = "qpass\(UUID().uuidString.prefix(8))"
        Logger.info("GET /login?username=alice&password=\(pass)&remember=true")
        let lines = recentLines()
        #expect(!logContains(pass, in: lines))
        #expect(logContains("password=[REDACTED]", in: lines))
    }

    @Test func queryStringTokenIsRedacted() {
        let tok = "qtok\(UUID().uuidString.prefix(8))"
        Logger.info("GET /resource?token=\(tok)")
        let lines = recentLines()
        #expect(!logContains(tok, in: lines))
    }

    @Test func queryStringApiKeyIsRedacted() {
        let key = "qkey\(UUID().uuidString.prefix(8))"
        Logger.info("GET /data?api_key=\(key)&format=json")
        let lines = recentLines()
        #expect(!logContains(key, in: lines))
    }

    @Test func queryStringApikeyVariantIsRedacted() {
        let key = "apikeyval\(UUID().uuidString.prefix(6))"
        Logger.info("GET /data?apikey=\(key)")
        let lines = recentLines()
        #expect(!logContains(key, in: lines))
    }

    @Test func queryStringSecretIsRedacted() {
        let sec = "qsec\(UUID().uuidString.prefix(8))"
        Logger.info("GET /data?secret=\(sec)")
        let lines = recentLines()
        #expect(!logContains(sec, in: lines))
    }

    // MARK: - Edge cases

    @Test func multipleSecretsOnOneLine() {
        let tok = "multiTok\(UUID().uuidString.prefix(6))"
        let bearer = "multiBearer\(UUID().uuidString.prefix(6))"
        Logger.info("Authorization: Token \(tok) and Authorization: Bearer \(bearer)")
        let lines = recentLines()
        #expect(!(logContains(tok, in: lines)), "First secret must be redacted")
        #expect(!(logContains(bearer, in: lines)), "Second secret must be redacted")
    }

    @Test func malformedAuthHeaderPassesThroughSafely() {
        // No actual secret value — just a bare header name with no value.
        // The regex should not crash or corrupt the message.
        Logger.info("Authorization: Token")
        let lines = recentLines()
        // Should appear unchanged (nothing to redact) — or at worst contain [REDACTED].
        // The critical requirement: no crash and the log line is written.
        #expect(lines.contains { $0.contains("Authorization: Token") })
    }

    @Test func emptyStringDoesNotCrash() {
        // Should log without crashing; empty message is fine.
        Logger.info("")
        // No assertion needed — test passes if no exception is thrown.
    }

    // MARK: - Normal output must not be modified

    @Test func safeMessageIsNotModified() {
        let msg = "File synced successfully: document.pdf (42 KB)"
        Logger.info(msg)
        let lines = recentLines()
        #expect(logContains(msg, in: lines), "Non-secret log messages must pass through unchanged")
        #expect(!(logContains("[REDACTED]", in: lines.filter { $0.contains(msg) })), "Safe messages must not be altered by redaction")
    }

    @Test func urlWithoutSecretParamsIsNotModified() {
        let url = "GET /api/v1/documents?page=1&ordering=-created"
        Logger.info(url)
        let lines = recentLines()
        #expect(logContains(url, in: lines))
    }

    // MARK: - maskPathsInText (item 10)

    @Test func maskPathsInTextMasksAnEmbeddedLocalPath() {
        let masked = Logger.maskPathsInText("Failed to move file /Users/Test_User/Documents/secret-client.pdf to archive")
        #expect(masked == "Failed to move file .../secret-client.pdf to archive")
    }

    @Test func maskPathsInTextMasksMultiplePaths() {
        let masked = Logger.maskPathsInText("Moved /Users/Test_User/Inbox/a.pdf to /Users/Test_User/Archive/a.pdf")
        #expect(masked == "Moved .../a.pdf to .../a.pdf")
    }

    @Test func maskPathsInTextLeavesServerURLsAlone() {
        let message = "POST https://paperless.example.com/api/documents/post_document/ returned 500"
        #expect(Logger.maskPathsInText(message) == message)
    }

    @Test func maskPathsInTextLeavesPlainProseAlone() {
        let message = "Duplicate of an existing document (hash match)"
        #expect(Logger.maskPathsInText(message) == message)
    }
}
