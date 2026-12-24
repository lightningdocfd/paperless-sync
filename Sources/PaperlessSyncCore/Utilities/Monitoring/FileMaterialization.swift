// SPDX-License-Identifier: GPL-3.0-only
import Darwin
import Foundation

/// Detects cloud placeholders (iCloud Drive, FileProvider) whose contents are not on disk yet.
enum FileMaterialization {
    /// `SF_DATALESS` from `<sys/stat.h>`: set on a file whose data lives only in the cloud.
    static let datalessFlag: UInt32 = 0x4000_0000

    /// True when `flags` (an `st_flags` value) marks a dataless placeholder.
    static func isDataless(flags: UInt32) -> Bool { flags & datalessFlag != 0 }

    /// True when the file at `path` is a placeholder; reading it would download it. Uses `lstat`,
    /// which does not materialize the file.
    static let isDatalessAtPath: @Sendable (String) -> Bool = { path in
        var info = stat()
        guard lstat(path, &info) == 0 else { return false }
        return isDataless(flags: info.st_flags)
    }
}

/// Classifies a path as an undownloaded placeholder, a downloaded placeholder, or an ordinary local file.
struct CloudPlaceholderGate: Sendable {
    enum State: Equatable, Sendable { case placeholder, formerPlaceholder, local }

    /// Reports whether a path is a placeholder; injectable so tests need no real one.
    let isDataless: @Sendable (String) -> Bool
    /// Placeholders skipped earlier, remembered across launches.
    let deferred: DeferredPlaceholders

    init(
        isDataless: @escaping @Sendable (String) -> Bool = FileMaterialization.isDatalessAtPath,
        deferred: DeferredPlaceholders = .shared
    ) {
        self.isDataless = isDataless
        self.deferred = deferred
    }

    /// What a path was when last examined; `generation` identifies the deferral that was seen.
    struct Observation: Sendable {
        let state: State
        let generation: UInt64?
    }

    /// Records a placeholder as deferred. A path that was deferred reports `formerPlaceholder` until
    /// `accountedFor` is called, so the deferral outlives a failed queue write.
    func observe(_ path: String) -> Observation {
        // The generation is read first, so a deferral recorded while the file is examined is never paired with a stale result.
        let generation = deferred.generation(of: path)
        if isDataless(path) {
            deferred.add(path)
            return Observation(state: .placeholder, generation: nil)
        }
        return Observation(state: generation == nil ? .local : .formerPlaceholder, generation: generation)
    }

    /// Forgets the deferral that `observation` saw once the queue has accepted the file; a newer
    /// deferral of the same path is kept.
    func accountedFor(_ path: String, _ observation: Observation) {
        guard let generation = observation.generation else {
            deferred.forgetUnread(path)
            return
        }
        deferred.remove(path, ifGeneration: generation)
    }
}
