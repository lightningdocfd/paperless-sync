// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import XCTest

@testable import PaperlessSyncCore
@testable import PaperlessSyncShared

/// Token and credential calls refuse plain http:// to a non-local host unless the vault allows it.
final class InsecureHTTPPolicyTests: XCTestCase {
    private struct NoOpTokenStore: APITokenPersisting {
        func persistAPIToken(_ token: String) async {}
    }

    private let remote = URL(string: "http://paperless.example.invalid:8000/")!

    private var config: UploadConfig {
        UploadConfig(
            paperlessURL: remote.absoluteString, apiToken: "tok", username: "u", password: "p",
            applyFolderTags: false, skipDuplicates: false, correspondentMappings: [:],
            folderTagRules: [:], filenameTagRules: [:], filenameCorrespondentRules: [:],
            documentTypeRules: [:], postUploadAction: "keep", archiveFolderPath: "")
    }

    override func setUp() {
        super.setUp()
        InsecureHTTPPolicy.isAllowed = false
    }

    override func tearDown() {
        InsecureHTTPPolicy.isAllowed = false
        super.tearDown()
    }

    private func makeTransport() -> PaperlessTransport {
        PaperlessTransport(tokenStore: NoOpTokenStore())
    }

    private func assertForbidden(
        _ label: String, file: StaticString = #filePath, line: UInt = #line, _ op: () async throws -> Void
    ) async {
        do {
            try await op()
            XCTFail("\(label) should be blocked", file: file, line: line)
        } catch let error as NetworkError {
            guard case .forbidden = error else { return XCTFail("\(label): \(error)", file: file, line: line) }
            XCTAssertTrue(error.isAuthRejection, file: file, line: line)
        } catch {
            XCTFail("\(label): unexpected \(error)", file: file, line: line)
        }
    }

    func testAuthenticatedRequestToRemoteHTTPIsBlocked() async {
        let transport = makeTransport()
        let url = remote.appendingPathComponent("api/documents/")
        let config = self.config
        await assertForbidden("request") { _ = try await transport.sendAuthenticatedRequest(url: url, config: config) }
    }

    func testUploadToRemoteHTTPIsBlocked() async throws {
        let transport = makeTransport()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("insecure-\(UUID().uuidString).txt")
        try Data("x".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        var request = URLRequest(url: remote.appendingPathComponent("api/documents/post_document/"))
        request.httpMethod = "POST"
        await assertForbidden("upload") { _ = try await transport.uploadFile(for: request, fromFile: file) }
    }

    func testPreviewToRemoteHTTPIsBlocked() async {
        let transport = makeTransport()
        let url = remote.appendingPathComponent("api/documents/1/preview/")
        let config = self.config
        await assertForbidden("preview") { _ = try await transport.fetchBinary(url: url, config: config) }
    }

    func testCredentialLoginOnRemoteHTTPIsBlocked() async {
        let transport = makeTransport()
        let remote = self.remote
        await assertForbidden("login") {
            _ = try await transport.authenticateWithCredentials(baseURL: remote, username: "u", password: "p")
        }
    }

    func testConnectionTestOnRemoteHTTPReportsTheBlock() async {
        do {
            _ = try await testPaperlessConnection(url: remote, token: "tok", extraHeaders: [:])
            XCTFail("connection test should be blocked")
        } catch let NetworkError.badRequest(message) {
            XCTAssertTrue(message.contains("Allow insecure HTTP"))
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testAllowingInsecureHTTPLetsTheRequestThrough() async {
        InsecureHTTPPolicy.isAllowed = true
        let transport = makeTransport()
        do {
            _ = try await transport.sendAuthenticatedRequest(
                url: remote.appendingPathComponent("api/documents/"), config: config, timeout: 3)
            XCTFail("host does not resolve")
        } catch let error as NetworkError {
            if case .forbidden = error { XCTFail("policy should not block when allowed") }
        } catch {}
    }

    func testLocalHostRule() throws {
        for host in ["localhost", "127.0.0.1", "::1", "paperless.localhost"] {
            XCTAssertTrue(InsecureHTTPPolicy.isLocalHost(host), host)
        }
        for host in ["192.168.1.5", "10.0.0.2", "nas.local", "example.com"] {
            XCTAssertFalse(InsecureHTTPPolicy.isLocalHost(host), host)
        }
        XCTAssertFalse(InsecureHTTPPolicy.isLocalHost(nil))
        XCTAssertFalse(InsecureHTTPPolicy.blocks(try XCTUnwrap(URL(string: "http://localhost:8000"))))
        XCTAssertFalse(InsecureHTTPPolicy.blocks(try XCTUnwrap(URL(string: "https://example.com"))))
        XCTAssertTrue(InsecureHTTPPolicy.blocks(try XCTUnwrap(URL(string: "http://192.168.1.5:8000"))))
    }

    @MainActor
    func testVaultSettingDefaultsOffDecodesFromOldVaultAndPersists() throws {
        let old = try JSONDecoder().decode(ConnectionVault.self, from: Data(#"{"apiToken":"a"}"#.utf8))
        XCTAssertFalse(old.allowInsecureHTTP)

        let keychain = KeychainManager(service: "test.insecure.\(UUID().uuidString)")
        let defaults = UserDefaults(suiteName: TestDefaults.suiteName("test.insecure")) ?? .standard
        defer { keychain.delete(key: ConnectionSettings.SecureKeys.connectionVault) }
        let settings = ConnectionSettings(keychain: keychain, defaults: defaults)
        XCTAssertFalse(settings.allowInsecureHTTP)
        settings.allowInsecureHTTP = true
        XCTAssertTrue(InsecureHTTPPolicy.isAllowed)
        let reloaded = ConnectionSettings(keychain: keychain, defaults: defaults)
        XCTAssertTrue(reloaded.allowInsecureHTTP)
        XCTAssertNil(defaults.object(forKey: "allowInsecureHTTP"))
    }
}
