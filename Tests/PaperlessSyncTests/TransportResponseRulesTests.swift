// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
@testable import PaperlessSyncShared
import Testing

private struct RulesTokenStore: APITokenPersisting {
    func persistAPIToken(_ token: String) async {}
}

private func jsonResponse(status: Int, headers: [String: String] = [:]) throws -> HTTPURLResponse {
    var fields = ["Content-Type": "application/json"]
    fields.merge(headers) { _, new in new }
    let url = try #require(URL(string: "https://paperless.example/api/tags/"))
    return try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: fields))
}

private func tempFile(_ name: String, contents: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rules-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appendingPathComponent(name)
    try Data(contents.utf8).write(to: url)
    return url
}

/// Redirect statuses, text-file MIME admission, config descriptions and pagination subpaths.
struct TransportResponseRulesTests {

    @Test(arguments: [300, 303, 304, 305])
    func everyRedirectStatusIsRejected(status: Int) throws {
        let response = try jsonResponse(status: status)
        #expect(throws: NetworkError.self) {
            try PaperlessTransport.validateAPIResponse(response, requestURL: response.url)
        }
    }

    @Test func decodeJSONRejects303() async throws {
        let transport = PaperlessTransport(tokenStore: RulesTokenStore())
        let response = try jsonResponse(status: 303)
        await #expect(throws: NetworkError.self) {
            let _: [String: Int] = try await transport.decodeJSON(Data("{}".utf8), response: response)
        }
    }

    @Test func plain200StillPasses() throws {
        let response = try jsonResponse(status: 200)
        try PaperlessTransport.validateAPIResponse(response, requestURL: response.url)
    }

    @Test func locationLogTextCarriesNoUserinfoOrToken() throws {
        let response = try jsonResponse(
            status: 302,
            headers: ["Location": "https://user:hunter2@sso.example/login?token=abc&next=/x"]
        )
        let text = PaperlessTransport.safeLocationDescription(response)
        #expect(!text.contains("hunter2"))
        #expect(!text.contains("token=abc"))
        #expect(text.contains("sso.example"))
    }

    @Test(arguments: [
        ("https://sso.example/login?meta=SECRET1&state=SECRET2#id_token=SECRET3", "https://sso.example/login"),
        ("/cdn-cgi/access/login?meta=SECRET1&state=SECRET2#SECRET3", "/cdn-cgi/access/login"),
        ("?meta=SECRET1", "unknown")
    ])
    func locationLogTextDropsQueryAndFragment(location: String, expected: String) throws {
        let response = try jsonResponse(status: 302, headers: ["Location": location])
        #expect(PaperlessTransport.safeLocationDescription(response) == expected)
    }

    @Test(arguments: [
        "https://u:hunter?SECRET@sso.example/x?a=1",
        "https://user:hunter#SECRET@sso.example/x"
    ])
    func locationLogTextRedactsAPasswordWithDelimiters(location: String) throws {
        let response = try jsonResponse(status: 302, headers: ["Location": location])
        let text = PaperlessTransport.safeLocationDescription(response)
        #expect(!text.contains("hunter"))
        #expect(!text.contains("SECRET"))
    }

    @Test func uploadRedirectLogCarriesNoLoginParameters() async throws {
        let host = "sso-\(UUID().uuidString.lowercased()).example"
        let secret = "meta\(UUID().uuidString)"
        let response = try jsonResponse(status: 302, headers: ["Location": "https://\(host)/login?meta=\(secret)"])
        let transport = PaperlessTransport(tokenStore: RulesTokenStore())
        await #expect(throws: NetworkError.self) {
            _ = try await transport.validateUploadResponse(data: Data(), response: response, filename: "a.pdf")
        }
        Logger.flush()
        let lines = Logger.readRecentLogs().filter { $0.contains(host) }
        #expect(!lines.isEmpty)
        #expect(!lines.contains { $0.contains(secret) })
    }

    @Test func textFileStartingWithMZIsPlainText() throws {
        let url = try tempFile("notes.txt", contents: "MZ meeting notes")
        let transport = PaperlessTransport(tokenStore: RulesTokenStore())
        #expect(try transport.mimeType(for: url) == "text/plain")
    }

    @Test func textFileStartingWithShebangMarkerIsPlainText() throws {
        let url = try tempFile("readme.txt", contents: "#!important: read me")
        let transport = PaperlessTransport(tokenStore: RulesTokenStore())
        #expect(try transport.mimeType(for: url) == "text/plain")
    }

    @Test(arguments: ["#!/bin/sh\necho hi", "#! /usr/bin/env python3\nprint(1)"])
    func scriptWithAShebangIsRejectedEvenWithATextExtension(contents: String) throws {
        let url = try tempFile("notes.txt", contents: contents)
        let transport = PaperlessTransport(tokenStore: RulesTokenStore())
        #expect(throws: NetworkError.self) { try transport.mimeType(for: url) }
    }

    @Test func rtfIsAcceptedWithoutAllowlistMiss() throws {
        let url = try tempFile("memo.rtf", contents: "{\\rtf1 hello}")
        let transport = PaperlessTransport(tokenStore: RulesTokenStore())
        let mime = try transport.mimeType(for: url)
        #expect(PaperlessTransport.allowedMIMETypes.contains(mime))
        #expect(PaperlessTransport.allowedMIMETypes.contains("text/rtf"))
    }

    @Test func configDescriptionOmitsUrlCredentials() {
        let config = UploadConfig(
            paperlessURL: "https://admin:s3cretpw@paperless.example/sub", apiToken: "t", username: "u",
            password: "p", applyFolderTags: false, skipDuplicates: false, correspondentMappings: [:],
            folderTagRules: [:], filenameTagRules: [:], filenameCorrespondentRules: [:],
            documentTypeRules: [:], postUploadAction: "keep", archiveFolderPath: ""
        )
        #expect(!"\(config)".contains("s3cretpw"))
        #expect(!String(reflecting: config).contains("s3cretpw"))
    }

    @Test func paginationKeepsSubpathWhenNextOmitsIt() async throws {
        let service = PaperlessMetadataService(transport: PaperlessTransport(tokenStore: RulesTokenStore()))
        let base = try #require(URL(string: "https://h.example/paperless"))
        let stripped = try await service.resolvePaginationURL("http://internal:8000/api/documents/?page=2", baseURL: base)
        #expect(stripped?.absoluteString == "https://h.example/paperless/api/documents/?page=2")
        let full = try await service.resolvePaginationURL(
            "https://h.example/paperless/api/documents/?page=3", baseURL: base)
        #expect(full?.absoluteString == "https://h.example/paperless/api/documents/?page=3")
    }
}
