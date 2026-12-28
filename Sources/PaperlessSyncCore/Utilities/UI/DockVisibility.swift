// SPDX-License-Identifier: GPL-3.0-only
import AppKit

/// The parts of `NSApplication` that showing or removing the Dock icon touches.
@MainActor
protocol DockPresenting: AnyObject {
    @discardableResult
    func setActivationPolicy(_ activationPolicy: NSApplication.ActivationPolicy) -> Bool
    var windows: [NSWindow] { get }
    var keyWindow: NSWindow? { get }
    func activate()
}

extension NSApplication: DockPresenting {}

/// Applies the Show in Dock setting. The app is `LSUIElement`, so it has no Dock icon until asked.
@MainActor
enum DockVisibility {
    /// Changing the activation policy can deactivate the app and order its windows out, so windows
    /// that were on screen are brought back once AppKit has finished the change.
    ///
    /// Returns the task doing that, or nil when nothing was on screen (as at launch).
    @discardableResult
    static func apply(showInDock: Bool, to app: any DockPresenting = NSApplication.shared) -> Task<Void, Never>? {
        // Status item windows cannot become main, so they are left alone.
        var onScreen = app.windows.filter { $0.isVisible && $0.canBecomeMain }
        // The key window goes last so it ends up in front.
        if let key = app.keyWindow, let index = onScreen.firstIndex(where: { $0 === key }) {
            onScreen.append(onScreen.remove(at: index))
        }

        app.setActivationPolicy(showInDock ? .regular : .accessory)

        guard !onScreen.isEmpty else { return nil }
        let restored = onScreen
        return Task { @MainActor in
            app.activate()
            for window in restored {
                window.makeKeyAndOrderFront(nil)
            }
        }
    }
}
