// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Foundation
import Observation
import SwiftUI

/// Orchestrates UI state, window management, system notifications, and status menu updates.
/// Routes lifecycle notifications (app termination, workspace sleep) to AppController.
@MainActor
@Observable
class UIOrchestrator {
    var selectedTab: MainWindowView.Tab = .settings

    // Status Menu & Dashboard State
    var isSyncing = false
    var isPaused = false
    var pauseReason: AppPauseReason?
    var pendingCount = 0
    var failedCount = 0
    /// Uploads whose bytes the server holds but whose consume task has not settled. Tracked apart
    /// from `pendingCount` so a parked upload is visible rather than silently absent from both the
    /// pending and the completed figures.
    var awaitingConfirmationCount = 0
    var uploadProgress: UploadProgress?
    /// When the most recent upload finished, from the database, so rows outside the History window still count.
    var lastUploadAt: Date?
    var wasDbReset = false
    /// The database could not be opened at launch, so nothing is queued, deduplicated or recorded.
    var dbOpenFailed = false
    /// The queue is at its row limit and is refusing new files.
    var queueFull = false

    /// Every file excluded in History, from the database, so none is lost outside the History window.
    var excludedUploads: [QueueItem] = []

    /// Row ids selected in History. Held here, not in the view, because the ids belong to one database file.
    var historySelection = Set<QueueItem.ID>()

    /// True while a restore swaps the database file; a refresh that lands then may hold the old rows.
    var isSwappingDatabase = false

    /// Forgets every row id on screen. After a restore the same id can name a different file.
    func dropHistoryRowIDs() {
        historySelection = []
        excludedUploads = []
    }

    /// Called once the database has been (re)opened successfully from the app, e.g. after a restore.
    func databaseDidOpen() {
        dbOpenFailed = false
    }

    private let windowCoordinator: any WindowCoordinating

    init(windowCoordinator: any WindowCoordinating) {
        self.windowCoordinator = windowCoordinator
    }

    func openWindow(tab: MainWindowView.Tab, controller: AppController) {
        self.selectedTab = tab
        windowCoordinator.openMainWindow(controller: controller)
    }

}
