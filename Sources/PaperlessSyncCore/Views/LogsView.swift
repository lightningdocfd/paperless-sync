// SPDX-License-Identifier: GPL-3.0-only
import PaperlessSyncShared
import SwiftUI

struct LogsView: View {
    @Bindable var syncSettings: SyncSettings
    let service: MonitoringService
    @Environment(\.dismiss) var dismiss
    @State private var logLines: [String] = []
    @State private var isRefreshing = false
    @State private var searchText = ""
    @State private var refreshCount = 0
    @State private var refreshTask: Task<Void, Never>?

    var filteredLines: [String] {
        if searchText.isEmpty {
            return logLines
        } else {
            return logLines.filter { $0.localizedCaseInsensitiveContains(searchText) }
        }
    }

    var body: some View {
        VStack {
            HStack {
                Text("Diagnostic Logs")
                    .font(.headline)

                Spacer()

                HStack {
                    Image(systemName: "magnifyingglass")
                        .foregroundColor(.secondary)
                    TextField("Search logs...", text: $searchText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 200)
                }
                .padding(.horizontal, 8)

                Toggle("Verbose Logging", isOn: $syncSettings.enableSupportLogging)
                    .help("Enable more detailed logs for troubleshooting. Takes effect immediately.")
                    .font(.subheadline)
                    .padding(.trailing, 8)

                Button {
                    refreshLogs()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .disabled(isRefreshing)

                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(Self.copyText(for: filteredLines), forType: .string)
                } label: {
                    Label(searchText.isEmpty ? "Copy All" : "Copy Filtered", systemImage: "doc.on.doc")
                }
                .disabled(filteredLines.isEmpty)

                Button("Close") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                .buttonStyle(.borderedProminent)
            }
            .padding()
            .background(Color(NSColor.controlBackgroundColor))

            Divider()

            // Log Content
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        if filteredLines.isEmpty {
                            Text(searchText.isEmpty ? "No logs found." : "No matches found for '\(searchText)'.")
                                .foregroundColor(.secondary)
                                .font(.body)
                                .padding()
                        } else {
                            ForEach(Array(filteredLines.enumerated()), id: \.offset) { index, line in
                                Text(line)
                                    .font(.system(.caption, design: .monospaced))
                                    .lineLimit(nil)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .textSelection(.enabled)
                                    .id(index)
                            }
                        }
                    }
                    .padding()
                }
                .background(Color(NSColor.textBackgroundColor))
                .onChange(of: refreshCount) {
                    if !filteredLines.isEmpty && searchText.isEmpty {
                        proxy.scrollTo(filteredLines.count - 1, anchor: .bottom)
                    }
                }
                .onAppear {
                    if !filteredLines.isEmpty {
                        proxy.scrollTo(filteredLines.count - 1, anchor: .bottom)
                    }
                }
            }
        }
        .frame(minWidth: 700, minHeight: 500)
        .onAppear {
            refreshLogs()
        }
    }

    /// Log lines for the clipboard, with credentials redacted and local directories masked.
    nonisolated static func copyText(for lines: [String]) -> String {
        Logger.maskPathsInText(Logger.redact(lines.joined(separator: "\n")))
    }

    private func refreshLogs() {
        refreshTask?.cancel()
        isRefreshing = true
        refreshTask = Task {
            let lines = await service.readRecentLogs(limit: 1000)
            guard !Task.isCancelled else { return }
            self.logLines = lines
            self.refreshCount += 1
            self.isRefreshing = false
        }
    }
}
