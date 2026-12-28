// SPDX-License-Identifier: GPL-3.0-only
import XCTest

@testable import PaperlessSyncCore

final class UpdateCheckerTests: XCTestCase {

    private func version(_ text: String) throws -> AppVersion {
        try XCTUnwrap(AppVersion(text), text)
    }

    func testVersionsCompareNumerically() throws {
        XCTAssertLessThan(try version("1.9.0"), try version("1.10.0"))
        XCTAssertLessThan(try version("1.1"), try version("1.1.1"))
        XCTAssertLessThan(try version("v0.9"), try version("1.0"))
        XCTAssertLessThan(try version("1.2.0-beta.1"), try version("1.2.0"))
        XCTAssertEqual(try version("v1.2"), try version("1.2.0+7"))
    }

    func testMalformedVersionsAreRejected() {
        for text in ["", "v", "latest", "1..2", "1.2.", "1.x", "-1", "1.2-", "1,2", "99999999999999999999"] {
            XCTAssertNil(AppVersion(text), text)
        }
    }

    private func evaluate(
        _ body: String, status: Int = 200, headers: [String: String] = [:], installed: String = "1.1.0"
    ) throws -> UpdateStatus {
        let response = try XCTUnwrap(HTTPURLResponse(
            url: ProjectLinks.latestReleaseAPI, statusCode: status, httpVersion: nil, headerFields: headers))
        return UpdateChecker.evaluate(data: Data(body.utf8), response: response, installed: try version(installed))
    }

    private let releasePage = "https://github.com/lightningdocfd/paperless-sync/releases/tag/v1.2.0"

    func testNewerReleaseIsOfferedWithItsPage() throws {
        let body = #"{"tag_name":"v1.2.0","html_url":"\#(releasePage)","draft":false,"prerelease":false}"#
        XCTAssertEqual(try evaluate(body), .updateAvailable(version: "1.2.0", page: try XCTUnwrap(URL(string: releasePage))))
    }

    func testSameOrOlderReleaseIsUpToDate() throws {
        XCTAssertEqual(try evaluate(#"{"tag_name":"v1.1.0"}"#), .upToDate)
        XCTAssertEqual(try evaluate(#"{"tag_name":"v1.0.3"}"#), .upToDate)
    }

    func testPageOutsideTheRepositoryIsReplaced() throws {
        for page in ["https://evil.example/releases/", "http://github.com/lightningdocfd/paperless-sync/releases/tag/v2",
                     "https://github.com/lightningdocfd/paperless-sync/releases/../../other", "file:///etc/passwd"] {
            let status = try evaluate(#"{"tag_name":"v2.0.0","html_url":"\#(page)"}"#)
            XCTAssertEqual(status, .updateAvailable(version: "2.0.0", page: ProjectLinks.releases), page)
        }
    }

    func testPrereleaseAndDraftAreNeverOffered() throws {
        for body in [#"{"tag_name":"v2.0.0","prerelease":true}"#, #"{"tag_name":"v2.0.0","draft":true}"#,
                     #"{"tag_name":"v2.0.0-rc.1"}"#] {
            XCTAssertEqual(try evaluate(body), .failed(.noRelease), body)
        }
    }

    func testUnreadableAnswersAreFailures() throws {
        for body in ["", "<html>", "{}", #"{"tag_name":"nightly"}"#, #"{"tag_name":5}"#] {
            XCTAssertEqual(try evaluate(body), .failed(.badResponse), body)
        }
        XCTAssertEqual(try evaluate("", status: 404), .failed(.noRelease))
        XCTAssertEqual(try evaluate("", status: 500), .failed(.badResponse))
        XCTAssertEqual(try evaluate("", status: 302), .failed(.badResponse))
    }

    func testRateLimitsAreReportedWithTheResetTime() throws {
        let reset = try evaluate("", status: 403, headers: ["X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "2000000000"])
        XCTAssertEqual(reset, .failed(.rateLimited(retryAt: Date(timeIntervalSince1970: 2_000_000_000))))
        XCTAssertEqual(try evaluate("", status: 429), .failed(.rateLimited(retryAt: nil)))
        XCTAssertEqual(try evaluate("", status: 403), .failed(.badResponse))
    }

    func testConnectionErrorIsOfflineAndUnknownVersionSendsNothing() async {
        let offline = UpdateChecker { _ in throw URLError(.notConnectedToInternet) }
        let result = await offline.check(installedVersion: "1.1.0")
        XCTAssertEqual(result, .failed(.offline))
        let unreachable = UpdateChecker { _ in
            XCTFail("No request without an installed version")
            throw URLError(.badURL)
        }
        let unknown = await unreachable.check(installedVersion: nil)
        XCTAssertEqual(unknown, .failed(.unknownInstalledVersion))
    }

    func testRequestCarriesNoIdentifyingData() {
        let request = UpdateChecker.request()
        XCTAssertEqual(request.url, ProjectLinks.latestReleaseAPI)
        XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "PaperlessSync")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept-Language"), "en")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
    }

    func testRedirectsStayOnTheGitHubAPIOverHTTPS() {
        XCTAssertTrue(UpdateRedirectPolicy.allows(URL(string: "https://api.github.com/repositories/1/releases/latest")))
        XCTAssertFalse(UpdateRedirectPolicy.allows(URL(string: "http://api.github.com/x")))
        XCTAssertFalse(UpdateRedirectPolicy.allows(URL(string: "https://example.com/x")))
        XCTAssertFalse(UpdateRedirectPolicy.allows(nil))
    }
}
