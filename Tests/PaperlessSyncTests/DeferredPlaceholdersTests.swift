// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
import XCTest

final class DeferredPlaceholdersTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("deferred-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    func testSurvivesARelaunch() {
        let url = dir.appendingPathComponent("state.json")
        let first = DeferredPlaceholders(fileURL: url)
        first.add("/a/one.pdf")
        first.add("/a/two.pdf")
        first.remove("/a/two.pdf")
        first.save()
        let second = DeferredPlaceholders(fileURL: url)
        XCTAssertTrue(second.contains("/a/one.pdf"))
        XCTAssertFalse(second.contains("/a/two.pdf"))
    }

    func testFailedSaveIsRetriedOnTheNextSave() throws {
        let missingDir = dir.appendingPathComponent("later", isDirectory: true)
        let url = missingDir.appendingPathComponent("state.json")
        let store = DeferredPlaceholders(fileURL: url)
        store.add("/a/one.pdf")
        store.save()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "The first write cannot succeed")
        try FileManager.default.createDirectory(at: missingDir, withIntermediateDirectories: true)
        store.save()
        XCTAssertTrue(DeferredPlaceholders(fileURL: url).contains("/a/one.pdf"), "A failed save must stay pending")
    }

    func testFullSetReclaimsRoomFromDeletedFiles() throws {
        let store = DeferredPlaceholders(fileURL: nil, capacity: 2)
        let kept = dir.appendingPathComponent("kept.pdf")
        try Data("x".utf8).write(to: kept)
        store.add(kept.path)
        store.add(dir.appendingPathComponent("gone.pdf").path)
        let fresh = dir.appendingPathComponent("fresh.pdf")
        store.add(fresh.path)
        XCTAssertTrue(store.contains(fresh.path), "A deleted file's entry must not block a new one")
        XCTAssertTrue(store.contains(kept.path))
    }

    func testFullSetOfLiveFilesRefusesNewEntries() throws {
        let store = DeferredPlaceholders(fileURL: nil, capacity: 1)
        let one = dir.appendingPathComponent("one.pdf")
        try Data("x".utf8).write(to: one)
        store.add(one.path)
        store.add(dir.appendingPathComponent("two.pdf").path)
        XCTAssertTrue(store.contains(one.path))
        XCTAssertFalse(store.contains(dir.appendingPathComponent("two.pdf").path))
    }
}
