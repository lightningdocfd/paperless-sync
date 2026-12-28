// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Observation
import PaperlessSyncShared
import ServiceManagement

@MainActor
@Observable
class GeneralSettings: SettingsBase {
    private enum Keys {
        static let showUploadProgress = "showUploadProgress"
        static let showMenuBarBadge = "showMenuBarBadge"
        static let autoStartAtLogin = "autoStartAtLogin"
        static let showInDock = "showInDock"
    }

    var showUploadProgress: Bool {
        didSet { persist(showUploadProgress, forKey: Keys.showUploadProgress) }
    }

    var showMenuBarBadge: Bool {
        didSet { persist(showMenuBarBadge, forKey: Keys.showMenuBarBadge) }
    }

    var showInDock: Bool {
        didSet {
            persist(showInDock, forKey: Keys.showInDock)
            applyDockVisibility()
        }
    }

    var autoStartAtLogin: Bool {
        didSet {
            persist(autoStartAtLogin, forKey: Keys.autoStartAtLogin)
            updateLoginItem()
        }
    }

    /// Injection seams for testing the login-item behavior without touching the real
    /// `~/Library/LaunchAgents` or invoking the real `launchctl`. Production call sites rely on
    /// the defaults; tests override them via the designated initializer below.
    private let launchAgentsDirectory: URL
    private let launchctlRunner: ([String]) throws -> Void
    private let appBundleURL: URL?
    /// Queue launchctl runs on; nil runs them inline (tests).
    private let launchctlQueue: DispatchQueue?
    /// Shows or removes the Dock icon; tests override it so they never change the test runner's policy.
    private let dockVisibilityApplier: @MainActor (Bool) -> Void

    convenience override init(defaults: UserDefaults = SettingsStore.defaults) {
        self.init(
            defaults: defaults, launchAgentsDirectory: nil, launchctlRunner: nil,
            launchctlQueue: DispatchQueue(label: "com.paperlesssync.launchctl", qos: .utility)
        )
    }

    init(
        defaults: UserDefaults = SettingsStore.defaults,
        launchAgentsDirectory: URL? = nil,
        launchctlRunner: (([String]) throws -> Void)? = nil,
        appBundleURL: URL? = Bundle.main.bundleURL,
        launchctlQueue: DispatchQueue? = nil,
        dockVisibilityApplier: (@MainActor (Bool) -> Void)? = nil
    ) {
        self.dockVisibilityApplier = dockVisibilityApplier ?? { DockVisibility.apply(showInDock: $0) }
        self.appBundleURL = appBundleURL
        self.launchctlQueue = launchctlQueue
        self.showUploadProgress = defaults.object(forKey: Keys.showUploadProgress) as? Bool ?? true
        self.showMenuBarBadge = defaults.object(forKey: Keys.showMenuBarBadge) as? Bool ?? true
        self.showInDock = defaults.object(forKey: Keys.showInDock) as? Bool ?? false
        self.autoStartAtLogin = defaults.object(forKey: Keys.autoStartAtLogin) as? Bool ?? false
        self.launchAgentsDirectory = launchAgentsDirectory ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        self.launchctlRunner = launchctlRunner ?? GeneralSettings.defaultLaunchctlRunner
        super.init(defaults: defaults)
    }

    /// Runs on every change, and once at launch because `didSet` does not fire during `init`.
    func applyDockVisibility() {
        dockVisibilityApplier(showInDock)
    }

    private func updateLoginItem() {
        // --- launchd plist approach (no Apple Developer account required) ---
        // Works with ad-hoc signing. Requires app-sandbox to be disabled in Entitlements.plist.
        // To revert to SMAppService (requires paid Developer ID cert + sandbox enabled):
        //   1. Re-enable sandbox keys in Entitlements.plist
        //   2. Delete this block and uncomment the SMAppService block below
        let plistURL = launchAgentsDirectory.appendingPathComponent(Self.loginItemLabel)
            .appendingPathExtension("plist")
        let serviceTarget = "gui/\(getuid())/\(Self.loginItemLabel)"

        do {
            if autoStartAtLogin {
                try writeLoginItemPlist(to: plistURL)
                // Deliberately do NOT bootstrap the agent now: the app is already running, and
                // bootstrapping it while running would launch a second instance (two menu bar
                // icons, two watchers, two sync loops racing on one database). The plist takes
                // effect on the next login.
                //
                // `launchctl disable` persists a disabled override in launchd's on-disk state,
                // keyed by label, independent of whether the plist exists or is loaded — so a
                // prior opt-out (see the `else` branch) would otherwise silently keep launchd
                // from ever loading this agent again at login, even after the plist is rewritten.
                // Undo that override here. There may be nothing to re-enable, so a failure is
                // logged at debug level rather than treated as an error.
                runLaunchctl(["enable", serviceTarget])
                Logger.info("Wrote login item plist; will take effect at next login", log: .general)
            } else {
                try removeLoginItemPlist(at: plistURL)
                // Never `bootout` here. The app may currently be running as exactly this launchd
                // service, and bootout would SIGTERM it — but there is no reliable way to detect
                // that from inside the process: `getppid() == 1` assumes launchd is the direct
                // parent, which holds for a classic `RunAtLoad` plist executing the binary
                // directly, but not when `ProgramArguments` goes through `/usr/bin/open` (this
                // plist's own shape) — there `open` is the parent, launchd is the grandparent,
                // and `getppid()` never observes launchd at all. `launchctl disable` is safe
                // unconditionally: it only prevents the agent from being loaded at the NEXT
                // login (or by any future bootstrap of this label) and never touches an
                // already-running process.
                runLaunchctl(["disable", serviceTarget])
                Logger.info("Unregistered login item", log: .general)
            }
        } catch {
            Logger.error("Failed to update login item: \(error)", log: .general)
        }
    }

    /// Brings the on-disk login item back in line with the saved `autoStartAtLogin` setting.
    ///
    /// `updateLoginItem()` only runs from the property's `didSet`, which Swift does not fire
    /// during `init`, so a saved `true` with a missing, stale, or launchd-disabled agent was never
    /// repaired and "Start at Login" silently did nothing. Call once at launch. Idempotent: the
    /// plist is only rewritten when its content differs, and nothing is bootstrapped or booted
    /// out, so it is safe while the app is running as that very service.
    func reconcileLoginItem() {
        let plistURL = launchAgentsDirectory.appendingPathComponent(Self.loginItemLabel)
            .appendingPathExtension("plist")
        if autoStartAtLogin {
            do {
                let changed = try writeLoginItemPlist(to: plistURL)
                if changed {
                    Logger.warning("Login item was missing or stale; rewrote it", log: .general)
                }
                // Always re-enable: a leftover `launchctl disable` override is invisible on disk.
                runLaunchctl(["enable", "gui/\(getuid())/\(Self.loginItemLabel)"])
            } catch {
                Logger.error("Failed to reconcile login item: \(error)", log: .general)
            }
        } else if FileManager.default.fileExists(atPath: plistURL.path) {
            do {
                try removeLoginItemPlist(at: plistURL)
                Logger.info("Removed stale login item plist", log: .general)
            } catch {
                Logger.error("Failed to remove stale login item plist: \(error)", log: .general)
            }
        }
    }

    private static let loginItemLabel = "com.paperlesssync.macos"

    /// Launching by bundle path rather than bundle ID avoids `open -b` resolving to a different
    /// copy of the app (e.g. `build/Paperless Sync.app` vs `/Applications`). Falls back to the bundle
    /// ID when not running from a `.app` (`swift run`, tests).
    private func loginItemProgramArguments() -> [String] {
        if let bundleURL = appBundleURL, bundleURL.pathExtension == "app" {
            return ["/usr/bin/open", bundleURL.path]
        }
        return ["/usr/bin/open", "-b", Bundle.main.bundleIdentifier ?? Self.loginItemLabel]
    }

    /// Writes the login item plist if its content differs. Returns whether it wrote anything.
    @discardableResult
    private func writeLoginItemPlist(to plistURL: URL) throws -> Bool {
        let plist: [String: Any] = [
            "Label": Self.loginItemLabel,
            "ProgramArguments": loginItemProgramArguments(),
            "RunAtLoad": true,
            "KeepAlive": false
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        if let existing = try? Data(contentsOf: plistURL), existing == data { return false }
        try FileManager.default.createDirectory(at: launchAgentsDirectory, withIntermediateDirectories: true)
        try data.write(to: plistURL, options: .atomic)
        return true
    }

    private func removeLoginItemPlist(at plistURL: URL) throws {
        guard FileManager.default.fileExists(atPath: plistURL.path) else { return }
        try FileManager.default.removeItem(at: plistURL)
    }

    private func runLaunchctl(_ args: [String]) {
        Self.dispatchLaunchctl(LaunchctlJob(runner: launchctlRunner), args: args, queue: launchctlQueue)
    }

    /// Runs the runner off the main actor; the closure is built in a nonisolated context.
    private nonisolated static func dispatchLaunchctl(_ job: LaunchctlJob, args: [String], queue: DispatchQueue?) {
        let run: @Sendable () -> Void = {
            do {
                try job.runner(args)
            } catch {
                Logger.warning("launchctl \(args.joined(separator: " ")) failed: \(error)", log: .general)
            }
        }
        if let queue {
            queue.async(execute: run)
        } else {
            run()
        }
    }

    /// Carries the runner to the serial launchctl queue, which is the only place it is invoked.
    private struct LaunchctlJob: @unchecked Sendable {
        let runner: ([String]) throws -> Void
    }

    /// The real launchctl runner, defined nonisolated so the background queue may call it.
    private nonisolated static let defaultLaunchctlRunner: @Sendable ([String]) throws -> Void = { args in
        try runLaunchctl(args)
    }

    private nonisolated static func runLaunchctl(_ args: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = args
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(
                domain: "launchctl", code: Int(process.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: "launchctl \(args.joined(separator: " ")) exited \(process.terminationStatus)"]
            )
        }
    }

    // --- SMAppService approach (requires paid Apple Developer ID + app-sandbox enabled) ---
    // Uncomment this block and delete the launchd block above to switch back.
    // Also re-enable the sandbox entitlements in Entitlements.plist.
    //
    // private func updateLoginItem() {
    //     let appService = SMAppService.mainApp
    //     do {
    //         if autoStartAtLogin {
    //             try appService.register()
    //             Logger.info("Registered as login item", log: .general)
    //         } else {
    //             try appService.unregister()
    //             Logger.info("Unregistered login item", log: .general)
    //         }
    //     } catch {
    //         Logger.error("Failed to update login item: \(error)", log: .general)
    //     }
    // }
}
