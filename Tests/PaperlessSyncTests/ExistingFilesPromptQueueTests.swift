// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing

@testable import PaperlessSyncCore

struct ExistingFilesPromptQueueTests {
    private let some = ExistingFileCount(count: 3, isCapped: false)

    @Test func severalFoldersAreShownOneAfterAnother() {
        var queue = ExistingFilesPromptQueue()
        queue.offer(path: "/a", count: some)
        queue.offer(path: "/b", count: ExistingFileCount(count: 7, isCapped: false))
        #expect(queue.current?.path == "/a")
        queue.dismissCurrent()
        #expect(queue.current?.path == "/b")
        #expect(queue.current?.count.count == 7)
        queue.dismissCurrent()
        #expect(queue.current == nil)
    }

    @Test func samePathIsNeverPromptedTwiceAndZeroNeverPrompts() {
        var queue = ExistingFilesPromptQueue()
        queue.offer(path: "/a", count: ExistingFileCount(count: 0, isCapped: false))
        #expect(queue.current == nil)
        queue.offer(path: "/a", count: some)
        queue.offer(path: "/a", count: some)
        queue.dismissCurrent()
        queue.offer(path: "/a", count: some)
        #expect(queue.current == nil)
    }

    @Test func removedFolderPromptsAreDroppedAndStillValidates() {
        var queue = ExistingFilesPromptQueue()
        queue.offer(path: "/a", count: some)
        queue.offer(path: "/b", count: some)
        queue.remove(path: "/a")
        #expect(queue.current?.path == "/b")
        #expect(queue.isStillWatched(watchPaths: ["/b"]))
        queue.remove(path: "/b")
        #expect(queue.current == nil)
        #expect(!queue.isStillWatched(watchPaths: ["/b"]))
    }
}
