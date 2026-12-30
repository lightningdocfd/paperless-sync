// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore

extension DatabaseManager {
    /// Both halves of a restore in one call; the app runs them apart to save its rescan cutoff in between.
    func restoreDatabase(from sourceUrl: URL) throws {
        try installRestore(stageRestore(from: sourceUrl))
    }
}
