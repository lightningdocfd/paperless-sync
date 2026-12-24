// SPDX-License-Identifier: GPL-3.0-only
@testable import PaperlessSyncCore
import XCTest

/// `PinningSessionDelegate` backs every authenticated request and upload. URLSession strips
/// Authorization and other headers on redirect by default; a Paperless install behind a reverse
/// proxy or SSO gateway can 302 (http -> https, a missing trailing slash) and, without this
/// delegate re-applying the original headers, every redirected request would silently lose both
/// the API token and the secret SSO-bypass header.
final class PinningSessionDelegateRedirectTests: XCTestCase {

    /// Builds a real `URLSessionTask` (never started) whose `originalRequest` carries the given
    /// headers, so the delegate is exercised against the same shape of object URLSession hands it.
    private func makeTask(url: URL, headers: [String: String]) -> URLSessionTask {
        var request = URLRequest(url: url)
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        let session = URLSession(configuration: .ephemeral)
        return session.dataTask(with: request)
    }

    func testSameOriginRedirectReapliesAuthorizationAndCustomHeaders() throws {
        let delegate = PinningSessionDelegate(pinnedSHA256: "", allowSelfSigned: false)
        let originalURL = try XCTUnwrap(URL(string: "https://paperless.example.com/api/documents/"))
        let redirectedURL = try XCTUnwrap(URL(string: "https://paperless.example.com/api/documents/?page_size=1"))
        let task = makeTask(
            url: originalURL,
            headers: [
                "Authorization": "Token real-token",
                "X-Api-Token": "sso-bypass-secret",
                "Content-Length": "0",
                "Host": "paperless.example.com"
            ]
        )

        let newRequest = URLRequest(url: redirectedURL)
        // URLSession's own default redirect behaviour already strips Authorization; simulate that.
        let redirectResponse = try XCTUnwrap(
            HTTPURLResponse(url: originalURL, statusCode: 302, httpVersion: nil, headerFields: ["Location": redirectedURL.absoluteString])
        )

        let expectation = expectation(description: "redirect handled")
        var result: URLRequest?
        delegate.urlSession(
            URLSession(configuration: .ephemeral),
            task: task,
            willPerformHTTPRedirection: redirectResponse,
            newRequest: newRequest
        ) { request in
            result = request
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 1)

        let redirected = try XCTUnwrap(result, "same-origin redirect must not be refused")
        XCTAssertEqual(redirected.value(forHTTPHeaderField: "Authorization"), "Token real-token")
        XCTAssertEqual(redirected.value(forHTTPHeaderField: "X-Api-Token"), "sso-bypass-secret")
        // Hop-by-hop headers describe the old connection and must not be forced onto the new one.
        XCTAssertNotEqual(redirected.value(forHTTPHeaderField: "Content-Length"), "0")
    }

    func testCrossOriginRedirectIsStillRefused() throws {
        let delegate = PinningSessionDelegate(pinnedSHA256: "", allowSelfSigned: false)
        let originalURL = try XCTUnwrap(URL(string: "https://paperless.example.com/api/documents/"))
        let attackerURL = try XCTUnwrap(URL(string: "https://attacker.example.com/steal"))
        let task = makeTask(url: originalURL, headers: ["Authorization": "Token real-token"])

        let newRequest = URLRequest(url: attackerURL)
        let redirectResponse = try XCTUnwrap(
            HTTPURLResponse(url: originalURL, statusCode: 302, httpVersion: nil, headerFields: ["Location": attackerURL.absoluteString])
        )

        let expectation = expectation(description: "redirect handled")
        var result: URLRequest??
        delegate.urlSession(
            URLSession(configuration: .ephemeral),
            task: task,
            willPerformHTTPRedirection: redirectResponse,
            newRequest: newRequest
        ) { request in
            result = .some(request)
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 1)

        XCTAssertEqual(result, .some(nil), "cross-origin redirects must still be refused")
    }
}
