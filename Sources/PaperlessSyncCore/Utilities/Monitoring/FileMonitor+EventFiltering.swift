// SPDX-License-Identifier: GPL-3.0-only
//
//  FileMonitor+EventFiltering.swift
//  Path-level filtering shared by the FSEvents callback. Split out of FileMonitor.swift to keep
//  the main file within the file-length budget.
//

import Foundation

extension FileMonitor {
    /// True when a hidden directory appears anywhere in `path`, not just as the leaf name, matching
    /// FileScanner's `.skipsHiddenFiles` enumeration. FSEvents reports only the leaf path.
    /// With `watchRoots`, only components below the longest matching root count (a root inside a
    /// dot-directory such as `~/.scans/inbox` stays watchable); a path under no root is checked whole.
    nonisolated static func pathHasHiddenComponent(_ path: String, watchRoots: [String] = []) -> Bool {
        var components = URL(fileURLWithPath: path).pathComponents
        let best = watchRoots
            .map { URL(fileURLWithPath: $0).pathComponents }
            .filter { $0.count < components.count && Array(components.prefix($0.count)) == $0 }
            .max { $0.count < $1.count }
        if let best { components.removeFirst(best.count) }
        return components.contains { $0 != "." && $0 != "/" && $0.hasPrefix(".") }
    }

    /// True when `path` is (or resolves through) a symbolic link. FSEvents reports the leaf path
    /// with no indication it is a link, so without this check a symlinked file would be enqueued
    /// and uploaded as if it were the real file — the same case FileScanner's `decideFile` guards
    /// against for folder scans.
    nonisolated static func pathIsSymbolicLink(_ path: String) -> Bool {
        let url = URL(fileURLWithPath: path)
        return (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true
    }
}
