// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
import Testing

/// FSEvents coalesces a burst it cannot deliver into a directory-level event and expects the
/// client to walk the tree. Those events carry `ItemIsDir`, so the monitor's per-file filter
/// discards them — they must be recognised before that filter runs, or the whole burst is lost.
struct FSEventDropRecoveryTests {

    private func flag(_ raw: Int) -> FSEventStreamEventFlags { FSEventStreamEventFlags(raw) }

    @Test func mustScanSubDirsRequestsResync() {
        #expect(FileMonitor.signalsLostEvents(flag(kFSEventStreamEventFlagMustScanSubDirs)))
    }

    @Test func userAndKernelDropsRequestResync() {
        #expect(FileMonitor.signalsLostEvents(flag(kFSEventStreamEventFlagUserDropped)))
        #expect(FileMonitor.signalsLostEvents(flag(kFSEventStreamEventFlagKernelDropped)))
    }

    /// A watch folder that is renamed, deleted, or replaced leaves the stream watching an inode
    /// that no longer backs the configured path.
    @Test func rootChangedRequestsResync() {
        #expect(FileMonitor.signalsLostEvents(flag(kFSEventStreamEventFlagRootChanged)))
    }

    /// A volume appearing under a watch path may already contain files that produced no events.
    @Test func mountRequestsResync() {
        #expect(FileMonitor.signalsLostEvents(flag(kFSEventStreamEventFlagMount)))
    }

    /// The real-world shape: the kernel sets the drop flag alongside the directory bit.
    @Test func dropFlagCombinedWithDirectoryBitIsStillRecognised() {
        let combined = flag(kFSEventStreamEventFlagMustScanSubDirs)
            | flag(kFSEventStreamEventFlagKernelDropped)
            | flag(kFSEventStreamEventFlagItemIsDir)
        #expect(FileMonitor.signalsLostEvents(combined))
    }

    /// Ordinary per-file events must not trigger a full tree walk.
    @Test func ordinaryFileEventsDoNotRequestResync() {
        let created = flag(kFSEventStreamEventFlagItemIsFile) | flag(kFSEventStreamEventFlagItemCreated)
        let renamed = flag(kFSEventStreamEventFlagItemIsFile) | flag(kFSEventStreamEventFlagItemRenamed)
        let modified = flag(kFSEventStreamEventFlagItemIsFile) | flag(kFSEventStreamEventFlagItemModified)

        #expect(!FileMonitor.signalsLostEvents(created))
        #expect(!FileMonitor.signalsLostEvents(renamed))
        #expect(!FileMonitor.signalsLostEvents(modified))
        #expect(!FileMonitor.signalsLostEvents(flag(kFSEventStreamEventFlagNone)))
    }

    // MARK: - Item 13: hidden directories and symlinks in the real-time FSEvents path

    @Test func pathHasHiddenComponentDetectsAnyComponentNotJustTheLeaf() {
        #expect(FileMonitor.pathHasHiddenComponent("/Users/Test_User/Scans/.stfolder/scan.pdf"))
        #expect(FileMonitor.pathHasHiddenComponent("/Users/Test_User/.hidden/scan.pdf"))
        #expect(FileMonitor.pathHasHiddenComponent("/Users/Test_User/Scans/.scan.pdf"), "The leaf itself is still checked")
        #expect(!FileMonitor.pathHasHiddenComponent("/Users/Test_User/Scans/scan.pdf"))
    }

    @Test func hiddenCheckIgnoresDotDirectoriesAtOrAboveTheWatchRoot() {
        let roots = ["/Users/Test_User/.scans/inbox"]
        #expect(!FileMonitor.pathHasHiddenComponent("/Users/Test_User/.scans/inbox/scan.pdf", watchRoots: roots))
        #expect(!FileMonitor.pathHasHiddenComponent("/Users/Test_User/.scans/inbox/2026/scan.pdf", watchRoots: roots))
        #expect(FileMonitor.pathHasHiddenComponent("/Users/Test_User/.scans/inbox/.stfolder/scan.pdf", watchRoots: roots))
        #expect(FileMonitor.pathHasHiddenComponent("/Users/Test_User/.scans/inbox/.scan.pdf", watchRoots: roots))
    }

    @Test func hiddenCheckUsesTheLongestMatchingRootAndIsNotFooledByPrefixSiblings() {
        let roots = ["/Users/Test_User/.a", "/Users/Test_User/.a/b"]
        #expect(!FileMonitor.pathHasHiddenComponent("/Users/Test_User/.a/b/x.pdf", watchRoots: roots))
        #expect(FileMonitor.pathHasHiddenComponent("/Users/Test_User/.a/.c/x.pdf", watchRoots: roots))
        // "/Users/Test_User/.a2" is not under root "/Users/Test_User/.a": falls back to the whole path.
        #expect(FileMonitor.pathHasHiddenComponent("/Users/Test_User/.a2/x.pdf", watchRoots: roots))
    }

    @Test func hiddenCheckForAPathOutsideEveryRootKeepsWholePathBehaviour() {
        #expect(FileMonitor.pathHasHiddenComponent("/elsewhere/.hidden/x.pdf", watchRoots: ["/Users/Test_User/Scans"]))
        #expect(!FileMonitor.pathHasHiddenComponent("/elsewhere/x.pdf", watchRoots: ["/Users/Test_User/Scans"]))
    }

    @Test func pathIsSymbolicLinkDetectsARealSymlinkAndNotAnOrdinaryFile() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fsevents-symlink-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let realFile = dir.appendingPathComponent("real.pdf")
        try Data("content".utf8).write(to: realFile)
        #expect(!FileMonitor.pathIsSymbolicLink(realFile.path))

        let linkFile = dir.appendingPathComponent("link.pdf")
        try FileManager.default.createSymbolicLink(at: linkFile, withDestinationURL: realFile)
        #expect(FileMonitor.pathIsSymbolicLink(linkFile.path))
    }
}
