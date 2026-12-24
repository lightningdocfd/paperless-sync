// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing

@testable import PaperlessSyncCore

/// A lookup still in flight against the primary must neither answer a secondary lookup nor
/// seed the cache once the service has moved to the secondary.
struct PaperlessMetadataFailoverInFlightTests {
  private func config(for server: LoopbackTestServer) -> UploadConfig {
    UploadConfig(
      paperlessURL: server.baseURLString,
      apiToken: "test-token",
      username: "",
      password: "",
      applyFolderTags: false,
      skipDuplicates: false,
      correspondentMappings: [:],
      folderTagRules: [:],
      filenameTagRules: [:],
      filenameCorrespondentRules: [:],
      documentTypeRules: [:],
      postUploadAction: "keep",
      archiveFolderPath: "",
      extraHeaders: [:]
    )
  }

  @Test func inFlightPrimaryLookupDoesNotAnswerOrPoisonSecondary() async throws {
    let gate = DispatchSemaphore(value: 0)
    let primary = try LoopbackTestServer(routes: [
      LoopbackRoute(method: "GET", pathPrefix: "/api/tags/?name__iexact") {
        _ = gate.wait(timeout: .now() + 20)
        return LoopbackTestServer.json("{\"results\":[{\"id\":111}]}")
      }
    ])
    let secondary = try LoopbackTestServer(routes: [
      LoopbackRoute(
        method: "GET", pathPrefix: "/api/tags/?name__iexact",
        response: LoopbackTestServer.json("{\"results\":[{\"id\":222}]}"))
    ])
    primary.start()
    secondary.start()
    defer {
      gate.signal()
      primary.stop()
      secondary.stop()
    }

    let primaryURL = try #require(URL(string: primary.baseURLString))
    let secondaryURL = try #require(URL(string: secondary.baseURLString))
    let service = PaperlessMetadataService(transport: PaperlessTransport(tokenStore: InFlightTestTokenStore()))
    let primaryConfig = config(for: primary)
    let secondaryConfig = config(for: secondary)

    let primaryLookup = Task {
      try await service.getOrCreateTag(name: "Invoices", baseURL: primaryURL, config: primaryConfig)
    }
    while primary.requests.isEmpty { try await Task.sleep(for: .milliseconds(10)) }

    let secondaryLookup = Task {
      try await service.getOrCreateTag(name: "Invoices", baseURL: secondaryURL, config: secondaryConfig)
    }
    try await Task.sleep(for: .milliseconds(300))
    gate.signal()

    #expect(try await primaryLookup.value == 111)
    #expect(try await secondaryLookup.value == 222)

    // The finished primary lookup must not have cached its id for the secondary.
    let again = try await service.getOrCreateTag(name: "Invoices", baseURL: secondaryURL, config: secondaryConfig)
    #expect(again == 222)
  }

  /// Page 1 must carry page_size even when the server's `next` link omits it.
  @Test func fetchRemoteTagsSetsPageSizeOnEveryPage() async throws {
    let server = try LoopbackTestServer(routes: [
      LoopbackRoute(
        method: "GET", pathPrefix: "/api/tags/?page=2",
        response: LoopbackTestServer.json("{\"next\":null,\"results\":[{\"id\":2,\"name\":\"B\"}]}")),
      LoopbackRoute(
        method: "GET", pathPrefix: "/api/tags/",
        response: LoopbackTestServer.json(
          "{\"next\":\"/api/tags/?page=2\",\"results\":[{\"id\":1,\"name\":\"A\"}]}"))
    ])
    server.start()
    defer { server.stop() }
    let base = try #require(URL(string: server.baseURLString))
    let service = PaperlessMetadataService(transport: PaperlessTransport(tokenStore: InFlightTestTokenStore()))
    let tags = try await service.fetchRemoteTags(baseURL: base, config: config(for: server))
    #expect(tags == ["A": 1, "B": 2])
    let paths = server.requests.map(\.path)
    #expect(paths.count == 2)
    #expect(paths.allSatisfy { $0.contains("page_size=1000") })
  }
}

/// Stateless token store handed to the transport.
private final class InFlightTestTokenStore: APITokenPersisting, @unchecked Sendable {
  func persistAPIToken(_ token: String) async {}
}
