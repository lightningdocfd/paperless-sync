// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing

@testable import PaperlessSyncCore

struct ErrorRedactionAndFilePermissionTests {
    @Test func malformedURLWithCredentialsIsNotEchoed() {
        let out = DiagnosticsExporter.redactedURL("http://admin:s3cret pw@host/ path")
        #expect(!out.contains("s3cret"))
        #expect(!out.contains("admin"))
        #expect(DiagnosticsExporter.redactedURL("") == "")
    }

    @Test func wellFormedURLStillRedactsCredentials() {
        let out = DiagnosticsExporter.redactedURL("https://admin:pw@paperless.local:8000/api")
        #expect(out == "https://[REDACTED]:[REDACTED]@paperless.local:8000/api")
    }

    @Test func ownerOnlyWriteIs0600AndReplacesExisting() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("r2-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("out.json")
        try Data("old".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)

        try DiagnosticsExporter.writeOwnerOnly(Data("new".utf8), to: url)

        #expect(try Data(contentsOf: url) == Data("new".utf8))
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["out.json"])
    }

    @Test func errorTextIsOneLineAndCapped() {
        let long = "line one\nline two\r\n" + String(repeating: "x", count: 500)
        let out = NotificationManager.sanitizedErrorText(long)
        #expect(!out.contains("\n") && !out.contains("\r"))
        #expect(out.count == 120)
        #expect(out.hasSuffix("..."))
        #expect(NotificationManager.sanitizedErrorText("short") == "short")
    }

    @Test func keychainDeleteOfMissingKeyIsOK() {
        let keychain = KeychainManager(service: "r2-test-\(UUID().uuidString)")
        #expect(keychain.delete(key: "missing"))
    }

    @MainActor @Test func headerValidationRejectsEmptyKey() {
        #expect(!ConnectionSettings.isSafeCustomHeader(key: "", value: "v"))
        #expect(!ConnectionSettings.isSafeCustomHeader(key: " \n", value: "v"))
        #expect(ConnectionSettings.isSafeCustomHeader(key: "X-Test", value: "v"))
    }

    @MainActor @Test func legacyAdoptionWithNothingStoredReportsNoMigration() {
        let keychain = KeychainManager(service: "r2-test-\(UUID().uuidString)")
        var vault = ConnectionVault()
        #expect(ConnectionSettings.adoptLegacyKeychainItems(into: &vault, keychain: keychain) == .nothingFound)
    }

    @MainActor @Test func onlyCredentialReadFailuresAbortLegacyAdoption() {
        typealias Keys = ConnectionSettings.SecureKeys
        for key in [Keys.username, Keys.password, Keys.apiToken] {
            #expect(ConnectionSettings.legacyReadFailureAborts(key: key))
        }
        for key in [Keys.primaryHeaders, Keys.secondaryHeaders] {
            #expect(!ConnectionSettings.legacyReadFailureAborts(key: key))
        }
    }
}
