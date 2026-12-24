// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import XCTest

@testable import PaperlessSyncCore

/// Covers the login-item behavior in `GeneralSettings.updateLoginItem()`: enabling must only write the plist (never
/// bootstrap the running app, which would launch a second instance) and clears any prior
/// `launchctl disable` override; disabling must NEVER bootout — there is no reliable way to
/// detect from inside the process whether doing so would SIGTERM the app itself (a
/// `getppid() == 1` check does not hold for this plist's own `["/usr/bin/open", "-b", bundleID]`
/// ProgramArguments, where launchd is the grandparent, not the parent) — and instead uses
/// `launchctl disable`, which persists and prevents the agent from loading at the next login
/// without touching the current process.
@MainActor
final class GeneralSettingsTests: XCTestCase {
    private var tempDirectory: URL!

    override func setUp() async throws {
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("GeneralSettingsTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: tempDirectory)
        tempDirectory = nil
    }

    private func makeSettings(
        appBundleURL: URL? = nil,
        launchctlRunner: @escaping ([String]) throws -> Void
    ) -> GeneralSettings {
        GeneralSettings(
            defaults: IsolatedRuntime.defaults,
            launchAgentsDirectory: tempDirectory,
            launchctlRunner: launchctlRunner,
            appBundleURL: appBundleURL
        )
    }

    private var plistURL: URL { tempDirectory.appendingPathComponent("com.paperlesssync.macos.plist") }

    func testEnablingLoginItemWritesPlistWithoutBootstrapping() throws {
        var launchctlCalls: [[String]] = []
        let settings = makeSettings(launchctlRunner: { args in launchctlCalls.append(args) })

        settings.autoStartAtLogin = true

        let plistURL = tempDirectory.appendingPathComponent("com.paperlesssync.macos.plist")
        XCTAssertTrue(FileManager.default.fileExists(atPath: plistURL.path))
        XCTAssertFalse(
            launchctlCalls.contains { $0.first == "bootstrap" },
            "enabling must never bootstrap a running app (would launch a second instance)"
        )

        let plistData = try XCTUnwrap(try? Data(contentsOf: plistURL))
        let plist = try XCTUnwrap(
            try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any]
        )
        let programArguments = plist["ProgramArguments"] as? [String]
        XCTAssertEqual(programArguments?.first, "/usr/bin/open")
        XCTAssertEqual(programArguments?.contains("-b"), true)
        XCTAssertEqual(plist["RunAtLoad"] as? Bool, true)
    }

    func testEnablingLoginItemClearsAnyPriorDisableOverride() {
        var launchctlCalls: [[String]] = []
        let settings = makeSettings(launchctlRunner: { args in launchctlCalls.append(args) })

        settings.autoStartAtLogin = true

        XCTAssertTrue(
            launchctlCalls.contains { $0.first == "enable" },
            "enabling must undo any earlier `launchctl disable`, or a prior opt-out could silently" +
                " keep launchd from ever loading the agent again at login"
        )
    }

    func testDisablingLoginItemNeverInvokesBootout() {
        var launchctlCalls: [[String]] = []
        let settings = makeSettings(launchctlRunner: { args in launchctlCalls.append(args) })
        settings.autoStartAtLogin = true
        launchctlCalls.removeAll()

        settings.autoStartAtLogin = false

        XCTAssertFalse(
            launchctlCalls.contains { $0.first == "bootout" },
            "bootout must never run — there is no reliable way to tell from inside the process" +
                " whether that would SIGTERM the app itself"
        )
    }

    func testDisablingLoginItemRemovesPlistAndDisablesTheService() {
        var launchctlCalls: [[String]] = []
        let settings = makeSettings(launchctlRunner: { args in launchctlCalls.append(args) })
        settings.autoStartAtLogin = true
        launchctlCalls.removeAll()

        settings.autoStartAtLogin = false

        let plistURL = tempDirectory.appendingPathComponent("com.paperlesssync.macos.plist")
        XCTAssertFalse(FileManager.default.fileExists(atPath: plistURL.path))
        XCTAssertEqual(launchctlCalls.count, 1)
        XCTAssertEqual(launchctlCalls.first?.first, "disable")
    }

    func testReconcileRewritesMissingPlistWhenSettingIsOn() throws {
        var launchctlCalls: [[String]] = []
        let settings = makeSettings(launchctlRunner: { args in launchctlCalls.append(args) })
        settings.autoStartAtLogin = true
        try FileManager.default.removeItem(at: plistURL)
        launchctlCalls.removeAll()

        settings.reconcileLoginItem()

        XCTAssertTrue(FileManager.default.fileExists(atPath: plistURL.path))
        XCTAssertEqual(launchctlCalls.map { $0.first }, ["enable"])
    }

    func testReconcileRemovesStalePlistWhenSettingIsOff() throws {
        let settings = makeSettings(launchctlRunner: { _ in })
        settings.autoStartAtLogin = true
        settings.autoStartAtLogin = false
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        try Data("stale".utf8).write(to: plistURL)

        settings.reconcileLoginItem()

        XCTAssertFalse(FileManager.default.fileExists(atPath: plistURL.path))
    }

    func testReconcileDoesNotRewriteUpToDatePlist() throws {
        let settings = makeSettings(launchctlRunner: { _ in })
        settings.autoStartAtLogin = true
        let before = try FileManager.default.attributesOfItem(atPath: plistURL.path)[.modificationDate] as? Date

        settings.reconcileLoginItem()

        let after = try FileManager.default.attributesOfItem(atPath: plistURL.path)[.modificationDate] as? Date
        XCTAssertEqual(before, after)
    }

    func testPlistLaunchesByBundlePathWhenRunningFromAppBundle() throws {
        let appURL = URL(fileURLWithPath: "/Applications/Paperless Sync.app")
        let settings = makeSettings(appBundleURL: appURL, launchctlRunner: { _ in })

        settings.autoStartAtLogin = true

        let data = try Data(contentsOf: plistURL)
        let plist = try XCTUnwrap(
            try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        )
        XCTAssertEqual(plist["ProgramArguments"] as? [String], ["/usr/bin/open", "/Applications/Paperless Sync.app"])
    }

    func testLaunchctlFailureDoesNotPreventPlistWrite() {
        struct Boom: Error {}
        let settings = makeSettings(launchctlRunner: { _ in throw Boom() })

        settings.autoStartAtLogin = true

        XCTAssertTrue(FileManager.default.fileExists(atPath: plistURL.path))
    }
}
