// SPDX-License-Identifier: GPL-3.0-only
import CoreLocation
import Foundation

struct NetworkMonitorDependencies {
    let connectionSettings: ConnectionSettings
    let syncSettings: SyncSettings
    /// Location authorization as the pause logic sees it; nil reads the system value.
    var locationAuthorization: (@MainActor () -> CLAuthorizationStatus)?
}
