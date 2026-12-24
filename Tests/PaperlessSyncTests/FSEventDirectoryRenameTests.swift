// SPDX-License-Identifier: GPL-3.0-only
import Foundation
@testable import PaperlessSyncCore
import Testing

struct FSEventDirectoryRenameTests {
  private func flag(_ flags: Int...) -> FSEventStreamEventFlags { flags.reduce(0) { $0 | UInt32($1) } }

  @Test func createdOrRenamedDirectoryTriggersScan() {
    #expect(FileMonitor.directoryEventNeedsScan(isDirectory: true, flags: flag(kFSEventStreamEventFlagItemRenamed)))
    #expect(FileMonitor.directoryEventNeedsScan(isDirectory: true, flags: flag(kFSEventStreamEventFlagItemCreated)))
    #expect(!FileMonitor.directoryEventNeedsScan(isDirectory: true, flags: flag(kFSEventStreamEventFlagItemModified)))
    #expect(!FileMonitor.directoryEventNeedsScan(isDirectory: false, flags: flag(kFSEventStreamEventFlagItemCreated)))
  }

  @Test func renamedAwayFileIsStaleOnlyWhenGone() {
    let renamed = flag(kFSEventStreamEventFlagItemRenamed)
    #expect(FileMonitor.renamedAwayFile(isFile: true, flags: renamed, exists: false))
    #expect(!FileMonitor.renamedAwayFile(isFile: true, flags: renamed, exists: true))
    #expect(!FileMonitor.renamedAwayFile(
      isFile: true, flags: renamed | flag(kFSEventStreamEventFlagItemCreated), exists: false))
  }

  @Test func removedOrRenamedDirectoryIsGoneOnlyWhenAbsent() {
    let renamed = flag(kFSEventStreamEventFlagItemRenamed)
    let removed = flag(kFSEventStreamEventFlagItemRemoved)
    #expect(FileMonitor.directoryGone(isDirectory: true, flags: renamed, exists: false))
    #expect(FileMonitor.directoryGone(isDirectory: true, flags: removed, exists: false))
    #expect(!FileMonitor.directoryGone(isDirectory: true, flags: renamed, exists: true))
    #expect(!FileMonitor.directoryGone(isDirectory: false, flags: renamed, exists: false))
  }

  @Test func cancelledSubtreeScanDoesNotTouchTheScanner() async throws {
    let scanner = RecordingScanner()
    let dir = FileManager.default.temporaryDirectory.path
    let task = Task {
      while !Task.isCancelled { await Task.yield() }
      await FileMonitor.scanSubtrees(
        [dir], scanner: scanner, exclusions: .none, repository: MockQueueRepository(),
        enableLocalHashDedup: false)
    }
    task.cancel()
    await task.value
    #expect(scanner.calls == 0)
  }
}

private final class RecordingScanner: FileScannerProtocol, @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0
  var calls: Int { lock.withLock { count } }
  // swiftlint:disable:next function_parameter_count
  func scanDirectory(
    path: URL, exclusions: ExclusionEvaluator, initialStatus: QueueStatus, threshold: Date?,
    repository: any SyncRepositoryProtocol, bypassDebounce: Bool, enableLocalHashDedup: Bool
  ) async { lock.withLock { count += 1 } }
}
