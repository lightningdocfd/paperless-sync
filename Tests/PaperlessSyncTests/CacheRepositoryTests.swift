// SPDX-License-Identifier: GPL-3.0-only
import XCTest

@testable import PaperlessSyncCore

/// Lock-guarded accumulator for values produced by concurrently-executing closures.
private final class ConcurrentResults<Element>: @unchecked Sendable {
  private let lock = NSLock()
  private var storage: [Element] = []

  func append(_ element: Element) {
    lock.lock()
    storage.append(element)
    lock.unlock()
  }

  var values: [Element] {
    lock.lock()
    defer { lock.unlock() }
    return storage
  }
}

final class CacheRepositoryTests: XCTestCase {

  var dbManager: DatabaseManager!
  var cacheRepo: CacheRepository!

  override func setUpWithError() throws {
    // Use in-memory database for fast, isolated tests
    dbManager = DatabaseManager(path: ":memory:")
    try dbManager.open()
    cacheRepo = CacheRepository(dbManager: dbManager)
  }

  override func tearDownWithError() throws {
    dbManager.close()
    dbManager = nil
    cacheRepo = nil
  }

  // MARK: - Remote Manifest Tests

  func testIsChecksumRemote() throws {
    let checksums = [
      "checksum-1": 100,
      "checksum-2": 200
    ]

    try cacheRepo.replaceRemoteManifest(checksums: checksums)

    XCTAssertTrue(cacheRepo.isChecksumRemote("checksum-1"))
    XCTAssertTrue(cacheRepo.isChecksumRemote("checksum-2"))
    XCTAssertFalse(cacheRepo.isChecksumRemote("nonexistent-checksum"))
  }

  func testIsChecksumRemoteBeforeInsert() {
    XCTAssertFalse(
      cacheRepo.isChecksumRemote("any-checksum"), "Should return false when manifest is empty")
  }

  func testRemoteManifestEmptyChecksums() throws {
    let emptyChecksums: [String: Int] = [:]
    try cacheRepo.replaceRemoteManifest(checksums: emptyChecksums)

    // Should not crash and no checksums should be found
    XCTAssertFalse(cacheRepo.isChecksumRemote("any-checksum"))
  }

  // MARK: - Concurrency Tests

  func testConcurrentRemoteManifestAccess() throws {
    var checksums: [String: Int] = [:]
    for index in 0..<100 {
      checksums["checksum-\(index)"] = index
    }

    try cacheRepo.replaceRemoteManifest(checksums: checksums)

    let group = DispatchGroup()
    let queue = DispatchQueue.global()

    let results = ConcurrentResults<Bool>()
    let repo = try XCTUnwrap(cacheRepo)

    for index in 0..<10 {
      group.enter()
      queue.async {
        let result = repo.isChecksumRemote("checksum-\(index % 100)")
        results.append(result)
        group.leave()
      }
    }

    let timeout = DispatchTime.now() + .seconds(5)
    if group.wait(timeout: timeout) == .timedOut {
      XCTFail("Concurrent access timed out")
    }

    let collected = results.values
    XCTAssertEqual(collected.count, 10, "All concurrent reads should complete")
    XCTAssertTrue(collected.allSatisfy { $0 }, "All checksums should be found")
  }

  // MARK: - Database Persistence Simulation

  func testRemoteManifestPersistence() throws {
    let checksums = [
      "persistent-1": 1,
      "persistent-2": 2
    ]

    try cacheRepo.replaceRemoteManifest(checksums: checksums)
    XCTAssertTrue(cacheRepo.isChecksumRemote("persistent-1"))

    // Simulate app restart by querying again from same database context
    let retrieved = cacheRepo.isChecksumRemote("persistent-1")
    XCTAssertTrue(retrieved, "Data should persist in same database session")
  }

  // MARK: - Large Data Sets

  func testLargeRemoteManifestReplace() throws {
    let largeChecksums = (0..<1000).reduce(into: [String: Int]()) { dict, index in
      dict["checksum-\(String(format: "%05d", index))"] = index
    }

    try cacheRepo.replaceRemoteManifest(checksums: largeChecksums)

    // Verify a few spot-checks
    XCTAssertTrue(cacheRepo.isChecksumRemote("checksum-00000"))
    XCTAssertTrue(cacheRepo.isChecksumRemote("checksum-00500"))
    XCTAssertTrue(cacheRepo.isChecksumRemote("checksum-00999"))
    XCTAssertFalse(cacheRepo.isChecksumRemote("checksum-01000"))
  }
}
