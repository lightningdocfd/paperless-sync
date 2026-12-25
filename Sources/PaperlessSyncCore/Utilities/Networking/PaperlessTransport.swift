// SPDX-License-Identifier: GPL-3.0-only
import CryptoKit
import Foundation
import OSLog
import PaperlessSyncShared
import Security
import UniformTypeIdentifiers
/// Handles low-level transport for Paperless-ngx, including authentication and file uploads.
actor PaperlessTransport {
    let urlSession: URLSession
    let tokenStore: any APITokenPersisting
    private var inFlightRefreshes: [String: Task<String, Error>] = [:]

    init(
        tokenStore: any APITokenPersisting,
        pinnedSHA256: String = "",
        allowSelfSigned: Bool = false
    ) {
        self.tokenStore = tokenStore
        self.urlSession = makePinnedSession(
            pinnedSHA256: pinnedSHA256,
            allowSelfSigned: allowSelfSigned,
            timeoutRequest: 60,
            timeoutResource: 3600
        )
    }

    /// A delegate-bearing URLSession keeps a strong reference to its delegate and to itself until
    /// explicitly invalidated, so without this every PaperlessTransport ever constructed would
    /// leak a session, a `PinningSessionDelegate`, and a connection pool for the process lifetime.
    ///
    /// `finishTasksAndInvalidate` rather than `invalidateAndCancel`: the transport is going away,
    /// but any request already in flight should be allowed to complete rather than be torn out
    /// from under URLSession mid-write.
    deinit {
        urlSession.finishTasksAndInvalidate()
    }

    func applyHeaders(to request: inout URLRequest, token: String, extraHeaders: [String: String]) {
        applyPaperlessHeaders(to: &request, token: token, extraHeaders: extraHeaders)
    }

    func sendRequest(_ request: URLRequest, timeout: TimeInterval? = nil) async throws -> (Data, URLResponse) {
        try InsecureHTTPPolicy.enforce(request.url)
        var req = request
        if let timeout {
            req.timeoutInterval = timeout
        }

        return try await urlSession.data(for: req)
    }

    func uploadFile(
        for request: URLRequest,
        fromFile: URL,
        timeout: TimeInterval? = nil,
        progressDelegate: UploadProgressTaskDelegate? = nil
    ) async throws -> (Data, URLResponse) {
        try InsecureHTTPPolicy.enforce(request.url)
        var req = request
        if let timeout {
            req.timeoutInterval = timeout
        }
        return try await urlSession.upload(for: req, fromFile: fromFile, delegate: progressDelegate)
    }

    /// Concurrent 401s share one token exchange per server and user; the entry clears when it ends.
    /// `rejectedToken` is the token the 401'd request carried; the result is stored only while that token is still the stored one.
    func refreshToken(
        baseURL: URL,
        username: String,
        password: String,
        rejectedToken: String,
        extraHeaders: [String: String] = [:]
    ) async throws -> String {
        let key = "\(baseURL.absoluteString)|\(username)"
        if let existing = inFlightRefreshes[key] { return try await existing.value }
        let task = Task { [self] () throws -> String in
            let token = try await authenticateWithCredentials(
                baseURL: baseURL,
                username: username,
                password: password,
                extraHeaders: extraHeaders
            )
            await tokenStore.persistAPIToken(token, ifStoredTokenIs: rejectedToken)
            return token
        }
        inFlightRefreshes[key] = task
        defer { inFlightRefreshes[key] = nil }
        return try await task.value
    }

    func authenticateWithCredentials(
        baseURL: URL,
        username: String,
        password: String,
        extraHeaders: [String: String] = [:]
    ) async throws -> String {
        try validateURLScheme(baseURL)
        // Credentials never travel over plain HTTP to a non-local host unless explicitly allowed
        try InsecureHTTPPolicy.enforce(baseURL)
        let authURL = baseURL.appendingPathComponent("api/token/")
        var request = URLRequest(url: authURL)
        request.httpMethod = "POST"
        applyPaperlessHeaders(to: &request, token: "", extraHeaders: extraHeaders)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let body = ["username": username, "password": password]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await sendRequest(request, timeout: 30)

        guard let httpResp = response as? HTTPURLResponse else {
            throw NetworkError.badRequest("Invalid response type")
        }

        try Self.throwIfInterceptedPage(httpResp, requestURL: authURL)

        switch httpResp.statusCode {
        case 200:
            break
        case 400, 401, 403:
            throw NetworkError.unauthorized
        case 500...599:
            throw NetworkError.serverError(httpResp.statusCode)
        default:
            throw NetworkError.badRequest("Unexpected response (HTTP \(httpResp.statusCode)) during token authentication")
        }

        let contentType = httpResp.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        guard contentType.contains("application/json") else {
            throw NetworkError.badRequest("Server sent a non-JSON response during token authentication; possible proxy redirect")
        }

        struct TokenResp: Codable { let token: String }
        let decoded: TokenResp = try JSONDecoder().decode(TokenResp.self, from: data)
        return decoded.token
    }

    /// Executes an operation, and on 401/unauthorized, refreshes the token and retries once.
    func withTokenRefresh<T: Sendable>(
        operation: () async throws -> T,
        onUnauthorized: () async throws -> Void
    ) async throws -> T {
        do {
            return try await operation()
        } catch {
            let isUnauthorized = if case NetworkError.unauthorized = error { true } else { false }

            // A non-JSON/redirect response usually means an SSO proxy intercepted the request, not
            // that the token itself is bad. Refreshing in that case (and surfacing `.unauthorized`
            // for token-only users when no credentials are configured to refresh with) turns a
            // transient proxy hiccup into a permanent auth failure that trips the circuit breaker.
            // Only a real 401 from the API itself should trigger a refresh.
            if isUnauthorized {
                try await onUnauthorized()
                return try await operation()
            }
            throw error
        }
    }

    /// The response's Location header without its query or fragment, which carry login state, and with userinfo redacted.
    static func safeLocationDescription(_ response: HTTPURLResponse) -> String {
        guard let location = response.value(forHTTPHeaderField: "Location") else { return "unknown" }
        // Userinfo is redacted before the cut, since a password may itself hold "?" or "#".
        let bare = String(Logger.safeURLString(location).prefix { $0 != "?" && $0 != "#" })
        return bare.isEmpty ? "unknown" : bare
    }

    func decodeJSON<T: Decodable>(_ data: Data, response: URLResponse) throws -> T {
        guard let httpResp = response as? HTTPURLResponse else {
            throw NetworkError.badRequest("Invalid response type")
        }

        // Proactive redirect/proxy detection: Check response status codes that indicate redirects
        // before checking MIME type. This moves us from reactive (after non-JSON) to proactive.
        if (300...399).contains(httpResp.statusCode) {
            let location = Self.safeLocationDescription(httpResp)
            Logger.warning(
                "Redirect response (HTTP \(httpResp.statusCode)) detected. Location: \(location). "
                    + "This may indicate a proxy.",
                log: .network
            )
            throw NetworkError.badRequest("Server sent redirect (HTTP \(httpResp.statusCode)); possible proxy or misconfiguration")
        }

        let contentType = httpResp.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        if !contentType.contains("application/json") {
            // Proactive response-type validation: for API endpoints returning non-JSON, treat as potential proxy/redirect
            // The snippet is expected content (an SSO proxy's login page, most commonly) that the
            // caller already turns into a typed, handled NetworkError below — logging it at error
            // level would flag routine, already-handled traffic as if it were a bug in this app.
            Logger.debug("Expected JSON but got '\(contentType)' (\(data.count) bytes).", log: .network)
            if let host = response.url?.host {
                Logger.warning("Non-JSON response from API endpoint at host '\(host)' — may indicate proxy or login page.", log: .network)
            }
            throw NetworkError.badRequest("Server returned non-JSON response (likely a login page or proxy redirect)")
        }

        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            let safeURL = Logger.safeURLString(response.url ?? URL(fileURLWithPath: "/invalid-response-url"))
            Logger.error(
                "JSON decode failed for \(safeURL): \(error.localizedDescription). Response size: \(data.count) bytes.",
                log: .network
            )
            throw error
        }
    }

    /// Sends an authenticated request, with automatic token refresh on 401.
    /// Rejects a response that is not a healthy JSON API reply before its body is handed back.
    ///
    /// Proactive rather than reactive: an SSO proxy in front of Paperless answers with a 200 HTML
    /// login page or a redirect, and without this check that page would be decoded as if it were
    /// the API's own answer.
    static func validateAPIResponse(_ response: URLResponse, requestURL: URL?) throws {
        guard let httpResp = response as? HTTPURLResponse else { return }

        try throwIfInterceptedPage(httpResp, requestURL: requestURL)

        if httpResp.statusCode == 401 { throw NetworkError.unauthorized }

        if (300...399).contains(httpResp.statusCode) {
            let location = safeLocationDescription(httpResp)
            Logger.warning(
                "Redirect from authenticated request (HTTP \(httpResp.statusCode)) to \(location). Likely proxy.",
                log: .network
            )
            throw NetworkError.badRequest(
                "Redirect detected (HTTP \(httpResp.statusCode)); possible proxy or server misconfiguration"
            )
        }

        let contentType = httpResp.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        if !contentType.contains("application/json") && (200...299).contains(httpResp.statusCode) {
            Logger.warning(
                "Non-JSON response (\(contentType)) to API request from host "
                    + "'\(requestURL?.host ?? "unknown")'. Possible proxy.",
                log: .network
            )
            throw NetworkError.badRequest("Server returned non-JSON response (likely a login page or proxy redirect)")
        }

        try throwForErrorStatus(httpResp.statusCode)
    }

    /// A 4xx whose body is not JSON did not come from Paperless's API (Cloudflare challenge, SSO
    /// login, proxy error page). It stays a transient `.badRequest` on the ordinary backoff path,
    /// since nothing about the request was judged and `.unauthorized`/`.clientError` would be
    /// permanent.
    ///
    /// Exceptions: a non-JSON 401 with `WWW-Authenticate: Token` is Paperless's own auth reply; and on
    /// the upload path (the only one passing the body) a 400/413/415/422 with a short non-HTML text
    /// body and no proxy marker is Paperless's own rejection and becomes a terminal `.clientError`
    /// carrying the server's message.
    static func throwIfInterceptedPage(_ httpResp: HTTPURLResponse, requestURL: URL?, body: Data? = nil) throws {
        guard (400...499).contains(httpResp.statusCode) else { return }
        let contentType = httpResp.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        guard !contentType.contains("application/json") else { return }
        if httpResp.statusCode == 401, isPaperlessTokenChallenge(httpResp, contentType: contentType) { return }
        if let body, [400, 413, 415, 422].contains(httpResp.statusCode), looksLikePaperlessRejection(body) {
            return
        }
        Logger.warning(
            "HTTP \(httpResp.statusCode) with non-JSON body (\(contentType)) from host "
                + "'\(requestURL?.host ?? "unknown")' — a proxy, SSO login, or bot-challenge page "
                + "intercepted the request; treating as transient.",
            log: .network
        )
        throw NetworkError.badRequest(
            "HTTP \(httpResp.statusCode) came from a proxy, SSO login, or bot-challenge page, not Paperless "
                + "— check DNS/proxy configuration"
        )
    }

    /// True for a non-JSON 401 that names DRF TokenAuthentication's own `WWW-Authenticate: Token` challenge.
    static func isPaperlessTokenChallenge(_ httpResp: HTTPURLResponse, contentType: String) -> Bool {
        guard !contentType.contains("html") else { return false }
        let challenge = httpResp.value(forHTTPHeaderField: "WWW-Authenticate")?.lowercased() ?? ""
        return challenge.split(whereSeparator: { $0 == "," || $0 == " " }).first == "token"
    }

    private static let proxyMarkers = [
        "<html", "<!doctype", "<body", "<head", "cloudflare", "authentik", "just a moment",
        "bad gateway", "traefik", "nginx", "haproxy", "caddy", "too large", "header or cookie"
    ]

    /// True for a short text body that names a file-type or validation rejection and is neither an
    /// HTML page nor a bare proxy status phrase ("Bad Request", "Request Entity Too Large").
    private static func looksLikePaperlessRejection(_ body: Data) -> Bool {
        guard !body.isEmpty, body.count <= 4096, let text = String(data: body, encoding: .utf8) else { return false }
        let lower = text.lowercased()
        guard !proxyMarkers.contains(where: { lower.contains($0) }) else { return false }
        let rejectionPhrases = ["not supported", "unsupported", "file type", "mime type", "invalid file", "document"]
        return rejectionPhrases.contains { lower.contains($0) }
    }

    /// Maps a non-2xx status onto a typed `NetworkError`, so callers branch on the error rather
    /// than on raw status codes.
    static func throwForErrorStatus(_ statusCode: Int) throws {
        switch statusCode {
        case 200...299:
            return
        case 403:
            throw NetworkError.forbidden
        case 404:
            throw NetworkError.badRequest("Resource not found (404)")
        case 408:
            throw NetworkError.badRequest("Request timeout (408)")
        case 409:
            throw NetworkError.badRequest("Conflict (409) — possible duplicate")
        case 429:
            throw NetworkError.badRequest("Rate limited (429) — too many requests")
        case 500...599:
            throw NetworkError.serverError(statusCode)
        case 400...499:
            // 400, 413, 415, 422, and any other 4xx not specially handled above: the request
            // itself is the problem (bad data, unsupported type), so retrying it unchanged can
            // never succeed. `clientError` is treated as terminal rather than retried.
            throw NetworkError.clientError(statusCode, "Client error (\(statusCode))")
        default:
            if statusCode >= 400 { throw NetworkError.serverError(statusCode) }
            throw NetworkError.badRequest("Unexpected HTTP \(statusCode); possible proxy or server misconfiguration")
        }
    }

    func sendAuthenticatedRequest(
        url: URL,
        method: String = "GET",
        jsonBody: [String: any Sendable]? = nil,
        config: UploadConfig,
        timeout: TimeInterval? = nil
    ) async throws -> (Data, URLResponse) {
        try validateURLScheme(url)
        func prepareRequest(token: String) throws -> URLRequest {
            var request = URLRequest(url: url)
            request.httpMethod = method
            if let jsonBody = jsonBody {
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try JSONSerialization.data(withJSONObject: jsonBody)
            }
            applyHeaders(to: &request, token: token, extraHeaders: config.extraHeaders)
            return request
        }

        var currentToken = config.apiToken

        return try await withTokenRefresh(
            operation: {
                let request = try prepareRequest(token: currentToken)
                let (data, response) = try await sendRequest(request, timeout: timeout)

                try Self.validateAPIResponse(response, requestURL: request.url)
                return (data, response)
            },
            onUnauthorized: {
                if !config.username.isEmpty && !config.password.isEmpty {
                    Logger.info("Authenticated request failed. Attempting token refresh...", log: .network)
                    guard let baseURL = URL(string: config.paperlessURL) else { throw NetworkError.invalidURL }
                    currentToken = try await refreshToken(
                        baseURL: baseURL,
                        username: config.username,
                        password: config.password,
                        rejectedToken: currentToken,
                        extraHeaders: config.extraHeaders
                    )
                } else {
                    throw NetworkError.unauthorized
                }
            }
        )
    }
}
