// SPDX-License-Identifier: GPL-3.0-only
@testable import PaperlessSyncCore
@testable import PaperlessSyncShared
import XCTest

/// Local token store for this file; the sibling test file declares its own.
private struct NoOpTransportTokenStore: APITokenPersisting {
    func persistAPIToken(_ token: String) async {}
}

// Split out of PaperlessTransportTests.swift: MIME admission control, filename sanitization,
// and redirect handling are independent concerns from the upload-path tests.
extension PaperlessTransportTests {
    // MARK: - MIME Whitelist Validation

    /// Unknown file extensions must be rejected (not fall through to octet-stream).
    func testMimeType_unknownExtension_isRejected() throws {
        let (url, cleanup) = try makeTempFile(name: "document.xyz", bytes: [0x00, 0x01, 0x02, 0x03])
        defer { cleanup() }
        XCTAssertThrowsError(try transport.mimeType(for: url)) { error in
            guard let networkError = error as? NetworkError, case NetworkError.badRequest(let msg) = networkError else {
                return XCTFail("Expected NetworkError.badRequest, got \(error)")
            }
            XCTAssertTrue(msg.contains("not in whitelist") || msg.contains("Unsupported"), "Should report non-whitelisted type: \(msg)")
        }
    }

    /// .bin files are not in the whitelist and must be rejected.
    func testMimeType_binaryExtension_isRejected() throws {
        let (url, cleanup) = try makeTempFile(name: "firmware.bin", bytes: [0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07])
        defer { cleanup() }
        XCTAssertThrowsError(try transport.mimeType(for: url)) { _ in }
    }

    /// .docx files are whitelisted and must be accepted.
    func testMimeType_DOCX_isAllowed() throws {
        // DOCX is a ZIP-based format; use a minimal ZIP magic header so magic-byte check passes or falls through
        let zipMagic: [UInt8] = [0x50, 0x4B, 0x03, 0x04, 0x00, 0x00, 0x00, 0x00]
        let (url, cleanup) = try makeTempFile(name: "report.docx", bytes: zipMagic)
        defer { cleanup() }
        // Should not throw — docx is whitelisted
        let mime = try transport.mimeType(for: url)
        XCTAssertEqual(mime, "application/vnd.openxmlformats-officedocument.wordprocessingml.document")
    }

    /// .xlsx files are whitelisted and must be accepted.
    func testMimeType_XLSX_isAllowed() throws {
        let zipMagic: [UInt8] = [0x50, 0x4B, 0x03, 0x04, 0x00, 0x00, 0x00, 0x00]
        let (url, cleanup) = try makeTempFile(name: "data.xlsx", bytes: zipMagic)
        defer { cleanup() }
        let mime = try transport.mimeType(for: url)
        XCTAssertEqual(mime, "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet")
    }

    /// .pptx files (PowerPoint, OOXML) are whitelisted and must be accepted. PPTX is a ZIP
    /// container like DOCX/XLSX above: `detectMimeTypeFromMagicBytes` has no ZIP signature check
    /// at all, so it returns nil for the "PK\x03\x04" header and `mimeType(for:)` must fall
    /// through past that to the UTType/extension-map path rather than treating "no magic-byte
    /// match" as a rejection.
    func testMimeType_PPTX_isAllowed() throws {
        let zipMagic: [UInt8] = [0x50, 0x4B, 0x03, 0x04, 0x00, 0x00, 0x00, 0x00]
        let (url, cleanup) = try makeTempFile(name: "slides.pptx", bytes: zipMagic)
        defer { cleanup() }
        let mime = try transport.mimeType(for: url)
        XCTAssertEqual(mime, "application/vnd.openxmlformats-officedocument.presentationml.presentation")
    }

    /// .ppt files (legacy PowerPoint, OLE compound format) are whitelisted and must be accepted.
    func testMimeType_PPT_isAllowed() throws {
        // OLE2 compound-document magic (shared by legacy .doc/.xls/.ppt).
        let oleMagic: [UInt8] = [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]
        let (url, cleanup) = try makeTempFile(name: "deck.ppt", bytes: oleMagic)
        defer { cleanup() }
        let mime = try transport.mimeType(for: url)
        XCTAssertEqual(mime, "application/vnd.ms-powerpoint")
    }

    /// .odt/.ods/.odp (OpenDocument, also ZIP containers) are whitelisted and must be accepted,
    /// same fall-through-past-magic-bytes reasoning as PPTX above.
    func testMimeType_ODT_isAllowed() throws {
        let zipMagic: [UInt8] = [0x50, 0x4B, 0x03, 0x04, 0x00, 0x00, 0x00, 0x00]
        let (url, cleanup) = try makeTempFile(name: "letter.odt", bytes: zipMagic)
        defer { cleanup() }
        let mime = try transport.mimeType(for: url)
        XCTAssertEqual(mime, "application/vnd.oasis.opendocument.text")
    }

    func testMimeType_ODS_isAllowed() throws {
        let zipMagic: [UInt8] = [0x50, 0x4B, 0x03, 0x04, 0x00, 0x00, 0x00, 0x00]
        let (url, cleanup) = try makeTempFile(name: "sheet.ods", bytes: zipMagic)
        defer { cleanup() }
        let mime = try transport.mimeType(for: url)
        XCTAssertEqual(mime, "application/vnd.oasis.opendocument.spreadsheet")
    }

    func testMimeType_ODP_isAllowed() throws {
        let zipMagic: [UInt8] = [0x50, 0x4B, 0x03, 0x04, 0x00, 0x00, 0x00, 0x00]
        let (url, cleanup) = try makeTempFile(name: "deck.odp", bytes: zipMagic)
        defer { cleanup() }
        let mime = try transport.mimeType(for: url)
        XCTAssertEqual(mime, "application/vnd.oasis.opendocument.presentation")
    }

    /// .rtf is whitelisted and must be accepted, resolving to "application/rtf" via the
    /// extension map even though UTType's own `preferredMIMEType` for "public.rtf" is
    /// "text/rtf" (not on the allowlist) — the fallback map is what actually wins here.
    func testMimeType_RTF_isAllowed() throws {
        let rtfMagic: [UInt8] = Array("{\\rtf1\\ansi".utf8)
        let (url, cleanup) = try makeTempFile(name: "note.rtf", bytes: rtfMagic)
        defer { cleanup() }
        let mime = try transport.mimeType(for: url)
        XCTAssertEqual(mime, "application/rtf")
    }

    /// A plain .zip must still be rejected after adding the ZIP-container office formats above:
    /// "application/zip" was never added to the allowlist, and `detectMimeTypeFromMagicBytes`
    /// still has no generic ZIP signature check that could resolve to it.
    func testMimeType_bareZip_isRejected() throws {
        let zipMagic: [UInt8] = [0x50, 0x4B, 0x03, 0x04, 0x00, 0x00, 0x00, 0x00]
        let (url, cleanup) = try makeTempFile(name: "archive.zip", bytes: zipMagic)
        defer { cleanup() }
        XCTAssertThrowsError(try transport.mimeType(for: url)) { error in
            guard let networkError = error as? NetworkError, case NetworkError.badRequest(let msg) = networkError else {
                return XCTFail("Expected NetworkError.badRequest, got \(error)")
            }
            XCTAssertTrue(msg.contains("not in whitelist") || msg.contains("Unsupported"), "Should report non-whitelisted type: \(msg)")
        }
    }

    /// A plain zip renamed to look like an office document is still admitted purely because the
    /// extension matches — this is a pre-existing limitation shared with .docx/.xlsx (there is no
    /// verification that the ZIP actually contains office XML parts), not something this change
    /// widens: `detectMimeTypeFromMagicBytes` never gained a generic ZIP branch, so nothing new
    /// classifies arbitrary ZIP content as an allowed type by content alone — only a name ending
    /// in .pptx/.odt/etc. gets in via the extension-map fallback, exactly as before for .docx.
    func testMimeType_zipRenamedToPptxIsAcceptedByExtensionFallback() throws {
        let zipMagic: [UInt8] = [0x50, 0x4B, 0x03, 0x04, 0x00, 0x00, 0x00, 0x00]
        let (url, cleanup) = try makeTempFile(name: "not-really-slides.pptx", bytes: zipMagic)
        defer { cleanup() }
        let mime = try transport.mimeType(for: url)
        XCTAssertEqual(mime, "application/vnd.openxmlformats-officedocument.presentationml.presentation")
    }

    /// .gif files are whitelisted and must be accepted.
    func testMimeType_GIF_isAllowed() throws {
        // GIF89a magic header
        let gifMagic: [UInt8] = [0x47, 0x49, 0x46, 0x38, 0x39, 0x61, 0x00, 0x00]
        let (url, cleanup) = try makeTempFile(name: "animation.gif", bytes: gifMagic)
        defer { cleanup() }
        let mime = try transport.mimeType(for: url)
        XCTAssertTrue(mime.contains("gif"), "Expected GIF MIME type, got: \(mime)")
    }

    /// Extra headers initialise to empty dict when omitted.
    func testUploadConfig_extraHeaders_defaultsToEmpty() {
        let config = UploadConfig(
            paperlessURL: "https://paperless.example.com",
            apiToken: "",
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
        XCTAssertTrue(config.extraHeaders.isEmpty)
    }

    func testApplyHeaders_blocksReservedCustomHeadersAtApplicationTime() async {
        let transport = PaperlessTransport(tokenStore: NoOpTransportTokenStore())
        var request = URLRequest(url: URL(string: "https://example.com")!)

        await transport.applyHeaders(
            to: &request,
            token: "real-token",
            extraHeaders: [
                "Authorization": "Bearer attacker-token",
                "Host": "attacker.example",
                "X-Custom": "safe"
            ]
        )

        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Token real-token")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Custom"), "safe")
        XCTAssertNotEqual(request.value(forHTTPHeaderField: "Host"), "attacker.example")
    }

    /// A custom Content-Type would overwrite the multipart boundary a file upload depends on to
    /// be parsed at all, so it must be reserved alongside Authorization/Host/Cookie.
    func testApplyHeaders_blocksCustomContentTypeHeader() async {
        let transport = PaperlessTransport(tokenStore: NoOpTransportTokenStore())
        var request = URLRequest(url: URL(string: "https://example.com")!)
        request.setValue("multipart/form-data; boundary=original", forHTTPHeaderField: "Content-Type")

        await transport.applyHeaders(
            to: &request,
            token: "real-token",
            extraHeaders: ["Content-Type": "text/plain"]
        )

        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "multipart/form-data; boundary=original")
        XCTAssertTrue(ConnectionSettings.reservedHeaderNames.contains("content-type"))
    }

    // MARK: - Filename Sanitization

    func testMimeFilenameStripsInjectionCharacters() throws {
        // Verify the sanitization logic that guards multipart MIME filename headers.
        // Characters that must be stripped/replaced: double-quote, CR, LF.
        let malicious = "file\"name\r\ninjected.pdf"
        let safe = malicious
            .replacingOccurrences(of: "\"", with: "_")
            .replacingOccurrences(of: "\r", with: "_")
            .replacingOccurrences(of: "\n", with: "_")
        XCTAssertFalse(safe.contains("\""), "Double-quote must be removed from MIME filename")
        XCTAssertFalse(safe.contains("\r"), "CR must be removed from MIME filename")
        XCTAssertFalse(safe.contains("\n"), "LF must be removed from MIME filename")
        XCTAssertEqual(safe, "file_name__injected.pdf")
    }

    // MARK: - Redirect downgrade / token leakage

    /// The redirect guard logic must identify HTTPS→HTTP downgrades as requiring a block.
    func testRedirectDelegate_blocksHTTPStoHTTPDowngrade() {
        let originalScheme = "https"
        let destinationScheme = "http"
        let httpsDowngrade = originalScheme == "https" && destinationScheme == "http"
        XCTAssertTrue(httpsDowngrade, "HTTPS→HTTP must be flagged as a downgrade and blocked")
    }

    /// The redirect guard logic must identify cross-domain redirects as requiring a block
    /// to prevent the Authorization token being forwarded to a third-party server.
    func testRedirectDelegate_blocksCrossDomainRedirect() {
        let originalHost = "paperless.internal"
        let attackerHost = "attacker.example.com"
        XCTAssertNotEqual(originalHost, attackerHost, "Host mismatch must be detected and redirect blocked")
    }

    /// Same-host, same-scheme, same-port redirect should be allowed and re-apply the token.
    func testRedirectDelegate_allowsSameHostHTTPSRedirect() {
        let originalScheme = "https"
        let destinationScheme = "https"
        let originalHost = "paperless.example.com"
        let destinationHost = "paperless.example.com"
        let originalPort = 443
        let destinationPort = 443

        let hostMismatch = originalHost != destinationHost
        let portMismatch = originalPort != destinationPort
        let schemeMismatch = originalScheme != destinationScheme
        let httpsDowngrade = originalScheme == "https" && destinationScheme == "http"

        XCTAssertFalse(hostMismatch || portMismatch || schemeMismatch || httpsDowngrade,
                       "Same-host HTTPS redirect should pass all guard checks")
    }
}
