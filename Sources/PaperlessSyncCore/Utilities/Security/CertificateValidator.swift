// SPDX-License-Identifier: GPL-3.0-only
import CryptoKit
import Foundation
import Security

/// Backs certificate pinning: extracts the leaf certificate from a `SecTrust` chain so
/// `PinningSessionDelegate` can compare its SHA-256 fingerprint against a pinned value.
struct CertificateValidator: Sendable {
  /// Returns the leaf certificate (index 0) of a trust object's certificate chain, or `nil`.
  ///
  /// Replaces the deprecated `SecTrustGetCertificateAtIndex`. `SecTrustCopyCertificateChain`
  /// returns `nil` when the chain cannot be built at all, and the array can in principle be
  /// empty; both cases yield `nil` here so every caller is forced to take its failure path.
  /// Callers must treat `nil` as "no certificate to inspect" and reject — never as "trusted".
  static func leafCertificate(from trust: SecTrust) -> SecCertificate? {
    leafCertificate(fromChain: SecTrustCopyCertificateChain(trust) as? [SecCertificate])
  }

  /// The chain-to-leaf decision, split out so the nil and empty cases are directly testable —
  /// `SecTrust` objects with an unbuildable chain cannot be constructed in a unit test.
  static func leafCertificate(fromChain chain: [SecCertificate]?) -> SecCertificate? {
    guard let chain, !chain.isEmpty else { return nil }
    return chain[0]
  }

  /// Lowercase hex SHA-256 of the certificate's SubjectPublicKeyInfo, the value
  /// `openssl x509 -pubkey -noout | openssl pkey -pubin -outform DER | openssl dgst -sha256` prints.
  /// It stays the same when a certificate is renewed with the same key. `nil` if the DER is malformed.
  static func publicKeySHA256Hex(ofCertificateDER der: Data) -> String? {
    guard let spki = subjectPublicKeyInfo(ofCertificateDER: der) else { return nil }
    return SHA256.hash(data: spki).map { String(format: "%02x", $0) }.joined()
  }

  /// The raw SubjectPublicKeyInfo element (tag, length and body) of an X.509 certificate.
  static func subjectPublicKeyInfo(ofCertificateDER der: Data) -> Data? {
    let bytes = [UInt8](der)
    guard let certificate = derElement(in: bytes, at: 0), certificate.tag == 0x30,
          let tbs = derElement(in: bytes, at: certificate.bodyStart), tbs.tag == 0x30 else { return nil }
    var offset = tbs.bodyStart
    // After the optional [0] version: serial, signature algorithm, issuer and validity are skipped,
    // then the subject, and the key info follows.
    var skip = 4
    if let first = derElement(in: bytes, at: offset), first.tag == 0xA0 { offset = first.end }
    while skip > 0 {
      guard let element = derElement(in: bytes, at: offset), element.end <= tbs.end else { return nil }
      offset = element.end
      skip -= 1
    }
    guard let subject = derElement(in: bytes, at: offset), subject.end <= tbs.end,
          let spki = derElement(in: bytes, at: subject.end), spki.tag == 0x30, spki.end <= tbs.end else { return nil }
    return Data(bytes[spki.start..<spki.end])
  }

  private struct DERElement {
    let tag: UInt8
    let start: Int
    let bodyStart: Int
    let end: Int
  }

  /// Reads one DER element header at `offset`; `nil` when it is truncated or uses an unsupported length form.
  private static func derElement(in bytes: [UInt8], at offset: Int) -> DERElement? {
    guard offset >= 0, offset + 2 <= bytes.count else { return nil }
    let tag = bytes[offset]
    let first = bytes[offset + 1]
    var length = Int(first)
    var bodyStart = offset + 2
    if first & 0x80 != 0 {
      let count = Int(first & 0x7F)
      guard count >= 1, count <= 4, bodyStart + count <= bytes.count else { return nil }
      length = 0
      for index in 0..<count { length = (length << 8) | Int(bytes[bodyStart + index]) }
      bodyStart += count
    }
    guard length >= 0, bodyStart + length <= bytes.count else { return nil }
    return DERElement(tag: tag, start: offset, bodyStart: bodyStart, end: bodyStart + length)
  }
}
