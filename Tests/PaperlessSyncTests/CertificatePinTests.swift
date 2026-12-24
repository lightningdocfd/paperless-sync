// SPDX-License-Identifier: GPL-3.0-only
import CryptoKit
import Foundation
@testable import PaperlessSyncCore
import Security
import Testing

/// Certificate pinning accepts either the certificate's SHA-256 or its public key's SHA-256.
/// The fixtures are self-signed certificates and the digests `openssl` printed for them.
struct CertificatePinTests {
    private struct Fixture {
        let der: Data
        let publicKeyHash: String
        let wholeHash: String
    }

    private static func fixture(_ b64: String, spki: String, whole: String) -> Fixture {
        Fixture(der: Data(base64Encoded: b64) ?? Data(), publicKeyHash: spki, wholeHash: whole)
    }

    private static let rsa = fixture(
        "MIIC5jCCAc6gAwIBAgIUZyFg7K8ghOyVe4eL2nMDMDgUsNQwDQYJKoZIhvcNAQELBQAwEzERMA8GA1UEAwwIcnNhLnRlc3QwHhcN" +
        "MjYxMjI0MTQ0MzUyWhcNMzYxMjIxMTQ0MzUyWjATMREwDwYDVQQDDAhyc2EudGVzdDCCASIwDQYJKoZIhvcNAQEBBQADggEPADCC" +
        "AQoCggEBAKgeagME3eSKA6iHc1X3e5LKO10bjV3KWKXC4urUWIT1qMZqa3t+Kj+hIuzUYYaHuxQURJPxq2+QVMm+dQFHeP/nFO3D" +
        "XJwliTz43nWRWAwhzWBwmEOtsZcY8yIol5WrYx8ntcRrV83TYo+Omf5UTzIlsIFtGsbB7a3wgLHmdooSz38vPGp7eKofUz0igFJ1" +
        "m23IL+B+/Q04xWaP1b1volMl/JOBfulce2w1XdlLfdiMeE3VPtbmhCwvzP7X/VeqSGeaewtUMNJ8LJuEB7F49v6nPmsXoN1r+tOD" +
        "sNF/WufK+suir+F+yveav5k4vH8vH4uiDen2tSzc1KpR8zSlj20CAwEAAaMyMDAwHQYDVR0OBBYEFJEtxQO8dZhwtyEO4rGdlJLc" +
        "uEqrMA8GA1UdEwEB/wQFMAMBAf8wDQYJKoZIhvcNAQELBQADggEBADV2VuL5Z0sgp3zvArrBNY7KYCPbKQDpAX+zfWVJCxn78pWA" +
        "NdjsxeMEDgR6O5UjkS0Ytyfh9+C7Pw3LkcXwbT5GW3ehnYOPalmrcWvhSkQIEsrzJ6LQQVw8fAxdyYElbnyznybgDsykqu2WNOwn" +
        "YaJrDgYlBHXslPdFUbAyhMAcYA/r1vuIzf7Psh8hO/QmIFypRF8yNgjjn66hfmV4EnxDr4NtPtYVwGFg/m+WMturBMGTS9/AUhYW" +
        "6l7P9Ku7Mn1mOfPlWL3ZyDjetr4XuFQYFRrVIPV/nkFJfSIf6WmjwbO34erAbFglH+DCSQXt9Zo+wt6m33IR99uhz1ZfZRY=",
        spki: "b9f88e39c661efef5e822767e9f2b7441d1e216024d21feeecddf8ccdcbc491d",
        whole: "5049a132e5d24ac0e022c19f18d08531c1222bfe56a97d95a25e52ffc677b911"
    )

    private static let ec = fixture(
        "MIIBVzCB/qADAgECAhQOJtWK+adcvyNWHr7Oxj2ahSH/qjAKBggqhkjOPQQDAjASMRAwDgYDVQQDDAdlYy50ZXN0MB4XDTI2MTIy" +
        "NDE0NDM1MloXDTM2MTIyMTE0NDM1MlowEjEQMA4GA1UEAwwHZWMudGVzdDBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IABO6MKx0y" +
        "jUvFPyS0bZCoHV3zhPcpwMyBtyIzgQ49NEyAYuYJkKzG1o2VDE7XgKYHjgJ/m9wpdOQsQD29KmEKKyGjMjAwMB0GA1UdDgQWBBR9" +
        "lUBx6IqTmuo8sN86FyInuxUOeDAPBgNVHRMBAf8EBTADAQH/MAoGCCqGSM49BAMCA0gAMEUCIQDgihWx5vwj1RMJVyxt5E3Jvyl5" +
        "9TQPTjkestWH0ghVjQIgAQ9z/JXtn/mO7zmclKWaePKJ3QAOlW8hpZH0or/otxw=",
        spki: "49b6b93bf0e24cdcd09c9fba100f1466655de871b0ad3f81514a67202d33a5e2",
        whole: "9e135f7ce9bba30da1018b0ea0806035e3da0cab7964c009882bcb81d34cf747"
    )

    @Test(arguments: [rsa, ec])
    private func publicKeyHashMatchesOpenSSL(_ fixture: Fixture) {
        #expect(CertificateValidator.publicKeySHA256Hex(ofCertificateDER: fixture.der) == fixture.publicKeyHash)
    }

    @Test(arguments: [rsa, ec])
    private func pinAcceptsWholeCertificateOrPublicKey(_ fixture: Fixture) {
        #expect(PinningSessionDelegate.pinMatches(pin: fixture.wholeHash, certificateDER: fixture.der))
        #expect(PinningSessionDelegate.pinMatches(pin: fixture.publicKeyHash, certificateDER: fixture.der))
        #expect(PinningSessionDelegate.pinMatches(pin: fixture.publicKeyHash.uppercased(), certificateDER: fixture.der))
    }

    @Test func pinRejectsAnotherCertificatesHashes() {
        #expect(!PinningSessionDelegate.pinMatches(pin: Self.ec.publicKeyHash, certificateDER: Self.rsa.der))
        #expect(!PinningSessionDelegate.pinMatches(pin: Self.ec.wholeHash, certificateDER: Self.rsa.der))
        #expect(!PinningSessionDelegate.pinMatches(pin: String(repeating: "0", count: 64), certificateDER: Self.rsa.der))
    }

    @Test func malformedDERYieldsNoPublicKeyHash() {
        #expect(CertificateValidator.publicKeySHA256Hex(ofCertificateDER: Data()) == nil)
        #expect(CertificateValidator.publicKeySHA256Hex(ofCertificateDER: Data([0x30, 0x03, 0x01])) == nil)
        #expect(CertificateValidator.publicKeySHA256Hex(ofCertificateDER: Self.rsa.der.prefix(100)) == nil)
    }
}
