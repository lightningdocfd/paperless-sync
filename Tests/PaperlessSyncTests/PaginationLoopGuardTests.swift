// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing

@testable import PaperlessSyncCore

struct PaginationLoopGuardTests {
  private func config(for server: LoopbackTestServer) -> UploadConfig {
    UploadConfig(
      paperlessURL: server.baseURLString, apiToken: "t", username: "", password: "",
      applyFolderTags: false, skipDuplicates: false, correspondentMappings: [:],
      folderTagRules: [:], filenameTagRules: [:], filenameCorrespondentRules: [:],
      documentTypeRules: [:], postUploadAction: "keep", archiveFolderPath: "", extraHeaders: [:]
    )
  }

  @Test func manifestFetchThrowsOnLoopingNextURL() async throws {
    let page = "{\"next\":\"/api/documents/?page=2\",\"results\":[{\"id\":1,\"checksum\":\"abc\"}]}"
    let server = try LoopbackTestServer(routes: [
      LoopbackRoute(method: "GET", pathPrefix: "/api/documents/", response: LoopbackTestServer.json(page))
    ])
    server.start()
    defer { server.stop() }
    let service = PaperlessMetadataService(transport: PaperlessTransport(tokenStore: FollowupTokenStore()))
    let base = try #require(URL(string: server.baseURLString))
    await #expect(throws: (any Error).self) {
      _ = try await service.fetchRemoteManifest(baseURL: base, config: config(for: server))
    }
  }

  @Test func tagsFetchThrowsOnLoopingNextURL() async throws {
    let page = "{\"next\":\"/api/tags/?page=2\",\"results\":[{\"id\":1,\"name\":\"a\"}]}"
    let server = try LoopbackTestServer(routes: [
      LoopbackRoute(method: "GET", pathPrefix: "/api/tags/", response: LoopbackTestServer.json(page))
    ])
    server.start()
    defer { server.stop() }
    let service = PaperlessMetadataService(transport: PaperlessTransport(tokenStore: FollowupTokenStore()))
    let base = try #require(URL(string: server.baseURLString))
    await #expect(throws: (any Error).self) {
      _ = try await service.fetchRemoteTags(baseURL: base, config: config(for: server))
    }
  }
}

private final class FollowupTokenStore: APITokenPersisting, @unchecked Sendable {
  func persistAPIToken(_ token: String) async {}
}
