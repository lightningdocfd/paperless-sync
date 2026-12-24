// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Foundation
import OSLog
import PaperlessSyncShared

/// History's links to an uploaded document on the Paperless-ngx server.
extension AppController {
    enum DocumentLinkError: LocalizedError {
        case noServerConfigured
        case previewUnavailable

        var errorDescription: String? {
            switch self {
            case .noServerConfigured: "No Paperless server is configured."
            case .previewUnavailable: "Preview is unavailable in this build."
            }
        }
    }

    /// The server Paperless Sync is currently syncing against (primary, or secondary after failover).
    private func activeServerContext() throws -> PaperlessServerContext {
        let context = PaperlessServerContext.resolveActive(
            connectionSettings: connectionSettings,
            networkMonitor: networkMonitor
        )
        guard !context.paperlessURL.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw DocumentLinkError.noServerConfigured
        }
        return context
    }

    /// The document's page in the Paperless web UI, or nil when no valid server URL is set.
    func paperlessWebURL(documentID: Int) -> URL? {
        guard let baseURL = try? activeServerContext().validatedBaseURL() else { return nil }
        return PaperlessDocumentLink.webURL(baseURL: baseURL, documentID: documentID)
    }

    /// Opens the document in the default browser.
    func openDocumentInPaperless(documentID: Int) {
        guard let url = paperlessWebURL(documentID: documentID) else {
            Logger.warning("Cannot open document \(documentID): no valid Paperless URL", log: .general)
            if !SettingsStore.isRunningTests {
                let alert = NSAlert()
                alert.messageText = "Cannot Open in Paperless"
                alert.informativeText = "No valid Paperless server URL is configured. Check Settings > Connection."
                alert.runModal()
            }
            return
        }
        NSWorkspace.shared.open(url)
    }

    /// Downloads the document's preview into memory for the History preview sheet.
    func fetchDocumentPreview(documentID: Int) async throws -> DocumentPreviewContent {
        guard let paperlessClient else { throw DocumentLinkError.previewUnavailable }
        let context = try activeServerContext()
        return try await paperlessClient.fetchDocumentPreview(documentID: documentID, context: context)
    }
}
