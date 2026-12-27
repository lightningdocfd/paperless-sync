// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing
import XCTest

@testable import PaperlessSyncCore
@testable import PaperlessSyncShared

struct ExclusionDoubleStarTests {
    private static func excluded(_ pattern: String, _ path: String) -> Bool {
        let rule = CustomExclusionRule(kind: .filenamePattern, value: pattern)
        let evaluator = ExclusionEvaluator(
            rules: ExclusionRules(categories: [], customRules: [rule]), watchRoots: ["/Users/Test_User/Scans"])
        return evaluator.reason(forPath: path) != nil
    }

    @Test(arguments: [
        ("invoices/**/*.pdf", "/Users/Test_User/Scans/invoices/a.pdf", true),
        ("invoices/**/*.pdf", "/Users/Test_User/Scans/invoices/2024/a.pdf", true),
        ("invoices/**/*.pdf", "/Users/Test_User/Scans/other/a.pdf", false),
        ("**/x.pdf", "/Users/Test_User/Scans/x.pdf", true),
        ("**/x.pdf", "/Users/Test_User/Scans/a/b/x.pdf", true),
        ("**/x.pdf", "/Users/Test_User/Scans/y.pdf", false),
        ("a/**/b/**/c.pdf", "/Users/Test_User/Scans/a/b/c.pdf", true),
        ("a/**/b/**/c.pdf", "/Users/Test_User/Scans/a/b/z/c.pdf", true),
        ("a/**/b/**/c.pdf", "/Users/Test_User/Scans/a/x/b/c.pdf", true),
        ("Invoices/**/*.PDF", "/Users/Test_User/Scans/invoices/a.pdf", true)
    ])
    func doubleStarMatchesZeroOrMoreDirectories(pattern: String, path: String, expected: Bool) {
        #expect(Self.excluded(pattern, path) == expected)
    }
}

struct NotificationBatcherGenerationTests {
    @Test func staleDebounceTaskDoesNotFlushNewerBatch() async {
        let batcher = NotificationBatcher(debounce: .seconds(30), cap: .seconds(60))
        let manager = NotificationManager()
        await batcher.enqueueSuccess(filename: "a.pdf", manager: manager)
        await batcher.flushSuccesses(manager: manager, ifGeneration: 0)
        #expect(await batcher.deliveries.isEmpty)
        await batcher.enqueueDuplicate(filename: "a.pdf", manager: manager)
        await batcher.flushDuplicates(manager: manager, ifGeneration: 0)
        await batcher.enqueueFailure(filename: "f1", error: "e", manager: manager)
        await batcher.enqueueFailure(filename: "f2", error: "e", manager: manager)
        await batcher.flushFailures(manager: manager, ifGeneration: 0)
        #expect(await batcher.deliveries.map(\.kind) == ["failure-immediate"])
        await batcher.flushAll(manager: manager)
    }

    @Test func recordedDeliveriesAreCapped() async {
        let batcher = NotificationBatcher(debounce: .seconds(30), cap: .seconds(60))
        let manager = NotificationManager()
        for index in 0..<150 {
            await batcher.enqueueDuplicate(filename: "f\(index)", manager: manager)
            await batcher.flushAll(manager: manager)
        }
        #expect(await batcher.deliveries.count == 100)
    }
}

struct DedupGateTests {
    @Test func skipDuplicatesOffDisablesBothDedupLayers() {
        typealias Provider = DefaultSyncRuntimeConfigProvider
        #expect(Provider.effectiveHashDedup(skipDuplicates: false, enableHashDedup: true) == false)
        #expect(Provider.effectiveServerSideDedup(skipDuplicates: false, enableServerSideDedup: true) == false)
        #expect(Provider.effectiveHashDedup(skipDuplicates: true, enableHashDedup: true))
        #expect(Provider.effectiveServerSideDedup(skipDuplicates: true, enableServerSideDedup: true))
        #expect(Provider.effectiveHashDedup(skipDuplicates: true, enableHashDedup: false) == false)
    }
}

struct HistoryDeletableTests {
    private static func item(_ id: Int64, _ status: QueueStatus) -> QueueItem {
        QueueItem(
            id: id, filePath: "/a/\(id).pdf", status: status, retries: 0, lastError: nil, nextRetryAt: nil,
            createdAt: 0, updatedAt: 0, fileSize: 1, skippedReason: nil, fileHash: nil)
    }

    @Test func inFlightRowsAreNotDeletable() {
        let items = [Self.item(1, .done), Self.item(2, .processing), Self.item(3, .awaitingConfirmation), Self.item(4, .failed)]
        let ids = HistoryView.deletableIDs(in: items, selected: [1, 2, 3, 4])
        #expect(Set(ids) == [1, 4])
    }
}

struct WindowReuseTests {
    @Test func miniaturizedWindowIsReusedAndClosedOneIsNot() {
        #expect(WindowCoordinator.shouldReuse(isVisible: false, isMiniaturized: true))
        #expect(WindowCoordinator.shouldReuse(isVisible: true, isMiniaturized: false))
        #expect(!WindowCoordinator.shouldReuse(isVisible: false, isMiniaturized: false))
    }
}

struct DebounceFormatterTests {
    @MainActor @Test func fractionalDebounceRoundTrips() throws {
        // A copy with a fixed locale: the app follows the user's decimal separator.
        let formatter = try #require(AdvancedSettingsView.debounceFormatter.copy() as? NumberFormatter)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        #expect(formatter.string(from: 0.5) == "0.5")
        #expect(formatter.string(from: 1.5) == "1.5")
        #expect(formatter.number(from: "0.5")?.doubleValue == 0.5)
    }
}

@MainActor
final class PermissionRekeyTests: XCTestCase {
    func testMovedFolderIsRekeyedUnderResolvedPath() throws {
        let key = "watchFolderBookmarks.rekeyTest"
        let defaults = SettingsStore.defaults
        defaults.removeObject(forKey: key)
        defer { defaults.removeObject(forKey: key) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rekey-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let data: Data
        do {
            data = try dir.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        } catch {
            throw XCTSkip("security-scoped bookmarks unavailable in this process: \(error)")
        }
        let oldPath = "/old/location/Scans"
        defaults.set([oldPath: data], forKey: key)

        let manager = PermissionManager(defaults: defaults, bookmarksKey: key)
        let resolved = try XCTUnwrap(manager.accessibleFolders.first)
        let stored = defaults.dictionary(forKey: key) as? [String: Data] ?? [:]
        XCTAssertNotNil(stored[resolved.path])
        XCTAssertNil(stored[oldPath])

        manager.removeBookmark(for: resolved.path)
        XCTAssertTrue(manager.accessibleFolders.isEmpty)
        XCTAssertTrue((defaults.dictionary(forKey: key) as? [String: Data] ?? [:]).isEmpty)
    }
}
