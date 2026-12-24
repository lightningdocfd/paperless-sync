// SPDX-License-Identifier: GPL-3.0-only
import Foundation

struct FileMonitorDependencies {
    let syncSettings: SyncSettings
    let syncRepo: any SyncRepositoryProtocol
    let permissionManager: PermissionManager
    let fileScanner: any FileScannerProtocol
}
