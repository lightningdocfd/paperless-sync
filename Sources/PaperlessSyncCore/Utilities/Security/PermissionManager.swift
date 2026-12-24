// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Observation
import PaperlessSyncShared

/// Manages security-scoped bookmarks to persist folder access permissions across app launches.
/// Essential for App Sandbox support.
@MainActor
@Observable
class PermissionManager {
    
    /// List of accessible folder URLs (resolved from bookmarks).
    var accessibleFolders: [URL] = []

    /// Paths of saved bookmarks that did not resolve (e.g. an unmounted volume), sorted. Kept in defaults so they
    /// can return, but never watched; they stay listed so the user can remove them.
    var unavailableFolders: [String] = []
    
    /// Track active security-scoped URLs so access can be released cleanly.
    private var activeAccessURLs: [String: URL] = [:]
    
    /// Paths whose unresolved-bookmark error was already logged this launch.
    @ObservationIgnored private var loggedUnavailable: Set<String> = []

    @ObservationIgnored private var mountRetrier: VolumeMountRetrier?

    private let defaults: UserDefaults
    private let bookmarksKey: String
    
    init(defaults: UserDefaults = SettingsStore.defaults, bookmarksKey: String = "watchFolderBookmarks") {
        self.defaults = defaults
        self.bookmarksKey = bookmarksKey
        restoreBookmarks()
    }
    
    /// Re-resolves unavailable bookmarks when a volume mounts; the change in `accessibleFolders` restarts monitoring.
    func startObservingVolumeMounts() {
        guard mountRetrier == nil else { return }
        let retrier = VolumeMountRetrier(
            hasUnavailable: { [weak self] in self?.unavailableFolders.isEmpty == false },
            restore: { [weak self] in self?.restoreBookmarks() })
        retrier.start()
        mountRetrier = retrier
    }

    func stopObservingVolumeMounts() {
        mountRetrier?.stop()
        mountRetrier = nil
    }

    /// Save a security-scoped bookmark for a URL.
    /// Returns true if successful.
    func saveBookmark(for url: URL) -> Bool {
        // A false return is expected for a plain URL outside a sandbox; the bookmark is still valid.
        let tookAccess = url.startAccessingSecurityScopedResource()
        do {
            let data = try url.bookmarkData(
                options: .withSecurityScope,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            if tookAccess {
                // Balance the earlier hold on this path; the new start above keeps access continuous.
                activeAccessURLs.updateValue(url, forKey: url.path)?.stopAccessingSecurityScopedResource()
            }
            registerSavedBookmark(url: url, data: data)

            Logger.info("Saved bookmark for: \(Logger.maskPath(url.path))", log: .general)
            return true
        } catch {
            Logger.error("Failed to save bookmark for \(Logger.maskPath(url.path)): \(error)", log: .general)
            if tookAccess { url.stopAccessingSecurityScopedResource() }
            return false
        }
    }
    
    /// Persists a freshly created bookmark and lists the folder as accessible. The folder is no longer
    /// unavailable: re-adding a remounted volume must not leave it in both lists.
    func registerSavedBookmark(url: URL, data: Data) {
        var updated = loadBookmarksDict()
        updated[url.path] = data
        defaults.set(updated, forKey: bookmarksKey)

        if let index = accessibleFolders.firstIndex(where: { $0.path == url.path }) {
            accessibleFolders[index] = url
        } else {
            accessibleFolders.append(url)
        }
        unavailableFolders.removeAll { $0 == url.path }
        loggedUnavailable.remove(url.path)
    }

    /// Remove a bookmark for a path.
    /// Stop security-scoped access when the bookmark is removed.
    func removeBookmark(for path: String) {
        var current = loadBookmarksDict()
        current.removeValue(forKey: path)
        defaults.set(current, forKey: bookmarksKey)
        
        let url = activeAccessURLs.removeValue(forKey: path)
        if let url {
            url.stopAccessingSecurityScopedResource()
            Logger.info("Stopped security-scoped access for removed bookmark: \(Logger.maskPath(path))", log: .general)
        }
        
        accessibleFolders.removeAll { $0.path == path }
        unavailableFolders.removeAll { $0 == path }
        loggedUnavailable.remove(path)
        Logger.info("Removed bookmark for: \(Logger.maskPath(path))", log: .general)
    }
    
    /// Restore all saved bookmarks and resolve them.
    /// Stale bookmarks are renewed; bookmarks that fail to resolve are skipped but kept.
    func restoreBookmarks() {
        for (_, url) in activeAccessURLs {
            url.stopAccessingSecurityScopedResource()
        }
        activeAccessURLs.removeAll()

        let bookmarks = loadBookmarksDict()
        var validUrls: [URL] = []
        var unavailable: [String] = []
        var updates = bookmarks
        
        for (path, data) in bookmarks {
            var isStale = false
            do {
                let url = try URL(
                    resolvingBookmarkData: data,
                    options: .withSecurityScope,
                    relativeTo: nil,
                    bookmarkDataIsStale: &isStale
                )
                
                if isStale {
                    Logger.info("Bookmark stale for \(Logger.maskPath(path)), attempting to renew", log: .general)
                    if url.startAccessingSecurityScopedResource() {
                        defer { url.stopAccessingSecurityScopedResource() }
                        do {
                            updates[path] = try url.bookmarkData(
                                options: .withSecurityScope,
                                includingResourceValuesForKeys: nil,
                                relativeTo: nil
                            )
                        } catch {
                            Logger.warning(
                                "Could not renew stale bookmark for \(Logger.maskPath(path)); keeping the resolved folder: \(error)",
                                log: .general
                            )
                        }
                    }
                }
                
                if url.startAccessingSecurityScopedResource() {
                    // A moved or renamed folder resolves to a new path; key it by that path.
                    if url.path != path {
                        WatchRootEnrollment.move(from: path, to: url.path, defaults: defaults)
                        if updates[url.path] == nil { updates[url.path] = updates[path] }
                        updates.removeValue(forKey: path)
                    }
                    adoptAccessedURL(url, into: &validUrls)
                } else {
                    unavailable.append(path)
                    logUnavailableOnce(path, "Failed to re-acquire access for \(Logger.maskPath(path))")
                }
            } catch {
                // Keep the stored data: a volume unmounted at launch fails to resolve now but
                // resolves again once it is back. Only removeBookmark(for:) drops an entry.
                unavailable.append(path)
                logUnavailableOnce(
                    path,
                    "Failed to resolve bookmark for \(Logger.maskPath(path)); keeping it for a later restore: \(error)")
            }
        }

        if updates != bookmarks {
            defaults.set(updates, forKey: bookmarksKey)
        }
        
        self.accessibleFolders = Self.sortedByPath(validUrls)
        self.unavailableFolders = unavailable.sorted()
        Logger.info("Restored \(validUrls.count) accessed folders", log: .general)
    }
    
    /// Records a URL whose access was just started; a path already held releases the extra start instead.
    func adoptAccessedURL(_ url: URL, into validUrls: inout [URL]) {
        guard activeAccessURLs[url.path] == nil else {
            url.stopAccessingSecurityScopedResource()
            return
        }
        activeAccessURLs[url.path] = url
        validUrls.append(url)
    }

    private func logUnavailableOnce(_ path: String, _ message: String) {
        if loggedUnavailable.insert(path).inserted { Logger.error(message, log: .general) }
    }

    /// Resolved folders in a stable order so repeated restores yield an identical `watchPaths`.
    nonisolated static func sortedByPath(_ urls: [URL]) -> [URL] {
        urls.sorted { $0.path < $1.path }
    }

    private func loadBookmarksDict() -> [String: Data] {
        return defaults.dictionary(forKey: bookmarksKey) as? [String: Data] ?? [:]
    }
    
}
