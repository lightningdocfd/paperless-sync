// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
import Testing

/// Regression tests for upload token refresh headers, fail-closed certificate pinning and
/// query-value encoding of metadata name lookups.
struct PaperlessNetworkingHardeningTests {

  private struct NoOpTokenStore: APITokenPersisting {
    func persistAPIToken(_ token: String) async {}
  }

  private func config(server: LoopbackTestServer, headers: [String: String] = [:]) -> UploadConfig {
    UploadConfig(
      paperlessURL: server.baseURLString,
      apiToken: "old-token",
      username: "user",
      password: "pass",
      applyFolderTags: false,
      skipDuplicates: false,
      correspondentMappings: [:],
      folderTagRules: [:],
      filenameTagRules: [:],
      filenameCorrespondentRules: [:],
      documentTypeRules: [:],
      postUploadAction: "keep",
      archiveFolderPath: "",
      extraHeaders: headers
    )
  }

  // MARK: - B-1

  @Test func uploadTokenRefreshCarriesExtraHeaders() async throws {
    let server = try LoopbackTestServer(routes: [
      LoopbackRoute(method: "POST", pathPrefix: "/api/token/", response: LoopbackTestServer.json(#"{"token":"new"}"#)),
      LoopbackRoute(
        method: "POST", pathPrefix: "/api/documents/post_document/",
        response: LoopbackTestServer.json(#"{"detail":"no"}"#, status: 401))
    ])
    server.start()
    defer { server.stop() }

    let file = FileManager.default.temporaryDirectory.appendingPathComponent("b1-\(UUID().uuidString).pdf")
    try Data([0x25, 0x50, 0x44, 0x46]).write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }

    let transport = PaperlessTransport(tokenStore: NoOpTokenStore())
    _ = try? await transport.upload(
      filePath: file.path, tagIDs: [], correspondentID: nil, documentTypeID: nil,
      config: config(server: server, headers: ["X-Api-Token": "sso-secret"]), timeout: 5
    )

    let tokenRequests = server.requests(matching: { $0.path.hasPrefix("/api/token/") })
    let first = try #require(tokenRequests.first, "a 401 on upload must trigger a token refresh")
    #expect(first.header("X-Api-Token") == "sso-secret")
  }

  // MARK: - B-2

  private static let goodPin = String(repeating: "ab", count: 32)

  @Test(arguments: [
    (false, "", ""),
    (false, "garbage", ""),
    (true, String(repeating: "ab", count: 32), String(repeating: "ab", count: 32)),
    (true, String(repeating: "AB", count: 32), String(repeating: "ab", count: 32)),
    (true, String(repeating: "ab:", count: 31) + "ab", String(repeating: "ab", count: 32))
  ])
  func effectivePinAcceptsOnlyValidPins(enabled: Bool, pin: String, expected: String) {
    #expect(ConnectionSettings.effectivePinnedSHA256(enabled: enabled, pin: pin) == expected)
  }

  @Test(arguments: ["", "abc", String(repeating: "g", count: 64), String(repeating: "ab", count: 31)])
  func effectivePinFailsClosedForInvalidPin(pin: String) {
    let effective = ConnectionSettings.effectivePinnedSHA256(enabled: true, pin: pin)
    #expect(!effective.isEmpty, "pinning enabled with an invalid pin must never fall back to system trust")
    #expect(PinningSessionDelegate.decision(pinnedSHA256: effective, allowSelfSigned: true) == .reject)
  }

  @Test func delegateDecisionTable() {
    #expect(PinningSessionDelegate.decision(pinnedSHA256: "", allowSelfSigned: true) == .acceptAny)
    #expect(PinningSessionDelegate.decision(pinnedSHA256: "", allowSelfSigned: false) == .system)
    #expect(PinningSessionDelegate.decision(pinnedSHA256: "xyz", allowSelfSigned: true) == .reject)
    #expect(PinningSessionDelegate.decision(pinnedSHA256: Self.goodPin, allowSelfSigned: true) == .comparePin)
  }

  // MARK: - B-3

  /// Decodes a query value the way Django does: `+` is a space, `%XX` is a byte.
  private func serverDecoded(_ path: String, key: String) -> String? {
    guard let q = path.split(separator: "?", maxSplits: 1).last else { return nil }
    for pair in q.split(separator: "&") {
      let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
      if kv.count == 2, kv[0] == key {
        return kv[1].replacingOccurrences(of: "+", with: " ").removingPercentEncoding
      }
    }
    return nil
  }

  @Test(arguments: ["C++", "A&B", "x=y", "café", "a b", "50%"])
  func nameLookupEncodesValueSoServerDecodesOriginal(name: String) async throws {
    let server = try LoopbackTestServer(routes: [
      LoopbackRoute(method: "GET", pathPrefix: "/api/tags/", response: LoopbackTestServer.json(#"{"results":[{"id":7}]}"#))
    ])
    server.start()
    defer { server.stop() }

    let service = PaperlessMetadataService(transport: PaperlessTransport(tokenStore: NoOpTokenStore()))
    let base = try #require(URL(string: server.baseURLString))
    _ = try await service.getOrCreateTag(name: name, baseURL: base, config: config(server: server))

    let req = try #require(server.requests.first)
    #expect(serverDecoded(req.path, key: "name__iexact") == name, "raw path was \(req.path)")
  }
}
