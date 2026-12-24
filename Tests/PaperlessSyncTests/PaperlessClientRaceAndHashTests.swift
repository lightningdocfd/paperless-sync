// SPDX-License-Identifier: GPL-3.0-only
@testable import PaperlessSyncCore
import XCTest

/// Split out of PaperlessClientTests.swift to stay under SwiftLint's type-body-length limit:
/// duplicate-hash checking (checksum__iexact, and validating rows rather than trusting `count`
/// alone) and getOrCreate's 409-only race recovery.
extension PaperlessClientTests {

  /// A 409 from create means another client won the race and created it first -- the fix must
  /// still re-search on that specific conflict.
  func testGetOrCreateRetriesSearchOn409Conflict() async throws {
    let server = try LoopbackTestServer(routes: [
      LoopbackRoute(
        method: "GET", pathPrefix: "/api/correspondents/?name__iexact",
        response: LoopbackTestServer.json("{\"results\":[]}")
      ),
      LoopbackRoute(
        method: "POST", pathPrefix: "/api/correspondents/",
        response: LoopbackTestServer.json("{\"detail\":\"conflict\"}", status: 409)
      )
    ])
    server.start()
    defer { server.stop() }

    let base = try XCTUnwrap(URL(string: server.baseURLString))
    do {
      _ = try await metadataService.getOrCreateCorrespondent(
      name: "Race Co", baseURL: base,
      config: uploadConfig(baseURL: base, credentials: PaperlessCredentials(apiToken: "test-token"), extraHeaders: [:])
    )
      XCTFail("Expected the original 409 to propagate once the retried search also comes up empty")
    } catch {
      // Expected: both this client's search and its retry found nothing, so the 409 propagates.
    }

    let searches = server.requests(matching: { $0.method == "GET" })
    XCTAssertEqual(searches.count, 2, "a 409 must trigger exactly one retried search")
  }

  /// A non-409 failure (a plain validation error, a proxy hiccup, anything else 4xx) must not
  /// trigger the race-recovery re-search -- that used to mask the real error behind a second,
  /// unrelated request.
  func testGetOrCreateDoesNotRetrySearchOnNonConflictError() async throws {
    let server = try LoopbackTestServer(routes: [
      LoopbackRoute(
        method: "GET", pathPrefix: "/api/correspondents/?name__iexact",
        response: LoopbackTestServer.json("{\"results\":[]}")
      ),
      LoopbackRoute(
        method: "POST", pathPrefix: "/api/correspondents/",
        response: LoopbackTestServer.json("{\"detail\":\"not found\"}", status: 404)
      )
    ])
    server.start()
    defer { server.stop() }

    let base = try XCTUnwrap(URL(string: server.baseURLString))
    do {
      _ = try await metadataService.getOrCreateCorrespondent(
      name: "No Retry Co", baseURL: base,
      config: uploadConfig(baseURL: base, credentials: PaperlessCredentials(apiToken: "test-token"), extraHeaders: [:])
    )
      XCTFail("Expected the 404 to propagate")
    } catch {
      // Expected.
    }

    let searches = server.requests(matching: { $0.method == "GET" })
    XCTAssertEqual(searches.count, 1, "a non-409 error must not trigger a retried search")
  }

  // MARK: - Duplicate hash checking

  // MARK: - Duplicate hash checking

  func testCheckDocumentExistsByHashReportsMatch() async throws {
    let server = try LoopbackTestServer(routes: [
      LoopbackRoute(
        pathPrefix: "/api/documents/",
        response: LoopbackTestServer.json(
          "{\"count\":1,\"results\":[{\"id\":1,\"versions\":[{\"id\":1,\"checksum\":\"DEADBEEF\"}]}]}")
      )
    ])
    server.start()
    defer { server.stop() }

    let base = try XCTUnwrap(URL(string: server.baseURLString))
    let exists = try await client.checkDocumentExistsByHash(
      hash: "deadbeef", baseURL: base, credentials: PaperlessCredentials(apiToken: "test-token"), extraHeaders: [:]
    )

    XCTAssertTrue(exists)
    XCTAssertTrue(
      server.requests.first?.path.contains("checksum__iexact=deadbeef") == true,
      "The hash must be sent as `checksum__iexact` -- plain `checksum=` is silently ignored by "
        + "Paperless-ngx 3.1.3 and returns every document. Got: \(server.requests.first?.path ?? "<none>")"
    )
  }

  /// A server whose response carries per-row checksums must be checked against them rather than
  /// trusting `count` alone -- a server that (despite the filter) still behaves like the
  /// unfiltered case would otherwise report a false positive on every single upload.
  func testCheckDocumentExistsByHashRequiresAMatchingChecksumWhenRowsCarryOne() async throws {
    let server = try LoopbackTestServer(routes: [
      LoopbackRoute(
        pathPrefix: "/api/documents/",
        response: LoopbackTestServer.json("{\"count\":1,\"results\":[{\"id\":1,\"checksum\":\"unrelated-hash\"}]}")
      )
    ])
    server.start()
    defer { server.stop() }

    let base = try XCTUnwrap(URL(string: server.baseURLString))
    let exists = try await client.checkDocumentExistsByHash(
      hash: "deadbeef", baseURL: base, credentials: PaperlessCredentials(apiToken: "test-token"), extraHeaders: [:]
    )

    XCTAssertFalse(exists, "count > 0 alone must not be trusted when a non-matching checksum is present in the rows")
  }

  func testCheckDocumentExistsByHashMatchesChecksumCaseInsensitively() async throws {
    let server = try LoopbackTestServer(routes: [
      LoopbackRoute(
        pathPrefix: "/api/documents/",
        response: LoopbackTestServer.json("{\"count\":1,\"results\":[{\"id\":1,\"checksum\":\"DEADBEEF\"}]}")
      )
    ])
    server.start()
    defer { server.stop() }

    let base = try XCTUnwrap(URL(string: server.baseURLString))
    let exists = try await client.checkDocumentExistsByHash(
      hash: "deadbeef", baseURL: base, credentials: PaperlessCredentials(apiToken: "test-token"), extraHeaders: [:]
    )

    XCTAssertTrue(exists)
  }

  func testCheckDocumentExistsByHashReportsNoMatch() async throws {
    let server = try LoopbackTestServer(routes: [
      LoopbackRoute(pathPrefix: "/api/documents/", response: LoopbackTestServer.json("{\"count\":0}"))
    ])
    server.start()
    defer { server.stop() }

    let base = try XCTUnwrap(URL(string: server.baseURLString))
    let exists = try await client.checkDocumentExistsByHash(
      hash: "deadbeef", baseURL: base, credentials: PaperlessCredentials(apiToken: "test-token"), extraHeaders: [:]
    )

    XCTAssertFalse(exists)
  }

}
