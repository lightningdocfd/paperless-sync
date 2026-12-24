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
