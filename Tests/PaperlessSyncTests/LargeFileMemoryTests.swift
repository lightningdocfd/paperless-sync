// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Foundation
import XCTest

@testable import PaperlessSyncCore

private struct NoOpTokenStoreForMemoryTests: APITokenPersisting {
    func persistAPIToken(_ token: String) async {}
}

/// Peak memory while hashing or copying one large file must stay flat, not grow with file size.
final class LargeFileMemoryTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LargeFileMemoryTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        try super.tearDownWithError()
    }

    private func makeSparseFile(named name: String, megabytes: Int) throws -> URL {
        let url = tempDir.appendingPathComponent(name)
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: nil))
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: UInt64(megabytes) * 1_048_576)
        return url
    }

    private static func physFootprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }

    /// Runs `body` while a background thread samples the process footprint; returns the peak growth in bytes.
    private func peakGrowth(during body: () throws -> Void) rethrows -> UInt64 {
        let baseline = Self.physFootprint()
        XCTAssertGreaterThan(baseline, 0, "task_info failed, so growth cannot be measured")
        let peak = PeakBox(baseline)
        let stop = PeakBox(0)
        let sampler = Thread {
            while stop.value == 0 {
                peak.raise(to: Self.physFootprint())
                usleep(2_000)
            }
        }
        sampler.start()
        defer { stop.set(1) }
        try body()
        let final = Self.physFootprint()
        XCTAssertGreaterThan(final, 0, "task_info failed after the operation, so growth cannot be measured")
        peak.raise(to: final)
        return peak.value > baseline ? peak.value - baseline : 0
    }

    func testChecksum_largeSparseFile_peakMemoryStaysFlat() throws {
        let url = try makeSparseFile(named: "big.bin", megabytes: 1024)
        var digest = ""
        let growth = try peakGrowth { digest = try ChecksumUtility.computeSHA256(url: url) }
        // SHA-256 of 1 GiB of zero bytes: proves the whole file was read, not just the first chunk.
        XCTAssertEqual(digest, "49bc20df15e412a64472421e13fe86ff1c5165e18b2afccf160d4dc19fe68a14")
        let limit: UInt64 = 200 * 1_048_576
        XCTAssertLessThan(growth, limit, "Hashing 1 GB grew footprint by \(growth / 1_048_576) MB")
    }

    func testMultipartBody_largeSparseFile_peakMemoryStaysFlat() async throws {
        let url = try makeSparseFile(named: "big.pdf", megabytes: 512)
        let transport = PaperlessTransport(tokenStore: NoOpTokenStoreForMemoryTests())
        let scratch = tempDir.appendingPathComponent("scratch", isDirectory: true)
        PaperlessTransport.uploadScratchDirectoryOverride = scratch
        defer { PaperlessTransport.uploadScratchDirectoryOverride = nil }
        var bodyURL: URL?
        defer { bodyURL.map { try? FileManager.default.removeItem(at: $0) } }
        let growth = try await peakGrowthAsync {
            bodyURL = try await Task.detached {
                try await transport.writeMultipartBody(
                    fileURL: url, fields: .init(tagIDs: [], correspondentID: nil, documentTypeID: nil),
                    boundary: "Boundary-\(UUID().uuidString)")
            }.value
        }
        let bodyPath = try XCTUnwrap(bodyURL).path
        let bodySize = try FileManager.default.attributesOfItem(atPath: bodyPath)[.size] as? UInt64 ?? 0
        XCTAssertGreaterThan(bodySize, 512 * 1_048_576, "multipart body must contain the whole 512 MB file")
        let limit: UInt64 = 128 * 1_048_576
        XCTAssertLessThan(growth, limit, "Copying 512 MB grew footprint by \(growth / 1_048_576) MB")
    }

    private func peakGrowthAsync(during body: () async throws -> Void) async rethrows -> UInt64 {
        let baseline = Self.physFootprint()
        XCTAssertGreaterThan(baseline, 0, "task_info failed, so growth cannot be measured")
        let peak = PeakBox(baseline)
        let stop = PeakBox(0)
        let sampler = Thread {
            while stop.value == 0 {
                peak.raise(to: Self.physFootprint())
                usleep(2_000)
            }
        }
        sampler.start()
        defer { stop.set(1) }
        try await body()
        let final = Self.physFootprint()
        XCTAssertGreaterThan(final, 0, "task_info failed after the operation, so growth cannot be measured")
        peak.raise(to: final)
        return peak.value > baseline ? peak.value - baseline : 0
    }
}

private final class PeakBox: @unchecked Sendable {
    // SAFETY: every access to `storage` is guarded by `lock`.
    private let lock = NSLock()
    private var storage: UInt64

    init(_ initial: UInt64) { storage = initial }

    var value: UInt64 { lock.withLock { storage } }
    func set(_ newValue: UInt64) { lock.withLock { storage = newValue } }
    func raise(to candidate: UInt64) { lock.withLock { storage = max(storage, candidate) } }
}
