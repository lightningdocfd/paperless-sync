// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// The project's public web addresses.
enum ProjectLinks {
    private static let repository = "https://github.com/lightningdocfd/paperless-sync"

    static let releases = page("/releases")
    static let newIssue = page("/issues/new")
    static let securityReport = page("/security/advisories/new")
    static let license = page("/blob/main/LICENSE")
    static let latestReleaseAPI = url("https://api.github.com/repos/lightningdocfd/paperless-sync/releases/latest")

    /// The source of the given release, or the repository when the version is unknown.
    static func source(version: String?) -> URL {
        guard let version, AppVersion(version) != nil else { return page("") }
        return page("/tree/v\(version)")
    }

    /// True for an https page under this repository's releases.
    static func isReleasePage(_ url: URL) -> Bool {
        url.scheme == "https" && url.host == "github.com" && url.user == nil && url.port == nil
            && url.path.hasPrefix("/lightningdocfd/paperless-sync/releases/")
            && !url.pathComponents.contains("..")
    }

    private static func page(_ path: String) -> URL { url(repository + path) }

    private static func url(_ text: String) -> URL {
        guard let url = URL(string: text) else { preconditionFailure("Invalid project URL") }
        return url
    }
}
