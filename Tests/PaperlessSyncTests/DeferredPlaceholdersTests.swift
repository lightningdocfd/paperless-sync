// SPDX-License-Identifier: GPL-3.0-only
import CoreServices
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

    func testEntriesUnderADeletedFolderArePruned() throws {
        let store = DeferredPlaceholders(fileURL: nil, capacity: 1)
        store.add(dir.appendingPathComponent("removed-folder/old.pdf").path)
        let live = dir.appendingPathComponent("live.pdf")
        try Data("x".utf8).write(to: live)
        store.add(live.path)
        XCTAssertTrue(store.contains(live.path), "A deleted folder's entries must not fill the set")
    }

    func testFailedSaveIsReported() {
        let store = DeferredPlaceholders(fileURL: dir.appendingPathComponent("nope/state.json"))
        store.add("/a/one.pdf")
        XCTAssertFalse(store.save())
    }

    func testUnmountedVolumeEntriesSurvivePruning() throws {
        let store = DeferredPlaceholders(fileURL: nil, capacity: 1)
        let offline = "/Volumes/NoSuchDisk-\(UUID().uuidString)/scan.pdf"
        store.add(offline)
        let live = dir.appendingPathComponent("live.pdf")
        try Data("x".utf8).write(to: live)
        store.add(live.path)
        XCTAssertTrue(store.contains(offline), "An entry on an unreachable volume must not be pruned")
    }

    func testMetadataEventOnlyCountsForRememberedPlaceholders() {
        let store = DeferredPlaceholders(fileURL: nil)
        store.add("/a/one.pdf")
        let meta = FSEventStreamEventFlags(kFSEventStreamEventFlagItemInodeMetaMod)
        XCTAssertTrue(FileMonitor.isPlaceholderMetadataChange(flags: meta, path: "/a/one.pdf", deferred: store))
        XCTAssertFalse(FileMonitor.isPlaceholderMetadataChange(flags: meta, path: "/a/other.pdf", deferred: store))
        let data = FSEventStreamEventFlags(kFSEventStreamEventFlagItemModified)
        XCTAssertFalse(FileMonitor.isPlaceholderMetadataChange(flags: data, path: "/a/one.pdf", deferred: store))
    }

    func testGateClassificationDoesNotForgetTheDeferral() {
        let store = DeferredPlaceholders(fileURL: nil)
        store.add("/a/one.pdf")
        let gate = CloudPlaceholderGate(isDataless: { _ in false }, deferred: store)
        XCTAssertEqual(gate.observe("/a/one.pdf").state, .formerPlaceholder)
        XCTAssertEqual(gate.observe("/a/one.pdf").state, .formerPlaceholder, "Asking twice must not consume it")
        gate.accountedFor("/a/one.pdf", gate.observe("/a/one.pdf"))
        XCTAssertEqual(gate.observe("/a/one.pdf").state, .local)
    }

    /// A file queued from an older observation must not erase a deferral recorded after it.
    func testAnOlderObservationDoesNotEraseANewerDeferral() {
        let store = DeferredPlaceholders(fileURL: nil)
        store.add("/a/one.pdf")
        let gate = CloudPlaceholderGate(isDataless: { _ in false }, deferred: store)
        let observed = gate.observe("/a/one.pdf")
        store.add("/a/one.pdf")
        gate.accountedFor("/a/one.pdf", observed)
        XCTAssertTrue(store.contains("/a/one.pdf"), "The newer deferral must survive")
        gate.accountedFor("/a/one.pdf", gate.observe("/a/one.pdf"))
        XCTAssertFalse(store.contains("/a/one.pdf"), "A current observation clears it")
    }

    /// A deferral recorded while a file is being examined must not be cleared by that examination.
    func testADeferralRecordedDuringTheCheckSurvives() {
        let store = DeferredPlaceholders(fileURL: nil)
        store.add("/a/one.pdf")
        let racing = CloudPlaceholderGate(isDataless: { path in store.add(path); return false }, deferred: store)
        let observed = racing.observe("/a/one.pdf")
        racing.accountedFor("/a/one.pdf", observed)
        XCTAssertTrue(store.contains("/a/one.pdf"), "The deferral added mid-check is newer than the observation")
    }

    func testEntriesInAnUnreadableFolderSurvivePruning() throws {
        let folder = dir.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let inside = folder.appendingPathComponent("held.pdf")
        try Data("x".utf8).write(to: inside)
        let store = DeferredPlaceholders(fileURL: nil, capacity: 1)
        store.add(inside.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        let other = dir.appendingPathComponent("other.pdf")
        try Data("x".utf8).write(to: other)
        store.add(other.path)
        XCTAssertTrue(store.contains(inside.path), "A path that cannot be examined is not a deleted path")
    }

    func testEntriesUnderAParentThatBecameAFileArePruned() throws {
        let parent = dir.appendingPathComponent("was-a-folder")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let store = DeferredPlaceholders(fileURL: nil, capacity: 1)
        store.add(parent.appendingPathComponent("held.pdf").path)
        try FileManager.default.removeItem(at: parent)
        try Data("x".utf8).write(to: parent)
        let other = dir.appendingPathComponent("other.pdf")
        try Data("x".utf8).write(to: other)
        store.add(other.path)
        XCTAssertTrue(store.contains(other.path), "An entry whose parent is now a file cannot exist and must free its slot")
    }
}
