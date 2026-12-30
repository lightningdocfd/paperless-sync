// SPDX-License-Identifier: GPL-3.0-only
@testable import PaperlessSyncCore
@testable import PaperlessSyncShared
import XCTest

/// Tests for PermissionManager bookmark management.
/// Note: Security-scoped bookmarks (.withSecurityScope) require an App Sandbox entitlement
/// and cannot be created or resolved in plain unit-test processes. Tests here exercise the
/// in-memory / UserDefaults-backed logic that is reachable without an actual sandbox grant.
@MainActor
final class PermissionManagerTests: XCTestCase {

    private var sut: PermissionManager!
    private var testDefaultsKey: String!

    override func setUp() async throws {
        // Each test gets its own PermissionManager so UserDefaults state is isolated
        // by clearing the key before initialization.
        testDefaultsKey = "watchFolderBookmarks"
        SettingsStore.defaults.removeObject(forKey: testDefaultsKey)
        sut = PermissionManager()
    }

    override func tearDown() async throws {
        SettingsStore.defaults.removeObject(forKey: testDefaultsKey)
        sut = nil
    }

    // MARK: - Initial state

    func testInit_accessibleFoldersIsEmpty_whenNoBookmarksSaved() {
        XCTAssertTrue(sut.accessibleFolders.isEmpty, "Fresh manager should start with no accessible folders")
    }

    // MARK: - removeBookmark

    func testRemoveBookmark_unknownPath_doesNotCrash() {
        // Removing a path that was never added should be a no-op
        sut.removeBookmark(for: "/never/added/path")
        XCTAssertTrue(sut.accessibleFolders.isEmpty)
    }

    // MARK: - restoreBookmarks

    func testRestoreBookmarks_withNoSavedData_leavesAccessibleFoldersEmpty() {
        SettingsStore.defaults.removeObject(forKey: testDefaultsKey)
        sut.restoreBookmarks()
        XCTAssertTrue(sut.accessibleFolders.isEmpty)
    }

    func testRestoreBookmarks_withCorruptData_skipsInvalidEntries() {
        // Store junk data for a non-existent path — should not crash and should not add a folder
        let junk: [String: Any] = ["/nonexistent/path/xyz": Data([0x00, 0x01, 0x02])]
        SettingsStore.defaults.set(junk, forKey: testDefaultsKey)
        sut.restoreBookmarks()
        XCTAssertFalse(sut.accessibleFolders.contains { $0.path == "/nonexistent/path/xyz" },
                       "Corrupt bookmark for non-reachable path must not become accessible")
    }

    // MARK: - unavailable folders

    func testRestoreBookmarks_unresolvableData_isListedAsUnavailableNotAccessible() {
        let junk: [String: Any] = ["/Volumes/gone/b": Data([0x01]), "/Volumes/gone/a": Data([0x02])]
        SettingsStore.defaults.set(junk, forKey: testDefaultsKey)
        sut.restoreBookmarks()
        XCTAssertEqual(sut.unavailableFolders, ["/Volumes/gone/a", "/Volumes/gone/b"])
        XCTAssertTrue(sut.accessibleFolders.isEmpty)
    }

    func testRemoveBookmark_unavailableFolder_clearsDefaultsAndList() {
        let junk: [String: Any] = ["/Volumes/gone/a": Data([0x02]), "/Volumes/gone/b": Data([0x01])]
        SettingsStore.defaults.set(junk, forKey: testDefaultsKey)
        sut.restoreBookmarks()
        sut.removeBookmark(for: "/Volumes/gone/a")
        XCTAssertEqual(sut.unavailableFolders, ["/Volumes/gone/b"])
        let stored = SettingsStore.defaults.dictionary(forKey: testDefaultsKey) as? [String: Data]
        XCTAssertEqual(Set(stored?.keys.map { $0 } ?? []), ["/Volumes/gone/b"])
        sut.restoreBookmarks()
        XCTAssertEqual(sut.unavailableFolders, ["/Volumes/gone/b"])
    }

    // MARK: - saveBookmark (sandbox-limited)

    func testSaveBookmark_forNonExistentURL_returnsFalse() {
        // Without sandbox entitlement startAccessingSecurityScopedResource returns false,
        // so saveBookmark must return false gracefully.
        let url = URL(fileURLWithPath: "/does/not/exist/at/all")
        let result = sut.saveBookmark(for: url)
        XCTAssertFalse(result, "saveBookmark should return false when access cannot be established")
    }

    func testRegisterSavedBookmark_clearsUnavailableEntryForRemountedFolder() {
        let (suite, name) = isolatedDefaults()
        defer { suite.removePersistentDomain(forName: name) }
        suite.set(["/Volumes/Gone/Scans": Data([0x00])], forKey: "bm")
        let manager = PermissionManager(defaults: suite, bookmarksKey: "bm")
        XCTAssertEqual(manager.unavailableFolders, ["/Volumes/Gone/Scans"])

        manager.registerSavedBookmark(url: URL(fileURLWithPath: "/Volumes/Gone/Scans"), data: Data([0x01]))

        XCTAssertTrue(manager.unavailableFolders.isEmpty, "A re-added folder must not stay listed as unavailable")
        XCTAssertEqual(manager.accessibleFolders.map(\.path), ["/Volumes/Gone/Scans"])
    }

    // MARK: - Unresolvable bookmarks are kept

    private func isolatedDefaults() -> (UserDefaults, String) {
        let name = TestDefaults.suiteName("PermissionManagerTests")
        return (UserDefaults(suiteName: name) ?? .standard, name)
    }

    func testRestoreBookmarks_unresolvableBookmark_isStillPersisted() {
        let (suite, name) = isolatedDefaults()
        defer { suite.removePersistentDomain(forName: name) }
        let junk = Data([0x00, 0x01, 0x02])
        suite.set(["/Volumes/Unmounted/Scans": junk], forKey: "bm")

        let manager = PermissionManager(defaults: suite, bookmarksKey: "bm")

        XCTAssertTrue(manager.accessibleFolders.isEmpty)
        let stored = suite.dictionary(forKey: "bm") as? [String: Data]
        XCTAssertEqual(stored?["/Volumes/Unmounted/Scans"], junk,
                       "A bookmark that fails to resolve (e.g. unmounted volume) must not be deleted")
    }

    func testRemoveBookmark_stillDropsTheStoredEntry() {
        let (suite, name) = isolatedDefaults()
        defer { suite.removePersistentDomain(forName: name) }
        suite.set(["/Volumes/A": Data([1])], forKey: "bm")
        let manager = PermissionManager(defaults: suite, bookmarksKey: "bm")

        manager.removeBookmark(for: "/Volumes/A")

        XCTAssertNil((suite.dictionary(forKey: "bm") as? [String: Data])?["/Volumes/A"])
    }

    // MARK: - Deterministic folder order

    func testSortedByPath_isIndependentOfInputOrder() {
        let urls = ["/b/two", "/a/one", "/c/three", "/a/alpha"].map { URL(fileURLWithPath: $0) }
        let expected = ["/a/alpha", "/a/one", "/b/two", "/c/three"]
        for _ in 0..<20 {
            XCTAssertEqual(PermissionManager.sortedByPath(urls.shuffled()).map { $0.path }, expected)
        }
    }

    func testAdoptAccessedURL_samePathTwice_isListedOnce() {
        let url = URL(fileURLWithPath: "/tmp/ws-dup-folder")
        var valid: [URL] = []
        sut.adoptAccessedURL(url, into: &valid)
        sut.adoptAccessedURL(URL(fileURLWithPath: "/tmp/ws-dup-folder"), into: &valid)
        XCTAssertEqual(valid.count, 1)
    }
}
