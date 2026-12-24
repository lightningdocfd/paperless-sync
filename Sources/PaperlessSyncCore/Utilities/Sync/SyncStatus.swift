// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Observation

/// Shared status for the sync engine and UI.
@MainActor
@Observable
class SyncStatus {
    var isSyncing = false
    var uploadProgress: UploadProgress?
    var authPauseActive = false
    var engineStalled = false
    
    init() {}
}
