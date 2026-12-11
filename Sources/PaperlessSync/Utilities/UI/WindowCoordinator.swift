// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import SwiftUI

/// Protocol defining window management operations.
@MainActor
protocol WindowCoordinating {
    func openMainWindow(controller: AppController)
}

/// Handles NSWindow lifecycle and navigation for the application.
@MainActor
class WindowCoordinator: WindowCoordinating {
    private var mainWindow: NSWindow?
    private var closeObserver: NSObjectProtocol?

    /// A window is reused while it is on screen or miniaturized; only a closed one is dropped.
    nonisolated static func shouldReuse(isVisible: Bool, isMiniaturized: Bool) -> Bool {
        isVisible || isMiniaturized
    }

    init() {}

    func openMainWindow(controller: AppController) {
        if let existing = mainWindow {
            if Self.shouldReuse(isVisible: existing.isVisible, isMiniaturized: existing.isMiniaturized) {
                if existing.isMiniaturized { existing.deminiaturize(nil) }
                existing.makeKeyAndOrderFront(nil)
                NSApp.activate()
                return
            }
            mainWindow = nil
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 600),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered, defer: false)
        
        // Prevent zombie pointer crash by explicitly managing lifecycle
        window.isReleasedWhenClosed = false
        // Minimum on the *content* area, matching MainWindowView's `.frame(minWidth: 700, minHeight:
        // 550)`. `minSize` is a frame size, and the title bar with the tab strip is 52pt on macOS 26,
        // so a 550pt frame minimum left a 518pt content area: the SwiftUI root overflowed by 32pt,
        // was centred, and the top of every tab (the History toolbar) slid under the tab bar.
        window.contentMinSize = NSSize(width: 700, height: 550)
        window.title = "Paperless Sync"

        // Persist the window size/position between launches. `setFrameAutosaveName` restores a saved
        // frame as a side effect and autosaves later changes; center only when nothing is saved.
        let autosaveName = "PaperlessSyncMainWindow"
        let hasSavedFrame = UserDefaults.standard.string(forKey: "NSWindow Frame \(autosaveName)") != nil
        window.setFrameAutosaveName(autosaveName)
        if !hasSavedFrame {
            window.center()
        }

        window.contentView = NSHostingView(rootView: MainWindowView(controller: controller))
        // Dropping the content view on close stops the closed window's view tree from observing.
        if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
        closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { [weak window] _ in
            MainActor.assumeIsolated {
                window?.contentView = nil
            }
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        
        self.mainWindow = window
    }
    
    // periphery:ignore - test hook: WindowCoordinator's own implementation, kept for
    // MainWindowLayoutTests; the WindowCoordinating protocol requirement was removed in phase 1
    func closeMainWindow() {
        mainWindow?.close()
        mainWindow = nil
    }
}
