// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing

@testable import PaperlessSyncCore

struct NetworkMonitorProbeHeadersTests {
    private let headers = ["X-Api-Token": "secret"]

    @Test func remoteHTTPProbeSendsNoTokenOrCustomHeaders() throws {
        let url = try #require(URL(string: "http://paperless.example.com/api/documents/"))
        let out = NetworkMonitor.probeCredentials(url: url, token: "tok", extraHeaders: headers, allowInsecure: false)
        #expect(out.token.isEmpty)
        #expect(out.extraHeaders.isEmpty)
    }

    @Test(arguments: ["https://paperless.example.com/api/", "http://localhost:8000/api/", "http://127.0.0.1/api/"])
    func safeURLsKeepCredentials(urlString: String) throws {
        let url = try #require(URL(string: urlString))
        let out = NetworkMonitor.probeCredentials(url: url, token: "tok", extraHeaders: headers, allowInsecure: false)
        #expect(out.token == "tok")
        #expect(out.extraHeaders == headers)
    }

    @Test func allowInsecureKeepsCredentialsOverRemoteHTTP() throws {
        let url = try #require(URL(string: "http://paperless.example.com/api/"))
        let out = NetworkMonitor.probeCredentials(url: url, token: "tok", extraHeaders: headers, allowInsecure: true)
        #expect(out.token == "tok")
        #expect(out.extraHeaders == headers)
    }
}
