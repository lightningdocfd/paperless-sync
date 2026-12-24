// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing
import XCTest

@testable import PaperlessSyncCore
@testable import PaperlessSyncShared

/// Single-instance tie-break and terminated-peer handling.
struct SingleInstanceTieBreakTests {
    private typealias Peer = PaperlessSyncApp.InstancePeer
    private let bundle = "com.paperlesssync.macos"
    private let early = Date(timeIntervalSince1970: 1_000)
    private let late = Date(timeIntervalSince1970: 2_000)

    private func yields(selfPid: pid_t, selfLaunch: Date?, peers: [Peer]) -> Bool {
        PaperlessSyncApp.shouldYieldToRunningInstance(
            bundleID: bundle, peers: peers, selfPid: selfPid, selfLaunchDate: selfLaunch
        )
    }

    @Test func terminatedPeerDoesNotCauseYield() {
        #expect(!yields(selfPid: 1, selfLaunch: late, peers: [Peer(pid: 999, isTerminated: true, launchDate: early)]))
    }

    @Test func nilBundleNeverYields() {
        #expect(!PaperlessSyncApp.shouldYieldToRunningInstance(
            bundleID: nil, peers: [Peer(pid: 2, isTerminated: false, launchDate: early)],
            selfPid: 1, selfLaunchDate: late
        ))
    }

    @Test func exactlyOneOfTwoMutuallyVisiblePeersYields() {
        let a = Peer(pid: 10, isTerminated: false, launchDate: early)
        let b = Peer(pid: 20, isTerminated: false, launchDate: late)
        let aYields = yields(selfPid: 10, selfLaunch: early, peers: [a, b])
        let bYields = yields(selfPid: 20, selfLaunch: late, peers: [a, b])
        #expect(aYields != bYields)
        #expect(!aYields)
    }

    @Test func equalLaunchDatesFallBackToLowestPid() {
        let a = Peer(pid: 10, isTerminated: false, launchDate: early)
        let b = Peer(pid: 20, isTerminated: false, launchDate: early)
        #expect(!yields(selfPid: 10, selfLaunch: early, peers: [a, b]))
        #expect(yields(selfPid: 20, selfLaunch: early, peers: [a, b]))
    }

    @Test func missingLaunchDatesStillPickOneWinner() {
        let a = Peer(pid: 10, isTerminated: false, launchDate: nil)
        let b = Peer(pid: 20, isTerminated: false, launchDate: nil)
        #expect(yields(selfPid: 10, selfLaunch: nil, peers: [a, b]) != yields(selfPid: 20, selfLaunch: nil, peers: [a, b]))
    }

    @Test func laterPeerDoesNotMakeEarlierInstanceYield() {
        #expect(!yields(selfPid: 50, selfLaunch: early, peers: [Peer(pid: 5, isTerminated: false, launchDate: late)]))
    }
}

/// Test-runner detection must not trip on arbitrary arguments.
struct TestRunnerDetectionTests {
    @Test func reportPathArgumentIsNotATestRunner() {
        #expect(!SettingsStore.detectTests(
            environment: [:], arguments: ["Paperless Sync", "/Users/Test_User/Report.xctest/notes"], xctestLoaded: false
        ))
    }

    @Test func emptyInputsAreNotATestRunner() {
        #expect(!SettingsStore.detectTests(environment: [:], arguments: [], xctestLoaded: false))
    }

    @Test(arguments: ["XCTestConfigurationFilePath", "XCTestSessionIdentifier", "XCTestBundlePath"])
    func xctestEnvironmentIsATestRunner(key: String) {
        #expect(SettingsStore.detectTests(environment: [key: "x"], arguments: ["Paperless Sync"], xctestLoaded: false))
    }

    @Test func loadedXCTestIsATestRunner() {
        #expect(SettingsStore.detectTests(environment: [:], arguments: ["Paperless Sync"], xctestLoaded: true))
    }

    @Test func xctestBundleArgumentIsATestRunner() {
        #expect(SettingsStore.detectTests(
            environment: [:], arguments: ["/usr/bin/xctest", "/b/PaperlessSyncPackageTests.xctest"], xctestLoaded: false
        ))
    }
}

@MainActor
final class SettingsGuardTests: XCTestCase {
    private var tempDirectory: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SettingsGuardTests-\(UUID().uuidString)", isDirectory: true)
        suiteName = "com.paperlesssync.macos.tests.guard-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: tempDirectory)
    }

    func testSlowLaunchctlDoesNotBlockTheSetter() throws {
        let queue = DispatchQueue(label: "test.launchctl")
        let settings = GeneralSettings(
            defaults: defaults,
            launchAgentsDirectory: tempDirectory,
            launchctlRunner: { _ in Thread.sleep(forTimeInterval: 1.5) },
            appBundleURL: nil,
            launchctlQueue: queue
        )
        let start = Date()
        settings.autoStartAtLogin = true
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.5)
        queue.sync {}
    }

    func testUnreadableExclusionBlobIsKeptBeforeFirstEdit() throws {
        let garbage = Data("garbage".utf8)
        defaults.set(garbage, forKey: SyncSettings.Keys.exclusionRules)
        let settings = SyncSettings(permissionManager: PermissionManager(), defaults: defaults)
        settings.exclusionRules.categories.insert(.archives)
        XCTAssertEqual(defaults.data(forKey: SyncSettings.Keys.exclusionRulesUnreadableBackup), garbage)
        XCTAssertNotEqual(defaults.data(forKey: SyncSettings.Keys.exclusionRules), garbage)
    }

    func testBackupIsNotOverwrittenBySecondEdit() throws {
        let garbage = Data("garbage".utf8)
        defaults.set(garbage, forKey: SyncSettings.Keys.exclusionRules)
        let settings = SyncSettings(permissionManager: PermissionManager(), defaults: defaults)
        settings.exclusionRules.categories.insert(.archives)
        settings.exclusionRules.categories.insert(.audioVideo)
        XCTAssertEqual(defaults.data(forKey: SyncSettings.Keys.exclusionRulesUnreadableBackup), garbage)
    }

    func testReadableRulesCreateNoBackup() throws {
        let settings = SyncSettings(permissionManager: PermissionManager(), defaults: defaults)
        settings.exclusionRules.categories.insert(.archives)
        settings.exclusionRules.categories.insert(.audioVideo)
        XCTAssertNil(defaults.data(forKey: SyncSettings.Keys.exclusionRulesUnreadableBackup))
    }

    func testInfoPlistDeclaresLocationUsage() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Info.plist")
        let data = try Data(contentsOf: url)
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        let text = (plist["NSLocationUsageDescription"] as? String) ?? (plist["NSLocationWhenInUseUsageDescription"] as? String)
        XCTAssertFalse((text ?? "").isEmpty)
    }
}
