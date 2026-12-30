// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

struct ConnectionSettingsView: View {
    @Bindable var settings: ConnectionSettings
    @Bindable var general: GeneralSettings
    // periphery:ignore - read only through the $primaryStatus binding, which Swift 6.4's index does not record
    @State private var primaryStatus: ServerConfigSection.ConnectionStatus = .idle
    // periphery:ignore - read only through the $secondaryStatus binding, which Swift 6.4's index does not record
    @State private var secondaryStatus: ServerConfigSection.ConnectionStatus = .idle

    var body: some View {
        SettingsPage {
            ServerConfigSection(settings: settings, primaryStatus: $primaryStatus, secondaryStatus: $secondaryStatus)
            AuthSection(settings: settings)
            TLSSection(settings: settings)
            TestConnectionSection(settings: settings, primaryStatus: $primaryStatus, secondaryStatus: $secondaryStatus)
            StartupSection(general: general)
        }
    }

    init(settings: ConnectionSettings, general: GeneralSettings) {
        self.settings = settings
        self.general = general
    }
}

// MARK: - Server Config

/// Every `TextField`/`SecureField` below that sits inside a manual `HStack`/`VStack` alongside
/// other content passes an empty title plus `.labelsHidden()`, with the original title moved to
/// `prompt:`. Under `.formStyle(.grouped)` on macOS, a field's title string is rendered a second
/// time as a synthesized leading row label whenever the field isn't the row's sole content — so
/// `TextField("https://paperless.example.com", text: $settings.paperlessURL)` drew that literal
/// text as a blue label immediately beside the real URL field, regardless of what the field
/// actually contained. A bare `TextField`/`SecureField`/`Picker`/`Toggle` that *is* the row's only
/// content (e.g. `AuthSection`'s API Token / Username / Password fields below) does not hit this —
/// its title becomes the row's one and only label, the same intended behavior a grouped-style
/// Toggle already has — so those are left as-is.
struct ServerConfigSection: View {
    @Bindable var settings: ConnectionSettings
    @Binding var primaryStatus: ConnectionStatus
    @Binding var secondaryStatus: ConnectionStatus
    @State private var showAddHeader = false
    @State private var activeHeaderType: HeaderType = .none
    @State private var newHeaderKey = ""
    @State private var headerError: String?
    @State private var newHeaderValue = ""
    @State private var hoveredHeader: String?
    @State private var showPrimaryOptions = false
    @State private var showSecondaryOptions = false

    enum ConnectionStatus: Equatable {
        case idle, testing
        case success(String)
        case failure(String)
    }

    enum HeaderType { case primary, secondary, none }

    private var isInsecureConnection: Bool {
        settings.isPrimaryInsecure || settings.isSecondaryInsecure
    }

    var body: some View {
        SettingsCard {
            Label("Server Configuration", systemImage: "server.rack")
        } content: {
            if let message = settings.vaultStatusMessage {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            primaryURLRow
            secondaryURLRow
            if isInsecureConnection {
                insecureWarning
            }
        }
        .popover(isPresented: $showAddHeader) {
            addHeaderPopover
        }
    }

    private var primaryURLRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Primary URL").font(.subheadline).foregroundColor(.secondary)
                Spacer()
            }
            HStack {
                TextField("", text: $settings.paperlessURL, prompt: Text("https://paperless.example.com"))
                    .labelsHidden()
                    .accessibilityLabel(Text("Primary URL"))
                    .textFieldStyle(.roundedBorder)
                Toggle(isOn: $showPrimaryOptions) { Image(systemName: "gearshape") }
                    .toggleStyle(.button).controlSize(.small).help("Advanced Options (Headers)")
                    .accessibilityLabel(Text("Primary URL advanced options"))
            }
            if showPrimaryOptions { headersList(for: .primary) }
        }
    }

    private var secondaryURLRow: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !settings.useSecondaryURL {
                Button {
                    settings.useSecondaryURL = true
                } label: {
                    HStack { Image(systemName: "plus"); Text("Add Secondary URL") }
                }
                .buttonStyle(.plain).foregroundColor(.blue)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Secondary URL").font(.subheadline).foregroundColor(.secondary)
                        Spacer()
                        Button {
                            settings.useSecondaryURL = false
                            settings.secondaryPaperlessURL = ""
                        } label: { Image(systemName: "trash").foregroundColor(.red) }
                        .buttonStyle(.plain).help("Remove Secondary URL")
                        .accessibilityLabel(Text("Remove Secondary URL"))
                    }
                    HStack {
                        TextField("", text: $settings.secondaryPaperlessURL, prompt: Text("https://paperless.example.com"))
                            .labelsHidden()
                            .accessibilityLabel(Text("Secondary URL"))
                            .textFieldStyle(.roundedBorder)
                        Toggle(isOn: $showSecondaryOptions) { Image(systemName: "gearshape") }
                            .toggleStyle(.button).controlSize(.small).help("Advanced Options (Headers)")
                            .accessibilityLabel(Text("Secondary URL advanced options"))
                    }
                    Text("""
                    A second address for the same Paperless server (for example a remote hostname). \
                    The primary is preferred and this one is used when it is unreachable. \
                    Dedup history is shared, so do not point it at a different server.
                    """)
                        .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                    if showSecondaryOptions { headersList(for: .secondary) }
                }
            }
        }
    }

    private var insecureWarning: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange)
                Text(settings.allowInsecureHTTP
                    ? """
                    Warning: Insecure HTTP is allowed. Your password and API token are sent in plaintext \
                    to this server and can be read by anyone on the network path.
                    """
                    : "Blocked: " + InsecureHTTPPolicy.blockedMessage)
                    .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Toggle("Allow insecure HTTP (sends token and password in plaintext)", isOn: $settings.allowInsecureHTTP)
                .font(.caption)
        }
    }

    private struct HeaderRow: Identifiable {
        let key: String
        let value: String
        var id: String { key }
    }

    @ViewBuilder
    private func headersList(for type: HeaderType) -> some View {
        let headers = type == .primary ? settings.primaryHeaders : settings.secondaryHeaders
        let rows = headers.sorted(by: <).map { HeaderRow(key: $0.key, value: $0.value) }
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("\(type == .primary ? "Primary" : "Secondary") Headers")
                    .font(.caption).fontWeight(.medium).foregroundColor(.secondary)
                Spacer()
                Button {
                    activeHeaderType = type
                    newHeaderKey = ""; newHeaderValue = ""; headerError = nil
                    showAddHeader = true
                } label: { Image(systemName: "plus").font(.caption) }
                .buttonStyle(.plain).foregroundColor(.blue)
                .help("Add Header for \(type == .primary ? "Primary" : "Secondary") URL")
                .accessibilityLabel(Text("Add \(type == .primary ? "Primary" : "Secondary") Header"))
            }
            if rows.isEmpty {
                Text("No custom headers configured.").font(.caption).foregroundColor(.secondary).padding(.vertical, 4)
            } else {
                Table(rows) {
                    TableColumn("Key") { row in
                        Text(row.key).font(.system(.caption, design: .monospaced))
                    }
                    .width(min: 80, ideal: 140)

                    TableColumn("Value") { row in
                        Text(hoveredHeader == row.key ? row.value : "••••••••")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundColor(.secondary)
                            .onHover { hoveredHeader = $0 ? row.key : nil }
                    }
                    .width(min: 80, ideal: 160)

                    TableColumn("") { row in
                        Button {
                            if type == .primary {
                                settings.removePrimaryHeader(key: row.key)
                            } else {
                                settings.removeSecondaryHeader(key: row.key)
                            }
                        } label: { Image(systemName: "trash").foregroundColor(.red).font(.caption) }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("Remove header \(row.key)"))
                    }
                    .width(30)
                }
                .frame(height: max(80, CGFloat(min(5, rows.count) * 24)))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.gray.opacity(0.2), lineWidth: 1))
            }
        }
        .padding(.leading, 4)
    }

    /// Mirrors the guard in `addPrimaryHeader`/`addSecondaryHeader`; nil means the header is accepted.
    private func headerValidationMessage(key: String, value: String) -> String? {
        if !settings.isValidHeaderName(key) { return "Header names may contain only letters, digits and hyphens." }
        if settings.isReservedHeaderName(key) { return "\(key) is reserved and cannot be set here." }
        if !settings.isValidHeaderValue(value) { return "The header value contains characters that are not allowed." }
        return nil
    }

    private var addHeaderPopover: some View {
        VStack(spacing: 12) {
            Text("Add \(activeHeaderType == .primary ? "Primary" : "Secondary") Header").font(.headline)
            TextField("", text: $newHeaderKey, prompt: Text("Key")).labelsHidden().accessibilityLabel(Text("Header Key"))
            SecureField("", text: $newHeaderValue, prompt: Text("Value")).labelsHidden().accessibilityLabel(Text("Header Value"))
            if let headerError {
                Text(headerError).font(.caption).foregroundColor(.red).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("Cancel") { showAddHeader = false }
                Button("Add") {
                    guard !newHeaderKey.isEmpty && !newHeaderValue.isEmpty else { return }
                    let key = newHeaderKey.trimmingCharacters(in: .whitespacesAndNewlines)
                    let value = newHeaderValue.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let message = headerValidationMessage(key: key, value: value) {
                        headerError = message
                        return
                    }
                    if activeHeaderType == .primary {
                        settings.addPrimaryHeader(key: key, value: value)
                    } else {
                        settings.addSecondaryHeader(key: key, value: value)
                    }
                    headerError = nil
                    showAddHeader = false
                }
                .buttonStyle(.borderedProminent)
                .disabled(newHeaderKey.isEmpty || newHeaderValue.isEmpty)
            }
        }
        .padding().frame(width: 300)
    }
}

// MARK: - Auth

private struct AuthSection: View {
    @Bindable var settings: ConnectionSettings
    @State private var authMethod: AuthMethod = .token

    enum AuthMethod: String, CaseIterable, Identifiable {
        case token = "API Token"
        case credentials = "Username / Password"
        var id: String { rawValue }
    }

    init(settings: ConnectionSettings) {
        self.settings = settings
        _authMethod = State(initialValue: settings.apiToken.isEmpty && !settings.username.isEmpty ? .credentials : .token)
    }

    var body: some View {
        SettingsCard {
            Label("Authentication", systemImage: "key")
        } content: {
            SettingsRow("Method") {
                Picker("Method", selection: $authMethod) {
                    ForEach(AuthMethod.allCases) { Text($0.rawValue).tag($0) }
                }
            }

            if authMethod == .token {
                SettingsRow("API Token") {
                    SecureField("API Token", text: $settings.apiToken)
                }
                Text("Found in Paperless-ngx Admin Settings.").font(.caption).foregroundColor(.secondary)
            } else {
                SettingsRow("Username") {
                    TextField("Username", text: $settings.username)
                }
                SettingsRow("Password") {
                    SecureField("Password", text: $settings.password)
                        .onChange(of: settings.password) { _, newValue in
                            if !newValue.isEmpty { settings.switchToCredentialAuthentication() }
                        }
                }
            }
        }
    }
}

// MARK: - TLS

/// Surfaces `allowSelfSignedCertificates`, `enableCertificatePinning`, and
/// `pinnedCertificateSHA256` in Settings. Before this, the only way to change them was directly
/// editing the Keychain vault's JSON — no view referenced them at all.
private struct TLSSection: View {
    @Bindable var settings: ConnectionSettings

    var body: some View {
        SettingsCard {
            Label("TLS / Certificates", systemImage: "lock.shield")
        } content: {
            selfSignedToggle
            pinningToggle
            if settings.enableCertificatePinning {
                pinnedFingerprintField
            }
        }
    }

    private var selfSignedToggle: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingsRow("Allow Self-Signed Certificates") {
                Toggle("Allow Self-Signed Certificates", isOn: $settings.allowSelfSignedCertificates)
            }
            if settings.allowSelfSignedCertificates {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange)
                    Text("""
                    Accepts any certificate presented at an https:// Primary URL, including one an attacker \
                    controls. Only enable this for a server you trust on a network you control. \
                    A Secondary URL on a different host or port is not affected. \
                    Certificate pinning, when on with a fingerprint set, takes precedence.
                    """)
                        .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var pinningToggle: some View {
        SettingsRow("Pin Server Certificate") {
            Toggle("Pin Server Certificate", isOn: $settings.enableCertificatePinning)
        }
    }

    private var pinnedFingerprintField: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField(
                "", text: $settings.pinnedCertificateSHA256,
                prompt: Text("SHA-256 of the certificate or of its public key")
            )
            .labelsHidden()
            .accessibilityLabel(Text("Pinned Certificate SHA-256 Fingerprint"))
            .textFieldStyle(.roundedBorder)
            .font(.system(.caption, design: .monospaced))
            Text("""
            Only a certificate that matches is accepted, by its own fingerprint \
            (openssl x509 -fingerprint -sha256) or by its public key's fingerprint \
            (openssl x509 -pubkey -noout | openssl pkey -pubin -outform DER | openssl dgst -sha256). \
            Colons and whitespace are stripped. A renewed certificate matches a public-key pin only \
            if it keeps the same key; otherwise this value must be updated.
            """)
                .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.leading, 4)
    }
}

// MARK: - Test Connection

private struct TestConnectionSection: View {
    @Bindable var settings: ConnectionSettings
    @Binding var primaryStatus: ServerConfigSection.ConnectionStatus
    @Binding var secondaryStatus: ServerConfigSection.ConnectionStatus
    @State private var testTasks: [Task<Void, Never>] = []

    var body: some View {
        SettingsCard {
            Label("Connection Test", systemImage: "checkmark.shield")
        } content: {
            HStack(alignment: .top, spacing: 12) {
                Button(action: runConnectionTest) {
                    HStack(spacing: 6) {
                        if primaryStatus == .testing || secondaryStatus == .testing {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "antenna.radiowaves.left.and.right")
                        }
                        Text("Test Connection")
                    }
                }
                .disabled(primaryStatus == .testing || secondaryStatus == .testing)
                statusBadge
            }
        }
    }

    @ViewBuilder
    private var statusBadge: some View {
        VStack(alignment: .leading, spacing: 6) {
            if primaryStatus != .idle {
                HStack(spacing: 6) {
                    if settings.useSecondaryURL {
                        Text("Primary:").font(.caption).foregroundColor(.secondary).frame(width: 60, alignment: .leading)
                    }
                    statusView(for: primaryStatus)
                }
            }
            if settings.useSecondaryURL && (secondaryStatus != .idle || primaryStatus == .testing) {
                HStack(spacing: 6) {
                    Text("Secondary:").font(.caption).foregroundColor(.secondary).frame(width: 60, alignment: .leading)
                    if secondaryStatus == .idle && primaryStatus == .testing {
                        Text("Waiting...").font(.caption).foregroundColor(.secondary)
                    } else {
                        statusView(for: secondaryStatus)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func statusView(for status: ServerConfigSection.ConnectionStatus) -> some View {
        switch status {
        case .idle: EmptyView()
        case .testing: ProgressView().controlSize(.small)
        case .success(let version):
            HStack(spacing: 4) {
                Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
                Text(version).font(.caption.weight(.medium)).foregroundColor(.green)
            }
        case .failure(let message):
            HStack(spacing: 4) {
                Image(systemName: "xmark.circle.fill").foregroundColor(.red)
                Text(message).font(.caption.weight(.medium)).foregroundColor(.red).lineLimit(1)
            }
            .help(message)
        }
    }

    private func runConnectionTest() {
        testTasks.forEach { $0.cancel() }
        primaryStatus = .testing
        secondaryStatus = settings.useSecondaryURL ? .testing : .idle

        let primaryTask = Task {
            guard let url = ConnectionTestInput.url(from: settings.paperlessURL) else {
                await MainActor.run { primaryStatus = .failure("Invalid URL") }
                return
            }
            do {
                let version = try await testPaperlessConnection(
                    url: url,
                    token: settings.apiToken,
                    extraHeaders: settings.primaryHeaders,
                    username: settings.username,
                    password: settings.password,
                    allowSelfSigned: settings.allowSelfSignedCertificates,
                    pinnedSHA256: ConnectionSettings.effectivePinnedSHA256(
                        enabled: settings.enableCertificatePinning, pin: settings.pinnedCertificateSHA256)
                )
                await MainActor.run { if !Task.isCancelled { primaryStatus = .success(version) } }
            } catch {
                await MainActor.run { if !Task.isCancelled { primaryStatus = .failure(error.localizedDescription) } }
            }
        }
        testTasks = [primaryTask]

        guard settings.useSecondaryURL else { return }
        let secondaryTask = Task {
            guard let url = ConnectionTestInput.url(from: settings.secondaryPaperlessURL) else {
                await MainActor.run { secondaryStatus = .failure("Invalid URL") }
                return
            }
            do {
                let version = try await testPaperlessConnection(
                    url: url,
                    token: settings.apiToken,
                    extraHeaders: settings.secondaryHeaders,
                    username: settings.username,
                    password: settings.password,
                    allowSelfSigned: settings.allowsSelfSigned(at: settings.secondaryPaperlessURL),
                    pinnedSHA256: ConnectionSettings.effectivePinnedSHA256(
                        enabled: settings.enableCertificatePinning, pin: settings.pinnedCertificateSHA256)
                )
                await MainActor.run { if !Task.isCancelled { secondaryStatus = .success(version) } }
            } catch {
                await MainActor.run { if !Task.isCancelled { secondaryStatus = .failure(error.localizedDescription) } }
            }
        }
        testTasks.append(secondaryTask)
    }
}

/// Parsing of the URL fields for the connection test.
enum ConnectionTestInput {
    /// The URL with surrounding whitespace removed, or nil when nothing usable remains.
    static func url(from text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : URL(string: trimmed)
    }
}

// MARK: - Startup

private struct StartupSection: View {
    @Bindable var general: GeneralSettings

    var body: some View {
        SettingsCard {
            Label("Startup", systemImage: "power")
        } content: {
            SettingsRow("Start at Login") {
                Toggle("Start at Login", isOn: $general.autoStartAtLogin)
            }
            SettingsRow("Show Menu Bar Badge") {
                Toggle("Show Menu Bar Badge", isOn: $general.showMenuBarBadge)
            }
            SettingsRow("Show in Dock") {
                Toggle("Show in Dock", isOn: $general.showInDock)
            }
        }
    }
}
