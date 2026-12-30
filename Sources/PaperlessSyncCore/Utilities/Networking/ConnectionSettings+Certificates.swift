// SPDX-License-Identifier: GPL-3.0-only
//
//  ConnectionSettings+Certificates.swift
//  Self-signed certificate detection, pinning, and the vault load/save/migrate paths.
//
//  Split out of ConnectionSettings.swift to keep the settings class itself readable.

import Foundation
import PaperlessSyncShared
import Security

@MainActor
extension ConnectionSettings {
    var isPrimaryInsecure: Bool {
        guard let url = URL(string: paperlessURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme?.lowercased() == "http" else { return false }
        return !InsecureHTTPPolicy.isLocalHost(url.host)
    }

    var isSecondaryInsecure: Bool {
        guard useSecondaryURL else { return false }
        guard let url = URL(string: secondaryPaperlessURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme?.lowercased() == "http" else { return false }
        return !InsecureHTTPPolicy.isLocalHost(url.host)
    }

    /// The only address allowed to present an untrusted certificate: the primary one, when enabled.
    var selfSignedURL: URL? {
        allowSelfSignedCertificates ? URL(string: paperlessURL) : nil
    }

    /// Whether an address may present an untrusted certificate: it is https on the primary's host and port.
    func allowsSelfSigned(at address: String) -> Bool {
        guard let url = URL(string: address), url.scheme?.lowercased() == "https", let host = url.host else { return false }
        return PinningSessionDelegate.covers(selfSignedURL, host: host, port: url.port ?? 443)
    }

    /// Switches to username/password authentication by clearing the API token, which the transport prefers when set.
    func switchToCredentialAuthentication() {
        guard !apiToken.isEmpty else { return }
        apiToken = ""
    }

    /// Writes the vault to the Keychain; returns whether it was actually written.
    @discardableResult
    func saveVault() -> Bool {
        // The vault failed to load this session (corrupt blob or a real Keychain-read failure);
        // `vault` is an empty in-memory placeholder. Without this guard, the *next* settings
        // edit — any of them, every `didSet` calls this — would silently persist that placeholder
        // over the real stored vault (or the corrupt one still preserved for manual recovery),
        // even though the failure might have been transient. Refusing for the rest of this
        // session means a restart (after fixing the underlying issue, if any) is required before
        // settings can be saved again.
        guard !vaultLoadFailed else {
            Logger.error(
                "ConnectionSettings: refusing to save — the vault failed to load this session; restart the app",
                log: .secureStorage
            )
            return false
        }
        do {
            let data = try JSONEncoder().encode(vault)
            guard let jsonString = String(data: data, encoding: .utf8) else {
                setVaultSaveFailed(true)
                return false
            }
            try vaultWriter(keychain, jsonString)
            setVaultSaveFailed(false)
            return true
        } catch {
            Logger.error("ConnectionSettings: Failed to save vault: \(error)", log: .secureStorage)
            setVaultSaveFailed(true)
            return false
        }
    }

    /// Debounced by ~1s so only the settled value, after typing pauses, resets failures and retries.
    func triggerRetry() {
        retryDebounceTask?.cancel()
        retryDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            self?.performRetry()
        }
    }

    func performRetry() {
        guard let repo = syncRepo else { return }
        Task { [weak self] in
            do {
                try await Task.detached { try repo.resetAllFailures() }.value
            } catch {
                Logger.error("Failed to reset failures after settings change: \(error)", log: .general)
                return
            }
            self?.syncTrigger?()
        }
    }

    // Header management methods kept for UI compatibility
    func addSecondaryHeader(key: String, value: String) {
        let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedValue = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidHeaderName(trimmedKey), isValidHeaderValue(trimmedValue), !isReservedHeaderName(trimmedKey) else { return }
        var updatedHeaders = secondaryHeaders
        updatedHeaders[trimmedKey] = trimmedValue
        secondaryHeaders = updatedHeaders
    }

    func removeSecondaryHeader(key: String) {
        var updatedHeaders = secondaryHeaders
        updatedHeaders.removeValue(forKey: key)
        secondaryHeaders = updatedHeaders
    }

    func addPrimaryHeader(key: String, value: String) {
        let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedValue = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidHeaderName(trimmedKey), isValidHeaderValue(trimmedValue), !isReservedHeaderName(trimmedKey) else { return }
        var updatedHeaders = primaryHeaders
        updatedHeaders[trimmedKey] = trimmedValue
        primaryHeaders = updatedHeaders
    }

    func removePrimaryHeader(key: String) {
        var updatedHeaders = primaryHeaders
        updatedHeaders.removeValue(forKey: key)
        primaryHeaders = updatedHeaders
    }

    nonisolated func isValidHeaderName(_ name: String) -> Bool {
        Self.isHTTPTokenName(name)
    }

    nonisolated func isReservedHeaderName(_ name: String) -> Bool {
        Self.reservedHeaderNames.contains(name.lowercased())
    }

    nonisolated func isValidHeaderValue(_ value: String) -> Bool {
        // Check Unicode scalars directly: \r\n forms a single grapheme cluster in Swift,
        // so String.contains("\r") would miss CRLF sequences.
        return !value.unicodeScalars.contains(where: { $0 == "\r" || $0 == "\n" || $0 == "\0" })
    }

    func sanitizeCustomHeaders(_ headers: [String: String]) -> [String: String] {
        var sanitized: [String: String] = [:]
        for (key, value) in headers {
            let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedValue = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isValidHeaderName(trimmedKey), isValidHeaderValue(trimmedValue), !isReservedHeaderName(trimmedKey) else {
                continue
            }
            sanitized[trimmedKey] = trimmedValue
        }
        return sanitized
    }
}
