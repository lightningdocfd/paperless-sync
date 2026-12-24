// SPDX-License-Identifier: GPL-3.0-only
import CryptoKit
import Foundation
import Security
import Testing

@testable import PaperlessSyncCore

/// Coverage for `CertificateValidator`, which backs certificate pinning by extracting the leaf
/// certificate from a `SecTrust` chain.
///
/// The fixtures below are real DER-encoded X.509 certificates generated with OpenSSL for this
/// test and valid until 2126, so the assertions are about the parsing and comparison logic
/// rather than about any live server:
/// - `selfSignedDER`  — CN=paperlesssync-selfsigned-test, issuer == subject
/// - `caIssuedLeafDER` — CN=paperlesssync-test-leaf, issued by CN=paperlesssync-test-ca
struct CertificateValidatorTests {

    // MARK: - Fixtures

    private static let selfSignedBase64 = """
        MIIDKzCCAhOgAwIBAgIUGjYGfGHOtVx3sPkBjY24MtXhJ9swDQYJKoZIhvcNAQELBQAwJDEiMCAGA1UEAwwZd2F0Y2hzeW5jLXNl\
        bGZzaWduZWQtdGVzdDAgFw0yNjA4MDQxMjMyNDRaGA8yMTI2MDcxMTEyMzI0NFowJDEiMCAGA1UEAwwZd2F0Y2hzeW5jLXNlbGZz\
        aWduZWQtdGVzdDCCASIwDQYJKoZIhvcNAQEBBQADggEPADCCAQoCggEBAKRgTP/Rafcy1oy6WDO7rvuQ11CGLbZVBUxtZ7bZBsxa\
        en/wFTbNQLc1C96qvzLns7T5KxDn3gUVJIyJSk/jJVkEhUgNaxcOJaIo0EPER1Z+sDYq1rkofyQSOJsQoSivz2WSPWlosWB/GW2C\
        WQpxEJgpo6wHBDa4IhRhyZIAK7Ng/kVepl9yxiH2p0NKzSNWGCswg3KriNfDCzHQ3CTL5UONdHgBshJHdgfJjVumrD35hU7m45+M\
        smw/ndoaHAImGCHhtEo0+z95kXKFEbMyRrQESw/gTl29Vk0B2btyyJrq7I0FmTqS2EWFDs5COcYl3RS5eaDMaKxp3/zj3jiHUB0C\
        AwEAAaNTMFEwHQYDVR0OBBYEFD8U3qu9A3acYyopIPOY1/Yi0lduMB8GA1UdIwQYMBaAFD8U3qu9A3acYyopIPOY1/Yi0lduMA8G\
        A1UdEwEB/wQFMAMBAf8wDQYJKoZIhvcNAQELBQADggEBAINTgBZq2TlLaLAFA0PtUQhT6k/ucLWtDtrq0wt8LC6MKMUOLIt+NC6H\
        U/TMYx11pNdRJ7E0g0F421P1jvBe1F4vvlHWhxHeVU0m6Ao4EtYvzGsasjIPVeyMqE9WqFON3n9ZdM03n54zvDlSQM8H9O+B9K+r\
        EI0eudMWi66D3ajCrUDscJp3nt6rd4EBY6zXxSM7XHM0/Me/1coBDK6qPcoGIAMjiJ4pE5tntcbTaN9MspHbnxfCenEUjAxhRGEf\
        HQ5rE3jRUORLUtPCxfhiNI2Nc1vGE4KIL+lXM2wUTY4u4nYhiatjCHLFqL8YIN6G3LYv58wxxurPNgysDuc5cjY=
        """

    private static let caIssuedLeafBase64 = """
        MIIDDDCCAfSgAwIBAgIUAKOZSmIeo9sfBilCRvjtyCWU5s8wDQYJKoZIhvcNAQELBQAwHDEaMBgGA1UEAwwRd2F0Y2hzeW5jLXRl\
        c3QtY2EwIBcNMjYwODA0MTIzMjQ0WhgPMjEyNjA3MTExMjMyNDRaMB4xHDAaBgNVBAMME3dhdGNoc3luYy10ZXN0LWxlYWYwggEi\
        MA0GCSqGSIb3DQEBAQUAA4IBDwAwggEKAoIBAQCYXfKguqEl5Zg3Ivft0CPZi5HFIwcaclglQQ7AAfwZFTT/fslWz29BjsrBb7xe\
        dvwpITxWy7dY6Okco0QWt1ZkdhihW6cbgXsZ+E+8ss9xHzYe1SL0KLCFqOzigPBot7AU1FxP89CowU504J+5AW+Gm6/b+4jlghsQ\
        IVi8jojjWj2ZiV92WNFODVKWhhHNVN7e6SlJJ0aKWZRchqFiI1pWUDE3U0vUd0nOY/j9MfFMIFuNrVnB9Au4JDCpM/tHzexbzoJD\
        yAeCwoD77JEwCBwYYFTY7CUCeTZ+FFYk9wX8FNCTJSDFkPIVBH4Ogq8c8CtCRhtc0H88Oz4hw5dtpoJ9AgMBAAGjQjBAMB0GA1Ud\
        DgQWBBRjgER+Wpfyepm3SECyYdwqBcJMXzAfBgNVHSMEGDAWgBQPc761QOe8IP0N2kPiri0f0ULClDANBgkqhkiG9w0BAQsFAAOC\
        AQEALYYGkmx5JfP8n2tsEiYDpqqAuHf60ODo4j6HUJkQup30iuYRkJne6IyBvNxlUiEbWna6bPraawevGC844FPZ7UD77e4ysX5T\
        1eid7OQ4dfwLGsNw6DPaSFLpo91UY12JZi476JTg2S3XmG7YNTjxCA5DBYyr2i9mYTtHGzx5CbAqRXBOlZ8GN7uw2vronhpzT2MG\
        iKcL5tvdpVijdtMNPzUwXLQczHKJHyaTqL/SMbZvAhL/KXIW1PuOZwns2SNTt92szEtmDSIB6Rt1DIdAhaS4HAWVlMaFRdS5Tsgc\
        cotOgEl5Umj++aPVGIbjdUiPypGDEu4S/uj22E2//5o+Fw==
        """

    private func der(_ base64: String) throws -> Data {
        try #require(Data(base64Encoded: base64), "Fixture is not valid base64")
    }

    private func certificate(from base64: String) throws -> SecCertificate {
        let data = try der(base64)
        return try #require(SecCertificateCreateWithData(nil, data as CFData), "Fixture is not a valid DER certificate")
    }

    private func trust(for certificate: SecCertificate) throws -> SecTrust {
        var trust: SecTrust?
        let status = SecTrustCreateWithCertificates(certificate, SecPolicyCreateBasicX509(), &trust)
        #expect(status == errSecSuccess, "Could not build SecTrust for fixture")
        return try #require(trust)
    }

    // MARK: - Leaf extraction (SecTrustCopyCertificateChain replacement)

    /// The happy path: index 0 of the chain is the leaf, and it is the certificate the pin is
    /// computed over. Asserting on the raw DER bytes rather than on identity proves the right
    /// certificate came back, not merely some certificate.
    @Test func leafCertificateReturnsChainLeaf() throws {
        let cert = try certificate(from: Self.selfSignedBase64)
        let leaf = try #require(CertificateValidator.leafCertificate(from: trust(for: cert)))
        let expectedLeaf = try der(Self.selfSignedBase64)
        #expect(SecCertificateCopyData(leaf) as Data == expectedLeaf)
    }

    /// Fail closed: `SecTrustCopyCertificateChain` returns nil when no chain can be built. That
    /// must produce "no certificate", so every call site takes its reject path. Returning
    /// anything non-nil here would hand a pin comparison a certificate the server never sent.
    @Test func leafCertificateIsNilForNilChain() {
        #expect(CertificateValidator.leafCertificate(fromChain: nil) == nil)
    }

    /// Fail closed: an empty chain is equally uninspectable and must not be indexed into.
    @Test func leafCertificateIsNilForEmptyChain() {
        #expect(CertificateValidator.leafCertificate(fromChain: []) == nil)
    }

    /// The chain is ordered leaf-first; a multi-entry chain must not accidentally yield the CA.
    @Test func leafCertificateSelectsFirstEntryNotTheIssuer() throws {
        let leafCert = try certificate(from: Self.caIssuedLeafBase64)
        let otherCert = try certificate(from: Self.selfSignedBase64)
        let picked = try #require(CertificateValidator.leafCertificate(fromChain: [leafCert, otherCert]))
        let expectedPicked = try der(Self.caIssuedLeafBase64)
        #expect(SecCertificateCopyData(picked) as Data == expectedPicked)
    }
}
