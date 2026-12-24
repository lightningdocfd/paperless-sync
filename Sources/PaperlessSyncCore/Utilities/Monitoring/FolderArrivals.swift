// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// Tracks, during a depth-first enumeration, when each file's folder chain last arrived below the root.
/// Moving a folder in updates only that folder's "date added", not the dates of the files inside it.
struct FolderArrivals {
    /// Arrivals up to this time are ignored: the folder was there when watching began.
    private let since: Date
    /// The latest arrival of the folder at each enumeration level and of those above it.
    private var latest: [Date] = []

    init(since: Date = .distantPast) {
        self.since = since
    }

    /// Forgets folders at `level` and below; called for every entry, so one that cannot be examined
    /// never passes a sibling's arrival on to its children.
    mutating func visit(level: Int) {
        if latest.count >= level { latest.removeSubrange((level - 1)...) }
    }

    /// Records a visited directory at `level` (1 is a direct child of the root).
    mutating func enter(level: Int, added: Date?) {
        let inherited = arrival(above: level)
        // An unexamined parent leaves a gap, filled so each index stays equal to its level.
        while latest.count < level - 1 { latest.append(inherited) }
        let arrived = added.flatMap { $0 > since ? $0 : nil }
        latest.append(max(inherited, arrived ?? .distantPast))
    }

    /// The latest arrival among the folders between the root and an entry at `level`.
    func arrival(above level: Int) -> Date {
        let count = min(level - 1, latest.count)
        return count > 0 ? latest[count - 1] : .distantPast
    }
}
