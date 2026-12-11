// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

struct CorrespondentSettingsView: View {
    var settings: SyncSettings
    @State private var newFolder = ""
    @State private var newCorrespondent = ""

    var body: some View {
        SettingsPage {
            SettingsCard {
                Label("Folder → Correspondent Mapping", systemImage: "person.text.rectangle")
            } content: {
                if settings.correspondentMappings.isEmpty {
                    ContentUnavailableView(
                        "No Mappings Configured",
                        systemImage: "person.crop.circle.badge.questionmark",
                        description: Text("Add a folder-to-correspondent mapping below.")
                    )
                    .frame(maxWidth: .infinity)
                } else {
                    ForEach(Array(settings.correspondentMappings.keys.sorted()), id: \.self) { folder in
                        HStack {
                            Image(systemName: "folder.fill")
                                .foregroundColor(.blue)
                            Text(folder)
                                .fontWeight(.medium)

                            Image(systemName: "arrow.right")
                                .foregroundColor(.secondary)
                                .font(.caption)

                            Image(systemName: "person.fill")
                                .foregroundColor(.green)
                            Text(settings.correspondentMappings[folder] ?? "")

                            Spacer()

                            Button {
                                settings.removeCorrespondentMapping(folder: folder)
                            } label: {
                                Image(systemName: "trash")
                                    .foregroundColor(.red)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove correspondent mapping for \(folder)")
                        }
                    }
                }
            } footer: {
                Text(
                    "Map watch folder names to Paperless-ngx correspondents. Unmapped folders are not assigned "
                        + "a correspondent (they are still applied as tags when folder tagging is enabled).")
            }

            SettingsCard {
                HStack {
                    TextField("", text: $newFolder, prompt: Text("Folder Name"))
                        .labelsHidden()
                        .accessibilityLabel(Text("Folder Name"))
                        .textFieldStyle(.roundedBorder)

                    Image(systemName: "arrow.right")
                        .foregroundColor(.secondary)

                    TextField("", text: $newCorrespondent, prompt: Text("Correspondent"))
                        .labelsHidden()
                        .accessibilityLabel(Text("Correspondent"))
                        .textFieldStyle(.roundedBorder)

                    Button("Add") {
                        let folder = newFolder.trimmingCharacters(in: .whitespaces)
                        let corr = newCorrespondent.trimmingCharacters(in: .whitespaces)
                        if !folder.isEmpty && !corr.isEmpty {
                            settings.setCorrespondentMapping(folder: folder, correspondent: corr)
                            newFolder = ""
                            newCorrespondent = ""
                        }
                    }
                    .disabled(
                        newFolder.trimmingCharacters(in: .whitespaces).isEmpty
                            || newCorrespondent.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }
}
