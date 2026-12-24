// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import OSLog
import PaperlessSyncShared

/// Resolved connection context (active URL, credentials, custom headers) for talking to Paperless-ngx.
///
/// Shared between `SyncEngine` and the document viewer so primary/secondary failover,
/// SSO-bypass headers, and token refresh behave identically across both parts of the app.
struct PaperlessServerContext: Sendable, Equatable {
    let paperlessURL: String
    let apiToken: String
    let username: String
    let password: String
    let extraHeaders: [String: String]
    let isSecondaryOverride: Bool

    init(
        paperlessURL: String,
        apiToken: String,
        username: String = "",
        password: String = "",
        extraHeaders: [String: String] = [:],
        isSecondaryOverride: Bool = false
    ) {
        self.paperlessURL = paperlessURL
        self.apiToken = apiToken
        self.username = username
        self.password = password
        self.extraHeaders = extraHeaders
        self.isSecondaryOverride = isSecondaryOverride
    }

    /// Validates and returns the parsed HTTP/HTTPS base URL.
    func validatedBaseURL() throws -> URL {
        guard let url = URL(string: paperlessURL) else {
            throw NetworkError.invalidURL
        }
        try validateURLScheme(url)
        return url
    }

    /// Adapts this context into a minimal `UploadConfig` for existing `PaperlessTransport` methods.
    func asUploadConfig() -> UploadConfig {
        UploadConfig(
            paperlessURL: paperlessURL,
            apiToken: apiToken,
            username: username,
            password: password,
            applyFolderTags: false,
            skipDuplicates: false,
            correspondentMappings: [:],
            folderTagRules: [:],
            filenameTagRules: [:],
            filenameCorrespondentRules: [:],
            documentTypeRules: [:],
            postUploadAction: "",
            archiveFolderPath: "",
            extraHeaders: extraHeaders
        )
    }

    /// Resolves the active server endpoint from `ConnectionSettings` and `NetworkMonitor`,
    /// preferring Primary unless Secondary is enabled, non-empty, Primary is unreachable, and
    /// Secondary is reachable.
    @MainActor
    static func resolveActive(
        connectionSettings: ConnectionSettings,
        networkMonitor: NetworkMonitor
    ) -> PaperlessServerContext {
        let useSecondary = connectionSettings.useSecondaryURL
            && !connectionSettings.secondaryPaperlessURL.isEmpty
            && !networkMonitor.isPrimaryReachable
            && networkMonitor.isSecondaryReachable

        let targetURL = useSecondary
            ? connectionSettings.secondaryPaperlessURL
            : connectionSettings.paperlessURL
        let headers = useSecondary
            ? connectionSettings.secondaryHeaders
            : connectionSettings.primaryHeaders

        return PaperlessServerContext(
            paperlessURL: targetURL,
            apiToken: connectionSettings.apiToken,
            username: connectionSettings.username,
            password: connectionSettings.password,
            extraHeaders: headers,
            isSecondaryOverride: useSecondary
        )
    }
}
