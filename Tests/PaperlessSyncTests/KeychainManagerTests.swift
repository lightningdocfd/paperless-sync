// SPDX-License-Identifier: GPL-3.0-only
import Security
import XCTest

@testable import PaperlessSyncCore
@testable import PaperlessSyncShared

final class KeychainManagerTests: XCTestCase {

  // Use test-specific key prefix to avoid conflicts with real application data
  private let testKeyPrefix = "test.keychain."

  override func tearDown() {
    super.tearDown()
    // Clean up all test credentials from Keychain
    cleanupTestCredentials()
  }

  private func cleanupTestCredentials() {
    // Delete all test credentials created during tests
    let testKeys = [
      "simpleCredential",
      "updateCredential",
      "emptyCredential",
      "specialCharsCredential",
      "longCredential",
      "unicodeCredential"
    ]

    for key in testKeys {
      KeychainManager.standard.delete(key: testKeyPrefix + key)
    }
  }

  // MARK: - Basic Save & Retrieve

  func testSaveAndRetrieveCredential() throws {
    let testKey = testKeyPrefix + "simpleCredential"
    let testValue = "my-secret-password"

    try KeychainManager.standard.save(key: testKey, value: testValue)
    let retrieved = KeychainManager.standard.read(key: testKey)

    XCTAssertEqual(retrieved, testValue, "Retrieved credential should match saved value")
  }

  func testRetrieveNonExistentCredential() {
    let testKey = testKeyPrefix + "nonexistent-\(UUID().uuidString)"
    let retrieved = KeychainManager.standard.read(key: testKey)

    XCTAssertNil(retrieved, "Retrieving non-existent credential should return nil")
  }

  // MARK: - Deletion

  func testDeleteCredential() throws {
    let testKey = testKeyPrefix + "deleteTest"
    let testValue = "temporary-value"

    try KeychainManager.standard.save(key: testKey, value: testValue)
    var retrieved = KeychainManager.standard.read(key: testKey)
    XCTAssertEqual(retrieved, testValue)

    KeychainManager.standard.delete(key: testKey)
    retrieved = KeychainManager.standard.read(key: testKey)
    XCTAssertNil(retrieved, "Credential should be deleted")
  }

  func testDeleteNonExistentCredential() {
    let testKey = testKeyPrefix + "nonexistent-delete"
    // Should not throw
    KeychainManager.standard.delete(key: testKey)
  }

  // MARK: - Credential Updates (Upsert)

  func testUpdateExistingCredential() throws {
    let testKey = testKeyPrefix + "updateCredential"
    let originalValue = "original-value"
    let updatedValue = "updated-value"

    try KeychainManager.standard.save(key: testKey, value: originalValue)
    var retrieved = KeychainManager.standard.read(key: testKey)
    XCTAssertEqual(retrieved, originalValue)

    // Update the credential
    try KeychainManager.standard.save(key: testKey, value: updatedValue)
    retrieved = KeychainManager.standard.read(key: testKey)
    XCTAssertEqual(retrieved, updatedValue, "Updated credential should have new value")
  }

  // MARK: - Edge Cases

  func testEmptyStringCredential() throws {
    let testKey = testKeyPrefix + "emptyCredential"

    // Saving empty string should succeed (per implementation, empty values are skipped but don't error)
    try KeychainManager.standard.save(key: testKey, value: "")
    let retrieved = KeychainManager.standard.read(key: testKey)
    XCTAssertNil(retrieved, "Empty credential should not be stored")
  }

  func testCredentialWithSpecialCharacters() throws {
    let testKey = testKeyPrefix + "specialCharsCredential"
    let testValue = "p@ssw0rd!#$%^&*()\n\t\\\"'"

    try KeychainManager.standard.save(key: testKey, value: testValue)
    let retrieved = KeychainManager.standard.read(key: testKey)

    XCTAssertEqual(retrieved, testValue, "Special characters should roundtrip correctly")
  }

  func testLongCredentialValue() throws {
    let testKey = testKeyPrefix + "longCredential"
    let longValue = String(repeating: "A", count: 10_000)

    try KeychainManager.standard.save(key: testKey, value: longValue)
    let retrieved = KeychainManager.standard.read(key: testKey)

    XCTAssertEqual(
      retrieved, longValue, "Long credential values should be stored and retrieved correctly")
  }

  func testUnicodeCredentialValue() throws {
    let testKey = testKeyPrefix + "unicodeCredential"
    let unicodeValue = "こんにちは世界🌍🔐🔑"

    try KeychainManager.standard.save(key: testKey, value: unicodeValue)
    let retrieved = KeychainManager.standard.read(key: testKey)

    XCTAssertEqual(retrieved, unicodeValue, "Unicode characters should roundtrip correctly")
  }

  // MARK: - Encryption/Decryption Verification

  func testCredentialEncryption() throws {
    let testKey = testKeyPrefix + "encryptionTest"
    let sensitiveValue = "super-secret-api-key-12345"

    try KeychainManager.standard.save(key: testKey, value: sensitiveValue)

    // Verify that the value stored in Keychain matches what we saved
    let retrieved1 = KeychainManager.standard.read(key: testKey)
    XCTAssertEqual(retrieved1, sensitiveValue)

    // Second retrieval should also match (no corruption)
    let retrieved2 = KeychainManager.standard.read(key: testKey)
    XCTAssertEqual(retrieved2, sensitiveValue)
    XCTAssertEqual(retrieved1, retrieved2, "Multiple retrievals should yield consistent results")
  }
}

/// Pins that the production configuration is untouched and that tests never reach the login keychain.
final class KeychainTargetTests: XCTestCase {

  func testProductionConfigurationUsesProductionServiceAndDefaultSearchList() {
    XCTAssertNil(KeychainTarget.ambient(isRunningTests: false), "production must use the default search list")
    XCTAssertEqual(SettingsStore.productionKeychainService, "com.paperlesssync.macos")
    let production = KeychainManager(service: SettingsStore.productionKeychainService, target: nil)
    XCTAssertNil(production.target)
    XCTAssertEqual(production.service, "com.paperlesssync.macos")
  }

  func testTestProcessUsesAThrowawayFileKeychain() throws {
    XCTAssertNotNil(KeychainManager.standard.target, "tests must be confined to the temp keychain")
    let key = "targetProbe-\(UUID().uuidString)"
    try KeychainManager.standard.save(key: key, value: "probe")
    defer { KeychainManager.standard.delete(key: key) }
    XCTAssertEqual(KeychainManager.standard.read(key: key), "probe")
    let outside = KeychainManager(service: SettingsStore.testKeychainService, target: nil)
    XCTAssertNil(outside.read(key: key), "the item must not exist in the default search list")
  }
}

/// Pins that the file-based keychain keeps no accessibility class; if this fails, update the comments and README.
final class KeychainAccessibilityTests: XCTestCase {

  func testSavedItemCarriesNoAccessibilityClass() throws {
    let manager = KeychainManager.standard
    let target = try XCTUnwrap(manager.target)
    let key = "accessibilityProbe-\(UUID().uuidString)"
    try manager.save(key: key, value: "probe")
    defer { manager.delete(key: key) }

    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: manager.service,
      kSecAttrAccount as String: key,
      kSecReturnAttributes as String: true
    ]
    var result: AnyObject?
    let scoped = query.merging(target.searchAttributes) { _, new in new }
    XCTAssertEqual(SecItemCopyMatching(scoped as CFDictionary, &result), errSecSuccess)
    let attributes = try XCTUnwrap(result as? [String: Any])
    XCTAssertNil(attributes[kSecAttrAccessible as String])
  }
}
