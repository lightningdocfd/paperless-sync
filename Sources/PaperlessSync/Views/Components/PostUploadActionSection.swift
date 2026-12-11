// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

/// Controls for `SyncSettings.postUploadAction` / `archiveFolderPath` — what happens to the
/// original file once Paperless has confirmed the upload. Extracted out of `SyncRulesView` so
/// that view stays focused on watched folders and exclusions.
struct PostUploadActionSection: View {
    @Bindable var settings: SyncSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SettingsRow("Action") {
                Picker("Action", selection: $settings.postUploadAction) {
                    ForEach(PostUploadAction.allCases, id: \.rawValue) { action in
                        Text(action.label).tag(action.rawValue)
                    }
                }
                .pickerStyle(.menu)
            }

            Text("The original file is only moved or trashed after Paperless confirms the document was stored.")
                .font(.caption)
                .foregroundColor(.secondary)

            if settings.postUploadAction == PostUploadAction.moveToArchive.rawValue {
                archiveFolderRow
            }

            if settings.postUploadAction == PostUploadAction.trash.rawValue {
                Text("Originals are moved to the Trash once Paperless confirms the document was stored.")
                    .font(.caption)
                    .foregroundColor(.orange)
            }

            if let issue = settings.postUploadArchivePathIssue {
                Text(issue)
                    .font(.caption)
                    .foregroundColor(.red)
            }
        }
    }

    private var archiveFolderRow: some View {
        HStack {
            TextField("", text: $settings.archiveFolderPath, prompt: Text("Archive Folder"))
                .labelsHidden()
                .accessibilityLabel(Text("Archive Folder"))
                .textFieldStyle(.roundedBorder)

            Button("Choose…") {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.canCreateDirectories = true

                if panel.runModal() == .OK, let url = panel.url {
                    settings.archiveFolderPath = url.path
                }
            }
        }
    }
}
