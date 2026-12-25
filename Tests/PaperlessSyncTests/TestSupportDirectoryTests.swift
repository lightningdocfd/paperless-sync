// SPDX-License-Identifier: GPL-3.0-only

import Foundation
@testable import PaperlessSyncCore
@testable import PaperlessSyncShared
import Testing
import XCTest

/// The paths a test process writes to by default.
private func defaultWritePaths() -> [String?] {
    [
        Logger.breadcrumbLogURL().path,
        Logger.supportLogFilePathForTesting(),
        DatabaseManager().dbPath,
        DeferredPlaceholders.sharedFileURL.path
    ]
}

private var installedAppDirectory: String {
    NSHomeDirectory() + "/Library/Application Support/PaperlessSync/"
}

final class TestSupportDirectoryTests: XCTestCase {
    func testDefaultPathsAvoidTheInstalledAppsDirectory() throws {
        for path in defaultWritePaths() {
            XCTAssertFalse(try XCTUnwrap(path).hasPrefix(installedAppDirectory), path ?? "")
        }
    }
}

@Test func swiftTestingDefaultPathsAvoidTheInstalledAppsDirectory() throws {
    for path in defaultWritePaths() {
        #expect(!(try #require(path)).hasPrefix(installedAppDirectory))
    }
}
