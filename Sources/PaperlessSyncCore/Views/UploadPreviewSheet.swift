// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

struct UploadPreviewSheet: View {
    let preview: UploadPreview?
    let errorMessage: String?
    let isLoading: Bool
    /// Dismisses the sheet. Without this the sheet has no exit path and traps the window.
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Upload Preview")
                    .font(.title2)
                    .fontWeight(.semibold)

                Spacer()

                Button(action: onDismiss) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.secondary)
                        .help("Close Preview")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close Preview")
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if isLoading {
                        VStack(alignment: .center, spacing: 10) {
                            ProgressView()
                            Text("Evaluating upload rules...")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                    } else if let errorMessage {
                        Text(errorMessage)
                            .foregroundColor(.red)
                    } else if let preview {
                        previewRow(title: "File", value: preview.filename)
                        previewRow(
                            title: "Queue Status",
                            value: HistoryView.labelForStatus(QueueStatus(rawValue: preview.status) ?? .unknown)
                        )
                        previewRow(title: "Target Server", value: preview.targetServer)
                        previewRow(
                            title: "Outcome",
                            value: preview.outcome == .ready ? "Ready to upload" : "Likely skip"
                        )
                        if let outcomeReason = preview.outcomeReason {
                            previewRow(title: "Notes", value: outcomeReason)
                        }
                        previewRow(
                            title: "Tags",
                            value: preview.tags.isEmpty ? "None" : preview.tags.joined(separator: ", ")
                        )
                        previewRow(title: "Correspondent", value: preview.correspondent ?? "None")
                        previewRow(title: "Document Type", value: preview.documentType ?? "None")
                        previewRow(
                            title: "Post-Upload Action",
                            value: PostUploadAction(rawValue: preview.postUploadAction)?.label ?? preview.postUploadAction
                        )
                        if let archiveFolderPath = preview.archiveFolderPath {
                            previewRow(title: "Archive Folder", value: archiveFolderPath)
                        }
                        previewRow(
                            title: "Dedup",
                            value: dedupLabel(for: preview)
                        )
                        if let computedHash = preview.computedHash {
                            previewRow(title: "SHA256", value: computedHash)
                        }
                    } else {
                        Text("No preview available.")
                            .foregroundColor(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Divider()

            HStack {
                Spacer()
                Button("Done", action: onDismiss)
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 520, height: 360)
    }

    @ViewBuilder
    private func previewRow(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundColor(.secondary)
            Text(value)
                .textSelection(.enabled)
        }
    }

    private func dedupLabel(for preview: UploadPreview) -> String {
        switch (preview.localDedupEnabled, preview.serverDedupEnabled) {
        case (true, true):
            return "Local + server-side"
        case (true, false):
            return "Local only"
        case (false, true):
            return "Server-side only"
        case (false, false):
            return "Disabled"
        }
    }
}
