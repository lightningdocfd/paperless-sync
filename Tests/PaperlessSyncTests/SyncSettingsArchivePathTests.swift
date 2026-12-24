// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import XCTest

@testable import PaperlessSyncCore

/// SyncSettings.init normalizes and persists the stored archive folder path.
@MainActor
final class SyncSettingsArchivePathTests: XCTestCase {
    private func loadedPath(_ raw: String) -> (path: String, stored: String?) {
        let name = "com.paperlesssync.macos.tests.archivepath.\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: name) ?? .standard
        defer { UserDefaults().removePersistentDomain(forName: name) }
        suite.set(raw, forKey: "archiveFolderPath")
        let settings = SyncSettings(permissionManager: PermissionManager(), defaults: suite)
        return (settings.archiveFolderPath, suite.string(forKey: "archiveFolderPath"))
    }

    func testTildePathIsExpandedAndPersistedAbsolute() {
        let result = loadedPath("~/Archive")
        let expected = NSHomeDirectory() + "/Archive"
        XCTAssertEqual(result.path, expected)
        XCTAssertEqual(result.stored, expected)
    }

    func testRelativePathStaysRelative() {
        XCTAssertEqual(loadedPath("Archive").path, "Archive")
        XCTAssertNotNil(PostUploadPathValidator.validationError(
            actionRawValue: PostUploadAction.moveToArchive.rawValue,
            archiveFolderPath: "Archive", watchPaths: []))
    }

    func testAbsoluteTraversalAndEmptyPaths() {
        XCTAssertEqual(loadedPath("/tmp/archive").path, "/tmp/archive")
        XCTAssertEqual(loadedPath("/tmp/../etc").path, "")
        XCTAssertEqual(loadedPath("~/../x").path, "")
        XCTAssertEqual(loadedPath("").path, "")
    }
}
