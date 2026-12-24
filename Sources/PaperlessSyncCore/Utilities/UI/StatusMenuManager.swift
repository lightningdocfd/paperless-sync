// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import PaperlessSyncShared
import SwiftUI

/// Manages the native macOS Status Bar Item (Menu Bar Icon).
/// Implements NSMenuDelegate to update items ONLY when the menu is opened.
/// This prevents background updates from crashing the menu during event tracking.
@MainActor
final class StatusMenuManager: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    internal let menu: NSMenu
    
    // UI Elements (Cached)
    private let statusMenuItem = NSMenuItem(title: "Status: Initializing...", action: nil, keyEquivalent: "")
    /// Compact summary line, e.g. "3 pending · 1 awaiting · last upload 2 min ago". Visible
    /// whenever `GeneralSettings.showMenuBarBadge` is on — unlike the badge line it replaced,
    /// which additionally required `pendingCount > 0 || failedCount > 0`, this one always has a
    /// "last upload ..." fallback so it is shown any time the setting is enabled, even at idle.
    private let summaryMenuItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let progressMenuItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let syncItem = NSMenuItem(title: "Sync Now", action: #selector(syncNow), keyEquivalent: "s")
    private let pauseItem = NSMenuItem(title: "Pause Monitoring", action: #selector(togglePause), keyEquivalent: "p")
    
    // periphery:ignore - held only to keep the observation alive
    private var observationToken: ObservationToken?
    private let controller: AppController
    
    init(controller: AppController) {
        self.controller = controller
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.statusItem = item
        let m = NSMenu()
        self.menu = m
        super.init()
        setupMenu()
        setupObservers()
    }

    private func setupMenu() {
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "doc.text.viewfinder", accessibilityDescription: "Paperless Sync")
        }

        // Build the Menu
        menu.delegate = self // CRITICAL: We update items lazily
        menu.autoenablesItems = false
        
        // 1. Status Info
        statusMenuItem.isEnabled = false
        menu.addItem(statusMenuItem)

        summaryMenuItem.isEnabled = false
        summaryMenuItem.isHidden = true
        menu.addItem(summaryMenuItem)
        
        progressMenuItem.isEnabled = false
        progressMenuItem.isHidden = true
        menu.addItem(progressMenuItem)
        
        menu.addItem(NSMenuItem.separator())
        
        // 2. Controls
        syncItem.target = self
        menu.addItem(syncItem)
        
        pauseItem.target = self
        menu.addItem(pauseItem)
        
        menu.addItem(NSMenuItem.separator())
        
        // 3. Windows
        // "y" (Safari's History shortcut), not "h" — Cmd+H is the system-reserved Hide shortcut.
        let historyItem = NSMenuItem(title: "History...", action: #selector(openHistory), keyEquivalent: "y")
        historyItem.target = self
        menu.addItem(historyItem)
        
        let statsItem = NSMenuItem(title: "Stats...", action: #selector(openStats), keyEquivalent: "")
        statsItem.target = self
        menu.addItem(statsItem)
        
        let settingsItem = NSMenuItem(title: "Settings...", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)
        
        menu.addItem(NSMenuItem.separator())
        
        // 4. Quit
        let quitItem = NSMenuItem(title: "Quit Paperless Sync", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
        
        statusItem.menu = menu
    }
    
    private func setupObservers() {
        // Only observe state for the ICON (Visible at all times)
        // We do NOT update menu items here.
        let ui = controller.uiOrchestrator
        observationToken = observeChanges(
            emitInitial: true, { (ui.pauseReason, ui.isSyncing, ui.failedCount, ui.dbOpenFailed) },
            onChange: { [weak self] pauseReason, isSyncing, failedCount, dbOpenFailed in
                self?.updateIcon(
                    pauseReason: pauseReason, isSyncing: isSyncing, failedCount: failedCount, dbOpenFailed: dbOpenFailed)
            })
    }
    
    // MARK: - NSMenuDelegate (Lazy Updates)
    
    /// Called immediately before the menu opens.
    /// This is the SAFEST place to update menu items.
    func menuNeedsUpdate(_ menu: NSMenu) {
        Logger.trace("Menu opening - Fetching state")
        
        let pauseReason = controller.uiOrchestrator.pauseReason
        Logger.trace("State: paused=\(pauseReason != nil)")
        
        let isSyncing = controller.uiOrchestrator.isSyncing
        Logger.trace("State: syncing=\(isSyncing)")
        
        let failedCount = controller.uiOrchestrator.failedCount
        Logger.trace("State: failed=\(failedCount)")
        
        let pendingCount = controller.uiOrchestrator.pendingCount
        Logger.trace("State: pending=\(pendingCount)")
        
        let progress = controller.uiOrchestrator.uploadProgress
        Logger.trace("State: progress=\(progress != nil)")
        
        // 1. Update Status Text + coloured status dot
        let status = Self.statusPresentation(
            pauseReason: pauseReason, failedCount: failedCount, isSyncing: isSyncing,
            dbOpenFailed: controller.uiOrchestrator.dbOpenFailed)
        statusMenuItem.title = status.title
        let statusColor = status.color
        statusMenuItem.image = Self.dotImage(color: statusColor)
        Logger.trace("Updated Status Text")

        // 2. Update the compact summary line, e.g. "3 pending · 1 awaiting · last upload 2 min ago".
        if controller.generalSettings.showMenuBarBadge {
            summaryMenuItem.title = summaryLine(pendingCount: pendingCount)
            summaryMenuItem.isHidden = false
        } else {
            summaryMenuItem.isHidden = true
        }
        Logger.trace("Updated Summary")
        
        // 3. Update Progress
        if let progress {
            progressMenuItem.title = Self.progressTitle(filename: progress.filename, fraction: progress.fraction)
            progressMenuItem.isHidden = false
        } else {
            progressMenuItem.isHidden = true
        }
        Logger.trace("Updated Progress")
        
        // 4. Update Controls
        syncItem.isEnabled = HistoryView.canForceSync(
            pauseReason: pauseReason, isSyncing: isSyncing, isSafeMode: controller.isSafeModeEnabled,
            dbOpenFailed: controller.uiOrchestrator.dbOpenFailed)
        // Title must track the user's own request, not `pauseReason != nil` — that is also true
        // for an automatic pause (offline, low power, ...), and togglePause() branches on the
        // manual flag: showing "Resume Monitoring" while auto-paused let a click pause further
        // instead of resuming anything.
        pauseItem.title = controller.isManuallyPaused ? "Resume Monitoring" : "Pause Monitoring"
        Logger.trace("Updated Controls - Menu Ready")
    }
    
    struct StatusPresentation {
        let title: String
        let color: NSColor
        // periphery:ignore - read by the menu rendering in tests
        let isError: Bool
    }

    /// Menu status title and dot colour; a database that failed to open outranks every other state.
    nonisolated static func statusPresentation(
        pauseReason: AppPauseReason?, failedCount: Int, isSyncing: Bool, dbOpenFailed: Bool
    ) -> StatusPresentation {
        if dbOpenFailed { return StatusPresentation(title: "Database unavailable", color: .systemRed, isError: true) }
        if let pauseReason { return StatusPresentation(title: pauseReason.menuStatusPrefix, color: .systemOrange, isError: false) }
        if failedCount > 0 { return StatusPresentation(title: "\(failedCount) Failed", color: .systemRed, isError: false) }
        if isSyncing { return StatusPresentation(title: "Syncing...", color: .systemBlue, isError: false) }
        return StatusPresentation(title: "Idle", color: .systemGreen, isError: false)
    }

    /// Upload progress line with the filename capped so a long name cannot widen the menu.
    nonisolated static func progressTitle(filename: String, fraction: Double) -> String {
        let shown = filename.count > 40 ? String(filename.prefix(39)) + "…" : filename
        return "↑ \(shown) (\(Int(fraction * 100))%)"
    }

    /// Builds the compact summary line from in-memory observable state only — same rule as the
    /// rest of `menuNeedsUpdate`: no database access here (see `UIResponsivenessTests
    /// .testStatusMenuRefreshDoesNotStallMainActor`, which measures this against a 100k-row
    /// queue and expects it to be independent of queue size by construction). The "last upload"
    /// time is read from `uiOrchestrator.lastUploadAt`, which `AppController.refreshState()`
    /// already keeps populated off the main actor — not a new query.
    private func summaryLine(pendingCount: Int) -> String {
        var parts: [String] = []
        if pendingCount > 0 {
            parts.append("\(pendingCount) pending")
        }
        let awaitingCount = controller.uiOrchestrator.awaitingConfirmationCount
        if awaitingCount > 0 {
            parts.append("\(awaitingCount) awaiting")
        }
        parts.append(lastUploadDescription)
        return parts.joined(separator: " · ")
    }

    private var lastUploadDescription: String {
        guard let lastDone = controller.uiOrchestrator.lastUploadAt else {
            return "no uploads yet"
        }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        let relative = formatter.localizedString(for: lastDone, relativeTo: Date())
        return "last upload \(relative)"
    }

    /// A small solid-colour dot rendered from the `circle.fill` SF Symbol, used as the status
    /// menu item's leading image so the state reads at a glance without relying on emoji glyphs
    /// embedded in the title text.
    private static func dotImage(color: NSColor) -> NSImage? {
        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 8, weight: .regular)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        return NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(symbolConfig)
    }

    private func updateIcon(pauseReason: AppPauseReason?, isSyncing: Bool, failedCount: Int, dbOpenFailed: Bool) {
        guard let button = statusItem.button else { return }
        
        if dbOpenFailed {
            button.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Database unavailable")
        } else if pauseReason != nil {
            button.image = NSImage(systemSymbolName: "pause.circle", accessibilityDescription: "Paused")
        } else if failedCount > 0 {
            // A distinct symbol from the idle icon makes "needs attention" visible at a glance.
            button.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Attention")
        } else if isSyncing {
            button.image = NSImage(systemSymbolName: "arrow.triangle.2.circlepath", accessibilityDescription: "Syncing")
        } else {
            button.image = NSImage(systemSymbolName: "doc.text.viewfinder", accessibilityDescription: "Idle")
        }
    }
    
    // MARK: - Actions
    
    @objc private func syncNow() {
        Logger.trace("Menu Action: Sync Now")
        guard !controller.uiOrchestrator.dbOpenFailed else { return }
        controller.syncNow()
    }
    
    @objc private func togglePause() {
        Logger.trace("Menu Action: Toggle Pause")
        controller.togglePause()
    }
    
    @objc private func openHistory() {
        Logger.trace("Menu Action: Open History")
        controller.openWindow(tab: .history)
    }
    
    @objc private func openStats() {
        Logger.trace("Menu Action: Open Stats")
        controller.openWindow(tab: .stats)
    }
    
    @objc private func openSettings() {
        Logger.trace("Menu Action: Open Settings")
        controller.openWindow(tab: .settings)
    }
    
    @objc private func quitApp() {
        Logger.trace("Menu Action: Quit App")
        // Shutdown itself is driven from AppDelegate.applicationShouldTerminate(_:), which
        // replies .terminateLater and awaits AppController.shutdownAndWait(); calling
        // controller.shutdown() here too would race it.
        NSApp?.terminate(nil)
    }
}
