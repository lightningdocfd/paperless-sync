// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import XCTest

@testable import PaperlessSyncShared

/// Throwaway preference suites whose plist files stay out of `~/Library/Preferences`.
///
/// `removePersistentDomain` empties a suite but leaves its plist behind. A suite named by an absolute
/// path keeps that file in the temporary directory, which the system clears.
enum TestDefaults {
    static let directory = SettingsStore.supportDirectory(forTests: true)
        .appendingPathComponent("suites", isDirectory: true)

    static func suiteName(_ prefix: String) -> String {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("\(prefix)-\(UUID().uuidString)").path
    }
}

final class TestDefaultsTests: XCTestCase {

    func testSuiteIsWrittenOutsideTheUsersPreferences() throws {
        let name = TestDefaults.suiteName("leftover-probe")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(true, forKey: "probe")
        defaults.synchronize()

        XCTAssertTrue(FileManager.default.fileExists(atPath: name + ".plist"))
        let preferences = try XCTUnwrap(FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first)
            .appendingPathComponent("Preferences")
        let leftover = preferences.appendingPathComponent((name as NSString).lastPathComponent + ".plist")
        XCTAssertFalse(FileManager.default.fileExists(atPath: leftover.path))
    }

    /// A suite named with a bare UUID string lands in `~/Library/Preferences` on every run.
    func testNoTestBuildsItsOwnUniqueSuiteName() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let pattern = #"(suiteName: |(suite|suiteName|let name) = )"[^"]*\\\(UUID\(\)"#
        var offenders: [String] = []
        for file in try FileManager.default.contentsOfDirectory(at: sources, includingPropertiesForKeys: nil)
        where file.pathExtension == "swift" {
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
            for (index, line) in lines.enumerated() where line.range(of: pattern, options: .regularExpression) != nil {
                offenders.append("\(file.lastPathComponent):\(index + 1)")
            }
        }
        XCTAssertEqual(offenders, [], "Use TestDefaults.suiteName(_:) for a per-test suite")
    }
}
