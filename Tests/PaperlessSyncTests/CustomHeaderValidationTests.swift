// SPDX-License-Identifier: GPL-3.0-only
@testable import PaperlessSyncCore
import XCTest

@MainActor
final class CustomHeaderValidationTests: XCTestCase {
    var connectionSettings: ConnectionSettings!

    override func setUp() async throws {
        let syncRepo = CompositeSyncRepository(dbManager: DatabaseManager(path: ":memory:"))
        connectionSettings = ConnectionSettings(syncRepo: syncRepo)
        connectionSettings.primaryHeaders = [:]
        connectionSettings.secondaryHeaders = [:]
    }

    override func tearDown() async throws {
        connectionSettings.primaryHeaders = [:]
        connectionSettings.secondaryHeaders = [:]
    }

    // MARK: - isValidHeaderName

    func testValidHeaderName_simple() {
        XCTAssertTrue(connectionSettings.isValidHeaderName("X-Custom-Header"))
    }

    func testValidHeaderName_withHyphens() {
        XCTAssertTrue(connectionSettings.isValidHeaderName("X-Custom-Header"))
        XCTAssertTrue(connectionSettings.isValidHeaderName("CF-Access-Client-Id"))
    }

    func testValidHeaderName_alphanumeric() {
        XCTAssertTrue(connectionSettings.isValidHeaderName("Header123"))
    }

    func testInvalidHeaderName_empty() {
        XCTAssertFalse(connectionSettings.isValidHeaderName(""))
    }

    func testInvalidHeaderName_withSpace() {
        XCTAssertFalse(connectionSettings.isValidHeaderName("My Header"))
        XCTAssertFalse(connectionSettings.isValidHeaderName(" X-Header"))
    }

    func testInvalidHeaderName_withAtSymbol() {
        XCTAssertFalse(connectionSettings.isValidHeaderName("user@host"))
    }

    func testInvalidHeaderName_withNullByte() {
        XCTAssertFalse(connectionSettings.isValidHeaderName("Header\0Name"))
    }

    func testInvalidHeaderName_withCRLF() {
        XCTAssertFalse(connectionSettings.isValidHeaderName("Header\r\nInjected"))
        XCTAssertFalse(connectionSettings.isValidHeaderName("Header\nInjected"))
    }

    func testInvalidHeaderName_withColon() {
        XCTAssertFalse(connectionSettings.isValidHeaderName("X-Header:Value"))
    }

    // MARK: - isValidHeaderValue

    func testValidHeaderValue_plainString() {
        XCTAssertTrue(connectionSettings.isValidHeaderValue("Bearer token123"))
    }

    func testValidHeaderValue_empty() {
        XCTAssertTrue(connectionSettings.isValidHeaderValue(""))
    }

    func testValidHeaderValue_specialChars() {
        XCTAssertTrue(connectionSettings.isValidHeaderValue("value with spaces and !@#$%^&*()"))
    }

    func testInvalidHeaderValue_carriageReturn() {
        XCTAssertFalse(connectionSettings.isValidHeaderValue("value\rinjected"))
    }

    func testInvalidHeaderValue_lineFeed() {
        XCTAssertFalse(connectionSettings.isValidHeaderValue("value\ninjected"))
    }

    func testInvalidHeaderValue_CRLF() {
        XCTAssertFalse(connectionSettings.isValidHeaderValue("value\r\nX-Injected: evil"))
    }

    func testInvalidHeaderValue_nullByte() {
        XCTAssertFalse(connectionSettings.isValidHeaderValue("value\0injected"))
    }

    // MARK: - addPrimaryHeader validation

    @MainActor
    func testAddPrimaryHeader_validHeaderAccepted() {
        connectionSettings.addPrimaryHeader(key: "X-Custom-Header", value: "safe-value")
        XCTAssertEqual(connectionSettings.primaryHeaders["X-Custom-Header"], "safe-value")
    }

    @MainActor
    func testAddPrimaryHeader_CRLFInValueRejected() {
        connectionSettings.addPrimaryHeader(key: "X-Header", value: "value\r\nX-Injected: evil")
        XCTAssertNil(connectionSettings.primaryHeaders["X-Header"])
        XCTAssertNil(connectionSettings.primaryHeaders["X-Injected"])
    }

    @MainActor
    func testAddPrimaryHeader_nullByteInNameRejected() {
        connectionSettings.addPrimaryHeader(key: "X-Header\0", value: "value")
        XCTAssertTrue(connectionSettings.primaryHeaders.isEmpty)
    }

    @MainActor
    func testAddPrimaryHeader_spaceInNameRejected() {
        connectionSettings.addPrimaryHeader(key: "Bad Header", value: "value")
        XCTAssertTrue(connectionSettings.primaryHeaders.isEmpty)
    }

    @MainActor
    func testAddPrimaryHeader_atSymbolInNameRejected() {
        connectionSettings.addPrimaryHeader(key: "user@example", value: "value")
        XCTAssertTrue(connectionSettings.primaryHeaders.isEmpty)
    }

    @MainActor
    func testAddPrimaryHeader_leadingTrailingWhitespaceStripped() {
        connectionSettings.addPrimaryHeader(key: "  X-Custom  ", value: "  trimmed  ")
        XCTAssertEqual(connectionSettings.primaryHeaders["X-Custom"], "trimmed")
        XCTAssertNil(connectionSettings.primaryHeaders["  X-Custom  "])
    }

    // MARK: - addSecondaryHeader validation

    @MainActor
    func testAddSecondaryHeader_validHeaderAccepted() {
        connectionSettings.addSecondaryHeader(key: "CF-Access-Client-Id", value: "abc123")
        XCTAssertEqual(connectionSettings.secondaryHeaders["CF-Access-Client-Id"], "abc123")
    }

    @MainActor
    func testAddSecondaryHeader_CRLFInValueRejected() {
        connectionSettings.addSecondaryHeader(key: "X-Header", value: "value\r\nX-Injected: evil")
        XCTAssertNil(connectionSettings.secondaryHeaders["X-Header"])
    }

    @MainActor
    func testAddSecondaryHeader_lineFeedInValueRejected() {
        connectionSettings.addSecondaryHeader(key: "X-Header", value: "line1\nline2")
        XCTAssertNil(connectionSettings.secondaryHeaders["X-Header"])
    }

    @MainActor
    func testAddSecondaryHeader_leadingTrailingWhitespaceStripped() {
        connectionSettings.addSecondaryHeader(key: "  X-Forwarded-For  ", value: "  127.0.0.1  ")
        XCTAssertEqual(connectionSettings.secondaryHeaders["X-Forwarded-For"], "127.0.0.1")
    }

    @MainActor
    func testAddPrimaryHeader_reservedAuthorizationRejected() {
        connectionSettings.addPrimaryHeader(key: "Authorization", value: "Bearer token")
        XCTAssertNil(connectionSettings.primaryHeaders["Authorization"])
    }

    @MainActor
    func testAddSecondaryHeader_reservedHostRejected_caseInsensitive() {
        connectionSettings.addSecondaryHeader(key: "hOsT", value: "evil.example")
        XCTAssertNil(connectionSettings.secondaryHeaders["hOsT"])
    }

    // MARK: - CRLF Injection Edge Cases

    func testInvalidHeaderValue_crlfEmbeddedInMiddle() {
        // Test injection pattern: "text\r\nX-Injected: malicious"
        let maliciousValue = "Bearer token\r\nX-Injected: evil-header"
        XCTAssertFalse(connectionSettings.isValidHeaderValue(maliciousValue))
    }

    @MainActor
    func testAddPrimaryHeader_crlfEmbeddedInMiddleRejected() {
        let maliciousValue = "valid-prefix\r\nX-Injected: malicious"
        connectionSettings.addPrimaryHeader(key: "X-Custom", value: maliciousValue)
        XCTAssertNil(connectionSettings.primaryHeaders["X-Custom"])
        XCTAssertNil(connectionSettings.primaryHeaders["X-Injected"])
    }

    @MainActor
    func testAddSecondaryHeader_crlfEmbeddedInMiddleRejected() {
        let maliciousValue = "Bearer token\r\nAuthorization: admin"
        connectionSettings.addSecondaryHeader(key: "X-Auth", value: maliciousValue)
        XCTAssertNil(connectionSettings.secondaryHeaders["X-Auth"])
        XCTAssertNil(connectionSettings.secondaryHeaders["Authorization"])
    }

    func testValidHeaderValue_doubleEncodedCrlf() {
        // Test literal backslash-r-backslash-n (not actual CR/LF bytes)
        let doubleEncodedValue = "Bearer token\\r\\nX-Injected: evil"
        XCTAssertTrue(connectionSettings.isValidHeaderValue(doubleEncodedValue))
    }

    @MainActor
    func testAddPrimaryHeader_doubleEncodedCrlfAccepted() {
        // Literal "\\r\\n" as backslashes should be treated as safe string
        let safeValue = "value\\r\\nX-Injected: notreal"
        connectionSettings.addPrimaryHeader(key: "X-Header", value: safeValue)
        XCTAssertEqual(connectionSettings.primaryHeaders["X-Header"], safeValue)
    }

    func testInvalidHeaderValue_crWithoutLf() {
        // Test carriage return without line feed
        let crOnlyValue = "value\rinjected"
        XCTAssertFalse(connectionSettings.isValidHeaderValue(crOnlyValue))
    }

    @MainActor
    func testAddSecondaryHeader_crWithoutLfRejected() {
        let crOnlyValue = "Bearer token\radmin"
        connectionSettings.addSecondaryHeader(key: "X-Token", value: crOnlyValue)
        XCTAssertNil(connectionSettings.secondaryHeaders["X-Token"])
    }

    func testInvalidHeaderValue_lfWithoutCr() {
        // Test line feed without carriage return
        let lfOnlyValue = "value\ninjected"
        XCTAssertFalse(connectionSettings.isValidHeaderValue(lfOnlyValue))
    }

    @MainActor
    func testAddPrimaryHeader_lfWithoutCrRejected() {
        let lfOnlyValue = "safe-prefix\nX-Injected: evil"
        connectionSettings.addPrimaryHeader(key: "X-Header", value: lfOnlyValue)
        XCTAssertNil(connectionSettings.primaryHeaders["X-Header"])
        XCTAssertNil(connectionSettings.primaryHeaders["X-Injected"])
    }

    func testInvalidHeaderValue_multipleInjectionAttempts() {
        // Test multiple CRLF sequences in one value
        let multipleInjection = "token\r\nX-Injected: evil\r\nAnother: header"
        XCTAssertFalse(connectionSettings.isValidHeaderValue(multipleInjection))
    }

    @MainActor
    func testAddSecondaryHeader_multipleInjectionAttemptsRejected() {
        let multipleInjection = "value\r\nHeader1: bad\r\nHeader2: worse"
        connectionSettings.addSecondaryHeader(key: "X-Safe", value: multipleInjection)
        XCTAssertNil(connectionSettings.secondaryHeaders["X-Safe"])
        XCTAssertNil(connectionSettings.secondaryHeaders["Header1"])
        XCTAssertNil(connectionSettings.secondaryHeaders["Header2"])
    }
}
