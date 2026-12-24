// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Combine
import os
import OSLog
import PaperlessSyncShared
import SwiftUI

struct PaperlessSyncApp: App {
    // Use AppDelegate to manage the native StatusItem
    // periphery:ignore - read by SwiftUI's @NSApplicationDelegateAdaptor, not by our code.
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    
    private var terminationCancellable: AnyCancellable?
    // periphery:ignore - keeps the whole dependency graph (FileMonitor/FSEvents, DatabaseManager,
    // NetworkMonitor, PowerMonitor, Combine subscriptions in wireTLSPolicy) alive for the app's
    // lifetime; nothing else on PaperlessSyncApp retains it.
    private let runtime: PaperlessSyncRuntime
    private let appController: AppController

    var body: some Scene {
        // The app is `LSUIElement`, but AppKit still synthesizes an app-menu "Settings…" item
        // (and binds ⌘,) whenever a `Settings` scene is declared. The real settings UI lives in
        // the main window opened via `AppController.openWindow(tab:)` / `UIOrchestrator` /
        // `WindowCoordinator`, not in a SwiftUI `Settings` scene window — so the scene body stays
        // an `EmptyView` (a valid `Scene` is still required), and `CommandGroup(replacing:
        // .appSettings)` swaps the menu item's action to route through the same window instead of
        // opening that empty scene.
        // `.suppressed` keeps SwiftUI from opening the empty scene window at launch.
        Settings {
            EmptyView()
        }
        .defaultLaunchBehavior(.suppressed)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") {
                    appController.openWindow(tab: .settings)
                }
                .keyboardShortcut(",", modifiers: .command)
            }
        }
    }

    // MARK: - Lifecycle & Crash Detection

    init() {
        // F6: installed as literally the first statement, before anything else in init runs —
        // including the crash/yield checks below and `PaperlessSyncRuntime.makeLive()`, which can
        // block on a Keychain prompt (`SecItemCopyMatching`). Before this handler is installed,
        // SIGTERM's default disposition terminates the process immediately: `pkill`/`launchctl
        // stop`/a logout kill arriving during that window skipped `crashRunningKey` cleanup
        // entirely and produced a false "Paperless Sync Quit Unexpectedly" alert on the next launch.
        // `installSIGTERMHandler()` only *ignores* the signal and arms a background dispatch
        // source; it does not touch the main run loop (which isn't pumping yet) or require any
        // other part of init to have run, so it is safe to call before `self` has any stored
        // property values — see its own doc comment for why its storage is static, not instance.
        Self.installSIGTERMHandler()

        // Runs before the crash counter is touched: a second instance yielding and quitting is
        // normal operation, not a crash, and must never be recorded as one.
        Self.yieldToRunningInstanceIfNeeded()

        // The crash counter must be advanced before anything else runs: if cleanup or runtime
        // construction itself crashes, that crash still needs to count toward the crash loop.
        let crashResult = Self.checkCrashStatus()
        let engagedSafeMode = crashResult == .safeModeEngaged

        let runtime = PaperlessSyncRuntime.makeLive()
        let controller = AppController(
            dependencies: runtime.makeAppControllerDependencies(startBackgroundWork: !engagedSafeMode)
        )

        self.runtime = runtime
        self.appController = controller
        runtime.controller = controller
        // Skipped in safe mode: the crash alert below turns the login item off.
        if !engagedSafeMode { runtime.generalSettings.reconcileLoginItem() }

        AppDelegate.controllerProvider = { controller }
        Self.presentCrashAlertIfNeeded(crashResult, runtime: runtime)
        setupTerminationObserver()
    }

    // MARK: - SIGTERM Handling

    // See PaperlessSyncApp+SIGTERM.swift (Utilities/Lifecycle/) for installSIGTERMHandler(),
    // handleSIGTERM, performGracefulTermination, and the rest of the graceful-shutdown
    // mechanism -- split out to keep this file under the project's file_length lint budget.

    // MARK: - Single Instance Guard

    // periphery:ignore - test seam: pure launch-guard logic exercised by tests
    /// Pure decision helper, unit-testable without `NSRunningApplication`: should this launch
    /// yield to an instance that's already running? A login item plus a manual `open -n` (or a
    /// `swift run` alongside the installed app) would otherwise run two FSEvents monitors and two
    /// `SyncEngine`s against the same SQLite queue and Keychain vault.
    ///
    /// A nil `bundleID` (SPM `swift run`, `swift test`) always returns `false` — those launches
    /// have no bundle identity to match against and must be a no-op here.
    nonisolated static func shouldYieldToRunningInstance(bundleID: String?, others: [pid_t], selfPid: pid_t) -> Bool {
        guard bundleID != nil else { return false }
        return others.contains { $0 != selfPid }
    }

    /// One other process running under this bundle identifier.
    struct InstancePeer: Equatable {
        let pid: pid_t
        let isTerminated: Bool
        let launchDate: Date?
    }

    /// Tie-break for simultaneous launches: terminated peers are ignored, and among live
    /// instances the earliest launch wins (lowest pid on a tie), so exactly one of two mutually
    /// visible processes yields. A missing launch date sorts last for every viewer alike.
    nonisolated static func shouldYieldToRunningInstance(
        bundleID: String?, peers: [InstancePeer], selfPid: pid_t, selfLaunchDate: Date?
    ) -> Bool {
        guard bundleID != nil else { return false }
        let selfKey = (selfLaunchDate ?? .distantFuture, selfPid)
        return peers.contains { peer in
            guard !peer.isTerminated, peer.pid != selfPid else { return false }
            let peerKey = (peer.launchDate ?? .distantFuture, peer.pid)
            return peerKey < selfKey
        }
    }

    /// If an earlier live instance of this app is running, activates it and terminates this
    /// process before any runtime, database, or FSEvents work starts. Ordered before
    /// `checkCrashStatus()` so a yield is never counted as a crash.
    private static func yieldToRunningInstanceIfNeeded() {
        let bundleID = Bundle.main.bundleIdentifier
        let selfPid = ProcessInfo.processInfo.processIdentifier
        let running = bundleID.map { NSRunningApplication.runningApplications(withBundleIdentifier: $0) } ?? []
        let peers = running.map {
            InstancePeer(pid: $0.processIdentifier, isTerminated: $0.isTerminated, launchDate: $0.launchDate)
        }
        let selfLaunch = running.first { $0.processIdentifier == selfPid }?.launchDate

        guard shouldYieldToRunningInstance(bundleID: bundleID, peers: peers, selfPid: selfPid, selfLaunchDate: selfLaunch)
        else { return }

        Logger.fault(
            "Another Paperless Sync instance is already running (pids \(peers.map(\.pid))); activating it and exiting.",
            log: .general)
        if let other = running.first(where: { $0.processIdentifier != selfPid && !$0.isTerminated }) {
            other.activate()
        }
        exit(0)
    }

    enum CrashCheckResult: Equatable {
        case none
        case quitUnexpectedly
        case safeModeEngaged
    }

    // `nonisolated`: `clearCrashRunningFlagForShutdown()` reads `crashRunningKey` from a background
    // queue (the independent deadline backstop), with no `MainActor` hop — these are plain
    // immutable `String` constants, safe from any isolation context.
    nonisolated static let crashCountKey = "com.paperlesssync.crashCount"
    nonisolated static let crashRunningKey = "com.paperlesssync.isRunning"
    nonisolated static let crashLastLaunchKey = "com.paperlesssync.lastLaunchDate"

    /// Bug found while writing lifecycle-churn stress coverage for this path: every call here
    /// used `UserDefaults.standard` directly instead of `SettingsStore.defaults`. `SettingsStore`
    /// exists specifically so a test process's writes land in an isolated suite instead of the
    /// user's real preferences domain (see `SettingsStoreIsolationTests`) — this function bypassed
    /// that redirection entirely, so exercising the crash-loop/safe-mode path from a test would
    /// have written real crash-count/launch-date/running keys into the user's own
    /// `UserDefaults.standard`, and this function was also `private`, so it could not be tested at
    /// all without that side effect via undocumented means. Routed through `SettingsStore.defaults`
    /// (which resolves to `.standard` in production and to the isolated test suite under
    /// `SettingsStore.isRunningTests`) and made `internal` so `LifecycleChurnStressTests` can drive
    /// it directly and safely.
    private static var stabilityResetWorkItem: DispatchWorkItem?

    // periphery:ignore - test seam: cancels the crash-counter reset in test teardown
    /// Cancels the pending 60 s crash-counter reset (test teardown seam; checkCrashStatus replaces it on re-entry).
    static func cancelStabilityReset() {
        stabilityResetWorkItem?.cancel()
        stabilityResetWorkItem = nil
    }

    static func checkCrashStatus() -> CrashCheckResult {
        let defaults = SettingsStore.defaults

        let wasRunning = defaults.bool(forKey: crashRunningKey)
        let lastLaunch = defaults.object(forKey: crashLastLaunchKey) as? Date ?? Date.distantPast
        var crashCount = defaults.integer(forKey: crashCountKey)

        let timeSinceLastLaunch = Date().timeIntervalSince(lastLaunch)

        // A negative interval (clock moved backwards) is not evidence of a crash loop.
        if wasRunning && timeSinceLastLaunch >= 0 && timeSinceLastLaunch < 60 {
            crashCount += 1
            Logger.fault("Crash Loop Detected: Crash #\(crashCount) (Time since last: \(Int(timeSinceLastLaunch))s)", log: .general)
        } else {
            crashCount = 0
        }

        defaults.set(crashCount, forKey: crashCountKey)
        defaults.set(Date(), forKey: crashLastLaunchKey)
        defaults.set(true, forKey: crashRunningKey)

        stabilityResetWorkItem?.cancel()
        let resetItem = DispatchWorkItem {
            defaults.set(0, forKey: crashCountKey)
            Logger.info("App has been stable for 60s. Crash count reset.", log: .general)
        }
        stabilityResetWorkItem = resetItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 60, execute: resetItem)

        if crashCount >= 3 {
            return .safeModeEngaged
        } else if wasRunning {
            return .quitUnexpectedly
        }
        return .none
    }

    /// Clears the crash-loop counter so the *next* launch does not re-engage Safe Mode. Backs the
    /// Advanced Settings "Reset Safe Mode" action; also used directly by
    /// `LifecycleChurnStressTests` to pin the reset path without going through SwiftUI.
    static func resetCrashLoopState() {
        SettingsStore.defaults.set(0, forKey: crashCountKey)
    }

    private static func presentCrashAlertIfNeeded(_ result: CrashCheckResult, runtime: PaperlessSyncRuntime) {
        switch result {
        case .none:
            return
        case .quitUnexpectedly:
            AppDelegate.pendingAlert = {
                let alert = NSAlert()
                alert.messageText = "Paperless Sync Quit Unexpectedly"
                alert.informativeText = "The application appears to have crashed. If this persists, safe mode will engage."
                alert.alertStyle = .warning
                alert.addButton(withTitle: "OK")
                alert.runModal()
            }
        case .safeModeEngaged:
            AppDelegate.pendingAlert = {
                let alert = NSAlert()
                alert.messageText = "Crash Loop Detected"
                alert.informativeText = """
                Paperless Sync has crashed repeatedly on startup. \
                Background monitoring has been paused and the "Start at Login" item has been disabled.
                """
                alert.alertStyle = .critical
                alert.addButton(withTitle: "OK")

                // Show the alert first, then mutate state — so the user always sees the
                // explanation before the login item and monitoring state actually change.
                alert.runModal()

                runtime.monitor.stopMonitoring()
                runtime.generalSettings.autoStartAtLogin = false
                SettingsStore.defaults.set(0, forKey: crashCountKey)
            }
        }
    }

    private mutating func setupTerminationObserver() {
        terminationCancellable = NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .sink { _ in
                Self.clearCrashRunningFlagForShutdown()
            }
    }
}

// periphery:ignore - entry point called from the thin PaperlessSync executable target.
@MainActor
public func runPaperlessSyncApp() {
    PaperlessSyncApp.main()
}
