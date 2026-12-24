// SPDX-License-Identifier: GPL-3.0-only
@testable import PaperlessSyncCore
@testable import PaperlessSyncShared
import XCTest

// MARK: - Helpers

/// Minimal token store used across transport tests.
private struct NoOpTokenStore: APITokenPersisting {
    func persistAPIToken(_ token: String) async {}
}

/// Creates a temporary file with the supplied raw bytes and returns its URL.
/// The caller is responsible for deleting the file via the returned cleanup closure.
func makeTempFile(name: String, bytes: [UInt8]) throws -> (URL, () -> Void) {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
    try Data(bytes).write(to: url)
    return (url, { try? FileManager.default.removeItem(at: url) })
}

// MARK: - PaperlessTransportTests

final class PaperlessTransportTests: XCTestCase {

    var transport: PaperlessTransport!

    override func setUp() {
        super.setUp()
        transport = PaperlessTransport(tokenStore: NoOpTokenStore())
    }

    override func tearDown() {
        transport = nil
        super.tearDown()
    }

    // MARK: - 1. Magic-byte rejection

    /// Mach-O 64-bit little-endian magic: 0xFEEDFACF
    func testMagicBytes_MachO64_isRejected() throws {
        let (url, cleanup) = try makeTempFile(
            name: "binary.pdf",
            bytes: [0xFE, 0xED, 0xFA, 0xCF, 0x00, 0x00, 0x00, 0x00]
        )
        defer { cleanup() }

        XCTAssertThrowsError(try transport.mimeType(for: url)) { error in
            guard let networkError = error as? NetworkError, case NetworkError.badRequest(let msg) = networkError else {
                return XCTFail("Expected NetworkError.badRequest, got \(error)")
            }
            XCTAssertTrue(msg.contains("Mach-O"), "Error should name the blocked type; got: \(msg)")
            XCTAssertTrue(msg.contains("Security Block"), "Error should indicate security block; got: \(msg)")
        }
    }

    /// Mach-O 32-bit little-endian magic: 0xFEEDFACE
    func testMagicBytes_MachO32_isRejected() throws {
        let (url, cleanup) = try makeTempFile(
            name: "binary32.pdf",
            bytes: [0xFE, 0xED, 0xFA, 0xCE, 0x00, 0x00, 0x00, 0x00]
        )
        defer { cleanup() }

        XCTAssertThrowsError(try transport.mimeType(for: url)) { error in
            guard let networkError = error as? NetworkError, case NetworkError.badRequest(let msg) = networkError else {
                return XCTFail("Expected NetworkError.badRequest, got \(error)")
            }
            XCTAssertTrue(msg.contains("Mach-O"), "Error should name the blocked type; got: \(msg)")
        }
    }

    /// Mach-O fat binary / Java class file magic: 0xCAFEBABE
    func testMagicBytes_MachOFat_isRejected() throws {
        let (url, cleanup) = try makeTempFile(
            name: "fat.pdf",
            bytes: [0xCA, 0xFE, 0xBA, 0xBE, 0x00, 0x00, 0x00, 0x00]
        )
        defer { cleanup() }

        XCTAssertThrowsError(try transport.mimeType(for: url)) { error in
            guard let networkError = error as? NetworkError, case NetworkError.badRequest(let msg) = networkError else {
                return XCTFail("Expected NetworkError.badRequest, got \(error)")
            }
            XCTAssertTrue(msg.contains("Mach-O"), "Error should name the blocked type; got: \(msg)")
        }
    }

    /// ELF magic: 0x7F 'E' 'L' 'F'
    func testMagicBytes_ELF_isRejected() throws {
        let (url, cleanup) = try makeTempFile(
            name: "elf.txt",
            bytes: [0x7F, 0x45, 0x4C, 0x46, 0x00, 0x00, 0x00, 0x00]
        )
        defer { cleanup() }

        XCTAssertThrowsError(try transport.mimeType(for: url)) { error in
            guard let networkError = error as? NetworkError, case NetworkError.badRequest(let msg) = networkError else {
                return XCTFail("Expected NetworkError.badRequest, got \(error)")
            }
            XCTAssertTrue(
                msg.contains("ELF") || msg.contains("Executable") || msg.contains("Security Block"),
                "Error should reference executable type; got: \(msg)"
            )
        }
    }

    /// PE (Windows executable) magic: 'M' 'Z'
    func testMagicBytes_PE_isRejected() throws {
        let (url, cleanup) = try makeTempFile(
            name: "windows.exe",
            bytes: [0x4D, 0x5A, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]
        )
        defer { cleanup() }

        XCTAssertThrowsError(try transport.mimeType(for: url)) { error in
            guard let networkError = error as? NetworkError, case NetworkError.badRequest(let msg) = networkError else {
                return XCTFail("Expected NetworkError.badRequest, got \(error)")
            }
            XCTAssertTrue(
                msg.contains("Windows") || msg.contains("Security Block"),
                "Error should reference Windows executable; got: \(msg)"
            )
        }
    }

    /// Shebang script magic: '#' '!'
    func testMagicBytes_ShebangScript_isRejected() throws {
        let content = "#!/bin/bash\nrm -rf /\n"
        let (url, cleanup) = try makeTempFile(
            name: "script.sh",
            bytes: Array(content.utf8)
        )
        defer { cleanup() }

        XCTAssertThrowsError(try transport.mimeType(for: url)) { error in
            guard let networkError = error as? NetworkError, case NetworkError.badRequest(let msg) = networkError else {
                return XCTFail("Expected NetworkError.badRequest, got \(error)")
            }
            XCTAssertTrue(msg.contains("Script"), "Error should mention Script; got: \(msg)")
        }
    }

    // MARK: - 2. MIME detection — allowed file types

    func testMimeType_PDF_isAllowed() throws {
        // Real PDF magic bytes: %PDF
        let (url, cleanup) = try makeTempFile(
            name: "document.pdf",
            bytes: [0x25, 0x50, 0x44, 0x46, 0x2D, 0x31, 0x2E, 0x34]  // %PDF-1.4
        )
        defer { cleanup() }

        let mime = try transport.mimeType(for: url)
        XCTAssertEqual(mime, "application/pdf")
    }

    func testMimeType_PNG_isAllowed() throws {
        // PNG magic: 89 50 4E 47 0D 0A 1A 0A
        let (url, cleanup) = try makeTempFile(
            name: "image.png",
            bytes: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        )
        defer { cleanup() }

        let mime = try transport.mimeType(for: url)
        XCTAssertEqual(mime, "image/png")
    }

    func testMimeType_JPEG_isAllowed() throws {
        // JPEG magic: FF D8 FF
        let (url, cleanup) = try makeTempFile(
            name: "photo.jpg",
            bytes: [0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46]
        )
        defer { cleanup() }

        let mime = try transport.mimeType(for: url)
        XCTAssertEqual(mime, "image/jpeg")
    }

    /// Plain-text files have no magic bytes; fallback relies on extension.
    func testMimeType_TXT_extensionFallback() throws {
        let (url, cleanup) = try makeTempFile(
            name: "notes.txt",
            bytes: Array("Hello, world.".utf8)
        )
        defer { cleanup() }

        let mime = try transport.mimeType(for: url)
        XCTAssertEqual(mime, "text/plain")
    }

    /// Non-file URLs should be rejected before reading bytes.
    func testMimeType_NonFileURL_throws() throws {
        // PaperlessTransport.mimeType guards `url.isFileURL`
        guard let httpURL = URL(string: "https://example.com/doc.pdf") else {
            return XCTFail("Could not construct URL")
        }

        // Access the transport's mimeType directly via the nonisolated forwarding method on PaperlessClient.
        XCTAssertThrowsError(try transport.mimeType(for: httpURL)) { error in
            guard let networkError = error as? NetworkError, case NetworkError.badRequest = networkError else {
                XCTFail("Expected NetworkError.badRequest for non-file URL, got \(error)")
                return
            }
        }
    }

    // MARK: - 4. Temp file cleanup

    /// After `performUpload` fails (no real server), the temp body file written to the system
    /// temporary directory must be cleaned up by the `defer` block regardless of the error path.
    func testTempFileCleanup_afterFailedUpload() async throws {
        // Snapshot all files in the temp directory before the attempted upload.
        let tempDir = FileManager.default.temporaryDirectory
        let beforeContents = (try? FileManager.default.contentsOfDirectory(atPath: tempDir.path)) ?? []

        // Create a real file to upload.
        let sourceFile = tempDir.appendingPathComponent("test-upload-\(UUID().uuidString).pdf")
        let pdfBytes: [UInt8] = [0x25, 0x50, 0x44, 0x46, 0x2D, 0x31, 0x2E, 0x34]
        try Data(pdfBytes).write(to: sourceFile)
        defer { try? FileManager.default.removeItem(at: sourceFile) }

        let config = UploadConfig(
            paperlessURL: "https://127.0.0.1:9999",  // unreachable → will throw
            apiToken: "fake-token",
            username: "",
            password: "",
            applyFolderTags: false,
            skipDuplicates: false,
            correspondentMappings: [:],
            folderTagRules: [:],
            filenameTagRules: [:],
            filenameCorrespondentRules: [:],
            documentTypeRules: [:],
            postUploadAction: "",
            archiveFolderPath: ""
        )

        let transport = PaperlessTransport(tokenStore: NoOpTokenStore())

        // The upload will fail because 127.0.0.1:9999 is unreachable, but the defer block
        // in performUpload should clean up the temp body file before propagating the error.
        do {
            try await transport.upload(
                filePath: sourceFile.path,
                tagIDs: [],
                correspondentID: nil,
                documentTypeID: nil,
                config: config,
                timeout: 5
            )
            XCTFail("Upload to unreachable server should have thrown")
        } catch {
            // Expected — now verify cleanup.
        }

        let afterContents = (try? FileManager.default.contentsOfDirectory(atPath: tempDir.path)) ?? []
        // `tempDir` is the shared system temp directory, so unrelated processes can add files
        // while this test runs. Only the transport's own leftovers are evidence of a leak, and
        // it names its multipart body file with a bare UUID
        // (`PaperlessTransport+Upload.swift`: `temporaryDirectory.appendingPathComponent(UUID().uuidString)`),
        // so restrict the diff to that shape rather than asserting on every new entry.
        let added = Set(afterContents)
            .subtracting(Set(beforeContents))
            .subtracting([sourceFile.lastPathComponent])
            .filter { UUID(uuidString: $0) != nil }
        XCTAssertTrue(
            added.isEmpty,
            "Temp body file(s) were not cleaned up after failed upload: \(added)"
        )
    }

    // MARK: - 5. UploadConfig

    func testUploadConfig_initializesCorrectly() {
        let config = UploadConfig(
            paperlessURL: "https://paperless.example.com",
            apiToken: "secret-token",
            username: "alice",
            password: "hunter2",
            applyFolderTags: true,
            skipDuplicates: false,
            correspondentMappings: ["Acme": "Acme Corp"],
            folderTagRules: ["invoices": "invoice"],
            filenameTagRules: ["receipt": "receipt"],
            filenameCorrespondentRules: [:],
            documentTypeRules: [:],
            postUploadAction: "move",
            archiveFolderPath: "/archive"
        )

        XCTAssertEqual(config.paperlessURL, "https://paperless.example.com")
        XCTAssertEqual(config.apiToken, "secret-token")
        XCTAssertEqual(config.username, "alice")
        XCTAssertEqual(config.password, "hunter2")
        XCTAssertTrue(config.applyFolderTags)
        XCTAssertFalse(config.skipDuplicates)
        XCTAssertEqual(config.correspondentMappings["Acme"], "Acme Corp")
        XCTAssertEqual(config.postUploadAction, "move")
        XCTAssertEqual(config.archiveFolderPath, "/archive")
    }

    /// `UploadConfig.description` must not leak credentials.
    func testUploadConfig_descriptionDoesNotLeakCredentials() {
        let config = UploadConfig(
            paperlessURL: "https://paperless.example.com",
            apiToken: "TOP-SECRET-TOKEN",
            username: "alice",
            password: "hunter2",
            applyFolderTags: false,
            skipDuplicates: false,
            correspondentMappings: [:],
            folderTagRules: [:],
            filenameTagRules: [:],
            filenameCorrespondentRules: [:],
            documentTypeRules: [:],
            postUploadAction: "",
            archiveFolderPath: ""
        )

        let desc = config.description
        XCTAssertFalse(desc.contains("TOP-SECRET-TOKEN"), "apiToken must not appear in description")
        XCTAssertFalse(desc.contains("hunter2"), "password must not appear in description")
        // username is also sensitive — verify it is absent
        XCTAssertFalse(desc.contains("alice"), "username must not appear in description")
    }

    /// `UploadConfig` carries an API token and a password, so it implements
    /// `CustomDebugStringConvertible` explicitly. Without it, the mirror-based default used by
    /// `dump()` and LLDB would print every stored property — credentials included — into logs
    /// and crash reports. This test is what keeps that conformance from being dropped.
    func testUploadConfig_debugDescriptionRedactsCredentials() {
        let config = UploadConfig(
            paperlessURL: "https://paperless.example.com",
            apiToken: "secret-token-abc123",
            username: "admin",
            password: "hunter2",
            applyFolderTags: false,
            skipDuplicates: false,
            correspondentMappings: [:],
            folderTagRules: [:],
            filenameTagRules: [:],
            filenameCorrespondentRules: [:],
            documentTypeRules: [:],
            postUploadAction: "",
            archiveFolderPath: ""
        )
        let debug = String(reflecting: config)
        XCTAssertFalse(debug.contains("secret-token-abc123"), "debugDescription must not leak apiToken")
        XCTAssertFalse(debug.contains("hunter2"), "debugDescription must not leak password")
        XCTAssertFalse(debug.contains("admin"), "debugDescription must not leak username")
        XCTAssertTrue(debug.contains("[REDACTED]"), "debugDescription should contain [REDACTED] placeholder")
    }

}
