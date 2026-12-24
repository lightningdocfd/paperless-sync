// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing

@testable import PaperlessSyncCore

private struct NoOpTokenStoreForConfirmation: APITokenPersisting {
    func persistAPIToken(_ token: String) async {}
}

/// Coverage for the storage-confirmation path.
///
/// `POST /api/documents/post_document/` is asynchronous: a 2xx means the bytes were queued, not
/// that a document exists. The consume task that follows can still reject the file, and nothing
/// revisits that 2xx. The app used to treat "accepted" as "stored" and then move or trash the
/// user's original on the strength of it, so these tests pin the behaviour that replaced it:
/// the destructive action happens only when the consume task actually reports SUCCESS.
struct UploadConfirmationTests {

    private let taskID = "3f2a9c1e-4b5d-4a6f-8c7b-0d1e2f3a4b5c"

    // MARK: - Task identifier parsing

    @Test func parseTaskIDAcceptsBareUUIDString() throws {
        let data = Data("\"\(taskID)\"".utf8)
        #expect(PaperlessTransport.parseTaskID(from: data) == taskID)
    }

    @Test func parseTaskIDAcceptsDashlessUUID() throws {
        let dashless = taskID.replacingOccurrences(of: "-", with: "")
        #expect(PaperlessTransport.parseTaskID(from: Data("\"\(dashless)\"".utf8)) == dashless)
    }

    @Test func parseTaskIDAcceptsObjectWithTaskIDField() throws {
        let data = Data("{\"task_id\":\"\(taskID)\"}".utf8)
        #expect(PaperlessTransport.parseTaskID(from: data) == taskID)
    }

    /// Paperless builds predating task ids answer with the literal string "OK". Reporting that as
    /// a task identifier would send the poller after a task that does not exist, and every poll
    /// would come back empty — so it must read as "cannot be confirmed" instead.
    @Test func parseTaskIDRejectsLegacyOKResponse() throws {
        #expect(PaperlessTransport.parseTaskID(from: Data("\"OK\"".utf8)) == nil)
    }

    @Test func parseTaskIDRejectsNonTaskStrings() throws {
        #expect(PaperlessTransport.parseTaskID(from: Data("\"<html>login</html>\"".utf8)) == nil)
        #expect(PaperlessTransport.parseTaskID(from: Data("not json at all".utf8)) == nil)
        #expect(PaperlessTransport.parseTaskID(from: Data()) == nil)
    }

    // MARK: - Task state parsing

    @Test func parseTaskStateReadsSuccessAndDocumentID() throws {
        let json = """
            [{"id":1,"task_id":"\(taskID)","status":"SUCCESS",
              "result":"Success. New document id 7 created","related_document":"7"}]
            """
        #expect(PaperlessTransport.parseTaskState(from: Data(json.utf8), taskID: taskID) == .success(documentID: 7))
    }

    @Test func parseTaskStateReadsPaginatedResults() throws {
        let json = """
            {"count":1,"results":[{"task_id":"\(taskID)","status":"SUCCESS","related_document":42}]}
            """
        #expect(PaperlessTransport.parseTaskState(from: Data(json.utf8), taskID: taskID) == .success(documentID: 42))
    }

    @Test func parseTaskStateReadsFailure() throws {
        let json = """
            [{"task_id":"\(taskID)","status":"FAILURE","result":"invoice.pdf: Not consumable"}]
            """
        #expect(PaperlessTransport.parseTaskState(from: Data(json.utf8), taskID: taskID)
            == .failure(message: "invoice.pdf: Not consumable"))
    }

    @Test func parseTaskStateReadsInProgressStatuses() throws {
        for status in ["PENDING", "RECEIVED", "STARTED", "RETRY"] {
            let json = "[{\"task_id\":\"\(taskID)\",\"status\":\"\(status)\"}]"
            #expect(PaperlessTransport.parseTaskState(from: Data(json.utf8), taskID: taskID) == .incomplete,
                "\(status) means the document is not stored yet")
        }
    }

    /// A server that ignores the `task_id` query parameter returns its whole task list. Matching
    /// the first row instead of the requested one would confirm this upload against somebody
    /// else's document and authorise deleting a file the server never stored.
    @Test func parseTaskStateIgnoresRowsForOtherTasks() throws {
        let json = """
            [{"task_id":"11111111-1111-1111-1111-111111111111","status":"SUCCESS","related_document":9}]
            """
        #expect(PaperlessTransport.parseTaskState(from: Data(json.utf8), taskID: taskID) == .unknown)
    }

    @Test func parseTaskStateHandlesEmptyAndUnparseableResponses() throws {
        #expect(PaperlessTransport.parseTaskState(from: Data("[]".utf8), taskID: taskID) == .unknown)
        #expect(PaperlessTransport.parseTaskState(from: Data("<html>".utf8), taskID: taskID) == .unknown)
    }

    // MARK: - Confirmation policy

    @Test func confirmationIsRequiredExactlyForDestructiveActions() {
        #expect(!UploadConfirmationPolicy.requiresConfirmation(postUploadAction: PostUploadAction.keep.rawValue))
        #expect(UploadConfirmationPolicy.requiresConfirmation(postUploadAction: PostUploadAction.moveToArchive.rawValue))
        #expect(UploadConfirmationPolicy.requiresConfirmation(postUploadAction: PostUploadAction.trash.rawValue))
    }

    /// An unrecognised action falls back to `keep`, which is non-destructive — so it must not
    /// demand confirmation, or every such upload would stall on a poll it does not need.
    @Test func unknownPostUploadActionDoesNotRequireConfirmation() {
        #expect(!UploadConfirmationPolicy.requiresConfirmation(postUploadAction: "nonsense"))
        #expect(!UploadConfirmationPolicy.requiresConfirmation(postUploadAction: ""))
        #expect(UploadConfirmationPolicy.requiresConfirmation(postUploadAction: "  trash  "))
    }

    // MARK: - End-to-end against a loopback Paperless

    /// Fix A, at the client boundary: a destructive upload returns as soon as the bytes are
    /// accepted, carrying the task id for a later cycle to poll. Waiting here would hold an upload
    /// slot for the whole of the server's OCR run.
    @Test func destructiveUploadReturnsWithoutWaitingOnTheConsumeTask() async throws {
        let server = try PaperlessStubServer(
            taskID: taskID,
            taskResponses: [
                .init(status: 200, body: "[{\"task_id\":\"\(taskID)\",\"status\":\"PENDING\"}]"),
                .init(
                    status: 200,
                    body: "[{\"task_id\":\"\(taskID)\",\"status\":\"SUCCESS\",\"related_document\":7}]"
                )
            ]
        )
        server.start()
        defer { server.stop() }

        let fileURL = try makeTempPDF()
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let client = PaperlessClient(tokenStore: NoOpTokenStoreForConfirmation())
        let start = Date()
        let receipt = try await client.upload(
            filePath: fileURL.path,
            uploadConfig: makeConfig(port: server.port, action: .trash)
        )
        let elapsed = Date().timeIntervalSince(start)

        #expect(receipt.taskID == taskID, "The task id has to come back so it can be persisted")
        guard case .unverified = receipt.confirmation else {
            Issue.record("Upload must not claim a verdict it did not wait for: \(receipt.confirmation)")
            return
        }
        #expect(server.taskRequestCount == 0, "The upload call must not poll /api/tasks/ at all")
        #expect(elapsed < 5, "The upload must return as soon as the bytes are accepted")

        // The verdict is available separately, one poll at a time, off the upload path.
        let config = makeConfig(port: server.port, action: .trash)
        let first = try await client.taskState(taskID: taskID, uploadConfig: config)
        #expect(first == .incomplete)
        let second = try await client.taskState(taskID: taskID, uploadConfig: config)
        #expect(second == .success(documentID: 7))
    }

    /// Paperless reports "it is a duplicate" as a task *failure*. The bytes are safe on the server,
    /// but this upload created nothing — so it must be reported distinctly rather than as success.
    @Test func duplicateRejectionIsReportedAsDuplicateNotSuccess() async throws {
        let result = "invoice.pdf: Not consuming invoice.pdf: It is a duplicate of invoice (#12)"
        let server = try PaperlessStubServer(
            taskID: taskID,
            taskResponses: [
                .init(
                    status: 200,
                    body: "[{\"task_id\":\"\(taskID)\",\"status\":\"FAILURE\",\"result\":\"\(result)\"}]"
                )
            ]
        )
        server.start()
        defer { server.stop() }

        let client = PaperlessClient(tokenStore: NoOpTokenStoreForConfirmation())
        let state = try await client.taskState(
            taskID: taskID,
            uploadConfig: makeConfig(port: server.port, action: .trash)
        )

        guard case .failure(let message) = state, message.lowercased().contains("duplicate") else {
            Issue.record("Expected a duplicate failure, got \(state)")
            return
        }
    }

    /// A consume failure that is not a duplicate is a real error: it surfaces as `.failure` so the
    /// engine's retry path handles it and the original file is definitely not touched.
    @Test func consumeFailureIsReportedAsFailure() async throws {
        let server = try PaperlessStubServer(
            taskID: taskID,
            taskResponses: [
                .init(
                    status: 200,
                    body: "[{\"task_id\":\"\(taskID)\",\"status\":\"FAILURE\","
                        + "\"result\":\"scan.pdf: Error while consuming document\"}]"
                )
            ]
        )
        server.start()
        defer { server.stop() }

        let client = PaperlessClient(tokenStore: NoOpTokenStoreForConfirmation())
        let state = try await client.taskState(
            taskID: taskID,
            uploadConfig: makeConfig(port: server.port, action: .trash)
        )

        guard case .failure(let message) = state, !message.lowercased().contains("duplicate") else {
            Issue.record("Expected a non-duplicate failure, got \(state)")
            return
        }
    }

    /// The confirmation poll is only worth its latency when the answer decides the fate of the
    /// user's file. With `keep`, the upload must return immediately even against a server whose
    /// task never settles.
    @Test func keepActionDoesNotWaitForConfirmation() async throws {
        let server = try PaperlessStubServer(
            taskID: taskID,
            taskResponses: [.init(status: 200, body: "[{\"task_id\":\"\(taskID)\",\"status\":\"PENDING\"}]")]
        )
        server.start()
        defer { server.stop() }

        let fileURL = try makeTempPDF()
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let client = PaperlessClient(tokenStore: NoOpTokenStoreForConfirmation())
        let start = Date()
        let receipt = try await client.upload(
            filePath: fileURL.path,
            uploadConfig: makeConfig(port: server.port, action: .keep)
        )
        let elapsed = Date().timeIntervalSince(start)

        guard case .unverified = receipt.confirmation else {
            Issue.record("A `keep` upload should not be confirmed, got \(receipt.confirmation)")
            return
        }
        #expect(elapsed < 5, "A `keep` upload must not wait on the consume task")
        #expect(server.taskRequestCount == 0, "A `keep` upload must not poll /api/tasks/ at all")
    }

    // MARK: - Helpers

    private func makeTempPDF() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("confirmation-\(UUID().uuidString).pdf")
        try Data("%PDF-1.4 confirmation-test".utf8).write(to: url)
        return url
    }

    private func makeConfig(port: UInt16, action: PostUploadAction) -> UploadConfig {
        UploadConfig(
            paperlessURL: "http://127.0.0.1:\(port)",
            apiToken: "test-token",
            username: "",
            password: "",
            applyFolderTags: false,
            skipDuplicates: false,
            correspondentMappings: [:],
            folderTagRules: [:],
            filenameTagRules: [:],
            filenameCorrespondentRules: [:],
            documentTypeRules: [:],
            postUploadAction: action.rawValue,
            archiveFolderPath: ""
        )
    }
}

// MARK: - Loopback Paperless stub

/// A loopback server that answers `post_document` with a task id and `/api/tasks/` from a scripted
/// list of responses (the last one repeats). Driving the real transport rather than a mock is the
/// point: the defect being pinned lives in what the app concludes from real HTTP.
private final class PaperlessStubServer {
    struct Response {
        let status: Int
        let body: String
    }

    private let socketFD: Int32
    let port: UInt16
    private let taskID: String
    private let taskResponses: [Response]
    private let counter = TaskRequestCounter()
    /// Signalled by the accept-loop thread right before it exits. `stop()` waits on this so the
    /// thread is provably gone — not just "close() was called" — before returning. See `stop()`.
    private let stoppedSemaphore = DispatchSemaphore(value: 0)

    var taskRequestCount: Int { counter.value }

    init(taskID: String, taskResponses: [Response]) throws {
        self.taskID = taskID
        self.taskResponses = taskResponses
        let (fd, boundPort) = try makeLoopbackSocket()
        socketFD = fd
        port = boundPort
    }

    func start() {
        let fd = socketFD
        let taskID = self.taskID
        let responses = taskResponses
        let counter = self.counter
        let stoppedSemaphore = self.stoppedSemaphore
        Thread {
            while true {
                let client = accept(fd, nil, nil)
                if client < 0 { break }
                var buffer = [UInt8](repeating: 0, count: 262_144)
                let received = recv(client, &buffer, buffer.count, 0)
                let request = received > 0 ? (String(bytes: buffer[0..<received], encoding: .utf8) ?? "") : ""

                let response: Response
                if request.contains("/api/tasks/") {
                    let index = min(counter.increment(), responses.count - 1)
                    response = responses.isEmpty ? Response(status: 404, body: "[]") : responses[max(index, 0)]
                } else {
                    response = Response(status: 200, body: "\"\(taskID)\"")
                }

                let raw =
                    "HTTP/1.1 \(response.status) OK\r\nContent-Type: application/json\r\n"
                    + "Content-Length: \(response.body.utf8.count)\r\nConnection: close\r\n\r\n\(response.body)"
                raw.withCString { _ = send(client, $0, strlen($0), 0) }
                close(client)
            }
            stoppedSemaphore.signal()
        }.start()
    }

    /// Tears the server down and blocks until its accept-loop thread has actually exited.
    ///
    /// A bare `close(socketFD)` is not enough: on Darwin, closing a file descriptor while another
    /// thread is blocked in `accept()` on that same descriptor is unspecified behavior — the
    /// blocked call does not reliably unblock. Meanwhile `stop()` runs inside a test's `defer`, and
    /// the very next test constructs its own `PaperlessStubServer`, whose `socket()` call is likely
    /// to be handed the exact same fd number this one just (attempted to) close. If this server's
    /// accept thread is still parked on that number when that happens, it can race the next test's
    /// real client connection and serve a response captured from THIS test's closure — which is
    /// exactly what made `testDuplicateRejectionIsReportedAsDuplicateNotSuccess` flake under CI
    /// load (it received a SUCCESS/documentID-7 response that only the *previous* test configures).
    ///
    /// Fix: connect a throwaway loopback socket to our own listener first, which reliably wakes an
    /// `accept()` call that is blocked (the kernel completes the handshake and hands it to the
    /// waiting thread), then close the listening socket so the thread's *next* `accept()` fails and
    /// the loop exits. Only after the thread has signalled that it actually exited (bounded by a
    /// generous timeout as a safety net, never an unbounded hang) does `stop()` return — so the fd
    /// number is provably free of any lingering reference before the next test can reuse it.
    func stop() {
        let wakeSocket = socket(AF_INET, SOCK_STREAM, 0)
        var woke = false
        if wakeSocket >= 0 {
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            let connected = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(wakeSocket, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            woke = connected == 0
            close(wakeSocket)
        }
        close(socketFD)
        if woke {
            _ = stoppedSemaphore.wait(timeout: .now() + 2)
        }
    }
}

/// Counts `/api/tasks/` hits across the accept thread and the test thread.
private final class TaskRequestCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    /// Returns the zero-based index of this request.
    func increment() -> Int {
        lock.lock()
        defer { lock.unlock() }
        let index = count
        count += 1
        return index
    }
}

/// Binds a listening socket to an ephemeral loopback port and returns the descriptor and port.
private func makeLoopbackSocket() throws -> (Int32, UInt16) {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw NSError(domain: "PaperlessStubServer", code: 1) }

    var yes: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = 0
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")

    let bound = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard bound == 0, listen(fd, 8) == 0 else {
        close(fd)
        throw NSError(domain: "PaperlessStubServer", code: 2)
    }

    var actual = sockaddr_in()
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &actual) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
    }
    return (fd, actual.sin_port.byteSwapped)
}
