// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Observation
import Security

// MARK: - Vault

// Hoisted to file scope: nested inside `ConnectionSettings` their own `CodingKeys` sat two levels
// deep, and the decoding contract below is the load-bearing part of credential storage — it
// deserves to be readable without scrolling through the settings class.

struct ConnectionVault: Codable {
    /// Storage generation this vault was written by. `0` means "written before versioning
    /// existed", which is what every pre-existing vault decodes to and is the only state in which
    /// values are still adopted from `UserDefaults`.
    ///
    /// Without this, adoption had to key off the *value* — "the vault's URL is empty, so take the
    /// one from `UserDefaults`" — and an empty secondary URL or a `false` TLS flag is precisely
    /// the healthy steady state, so the adoption window never closed. See
    /// `ConnectionSettings.LegacyDefaultsKeys`.
    var schemaVersion: Int = 0
    var apiToken: String = ""
    var password: String = ""
    var username: String = ""
    var primaryHeaders: [String: String] = [:]
    var secondaryHeaders: [String: String] = [:]
    var certificateSettings: CertificateSettings = CertificateSettings()
    var paperlessURL: String = ""
    var secondaryPaperlessURL: String = ""
    var useSecondaryURL: Bool = false
    var allowSelfSignedCertificates: Bool = false
    var allowInsecureHTTP: Bool = false

    enum CodingKeys: String, CodingKey {
        case schemaVersion
        case apiToken, password, username, primaryHeaders, secondaryHeaders, certificateSettings
        case paperlessURL, secondaryPaperlessURL, useSecondaryURL, allowSelfSignedCertificates
        case allowInsecureHTTP
    }

    init() {}

    /// Decodes key by key with `decodeIfPresent`, falling back to the property defaults.
    ///
    /// The synthesized initializer throws on the *first* missing key, and Swift does not
    /// consult a property's default value to fill the gap. A vault written by an older build
    /// has fewer keys, so synthesized decoding would fail, the caller would fall through to the
    /// legacy-migration branch, and that branch reads individual Keychain items which migration
    /// already deleted — silently wiping the user's token and password. Any field added here
    /// must keep a default so old vaults keep decoding.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 0
        apiToken = try container.decodeIfPresent(String.self, forKey: .apiToken) ?? ""
        password = try container.decodeIfPresent(String.self, forKey: .password) ?? ""
        username = try container.decodeIfPresent(String.self, forKey: .username) ?? ""
        primaryHeaders = try container.decodeIfPresent([String: String].self, forKey: .primaryHeaders) ?? [:]
        secondaryHeaders = try container.decodeIfPresent([String: String].self, forKey: .secondaryHeaders) ?? [:]
        certificateSettings =
            try container.decodeIfPresent(CertificateSettings.self, forKey: .certificateSettings)
            ?? CertificateSettings()
        paperlessURL = try container.decodeIfPresent(String.self, forKey: .paperlessURL) ?? ""
        secondaryPaperlessURL = try container.decodeIfPresent(String.self, forKey: .secondaryPaperlessURL) ?? ""
        useSecondaryURL = try container.decodeIfPresent(Bool.self, forKey: .useSecondaryURL) ?? false
        allowSelfSignedCertificates =
            try container.decodeIfPresent(Bool.self, forKey: .allowSelfSignedCertificates) ?? false
        allowInsecureHTTP = try container.decodeIfPresent(Bool.self, forKey: .allowInsecureHTTP) ?? false
    }
}

struct CertificateSettings: Codable {
    var enableCertificatePinning: Bool = false
    var pinnedCertificateSHA256: String = ""

    enum CodingKeys: String, CodingKey {
        case enableCertificatePinning, pinnedCertificateSHA256
    }

    init() {}

    /// Same tolerance as `ConnectionVault` — see the note there.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enableCertificatePinning =
            try container.decodeIfPresent(Bool.self, forKey: .enableCertificatePinning) ?? false
        pinnedCertificateSHA256 =
            try container.decodeIfPresent(String.self, forKey: .pinnedCertificateSHA256) ?? ""
    }
}

@MainActor
@Observable
class ConnectionSettings: SettingsBase, ConnectionSettingsProtocol {
    /// Header names a user-supplied custom header may never set.
    ///
    /// `nonisolated` because this is an immutable `Set<String>`: it inherits `@MainActor` from the
    /// enclosing class purely by syntax, but the transport reads it from nonisolated request-building
    /// code. There is nothing to isolate.
    nonisolated static let reservedHeaderNames: Set<String> = [
        "authorization",
        "host",
        "content-length",
        "content-type",
        "cookie",
        "transfer-encoding"
    ]
    /// The storage generation `saveVault` writes. Bump when a migration must run once more.
    ///
    /// v2 carries no format change. It exists to force exactly one rewrite of the Keychain item
    /// so it picks up `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`: the protection class is
    /// only applied when an item is written, and a settled vault is otherwise never rewritten.
    static let currentVaultSchemaVersion = 2

    /// The generation at which legacy storage stopped being read. Adoption is gated on *this*,
    /// never on `currentVaultSchemaVersion`: bumping the current version for an unrelated reason
    /// must not re-open the window and hand a `defaults write` one more chance to be adopted.
    static let legacyAdoptionSchemaVersion = 1

    /// Legacy `UserDefaults` keys.
    ///
    /// These settings now live in the Keychain vault; the constants remain only so values can be
    /// migrated out of `UserDefaults` once and then deleted.
    ///
    /// Adoption is gated on `ConnectionVault.schemaVersion`, not on the vault's current value. Once
    /// the vault is at the current generation these keys are deleted without ever being read.
    enum LegacyDefaultsKeys {
        static let paperlessURL = "paperlessURL"
        static let secondaryPaperlessURL = "secondaryPaperlessURL"
        static let useSecondaryURL = "useSecondaryURL"
        static let allowSelfSignedCertificates = "allowSelfSignedCertificates"

        static let all = [paperlessURL, secondaryPaperlessURL, useSecondaryURL, allowSelfSignedCertificates]
    }

    /// Credential keys from the generation *before* credentials moved to the Keychain at all.
    ///
    /// These predate `LegacyDefaultsKeys` and were never named by any migration, so an install
    /// old enough to have written them kept a plaintext API token in
    /// `~/Library/Preferences/com.paperlesssync.macos.plist` — readable by any process running as the
    /// user, with no Keychain prompt — through every subsequent migration. Nothing in production
    /// has ever *read* them (the token is only ever read from the Keychain), so they are pure
    /// residue: adopted only when the vault has no value of its own, then deleted.
    enum LegacyCredentialDefaultsKeys {
        static let apiToken = "apiToken"
        static let password = "password"
        static let username = "username"

        static let all = [apiToken, password, username]
    }

    /// The URL a fresh install starts with.
    static let defaultPaperlessURL = "http://localhost:8000"

    enum SecureKeys {
        static let connectionVault = "connectionVault"
        /// Where an undecodable vault blob is preserved for manual recovery. Never written to by
        /// normal operation — only `loadVault`'s corrupt-vault path touches it.
        static let connectionVaultCorruptBackup = "connectionVault.corrupt"
        // Legacy keys for migration
        static let apiToken = "apiToken"
        static let password = "password"
        static let username = "username"
        static let primaryHeaders = "primaryHeaders"
        static let secondaryHeaders = "secondaryHeaders"
    }

    @ObservationIgnored var vault = ConnectionVault()
    /// Set when the stored vault could not be read/decoded at launch, so this instance is running
    /// on an empty in-memory placeholder. `saveVault()` refuses to write while this is set — see
    /// `LoadedVault.loadFailed` for why persisting that placeholder would be destructive.
    @ObservationIgnored private(set) var vaultLoadFailed = false
    let syncRepo: (any SyncRepositoryProtocol)?
    /// The Keychain service this instance's vault lives in. Injectable so a test never touches the
    /// service holding the user's real credentials; defaults to the app's own.
    let keychain: KeychainManager
    /// Writes the encoded vault to the Keychain; injectable so a test can simulate a failed write.
    @ObservationIgnored let vaultWriter: @Sendable (KeychainManager, String) throws -> Void
    @ObservationIgnored var syncTrigger: (() -> Void)?
    /// True while a refreshed token is written back, so that write does not reset failed rows.
    @ObservationIgnored var isPersistingRefreshedToken = false
    /// Coalesces `triggerRetry()` calls so a half-typed token or URL does not reset failures and
    /// force-sync per keystroke. See `triggerRetry()` in ConnectionSettings+Certificates.swift.
    @ObservationIgnored var retryDebounceTask: Task<Void, Never>?

    /// True when the last vault write failed; observable so the settings screen can show it.
    private(set) var vaultSaveFailed = false

    /// User-facing description of a vault that failed to load or save, nil when storage is healthy.
    var vaultStatusMessage: String? {
        if vaultLoadFailed {
            return "Saved connection settings could not be read from the Keychain. Changes will not be saved; restart the app."
        }
        if vaultSaveFailed {
            return "Connection settings could not be saved to the Keychain. They will be lost when the app quits."
        }
        return nil
    }

    func setVaultSaveFailed(_ failed: Bool) {
        if vaultSaveFailed != failed { vaultSaveFailed = failed }
    }

    init(
        syncRepo: (any SyncRepositoryProtocol)? = nil,
        keychain: KeychainManager = .standard,
        defaults: UserDefaults = SettingsStore.defaults,
        vaultWriter: @escaping @Sendable (KeychainManager, String) throws -> Void = {
            try $0.save(key: SecureKeys.connectionVault, value: $1)
        }
    ) {
        self.syncRepo = syncRepo
        self.keychain = keychain
        self.vaultWriter = vaultWriter

        let loaded = Self.loadVault(keychain: keychain, defaults: defaults)
        let vault = loaded.vault
        self.vault = vault
        self.vaultLoadFailed = loaded.loadFailed

        self.paperlessURL = vault.paperlessURL
        self.secondaryPaperlessURL = vault.secondaryPaperlessURL
        self.useSecondaryURL = vault.useSecondaryURL
        self.allowSelfSignedCertificates = vault.allowSelfSignedCertificates
        self.allowInsecureHTTP = vault.allowInsecureHTTP
        self.apiToken = vault.apiToken
        self.password = vault.password
        self.username = vault.username
        self.secondaryHeaders = vault.secondaryHeaders
        self.primaryHeaders = vault.primaryHeaders
        self.enableCertificatePinning = vault.certificateSettings.enableCertificatePinning
        self.pinnedCertificateSHA256 = vault.certificateSettings.pinnedCertificateSHA256

        super.init(defaults: defaults)
        InsecureHTTPPolicy.isAllowed = vault.allowInsecureHTTP

        if loaded.needsMigration {
            if saveVault() {
                deleteLegacyStorage(keychain: keychain, defaults: defaults)
            }
        }
    }

    var paperlessURL: String {
        didSet {
            let sanitized = paperlessURL.trimmingCharacters(in: .whitespacesAndNewlines).prefix(2048)
            if paperlessURL != sanitized {
                paperlessURL = String(sanitized)
                return
            }
            vault.paperlessURL = paperlessURL
            saveVault()
            triggerRetry()
        }
    }

    var secondaryPaperlessURL: String {
        didSet {
            let sanitized = secondaryPaperlessURL.trimmingCharacters(in: .whitespacesAndNewlines).prefix(2048)
            if secondaryPaperlessURL != sanitized {
                secondaryPaperlessURL = String(sanitized)
                return
            }
            vault.secondaryPaperlessURL = secondaryPaperlessURL
            saveVault()
            triggerRetry()
        }
    }

    var useSecondaryURL: Bool {
        didSet {
            vault.useSecondaryURL = useSecondaryURL
            saveVault()
            triggerRetry()
        }
    }

    var secondaryHeaders: [String: String] {
        didSet { 
            let sanitized = sanitizeCustomHeaders(secondaryHeaders)
            if secondaryHeaders != sanitized {
                secondaryHeaders = sanitized
                return
            }
            vault.secondaryHeaders = secondaryHeaders
            saveVault()
            triggerRetry()
        }
    }

    var primaryHeaders: [String: String] {
        didSet { 
            let sanitized = sanitizeCustomHeaders(primaryHeaders)
            if primaryHeaders != sanitized {
                primaryHeaders = sanitized
                return
            }
            vault.primaryHeaders = primaryHeaders
            saveVault()
            triggerRetry()
        }
    }

    var username: String {
        didSet {
            let sanitized = String(username.prefix(256))
            if username != sanitized {
                username = sanitized
                return
            }
            vault.username = username
            saveVault()
            triggerRetry()
        }
    }

    var apiToken: String {
        didSet {
            let sanitized = String(apiToken.prefix(2048))
            if apiToken != sanitized {
                apiToken = sanitized
                return
            }
            vault.apiToken = apiToken
            saveVault()
            if !isPersistingRefreshedToken { triggerRetry() }
        }
    }

    var password: String {
        didSet {
            if password.count > 1024 {
                Logger.error(
                    "Password truncated: original length \(password.count) exceeds the 1024-character limit. "
                        + "The password has been shortened.",
                    log: .secureStorage)
                password = String(password.prefix(1024))
                return
            }
            vault.password = password
            saveVault()
            triggerRetry()
        }
    }

    var allowSelfSignedCertificates: Bool {
        didSet {
            vault.allowSelfSignedCertificates = allowSelfSignedCertificates
            saveVault()
            if allowSelfSignedCertificates != oldValue { triggerRetry() }
        }
    }

    /// Lets the token and credentials travel over plain http:// to a non-local host; off by default.
    var allowInsecureHTTP: Bool {
        didSet {
            vault.allowInsecureHTTP = allowInsecureHTTP
            InsecureHTTPPolicy.isAllowed = allowInsecureHTTP
            saveVault()
            if allowInsecureHTTP != oldValue { triggerRetry() }
        }
    }

    var enableCertificatePinning: Bool {
        didSet {
            vault.certificateSettings.enableCertificatePinning = enableCertificatePinning
            saveVault()
            if enableCertificatePinning != oldValue { triggerRetry() }
        }
    }

    var pinnedCertificateSHA256: String {
        didSet {
            let normalized = Self.normalizePinnedCertificateSHA256(pinnedCertificateSHA256)
            if pinnedCertificateSHA256 != normalized {
                pinnedCertificateSHA256 = normalized
                return
            }
            vault.certificateSettings.pinnedCertificateSHA256 = pinnedCertificateSHA256
            saveVault()
            if pinnedCertificateSHA256 != oldValue { triggerRetry() }
        }
    }

    /// Pin handed to the TLS layer: "" when pinning is off, the normalized pin when it is 64 hex
    /// chars, otherwise a sentinel that matches nothing so the connection fails closed.
    nonisolated static func effectivePinnedSHA256(enabled: Bool, pin: String) -> String {
        guard enabled else { return "" }
        let normalized = normalizePinnedCertificateSHA256(pin)
        if normalized.count == 64 { return normalized }
        Logger.warning("Certificate pinning is enabled but the stored pin is invalid; connections will be refused.", log: .network)
        return "invalid-pin"
    }

    /// Normalises a pasted certificate fingerprint into bare lowercase hex: strips the colons and
    /// whitespace a `openssl x509 -fingerprint` or Keychain Access copy/paste commonly carries,
    /// lowercases it to match `PinningSessionDelegate`'s comparison, and drops any character that
    /// isn't a hex digit rather than leaving a value that can never match a real fingerprint.
    nonisolated static func normalizePinnedCertificateSHA256(_ raw: String) -> String {
        let valuePart = raw.split(separator: "=", omittingEmptySubsequences: false).last.map(String.init) ?? raw
        let withoutSeparators = valuePart
            .replacingOccurrences(of: ":", with: "")
            .components(separatedBy: .whitespacesAndNewlines)
            .joined()
            .lowercased()
        return String(withoutSeparators.filter { $0.isHexDigit })
    }

}

// MARK: - APITokenPersisting

extension ConnectionSettings: APITokenPersisting {
    func persistAPIToken(_ token: String) async {
        await persistAPIToken(token, ifStoredTokenIs: nil)
    }

    func currentAPIToken() async -> String? {
        await MainActor.run { self.apiToken }
    }

    /// A token the user replaced while the exchange was in flight is never overwritten.
    func persistAPIToken(_ token: String, ifStoredTokenIs expected: String?) async {
        await MainActor.run {
            if let expected, self.apiToken != expected { return }
            // Writing an unchanged token would still run the didSet's saveVault()/triggerRetry(),
            // needlessly churning the Keychain for a value that didn't move.
            guard self.apiToken != token else { return }
            self.isPersistingRefreshedToken = true
            defer { self.isPersistingRefreshedToken = false }
            self.apiToken = token
        }
    }
}
