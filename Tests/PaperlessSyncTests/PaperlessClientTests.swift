// SPDX-License-Identifier: GPL-3.0-only
import XCTest

@testable import PaperlessSyncCore
@testable import PaperlessSyncShared

final class PaperlessClientTests: XCTestCase {
  var client: PaperlessClient!
  fileprivate var mockTokenStore: MockTokenStoreForClient!
  // MIME detection and tag/correspondent resolution live on the transport and metadata service
  // respectively; `PaperlessClient` has no forwarding wrappers of its own, so these tests reach
  // the same production logic directly.
  var transport: PaperlessTransport!
  var metadataService: PaperlessMetadataService!

  override func setUp() {
    super.setUp()
    mockTokenStore = MockTokenStoreForClient()
    client = PaperlessClient(tokenStore: mockTokenStore)
    transport = PaperlessTransport(tokenStore: mockTokenStore)
    metadataService = PaperlessMetadataService(transport: transport)
  }

  override func tearDown() {
    client = nil
    mockTokenStore = nil
    transport = nil
    metadataService = nil
    super.tearDown()
  }

  /// Builds the minimal `UploadConfig` `PaperlessMetadataService`'s tag/correspondent resolution
  /// needs from the token/header pair these tests pass around.
  func uploadConfig(baseURL: URL, credentials: PaperlessCredentials, extraHeaders: [String: String]) -> UploadConfig {
    UploadConfig(
      paperlessURL: baseURL.absoluteString,
      apiToken: credentials.apiToken,
      username: "",
      password: "",
      applyFolderTags: false,
      skipDuplicates: false,
      correspondentMappings: [:],
      folderTagRules: [:],
      filenameTagRules: [:],
      filenameCorrespondentRules: [:],
      documentTypeRules: [:],
      postUploadAction: "",
      archiveFolderPath: "",
      extraHeaders: extraHeaders
    )
  }

  // MARK: - SHA256 Hash computation

  func testComputeSHA256() throws {
    let testString = "Hello, World!"
    let testData = Data(testString.utf8)

    let tempFile = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString)
    try testData.write(to: tempFile)
    defer { try? FileManager.default.removeItem(at: tempFile) }

    let hash = try client.computeSHA256(url: tempFile)

    // SHA256 of "Hello, World!" is well-known
    let expectedHash = "dffd6021bb2bd5b0af676290809ec3a53191dd81c7f70a4b28688a362182986f"
    XCTAssertEqual(hash, expectedHash)
  }

  func testComputeSHA256WithEmptyFile() throws {
    let tempFile = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString)
    FileManager.default.createFile(atPath: tempFile.path, contents: Data())
    defer { try? FileManager.default.removeItem(at: tempFile) }

    let hash = try client.computeSHA256(url: tempFile)

    // SHA256 of empty file
    let expectedHash = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    XCTAssertEqual(hash, expectedHash)
  }

  func testComputeSHA256WithNonexistentFile() throws {
    let tempDir = FileManager.default.temporaryDirectory
    let uuid = UUID().uuidString
    let nonexistentFile = tempDir.appendingPathComponent("nonexistent_\(uuid)")

    XCTAssertThrowsError(try client.computeSHA256(url: nonexistentFile))
  }

  // MARK: - MIME type detection

  func testMimeTypeForPDF() throws {
    let pdfURL = createTestFile(withExtension: "pdf", content: "%PDF-1.4")
    defer { try? FileManager.default.removeItem(at: pdfURL) }

    let mimeType = try transport.mimeType(for: pdfURL)
    XCTAssertTrue(
      mimeType.contains("pdf") || mimeType == "application/pdf",
      "Expected PDF MIME type, got \(mimeType)"
    )
  }

  func testMimeTypeForPlainText() throws {
    let textURL = createTestFile(withExtension: "txt", content: "Hello, World!")
    defer { try? FileManager.default.removeItem(at: textURL) }

    let mimeType = try transport.mimeType(for: textURL)
    XCTAssertTrue(
      mimeType.contains("text") || mimeType == "text/plain",
      "Expected text MIME type, got \(mimeType)"
    )
  }

  func testMimeTypeForJSONIsRejected() throws {
    // JSON is not a Paperless-ngx supported document type; the whitelist must reject it.
    let jsonURL = createTestFile(withExtension: "json", content: "{\"key\": \"value\"}")
    defer { try? FileManager.default.removeItem(at: jsonURL) }

    XCTAssertThrowsError(try transport.mimeType(for: jsonURL)) { error in
      guard let netErr = error as? NetworkError,
            case .badRequest(let msg) = netErr else {
        XCTFail("Expected NetworkError.badRequest, got \(error)")
        return
      }
      XCTAssertTrue(msg.contains("not in whitelist") || msg.contains("Unsupported"),
                    "Expected whitelist rejection message, got: \(msg)")
    }
  }

  // MARK: - Server identity verification

  /// A Paperless response is JSON carrying `count`; anything else means we are talking to
  /// something that is not Paperless (typically an SSO proxy's login page).
  func testVerifyServerIdentityAcceptsPaperlessJSON() async throws {
    let server = try LoopbackTestServer(routes: [
      LoopbackRoute(
        pathPrefix: "/api/documents/",
        response: LoopbackTestServer.json("{\"count\":42,\"results\":[]}")
      )
    ])
    server.start()
    defer { server.stop() }

    let base = try XCTUnwrap(URL(string: server.baseURLString))
    try await client.verifyServerIdentity(baseURL: base, credentials: PaperlessCredentials(apiToken: "test-token"), extraHeaders: [:])

    let request = try XCTUnwrap(server.requests.first)
    XCTAssertEqual(request.method, "GET")
    XCTAssertTrue(
      request.path.hasPrefix("/api/documents/"),
      "Identity check must probe the documents endpoint, got \(request.path)"
    )
  }

  /// An expired SSO proxy answers 200 with an HTML login page. Accepting that would let the
  /// rest of the sync proceed against a server that is not Paperless.
  func testVerifyServerIdentityRejectsHTMLLoginPage() async throws {
    let server = try LoopbackTestServer(routes: [
      LoopbackRoute(
        pathPrefix: "/api/documents/",
        response: LoopbackTestServer.html("<html><body>Sign in to continue</body></html>")
      )
    ])
    server.start()
    defer { server.stop() }

    let base = try XCTUnwrap(URL(string: server.baseURLString))
    do {
      try await client.verifyServerIdentity(baseURL: base, credentials: PaperlessCredentials(apiToken: "test-token"), extraHeaders: [:])
      XCTFail("An HTML login page must not pass server identity verification")
    } catch {
      // Expected.
    }
  }

  /// A proxy that answers with a *well-formed JSON* error envelope gets past the Content-Type
  /// check, so the only thing standing between it and a "verified" server is the `count` key
  /// guard in `PaperlessMetadataService.verifyServerIdentity`. Without this case that guard
  /// could be deleted and the whole suite would still pass — the HTML test above is satisfied
  /// by the Content-Type rejection alone.
  func testVerifyServerIdentityRejectsWellFormedJSONWithoutPaperlessShape() async throws {
    let server = try LoopbackTestServer(routes: [
      LoopbackRoute(
        pathPrefix: "/api/documents/",
        response: LoopbackTestServer.json(#"{"detail":"Authentication credentials were not provided."}"#)
      )
    ])
    server.start()
    defer { server.stop() }

    let base = try XCTUnwrap(URL(string: server.baseURLString))
    do {
      try await client.verifyServerIdentity(baseURL: base, credentials: PaperlessCredentials(apiToken: "test-token"), extraHeaders: [:])
      XCTFail("JSON lacking Paperless's 'count' key must not pass server identity verification")
    } catch {
      // Expected.
    }
  }

  // MARK: - Tag and correspondent operations

  /// The tag list is paginated; a client that reads only the first page silently loses tags
  /// and then re-creates them as duplicates.
  func testFetchRemoteTagsFollowsPaginationAcrossPages() async throws {
    // Routes are installed after binding because the `next` link must name this server's port.
    let server = try LoopbackTestServer(routes: [])
    defer { server.stop() }
    let nextLink = "http://127.0.0.1:\(server.port)/api/tags/?page=2"
    server.setRoutes([
      LoopbackRoute(
        pathPrefix: "/api/tags/?page=2",
        response: LoopbackTestServer.json(
          "{\"next\":null,\"results\":[{\"id\":9,\"name\":\"Bank\"}]}"
        )
      ),
      LoopbackRoute(
        pathPrefix: "/api/tags/",
        response: LoopbackTestServer.json(
          "{\"next\":\"\(nextLink)\",\"results\":[{\"id\":7,\"name\":\"Invoices\"}]}"
        )
      )
    ])
    server.start()

    let base = try XCTUnwrap(URL(string: server.baseURLString))
    let tags = try await client.fetchRemoteTags(baseURL: base, credentials: PaperlessCredentials(apiToken: "test-token"), extraHeaders: [:])

    XCTAssertEqual(tags["Invoices"], 7)
    XCTAssertEqual(tags["Bank"], 9, "The second page must be followed via the `next` link")
    XCTAssertEqual(tags.count, 2)
  }

  /// The existing id must be reused. Creating a second tag with the same name is the failure
  /// this guards, so the absence of a create POST is asserted directly.
  func testGetOrCreateTagReturnsExistingIDWithoutCreating() async throws {
    let server = try LoopbackTestServer(routes: [
      LoopbackRoute(
        method: "GET",
        pathPrefix: "/api/tags/?name__iexact",
        response: LoopbackTestServer.json("{\"results\":[{\"id\":7}]}")
      ),
      LoopbackRoute(
        method: "POST",
        pathPrefix: "/api/tags/",
        response: LoopbackTestServer.json("{\"id\":999}", status: 201)
      )
    ])
    server.start()
    defer { server.stop() }

    let base = try XCTUnwrap(URL(string: server.baseURLString))
    let id = try await metadataService.getOrCreateTag(
      name: "Invoices", baseURL: base,
      config: uploadConfig(baseURL: base, credentials: PaperlessCredentials(apiToken: "test-token"), extraHeaders: [:])
    )

    XCTAssertEqual(id, 7)
    XCTAssertTrue(
      server.requests(matching: { $0.method == "POST" }).isEmpty,
      "An existing tag must not be re-created"
    )
  }

  /// The mirror case: when the lookup comes back empty, the client must POST and adopt the
  /// id the server assigns rather than returning nil.
  func testGetOrCreateCorrespondentCreatesWhenMissing() async throws {
    let server = try LoopbackTestServer(routes: [
      LoopbackRoute(
        method: "GET",
        pathPrefix: "/api/correspondents/?name__iexact",
        response: LoopbackTestServer.json("{\"results\":[]}")
      ),
      LoopbackRoute(
        method: "POST",
        pathPrefix: "/api/correspondents/",
        response: LoopbackTestServer.json("{\"id\":31}", status: 201)
      )
    ])
    server.start()
    defer { server.stop() }

    let base = try XCTUnwrap(URL(string: server.baseURLString))
    let id = try await metadataService.getOrCreateCorrespondent(
      name: "Acme Utilities", baseURL: base,
      config: uploadConfig(baseURL: base, credentials: PaperlessCredentials(apiToken: "test-token"), extraHeaders: [:])
    )

    XCTAssertEqual(id, 31)
    let creates = server.requests(matching: { $0.method == "POST" })
    XCTAssertEqual(creates.count, 1, "Exactly one create request is expected")
    XCTAssertTrue(
      creates.first?.body.contains("Acme Utilities") == true,
      "The create body must carry the requested name, got: \(creates.first?.body ?? "<none>")"
    )
  }

  // MARK: - Document manifest fetch

  /// The manifest backs local dedup: every returned checksum must map to its document id,
  /// including documents that only report `original_checksum`.
  func testFetchRemoteManifestMapsChecksumsToDocumentIDs() async throws {
    let results = "[{\"id\":11,\"checksum\":\"aaa\"},"
      + "{\"id\":12,\"original_checksum\":\"bbb\"},{\"id\":13},"
      + "{\"id\":14,\"versions\":[{\"id\":14,\"checksum\":\"ccc\"}]}]"
    let server = try LoopbackTestServer(routes: [
      LoopbackRoute(
        pathPrefix: "/api/documents/",
        response: LoopbackTestServer.json("{\"next\":null,\"results\":\(results)}")
      )
    ])
    server.start()
    defer { server.stop() }

    let base = try XCTUnwrap(URL(string: server.baseURLString))
    let manifest = try await client.fetchRemoteManifest(
      baseURL: base, credentials: PaperlessCredentials(apiToken: "test-token"), extraHeaders: [:]
    )

    XCTAssertEqual(manifest["aaa"], 11)
    XCTAssertEqual(manifest["bbb"], 12, "`original_checksum` must be used when `checksum` is absent")
    XCTAssertEqual(manifest["ccc"], 14, "Paperless-ngx 3.x keeps the checksum under versions[]")
    XCTAssertEqual(manifest.count, 3, "A document with no checksum contributes no manifest entry")
  }

  // MARK: - Upload operation

  /// The upload must actually put the file's bytes on the wire, authenticated. A request that
  /// arrives without the body or without the token would still look like a success to callers.
  func testUploadSendsFileBytesWithAuthorizationHeader() async throws {
    let server = try LoopbackTestServer(routes: [
      LoopbackRoute(
        method: "POST",
        pathPrefix: "/api/documents/post_document/",
        response: LoopbackTestServer.json("\"task-uuid-1234\"")
      )
    ])
    server.start()
    defer { server.stop() }

    let marker = "MARKER-\(UUID().uuidString)"
    let pdfURL = createTestFile(withExtension: "pdf", content: "%PDF-1.4 \(marker)")
    defer { try? FileManager.default.removeItem(at: pdfURL) }

    // `keep` avoids the confirmation-polling path, so the receipt resolves without a task fetch.
    let config = UploadConfig(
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
      archiveFolderPath: ""
    )
    _ = try await client.upload(filePath: pdfURL.path, uploadConfig: config)

    let upload = try XCTUnwrap(
      server.requests(matching: { $0.path.hasPrefix("/api/documents/post_document/") }).first,
      "The upload must reach the post_document endpoint"
    )
    XCTAssertEqual(upload.method, "POST")
    XCTAssertEqual(upload.header("Authorization"), "Token test-token")
    XCTAssertTrue(
      upload.header("Content-Type")?.contains("multipart/form-data") == true,
      "Expected a multipart body, got: \(upload.header("Content-Type") ?? "<none>")"
    )
    XCTAssertTrue(
      upload.body.contains(marker),
      "The multipart body must carry the file's bytes"
    )
  }

  // MARK: - Helpers

  private func createTestFile(withExtension ext: String, content: String) -> URL {
    let tempURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("test_\(UUID().uuidString)")
      .appendingPathExtension(ext)

    try? content.write(to: tempURL, atomically: true, encoding: .utf8)
    return tempURL
  }
}

// MARK: - Mock Token Store

/// Test spy handed to an actor (`PaperlessTransport`), so it must be genuinely `Sendable`.
/// Every access to the recorded state goes through `lock`, which is what serializes it.
private final class MockTokenStoreForClient: APITokenPersisting, @unchecked Sendable {
  private let lock = NSLock()
  private var _persistedToken: String?

  var persistedToken: String? {
    get { lock.withLock { _persistedToken } }
    set { lock.withLock { _persistedToken = newValue } }
  }

  func persistAPIToken(_ token: String) async {
    lock.withLock { _persistedToken = token }
  }
}
