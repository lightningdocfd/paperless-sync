// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI
import UniformTypeIdentifiers

/// Normalizes a typed watch-folder path and accepts it only if it names an existing directory.
enum WatchPathInput {
    static func normalizedDirectoryURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let expanded = (trimmed as NSString).expandingTildeInPath
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: expanded, isDirectory: &isDirectory),
            isDirectory.boolValue
        else { return nil }
        return URL(fileURLWithPath: expanded, isDirectory: true)
    }
}

struct SyncRulesView: View {
    var settings: SyncSettings
    private let fileMonitor: FileMonitor
    @State private var newPath = ""
    @State private var activeScans = 0
    private var isScanning: Bool { activeScans > 0 }
    @State private var addError: String?
    @State private var pathPendingRemoval: String?
    @State private var readability: [String: Bool] = [:]
    @State private var promptQueue = ExistingFilesPromptQueue()
    @State private var countTasks: [String: Task<Void, Never>] = [:]
    @State private var uploadScans: [String: Task<Void, Never>] = [:]

    init(settings: SyncSettings, fileMonitor: FileMonitor) {
        self.settings = settings
        self.fileMonitor = fileMonitor
    }

    var body: some View {
        SettingsPage {
            SettingsCard {
                Label("Watched Folders", systemImage: "folder.badge.plus")
            } content: {
                if settings.watchPaths.isEmpty && settings.unavailableWatchPaths.isEmpty {
                    ContentUnavailableView(
                        "No Watch Folders Configured",
                        systemImage: "folder.badge.questionmark",
                        description: Text("Drag & drop folders here, or add one below.")
                    )
                    .frame(maxWidth: .infinity)
                    .onDrop(of: [.fileURL], isTargeted: nil) { providers in
                        handleDrop(providers: providers)
                    }
                } else {
                    ForEach(settings.watchPaths, id: \.self) { path in
                        HStack {
                            let isReadable = readability[path] ?? true
                            Image(systemName: isReadable ? "folder.fill" : "exclamationmark.triangle.fill")
                                .foregroundColor(isReadable ? .blue : .red)
                                .help(isReadable ? "Accessible" : "No Read Permission - Check Full Disk Access")

                            Text(path)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .foregroundColor(isReadable ? .primary : .red)

                            Spacer()
                            Button {
                                pathPendingRemoval = path
                            } label: {
                                Image(systemName: "trash")
                                    .foregroundColor(.red)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove watch folder")
                        }
                    }
                    .onDrop(of: [.fileURL], isTargeted: nil) { providers in
                        handleDrop(providers: providers)
                    }
                }

                ForEach(settings.unavailableWatchPaths, id: \.self) { path in
                    HStack {
                        Image(systemName: "externaldrive.badge.exclamationmark")
                            .foregroundColor(.orange)
                            .help("Unavailable - the folder or its volume could not be found; it resumes if it returns")
                        Text(path)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundColor(.secondary)
                        Text("Unavailable")
                            .font(.caption)
                            .foregroundColor(.orange)
                        Spacer()
                        Button {
                            pathPendingRemoval = path
                        } label: {
                            Image(systemName: "trash")
                                .foregroundColor(.red)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Remove unavailable watch folder")
                    }
                }

                HStack {
                    TextField("", text: $newPath, prompt: Text("Path"))
                        .labelsHidden()
                        .accessibilityLabel(Text("Watch Folder Path"))
                        .textFieldStyle(.roundedBorder)

                    Button("Add") {
                        guard let url = WatchPathInput.normalizedDirectoryURL(newPath) else {
                            addError = "\(newPath.trimmingCharacters(in: .whitespacesAndNewlines)) is not an existing folder."
                            return
                        }
                        if settings.addWatchPath(url) {
                            newPath = ""
                            addError = nil
                            offerExistingFiles(in: url)
                        } else {
                            addError = "Could not add \(url.path). Check that the folder exists and is accessible."
                        }
                    }
                    .disabled(newPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    Button("Browse...") {
                        let panel = NSOpenPanel()
                        panel.canChooseFiles = false
                        panel.canChooseDirectories = true
                        panel.allowsMultipleSelection = true

                        if panel.runModal() == .OK {
                            let failed = panel.urls.filter { !settings.addWatchPath($0) }
                            panel.urls.filter { !failed.contains($0) }.forEach(offerExistingFiles)
                            addError = failed.isEmpty
                                ? nil : "Could not add: " + failed.map(\.lastPathComponent).joined(separator: ", ")
                        }
                    }

                    Button {
                        runScan { await fileMonitor.forceScan() }
                    } label: {
                         if isScanning {
                             ProgressView().controlSize(.small)
                         } else {
                             Image(systemName: "arrow.clockwise")
                         }
                    }
                    .disabled(!rescanEnabled)
                    .help("Scan watched folders now")
                    .accessibilityLabel("Scan watched folders now")

                    Button {
                        let threshold = Date().addingTimeInterval(-14 * 24 * 60 * 60)
                        runScan { await fileMonitor.forceScan(threshold: threshold) }
                    } label: {
                         if isScanning {
                             ProgressView().controlSize(.small)
                         } else {
                             Image(systemName: "calendar.badge.clock")
                         }
                    }
                    .disabled(!rescanEnabled)
                    .help("Rescan files from the last 14 days")
                    .accessibilityLabel("Rescan files from the last 14 days")
                }

                if let addError {
                    Text(addError)
                        .font(.caption)
                        .foregroundColor(.red)
                }
            }

            SettingsCard {
                Label("What to Upload", systemImage: "checklist")
            } content: {
                ExclusionSettingsView(settings: settings, fileMonitor: fileMonitor)
            }

            SettingsCard {
                Label("After Upload", systemImage: "arrow.up.doc")
            } content: {
                PostUploadActionSection(settings: settings)
            }
        }
        .task(id: settings.watchPaths) {
            let paths = settings.watchPaths
            readability = await Task.detached { FolderReadability.snapshot(of: paths) }.value
        }
        .onDisappear {
            countTasks.values.forEach { $0.cancel() }
            countTasks.removeAll()
        }
        .confirmationDialog(
            promptQueue.current?.title ?? "Upload existing files?",
            isPresented: Binding(
                get: { promptQueue.current != nil },
                set: { if !$0 { promptQueue.dismissCurrent() } }
            ),
            presenting: promptQueue.current
        ) { prompt in
            Button("Upload") {
                if promptQueue.isStillWatched(watchPaths: settings.watchPaths) {
                    uploadScans[prompt.path] = runScan {
                        await fileMonitor.forceScan(threshold: nil, watchPaths: [prompt.path])
                    }
                }
            }
            Button("Skip", role: .cancel) {}
        } message: { _ in
            Text("Skipping keeps only files added or changed from now on.")
        }
        .confirmationDialog(
            "Stop watching this folder?",
            isPresented: Binding(
                get: { pathPendingRemoval != nil },
                set: { if !$0 { pathPendingRemoval = nil } }
            ),
            presenting: pathPendingRemoval
        ) { path in
            Button("Remove", role: .destructive) {
                remove(path)
                promptQueue.remove(path: path)
                countTasks[path]?.cancel()
                countTasks[path] = nil
                pathPendingRemoval = nil
            }
            Button("Cancel", role: .cancel) { pathPendingRemoval = nil }
        } message: { path in
            Text("""
                \(path) will no longer be monitored, and its files still waiting to upload are removed from the queue. \
                Uploads already started are still finished, including the After Upload action. \
                Removing the folder does not delete or move any files.
                """)
        }
    }

    private var rescanEnabled: Bool {
        RescanControlPolicy.isEnabled(
            watchPaths: settings.watchPaths, unavailableFolders: settings.unavailableWatchPaths, isScanning: isScanning)
    }

    /// Removes the folder; a scan still queueing its files is stopped and its late rows are dropped too.
    private func remove(_ path: String) {
        let scan = uploadScans.removeValue(forKey: path)
        scan?.cancel()
        settings.removeWatchPath(path, queue: fileMonitor.syncRepo)
        guard let scan else { return }
        Task {
            await scan.value
            settings.cancelQueuedUploads(under: path, queue: fileMonitor.syncRepo)
        }
    }

    /// Runs a scan while counting it, so the rescan controls stay disabled until every scan has finished.
    @discardableResult
    private func runScan(_ scan: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        activeScans += 1
        return Task {
            await scan()
            activeScans -= 1
        }
    }

    /// Counts older files off-main after an explicit add and asks once whether to upload them.
    private func offerExistingFiles(in url: URL) {
        let path = url.path
        let threshold = ExistingFilesPolicy.threshold(lastRunTime: settings.lastRunTime)
        let rules = settings.exclusionRules
        countTasks[path]?.cancel()
        countTasks[path] = Task {
            let counter = Task.detached(priority: .utility) {
                let roots = FileMonitor.canonicalRoots([path])
                let evaluator = ExclusionEvaluator(rules: rules, watchRoots: roots)
                return ExistingFilesPolicy.countSkippedFiles(
                    in: roots.first ?? path, exclusions: evaluator, olderThan: threshold,
                    foldersSince: WatchRootEnrollment.date(for: path))
            }
            let count = await withTaskCancellationHandler { await counter.value } onCancel: { counter.cancel() }
            countTasks[path] = nil
            guard !Task.isCancelled, settings.watchPaths.contains(path) else { return }
            promptQueue.offer(path: path, count: count)
        }
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        var handled = false
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { data, _ in
                let url = (data as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
                Task { @MainActor in
                    guard let url, let folder = WatchPathInput.normalizedDirectoryURL(url.path) else {
                        addError = "\(url?.lastPathComponent ?? "The dropped item") is not an existing folder."
                        return
                    }
                    if settings.addWatchPath(folder) {
                        offerExistingFiles(in: folder)
                    } else {
                        addError = "Could not add \(folder.lastPathComponent)."
                    }
                }
            }
            handled = true
        }
        return handled
    }
}
