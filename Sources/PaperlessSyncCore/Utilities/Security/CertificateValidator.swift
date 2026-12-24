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
}
