// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import PaperlessSyncShared
import SwiftUI

/// Standard App Delegate to manage lifecycle events and the native Status Bar Item.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static var controllerProvider: (@MainActor () -> AppController)?
    static var pendingAlert: (@MainActor () -> Void)?

    /// Weak reference to whichever `AppDelegate` instance is currently live — set by `init()` so
    /// it is valid even before `applicationDidFinishLaunching` runs. Lets `PaperlessSyncApp`'s
    /// scheduled SIGTERM termination read `isTerminationInFlight` (via the `isTerminationInFlight`
    /// static below) without holding a strong reference of its own, and lets tests construct a
    /// standalone `AppDelegate()` and have it observed the same way the real `NSApp.delegate`
    /// would be. Weak, not unowned: a test instance that goes out of scope must not leave a
    /// dangling pointer for a later test's static read.
    private static weak var current: AppDelegate?

    // periphery:ignore - keeps the NSStatusItem it owns alive for the app's lifetime; nothing else
    // retains StatusMenuManager once this is assigned in applicationDidFinishLaunching.
    private var statusMenuManager: StatusMenuManager?

    /// Guards against replying to `applicationShouldTerminate` twice. AppKit can invoke this
    /// method again while a `.terminateLater` reply is still outstanding (e.g. a second Quit),
    /// and without this flag each call would spawn its own `Task` racing to call
    /// `NSApp.reply(toApplicationShouldTerminate:)` — a second reply while none is expected is
    /// documented AppKit misuse.
    private var isTerminationInFlight = false

    /// `true` while a termination request (SIGTERM or a manual Quit) has replied `.terminateLater`
    /// and is still waiting on `controller.shutdownAndWait()`. `PaperlessSyncApp.performGracefulTermination`
    /// checks this immediately before calling `NSApp.terminate(nil)` so a SIGTERM racing an
    /// already-in-flight termination — a second SIGTERM, or one racing a manual Quit whose reply is
    /// still pending — never starts a second, overlapping shutdown/reply sequence. Reading this
    /// instead of relying on `applicationShouldTerminate`'s own re-entrancy guard matters because
    /// that guard only fires if AppKit calls `applicationShouldTerminate` again; a redundant call to
    /// `NSApp.terminate(nil)` itself is better avoided altogether.
    @MainActor
    static var isTerminationInFlight: Bool {
        current?.isTerminationInFlight ?? false
    }

    override init() {
        super.init()
        Self.current = self
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let controllerProvider = Self.controllerProvider else {
            Logger.fault("CRITICAL: AppDelegate.controllerProvider not set during bootstrap. App cannot start.", log: .general)
            return
        }
        let controller = controllerProvider()
        controller.generalSettings.applyDockVisibility()
        statusMenuManager = StatusMenuManager(controller: controller)
        
        if let alert = Self.pendingAlert {
            alert()
            Self.pendingAlert = nil
        }
    }

    /// A click on the Dock icon opens the main window on the tab last shown. Without the Dock icon,
    /// AppKit's own handling is left as it was. Returning `false` tells AppKit not to open anything itself.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard let controller = Self.controllerProvider?(), controller.generalSettings.showInDock else { return true }
        controller.openWindow(tab: controller.uiOrchestrator.selectedTab)
        return false
    }

    /// Without this, quitting was fire-and-forget: StatusMenuManager called
    /// `controller.shutdown()` then `NSApp.terminate(nil)` immediately, so `syncEngine.stop()`,
    /// monitor teardown, and `dbManager.close()` rarely got to run before the process exited.
    /// Replying `.terminateLater` and awaiting the bounded shutdown here gives them a real
    /// chance to finish first.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isTerminationInFlight else {
            // A reply is already pending for an earlier terminate request; don't send a second.
            return .terminateLater
        }
        guard let controller = Self.controllerProvider?() else {
            // AppKit terminates immediately, so cancel any armed SIGTERM backstop to leave nothing pending.
            PaperlessSyncApp.cancelGracefulTerminationDeadlineBackstop()
            return .terminateNow
        }
        isTerminationInFlight = true

        // Extend the SIGTERM backstop now that `shutdownAndWait`'s own clock starts. Also records that
        // a shutdown is in flight, so a later SIGTERM arms a shutdown-relative deadline.
        // See `armGracefulTerminationDeadlineBackstop()`.
        PaperlessSyncApp.extendDeadlineBackstopForShutdown()

        Task { @MainActor [weak self] in
            await controller.shutdownAndWait()
            // Cancel before replying: a clean, on-time shutdown must never race a stale force-exit
            // timer armed for a shutdown that, by this point, has already finished.
            PaperlessSyncApp.cancelGracefulTerminationDeadlineBackstop()
            NSApp.reply(toApplicationShouldTerminate: true)
            self?.isTerminationInFlight = false
        }

        return .terminateLater
    }
}
