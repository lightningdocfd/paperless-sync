// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
import Security
import Testing

/// Allow Self-Signed Certificates covers the primary address only, never another host or port.
struct SelfSignedScopeTests {
    private static let certificate = Data(base64Encoded:
        "MIIBVzCB/qADAgECAhQOJtWK+adcvyNWHr7Oxj2ahSH/qjAKBggqhkjOPQQDAjASMRAwDgYDVQQDDAdlYy50ZXN0MB4XDTI2MTIy" +
        "NDE0NDM1MloXDTM2MTIyMTE0NDM1MlowEjEQMA4GA1UEAwwHZWMudGVzdDBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IABO6MKx0y" +
        "jUvFPyS0bZCoHV3zhPcpwMyBtyIzgQ49NEyAYuYJkKzG1o2VDE7XgKYHjgJ/m9wpdOQsQD29KmEKKyGjMjAwMB0GA1UdDgQWBBR9" +
        "lUBx6IqTmuo8sN86FyInuxUOeDAPBgNVHRMBAf8EBTADAQH/MAoGCCqGSM49BAMCA0gAMEUCIQDgihWx5vwj1RMJVyxt5E3Jvyl5" +
        "9TQPTjkestWH0ghVjQIgAQ9z/JXtn/mO7zmclKWaePKJ3QAOlW8hpZH0or/otxw=") ?? Data()

    private final class Space: URLProtectionSpace, @unchecked Sendable {
        // SAFETY: immutable after init.
        private var trust: SecTrust?

        convenience init(host: String, port: Int, trust: SecTrust) {
            self.init(host: host, port: port, protocol: "https", realm: nil,
                      authenticationMethod: NSURLAuthenticationMethodServerTrust)
            self.trust = trust
        }

        override var serverTrust: SecTrust? { trust }
    }

    private final class Sender: NSObject, URLAuthenticationChallengeSender {
        func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) {}
        func continueWithoutCredential(for challenge: URLAuthenticationChallenge) {}
        func cancel(_ challenge: URLAuthenticationChallenge) {}
    }

    private func disposition(
        host: String, port: Int, primary: String = "https://Paperless.lan:8443/docs"
    ) throws -> URLSession.AuthChallengeDisposition? {
        let cert = try #require(SecCertificateCreateWithData(nil, Self.certificate as CFData))
        var trust: SecTrust?
        SecTrustCreateWithCertificates(cert, SecPolicyCreateBasicX509(), &trust)
        let challenge = URLAuthenticationChallenge(
            protectionSpace: Space(host: host, port: port, trust: try #require(trust)),
            proposedCredential: nil, previousFailureCount: 0, failureResponse: nil, error: nil, sender: Sender())
        let delegate = PinningSessionDelegate(pinnedSHA256: "", selfSignedURL: URL(string: primary))
        var result: URLSession.AuthChallengeDisposition?
        delegate.urlSession(.shared, didReceive: challenge) { disposition, _ in result = disposition }
        return result
    }

    @Test func primaryAddressMayPresentAnyCertificate() throws {
        #expect(try disposition(host: "paperless.lan", port: 8443) == .useCredential)
    }

    /// The second value is the host URLSession puts in the challenge for that spelling of the primary.
    @Test(arguments: [
        ("https://b\u{FC}cher.lan", "xn--bcher-kva.lan"), ("https://xn--bcher-kva.lan", "xn--bcher-kva.lan"),
        ("https://b%C3%BCcher.lan", "b\u{FC}cher.lan"), ("https://%70aperless.lan", "paperless.lan"),
        ("https://[::1]", "::1")
    ])
    func encodedPrimaryHostsKeepTheException(primary: String, challengeHost: String) throws {
        #expect(try disposition(host: challengeHost, port: 443, primary: primary) == .useCredential)
    }

    @Test(arguments: [("paperless.example.com", 8443), ("paperless.lan", 443)])
    func otherAddressesAreValidatedBySystem(host: String, port: Int) throws {
        #expect(try disposition(host: host, port: port) == .performDefaultHandling)
    }

    @Test(arguments: [("http://paperless.lan", 443), ("http://paperless.lan:8443", 8443)])
    func httpPrimaryGrantsNoException(primary: String, port: Int) throws {
        #expect(try disposition(host: "paperless.lan", port: port, primary: primary) == .performDefaultHandling)
    }

    @Test func primarySchemeAndDefaultPortAreRecognised() throws {
        #expect(try disposition(host: "paperless.lan", port: 443, primary: "HTTPS://paperless.lan") == .useCredential)
    }

    @Test(arguments: [
        ("https://paperless.lan/other", true), ("HTTPS://PAPERLESS.lan:443", true),
        ("https://paperless.lan:8443", false), ("https://paperless.example.com", false),
        ("http://paperless.lan:443", false), ("", false)
    ])
    @MainActor func otherAddressesShareTheExceptionOnlyOnThePrimaryHostAndPort(address: String, allowed: Bool) {
        let settings = ConnectionSettings(syncRepo: MockQueueRepository())
        let original = (settings.paperlessURL, settings.allowSelfSignedCertificates)
        defer { (settings.paperlessURL, settings.allowSelfSignedCertificates) = original }
        settings.paperlessURL = "https://paperless.lan"
        settings.allowSelfSignedCertificates = true
        #expect(settings.allowsSelfSigned(at: address) == allowed)
        settings.allowSelfSignedCertificates = false
        #expect(!settings.allowsSelfSigned(at: address))
    }

    @Test @MainActor func selfSignedURLFollowsPrimaryAndToggle() {
        let settings = ConnectionSettings(syncRepo: MockQueueRepository())
        let original = (settings.paperlessURL, settings.allowSelfSignedCertificates)
        defer { (settings.paperlessURL, settings.allowSelfSignedCertificates) = original }
        settings.paperlessURL = "https://paperless.lan"
        settings.allowSelfSignedCertificates = false
        #expect(settings.selfSignedURL == nil)
        settings.allowSelfSignedCertificates = true
        #expect(settings.selfSignedURL?.host == "paperless.lan")
    }
}
