// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Synchronization
import Testing

@testable import PaperlessSyncCore

/// After `shutdown()`, events still buffered in the stream must never reach the repository.
struct FileEventIntakeShutdownTests {
  /// Holds the intake actor inside its first `addFile`, buffers more events behind it, shuts the
  /// intake down, then releases the actor: only the call already in progress may have happened.
  @Test func shutdownDiscardsBufferedEvents() async throws {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("intake-shutdown-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let old = Date(timeIntervalSinceNow: -3600)
    var paths: [String] = []
    for index in 0..<1500 {
      let url = dir.appendingPathComponent("f\(index).pdf")
      try Data("x".utf8).write(to: url)
      try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
      paths.append(url.path)
    }

    let entered = Mutex(false)
    let release = DispatchSemaphore(value: 0)
    let repo = MockQueueRepository()
    repo.addFileHook = {
      entered.withLock { $0 = true }
      _ = release.wait(timeout: .now() + 20)
      release.signal()
    }
    let intake = FileEventIntake(
      syncRepo: repo, settleDelay: .zero, confirmDelay: .zero,
      unstableRetryDelay: .seconds(10), minimumQuietPeriod: 0
    )
    intake.submit(path: paths[0], exclusions: .none)
    for _ in 0..<1000 where !entered.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(10)) }
    #expect(entered.withLock { $0 })

    for path in paths.dropFirst() { intake.submit(path: path, exclusions: .none) }
    intake.shutdown()
    release.signal()

    try await Task.sleep(for: .milliseconds(600))
    #expect(repo.addFileCalls.count == 1)
  }
}

/// Events the intake has accepted but not yet recorded count as uncommitted, so quitting can hold `lastRunTime` back.
struct FileEventIntakeUncommittedTests {
  private func makeOldFile(_ dir: URL, _ name: String) throws -> String {
    let url = dir.appendingPathComponent(name)
    try Data("x".utf8).write(to: url)
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: url.path)
    return url.path
  }

  @Test func eventStillSettlingAtShutdownIsReportedUncommitted() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("intake-uncommitted-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let intake = FileEventIntake(
      syncRepo: MockQueueRepository(), settleDelay: .seconds(30), confirmDelay: .zero,
      unstableRetryDelay: .seconds(30), minimumQuietPeriod: 0)
    #expect(!intake.hasUncommittedEvents)
    intake.submit(path: try makeOldFile(dir, "a.pdf"), exclusions: .none)
    intake.shutdown()
    #expect(intake.hasUncommittedEvents)
  }

  @Test func recordedEventIsNoLongerUncommitted() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("intake-committed-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let repo = MockQueueRepository()
    let intake = FileEventIntake(
      syncRepo: repo, settleDelay: .zero, confirmDelay: .zero, unstableRetryDelay: .seconds(30), minimumQuietPeriod: 0)
    intake.submit(path: try makeOldFile(dir, "b.pdf"), exclusions: .none)
    for _ in 0..<500 where repo.addFileCalls.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
    #expect(repo.addFileCalls.count == 1)
    for _ in 0..<500 where intake.hasUncommittedEvents { try await Task.sleep(for: .milliseconds(10)) }
    #expect(!intake.hasUncommittedEvents)
    intake.shutdown()
  }
}
