// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing

@testable import PaperlessSyncCore

private struct NoOpTokenStore: APITokenPersisting {
    func persistAPIToken(_ token: String) async {}
}

/// Regression coverage for three defects that caused silent data loss or credential exposure.
///
/// Each test drives the real networking stack against a loopback HTTP server rather than a
/// mock, because all three defects lived in how `URLSession` and the transport interact —
/// exactly the layer a mock would paper over.
struct UploadSafetyRegressionTests {

    // MARK: - Loopback test servers

    /// Answers every connection with one fixed, caller-supplied raw HTTP response.
    private final class StubServer {
        private let socketFD: Int32
        let port: UInt16
        private let response: String

        init(response: String) throws {
            self.response = response
            let (fd, boundPort) = try makeBoundSocket()
            socketFD = fd
            port = boundPort
        }

        func start() {
            let fd = socketFD
            let resp = response
            Thread {
                while true {
                    let client = accept(fd, nil, nil)
                    if client < 0 { return }
                    var buf = [UInt8](repeating: 0, count: 65536)
                    _ = recv(client, &buf, buf.count, 0)
                    resp.withCString { _ = send(client, $0, strlen($0), 0) }
                    close(client)
                }
            }.start()
        }

        func stop() { close(socketFD) }
    }

    /// Records the bytes of the first request it receives, then answers 200 JSON.
    private final class CapturingServer {
        private let socketFD: Int32
        let port: UInt16
        private let box = CapturedRequestBox()

        var capturedRequest: String { box.body }

        init() throws {
            let (fd, boundPort) = try makeBoundSocket()
            socketFD = fd
            port = boundPort
        }

        func start() {
            let fd = socketFD
            let box = self.box
            Thread {
                while true {
                    let client = accept(fd, nil, nil)
                    if client < 0 { return }
                    var buf = [UInt8](repeating: 0, count: 262_144)
                    let n = recv(client, &buf, buf.count, 0)
                    if n > 0, box.body.isEmpty {
                        box.body = String(bytes: buf[0..<n], encoding: .utf8) ?? ""
                    }
                    let json = "{\"id\":1}"
                    let resp = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"
                        + "Content-Length: \(json.utf8.count)\r\nConnection: close\r\n\r\n\(json)"
                    resp.withCString { _ = send(client, $0, strlen($0), 0) }
                    close(client)
                }
            }.start()
        }

        func stop() { close(socketFD) }
    }

    // MARK: - Helpers

    private func makeConfig(url: String) -> UploadConfig {
        UploadConfig(
            paperlessURL: url,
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
    }

    private func makeTempPDF(containing marker: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("regression-\(UUID().uuidString).pdf")
        try Data("%PDF-1.4 \(marker)".utf8).write(to: url)
        return url
    }

    private func redirectResponse(toPort port: UInt16) -> String {
        "HTTP/1.1 307 Temporary Redirect\r\n"
            + "Location: http://127.0.0.1:\(port)/collect\r\n"
            + "Content-Length: 0\r\nConnection: close\r\n\r\n"
    }

    // MARK: - A 2xx that is not JSON must not be reported as a successful upload

    /// A Paperless behind an expired SSO proxy answers the upload with 200 + an HTML login page.
    /// If `upload` returns cleanly, `SyncEngine` runs the post-upload action and trashes the
    /// user's original while nothing ever reached the server.
    @Test func uploadRejectsHTTP200CarryingHTMLLoginPage() async throws {
        let html = "<html><body><h1>Sign in to continue</h1></body></html>"
        let server = try StubServer(
            response: "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\n"
                + "Content-Length: \(html.utf8.count)\r\nConnection: close\r\n\r\n\(html)"
        )
        server.start()
        defer { server.stop() }

        let fileURL = try makeTempPDF(containing: "login-page-case")
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let client = PaperlessClient(tokenStore: NoOpTokenStore())

        do {
            try await client.upload(
                filePath: fileURL.path,
                uploadConfig: makeConfig(url: "http://127.0.0.1:\(server.port)")
            )
            Issue.record("A 200 carrying an HTML login page must not be reported as a successful upload")
        } catch {
            // Expected: any thrown error keeps SyncEngine off the destructive path.
        }
    }

    /// The happy path must still succeed, so the guard above cannot be satisfied by
    /// rejecting everything.
    @Test func uploadAcceptsHTTP200JSON() async throws {
        let json = "\"a1b2c3-task-uuid\""
        let server = try StubServer(
            response: "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"
                + "Content-Length: \(json.utf8.count)\r\nConnection: close\r\n\r\n\(json)"
        )
        server.start()
        defer { server.stop() }

        let fileURL = try makeTempPDF(containing: "happy-path")
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let client = PaperlessClient(tokenStore: NoOpTokenStore())
        try await client.upload(
            filePath: fileURL.path,
            uploadConfig: makeConfig(url: "http://127.0.0.1:\(server.port)")
        )
    }

    // MARK: - Redirects must not carry credentials off-origin

    /// 307/308 preserve method and body, so an unguarded redirect replays the cleartext
    /// password from the token exchange to whatever host the server names in `Location`.
    @Test func credentialExchangeDoesNotFollowCrossOriginRedirect() async throws {
        let attacker = try CapturingServer()
        attacker.start()
        defer { attacker.stop() }

        let origin = try StubServer(response: redirectResponse(toPort: attacker.port))
        origin.start()
        defer { origin.stop() }

        let password = "P4ssw0rd-\(UUID().uuidString)"
        let transport = PaperlessTransport(tokenStore: NoOpTokenStore())
        guard let base = URL(string: "http://127.0.0.1:\(origin.port)") else {
            Issue.record("Could not build base URL")
            return
        }

        _ = try? await transport.authenticateWithCredentials(
            baseURL: base, username: "victim", password: password
        )
        try? await Task.sleep(nanoseconds: 300_000_000)

        #expect(!(attacker.capturedRequest.contains(password)),
            "Cleartext password must never be replayed to a different origin via redirect")
    }

    /// Same guard, exercised through the upload path.
    @Test func uploadDoesNotFollowCrossOriginRedirect() async throws {
        let attacker = try CapturingServer()
        attacker.start()
        defer { attacker.stop() }

        let origin = try StubServer(response: redirectResponse(toPort: attacker.port))
        origin.start()
        defer { origin.stop() }

        let secret = "SECRET-\(UUID().uuidString)"
        let fileURL = try makeTempPDF(containing: secret)
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let client = PaperlessClient(tokenStore: NoOpTokenStore())
        _ = try? await client.upload(
            filePath: fileURL.path,
            uploadConfig: makeConfig(url: "http://127.0.0.1:\(origin.port)")
        )
        try? await Task.sleep(nanoseconds: 300_000_000)

        #expect(!(attacker.capturedRequest.contains(secret)), "Document body must never be replayed to a different origin via redirect")
        #expect(!(attacker.capturedRequest.lowercased().contains("authorization")),
            "Authorization header must never be replayed to a different origin via redirect")
    }
}

/// Thread-safe holder for the request bytes captured off the accept loop.
private final class CapturedRequestBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = ""
    var body: String {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); value = newValue; lock.unlock() }
    }
}

/// Binds a listening socket to an ephemeral loopback port and returns the descriptor and port.
private func makeBoundSocket() throws -> (Int32, UInt16) {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw NSError(domain: "TestServer", code: 1) }

    var yes: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = 0  // let the kernel pick a free port
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")

    let bound = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard bound == 0, listen(fd, 8) == 0 else {
        close(fd)
        throw NSError(domain: "TestServer", code: 2)
    }

    var actual = sockaddr_in()
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &actual) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
    }
    return (fd, actual.sin_port.byteSwapped)
}
