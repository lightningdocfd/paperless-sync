// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
@testable import PaperlessSyncShared
import Testing

private struct HardeningTokenStore: APITokenPersisting {
    func persistAPIToken(_ token: String) async {}
}

/// Upload scratch cleanup, credential-auth proxy detection and the 3xx upload rule.
@Suite(.serialized)
struct TransportHardeningTests {

    @Test func rejectedFileLeavesNoScratchBody() async throws {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("scratch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        PaperlessTransport.uploadScratchDirectoryOverride = scratch
        defer {
            PaperlessTransport.uploadScratchDirectoryOverride = nil
            try? FileManager.default.removeItem(at: scratch)
        }
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).pdf")
        try Data([0xFE, 0xED, 0xFA, 0xCF, 0, 0, 0, 0]).write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }

        let transport = PaperlessTransport(tokenStore: HardeningTokenStore())
        var threw = false
        do {
            _ = try await transport.writeMultipartBody(
                fileURL: source,
                fields: .init(tagIDs: [1], correspondentID: nil, documentTypeID: nil),
                boundary: "b")
        } catch { threw = true }
        #expect(threw)
        // Concurrent suites share the scratch override and clean up their own bodies; a leaked body never drains.
        let deadline = Date().addingTimeInterval(5)
        var leftovers = try FileManager.default.contentsOfDirectory(atPath: scratch.path)
        while !leftovers.isEmpty, Date() < deadline {
            try await Task.sleep(nanoseconds: 100_000_000)
            leftovers = try FileManager.default.contentsOfDirectory(atPath: scratch.path)
        }
        #expect(leftovers.isEmpty)
    }

    @Test func authenticateHTMLForbiddenIsProxyNotUnauthorized() async throws {
        let server = try LoopbackTestServer(routes: [
            LoopbackRoute(pathPrefix: "/api/token/", response: LoopbackTestServer.html("<html>Just a moment</html>", status: 403))
        ])
        server.start()
        defer { server.stop() }
        let transport = PaperlessTransport(tokenStore: HardeningTokenStore())
        let url = try #require(URL(string: server.baseURLString))
        let error = try await #require(throws: NetworkError.self) {
            try await transport.authenticateWithCredentials(baseURL: url, username: "u", password: "p")
        }
        guard case .badRequest = error else { Issue.record("expected badRequest, got \(error)"); return }
    }

    @Test func authenticateJSONUnauthorizedStaysUnauthorized() async throws {
        let server = try LoopbackTestServer(routes: [
            LoopbackRoute(pathPrefix: "/api/token/", response: LoopbackTestServer.json(#"{"non_field_errors":["bad"]}"#, status: 401))
        ])
        server.start()
        defer { server.stop() }
        let transport = PaperlessTransport(tokenStore: HardeningTokenStore())
        let url = try #require(URL(string: server.baseURLString))
        let error = try await #require(throws: NetworkError.self) {
            try await transport.authenticateWithCredentials(baseURL: url, username: "u", password: "p")
        }
        guard case .unauthorized = error else { Issue.record("expected unauthorized, got \(error)"); return }
    }

    @Test(arguments: [300, 303, 304, 305])
    func uploadOtherRedirectsAreTransient(status: Int) async throws {
        let url = try #require(URL(string: "https://paperless.example.com/api/documents/post_document/"))
        let response = try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: [:]))
        let transport = PaperlessTransport(tokenStore: HardeningTokenStore())
        do {
            _ = try await transport.validateUploadResponse(data: Data(), response: response, filename: "a.pdf")
            Issue.record("expected throw")
        } catch let error as NetworkError {
            guard case .badRequest = error else { Issue.record("expected badRequest, got \(error)"); return }
        }
    }
}
