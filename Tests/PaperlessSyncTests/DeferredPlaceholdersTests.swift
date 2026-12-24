// SPDX-License-Identifier: GPL-3.0-only
import CoreServices
import Foundation
@testable import PaperlessSyncCore
import Synchronization
import XCTest

final class DeferredPlaceholdersTests: XCTestCase {
    fileprivate var dir: URL!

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

    func testCrowdedSetDropsTheEntriesOfDeletedFiles() throws {
        let store = DeferredPlaceholders(fileURL: nil, pruneThreshold: 2)
        let kept = dir.appendingPathComponent("kept.pdf")
        try Data("x".utf8).write(to: kept)
        let gone = dir.appendingPathComponent("gone.pdf")
        store.add(kept.path)
        store.add(gone.path)
        store.add(dir.appendingPathComponent("fresh.pdf").path)
        XCTAssertFalse(store.contains(gone.path), "A deleted file's entry is cleaned out")
        XCTAssertTrue(store.contains(kept.path))
    }

    /// The threshold only triggers cleanup; a placeholder is never turned away.
    func testNoPlaceholderIsRefusedPastTheThreshold() throws {
        let store = DeferredPlaceholders(fileURL: nil, pruneThreshold: 1)
        let files = ["one.pdf", "two.pdf", "three.pdf"].map { dir.appendingPathComponent($0) }
        for file in files {
            try Data("x".utf8).write(to: file)
            store.add(file.path)
        }
        XCTAssertTrue(files.allSatisfy { store.contains($0.path) })
    }

    func testEntriesUnderADeletedFolderArePruned() throws {
        let store = DeferredPlaceholders(fileURL: nil, pruneThreshold: 1)
        let old = dir.appendingPathComponent("removed-folder/old.pdf").path
        store.add(old)
        store.add(dir.appendingPathComponent("live.pdf").path)
        XCTAssertFalse(store.contains(old))
    }

    func testSavingAppendsInsteadOfRewriting() throws {
        let url = dir.appendingPathComponent("journal.jsonl")
        let store = DeferredPlaceholders(fileURL: url)
        store.add("/a/one.pdf")
        XCTAssertTrue(store.save())
        let first = try Data(contentsOf: url)
        store.add("/a/two.pdf")
        store.remove("/a/one.pdf")
        XCTAssertTrue(store.save())
        let second = try Data(contentsOf: url)
        XCTAssertTrue(second.starts(with: first), "Earlier bytes are left in place")
        XCTAssertGreaterThan(second.count, first.count)
        let reloaded = DeferredPlaceholders(fileURL: url)
        XCTAssertTrue(reloaded.contains("/a/two.pdf"))
        XCTAssertFalse(reloaded.contains("/a/one.pdf"))
    }

    func testAMostlyStaleJournalIsCompacted() throws {
        let url = dir.appendingPathComponent("journal.jsonl")
        let store = DeferredPlaceholders(fileURL: url)
        store.add("/a/kept.pdf")
        for _ in 0..<600 {
            store.add("/a/one.pdf")
            store.save()
            store.remove("/a/one.pdf")
            store.save()
        }
        // Without compaction the 1,200 saved changes would all still be in the file.
        XCTAssertLessThan(try String(contentsOf: url, encoding: .utf8).split(separator: "\n").count, 1_010)
        let reloaded = DeferredPlaceholders(fileURL: url)
        XCTAssertTrue(reloaded.contains("/a/kept.pdf"))
        XCTAssertFalse(reloaded.contains("/a/one.pdf"))
    }

    /// A write cut off mid-line must not corrupt what is appended after it.
    func testACutOffLineIsRepairedByTheNextSave() throws {
        let url = dir.appendingPathComponent("journal.jsonl")
        let store = DeferredPlaceholders(fileURL: url)
        store.add("/a/one.pdf")
        store.save()
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"path\":\"/a/tor".utf8))
        try handle.close()

        let reopened = DeferredPlaceholders(fileURL: url)
        reopened.add("/a/two.pdf")
        XCTAssertTrue(reopened.save())
        let final = DeferredPlaceholders(fileURL: url)
        XCTAssertTrue(final.contains("/a/one.pdf"))
        XCTAssertTrue(final.contains("/a/two.pdf"))
    }

    func testAListSavedAsAJSONArrayIsReadAndRewritten() throws {
        let url = dir.appendingPathComponent("list.json")
        try JSONEncoder().encode(["/a/one.pdf"]).write(to: url)
        let store = DeferredPlaceholders(fileURL: url)
        XCTAssertTrue(store.contains("/a/one.pdf"))
        store.add("/a/two.pdf")
        XCTAssertTrue(store.save())
        let reloaded = DeferredPlaceholders(fileURL: url)
        XCTAssertTrue(reloaded.contains("/a/one.pdf"))
        XCTAssertTrue(reloaded.contains("/a/two.pdf"))
    }

    /// A folder that could not be examined is visited but never entered.
    func testAnUnexaminedFolderDoesNotInheritItsSiblingsArrival() {
        let recent = Date()
        var folders = FolderArrivals()
        folders.visit(level: 1)
        folders.enter(level: 1, added: recent)
        XCTAssertEqual(folders.arrival(above: 2), recent)
        folders.visit(level: 1)
        XCTAssertEqual(folders.arrival(above: 2), .distantPast)
    }

    func testAGapLeftByAnUnexaminedFolderKeepsLevelsAligned() {
        var folders = FolderArrivals()
        folders.visit(level: 1)
        folders.visit(level: 2)
        folders.enter(level: 2, added: Date())
        folders.visit(level: 2)
        XCTAssertEqual(folders.arrival(above: 3), .distantPast, "A sibling must not inherit the arrival")
    }

    func testChangesToOnePathAreAppendedAsItsFinalState() throws {
        let url = dir.appendingPathComponent("journal.jsonl")
        let store = DeferredPlaceholders(fileURL: url)
        store.add("/a/one.pdf")
        store.save()
        store.remove("/a/one.pdf")
        store.add("/a/one.pdf")
        store.save()
        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, 2)
        XCTAssertFalse(lines.contains { $0.contains("false") }, "No removal is left to outlive a cut-off addition")
    }

    func testAnUnreadableListIsKeptUntilItCanBeRead() throws {
        let url = dir.appendingPathComponent("list.json")
        try JSONEncoder().encode(["/a/one.pdf"]).write(to: url)
        let original = try Data(contentsOf: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o200], ofItemAtPath: url.path)
        let store = DeferredPlaceholders(fileURL: url)
        store.add("/a/two.pdf")
        XCTAssertFalse(store.save(), "Nothing is written over an unread list")

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertTrue(store.contains("/a/one.pdf"), "The entries are read once the file allows it")
        XCTAssertEqual(store.lateReadCount, 1, "A running scan is told entries arrived")
        XCTAssertTrue(store.save())
        let reloaded = DeferredPlaceholders(fileURL: url)
        XCTAssertTrue(reloaded.contains("/a/one.pdf"))
        XCTAssertTrue(reloaded.contains("/a/two.pdf"))
    }

    func testARemovalMadeWhileUnreadableStays() throws {
        let url = dir.appendingPathComponent("list.json")
        try JSONEncoder().encode(["/a/one.pdf"]).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o200], ofItemAtPath: url.path)
        let store = DeferredPlaceholders(fileURL: url)
        store.add("/a/one.pdf")
        store.remove("/a/one.pdf")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        XCTAssertFalse(store.contains("/a/one.pdf"))
    }

    func testAListInAnInaccessibleFolderIsNotTreatedAsMissing() throws {
        let folder = dir.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("list.json")
        try JSONEncoder().encode(["/a/one.pdf"]).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        let store = DeferredPlaceholders(fileURL: url)
        store.add("/a/two.pdf")
        XCTAssertFalse(store.save())
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        XCTAssertTrue(store.save())
        XCTAssertTrue(DeferredPlaceholders(fileURL: url).contains("/a/one.pdf"))
    }

    func testFailedSaveIsReported() {
        let store = DeferredPlaceholders(fileURL: dir.appendingPathComponent("nope/state.json"))
        store.add("/a/one.pdf")
        XCTAssertFalse(store.save())
    }

    func testUnmountedVolumeEntriesSurvivePruning() throws {
        let store = DeferredPlaceholders(fileURL: nil, pruneThreshold: 1)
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

    func testPruningKeepsAPathDeferredAgainDuringTheCheck() {
        let box = Mutex<DeferredPlaceholders?>(nil)
        let store = DeferredPlaceholders(fileURL: nil, pruneThreshold: 1, isGone: { path in
            box.withLock { $0 }?.add(path)
            return true
        })
        store.add("/a/one.pdf")
        box.withLock { $0 = store }
        store.add("/a/two.pdf")
        XCTAssertTrue(store.contains("/a/one.pdf"), "The newer deferral survives the prune")
    }

    func testEntriesInAnUnreadableFolderSurvivePruning() throws {
        let folder = dir.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let inside = folder.appendingPathComponent("held.pdf")
        try Data("x".utf8).write(to: inside)
        let store = DeferredPlaceholders(fileURL: nil, pruneThreshold: 1)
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
        let store = DeferredPlaceholders(fileURL: nil, pruneThreshold: 1)
        let held = parent.appendingPathComponent("held.pdf").path
        store.add(held)
        try FileManager.default.removeItem(at: parent)
        try Data("x".utf8).write(to: parent)
        let other = dir.appendingPathComponent("other.pdf")
        try Data("x".utf8).write(to: other)
        store.add(other.path)
        XCTAssertFalse(store.contains(held), "An entry whose parent is now a file cannot exist")
    }
}

extension DeferredPlaceholdersTests {
    func testAListThatStaysUnreadableIsSetAside() throws {
        let url = dir.appendingPathComponent("list.json")
        try JSONEncoder().encode(["/a/one.pdf"]).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        let patient = DeferredPlaceholders(fileURL: url)
        for _ in 0..<5 { XCTAssertFalse(patient.save(), "Repeated saves alone never set it aside") }
        XCTAssertEqual(try asideFiles(), 0)

        let store = DeferredPlaceholders(fileURL: url, setAsideAfter: 0)
        store.add("/a/two.pdf")
        XCTAssertTrue(store.save())
        XCTAssertEqual(try asideFiles(), 1)
        XCTAssertTrue(DeferredPlaceholders(fileURL: url).contains("/a/two.pdf"))

        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        XCTAssertTrue(DeferredPlaceholders(fileURL: url, setAsideAfter: 0).save())
        XCTAssertEqual(try asideFiles(), 2, "An earlier set-aside list is kept")
    }

    private func asideFiles() throws -> Int {
        try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.contains(".unreadable-") }.count
    }

    /// The queued file of an ordinary observation must not be remembered again by a late read.
    func testAFileQueuedWhileTheListIsUnreadableIsNotRemembered() throws {
        let url = dir.appendingPathComponent("list.json")
        try JSONEncoder().encode(["/a/one.pdf"]).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o200], ofItemAtPath: url.path)
        let store = DeferredPlaceholders(fileURL: url)
        let gate = CloudPlaceholderGate(isDataless: { _ in false }, deferred: store)
        gate.accountedFor("/a/one.pdf", gate.observe("/a/one.pdf"))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        XCTAssertFalse(store.contains("/a/one.pdf"))
    }
}
