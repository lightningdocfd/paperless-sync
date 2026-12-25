// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// Production reads and writes the user's own preferences domain and the app's own Keychain
/// service. A test process must touch neither: `UserDefaults.standard` is the real user's
/// preferences, and the `com.paperlesssync.macos` Keychain service holds live Paperless credentials.
///
/// The isolation is decided here, once, from the ambient process rather than at each of the
/// ~40 construction sites, so a call site that forgets to inject an isolated store still cannot
/// reach the user's data.
package enum SettingsStore {

    /// Suite backing every setting when the process is a test runner.
    ///
    /// A fixed name rather than a per-run UUID: the suite is a plist under the test user's
    /// preferences, and a fresh one per run would accumulate files forever.
    static let testDefaultsSuiteName = "com.paperlesssync.macos.tests"

    /// Keychain service used by the production app.
    static let productionKeychainService = "com.paperlesssync.macos"

    /// Keychain service used when the process is a test runner. Distinct from the production
    /// service, so no test can read, overwrite, or delete a real credential.
    static let testKeychainService = "com.paperlesssync.macos.tests"

    /// True when this process is an XCTest runner rather than the app.
    ///
    /// Checked several ways because no single signal survives every way the suite can be
    /// launched (`swift test`, `xcodebuild test`, running the bundle directly).
    package static let isRunningTests: Bool = detectTests(
        environment: ProcessInfo.processInfo.environment,
        arguments: ProcessInfo.processInfo.arguments,
        xctestLoaded: NSClassFromString("XCTestCase") != nil
    )

    /// Pure test-runner check: XCTest environment variables, an argument that is itself an
    /// `.xctest` bundle path, or a loaded XCTest. Other arguments never match by substring.
    static func detectTests(environment: [String: String], arguments: [String], xctestLoaded: Bool) -> Bool {
        let markers = ["XCTestConfigurationFilePath", "XCTestSessionIdentifier", "XCTestBundlePath"]
        if markers.contains(where: { environment[$0] != nil }) { return true }
        if arguments.contains(where: { URL(fileURLWithPath: $0).pathExtension == "xctest" }) { return true }
        return xctestLoaded
    }

    /// Where the database, logs and placeholder list live; a test runner gets a temporary directory instead.
    package static let supportDirectory = supportDirectory(forTests: isRunningTests)

    static func supportDirectory(forTests: Bool) -> URL {
        let temporary = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        guard !forTests,
              let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return temporary.appendingPathComponent(testDefaultsSuiteName, isDirectory: true) }
        return appSupport.appendingPathComponent("PaperlessSync", isDirectory: true)
    }

    /// The `UserDefaults` every settings object persists to unless a caller injects another.
    package nonisolated(unsafe) static let defaults: UserDefaults = {
        guard isRunningTests, let suite = UserDefaults(suiteName: testDefaultsSuiteName) else {
            return .standard
        }
        return suite
    }()

    /// The Keychain service `KeychainManager.standard` operates on.
    package static let keychainService: String = isRunningTests ? testKeychainService : productionKeychainService
}
