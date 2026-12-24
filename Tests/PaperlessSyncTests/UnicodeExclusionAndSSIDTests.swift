// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
import Testing

/// Unicode-normalisation-insensitive filename patterns, SSID truncation and redirect body-header handling.
struct UnicodeExclusionAndSSIDTests {
    private func evaluator(_ pattern: String) -> ExclusionEvaluator {
        let rule = CustomExclusionRule(kind: .filenamePattern, value: pattern)
        return ExclusionEvaluator(rules: ExclusionRules(categories: [], customRules: [rule]), watchRoots: ["/watch"])
    }

    @Test func decomposedFilenameMatchesPrecomposedPattern() {
        let evaluator = evaluator("caf\u{E9}*")
        #expect(evaluator.shouldExclude(path: "/watch/cafe\u{301}.pdf"))
        #expect(evaluator.shouldExclude(path: "/watch/caf\u{E9}.pdf"))
    }

    @Test func precomposedFilenameMatchesDecomposedPattern() {
        #expect(evaluator("cafe\u{301}*").shouldExclude(path: "/watch/caf\u{E9}.pdf"))
    }

    @MainActor
    @Test func overlongSSIDIsPersistedTruncated() throws {
        let suite = "com.paperlesssync.macos.tests.ssid-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SyncSettings(permissionManager: PermissionManager(), defaults: defaults)
        settings.allowedNetworkSSID = String(repeating: "a", count: 100)
        #expect(settings.allowedNetworkSSID.count == 64)
        let stored = try #require(defaults.string(forKey: SyncSettings.Keys.allowedNetworkSSID))
        #expect(stored.count == 64)
    }

    private func redirectedHeaders(originalMethod: String, redirectMethod: String) async throws -> [String: String] {
        var original = URLRequest(url: try #require(URL(string: "https://paperless.test/api/x")))
        original.httpMethod = originalMethod
        original.setValue("Token abc", forHTTPHeaderField: "Authorization")
        original.setValue("application/json", forHTTPHeaderField: "Content-Type")
        original.setValue("gzip", forHTTPHeaderField: "Content-Encoding")
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: original)
        var next = URLRequest(url: try #require(URL(string: "https://paperless.test/api/x/")))
        next.httpMethod = redirectMethod
        let originalURL = try #require(original.url)
        let response = try #require(HTTPURLResponse(
            url: originalURL, statusCode: 302, httpVersion: nil, headerFields: nil))
        let delegate = PinningSessionDelegate(pinnedSHA256: "", allowSelfSigned: false)
        let redirected: URLRequest? = await withCheckedContinuation { continuation in
            delegate.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: next) {
                continuation.resume(returning: $0)
            }
        }
        return try #require(redirected).allHTTPHeaderFields ?? [:]
    }

    @Test func redirectToGetDropsBodyDescriptorsButKeepsAuth() async throws {
        let headers = try await redirectedHeaders(originalMethod: "POST", redirectMethod: "GET")
        #expect(headers["Authorization"] == "Token abc")
        #expect(headers["Content-Type"] == nil)
        #expect(headers["Content-Encoding"] == nil)
    }

    @Test func redirectKeepingMethodAndBodyKeepsDescriptors() async throws {
        var original = URLRequest(url: try #require(URL(string: "https://paperless.test/api/x")))
        original.httpMethod = "POST"
        original.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: original)
        var next = URLRequest(url: try #require(URL(string: "https://paperless.test/api/x/")))
        next.httpMethod = "POST"
        next.httpBody = Data("{}".utf8)
        let originalURL = try #require(original.url)
        let response = try #require(HTTPURLResponse(
            url: originalURL, statusCode: 308, httpVersion: nil, headerFields: nil))
        let delegate = PinningSessionDelegate(pinnedSHA256: "", allowSelfSigned: false)
        let redirected: URLRequest? = await withCheckedContinuation { continuation in
            delegate.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: next) {
                continuation.resume(returning: $0)
            }
        }
        let result = try #require(redirected)
        #expect(result.value(forHTTPHeaderField: "Content-Type") == "application/json")
    }
}
