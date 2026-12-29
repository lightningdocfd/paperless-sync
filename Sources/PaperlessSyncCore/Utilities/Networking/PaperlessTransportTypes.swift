// SPDX-License-Identifier: GPL-3.0-only
//
//  PaperlessTransportTypes.swift
//  The value types the transport exchanges, the token-persistence seam, the URLSession
//  delegates, and the module-level request helpers the actor's init needs before `self` exists.
//
//  Split out of PaperlessTransport.swift, which had grown to the point where the actor itself
//  was hard to find among its supporting types.

import CryptoKit
import Foundation
import OSLog
import PaperlessSyncShared
import Security
import UniformTypeIdentifiers

/// Upload progress information.
struct UploadProgress: Sendable {
    let filename: String
    let bytesSent: Int64
    let totalBytes: Int64
    var fraction: Double { totalBytes > 0 ? Double(bytesSent) / Double(totalBytes) : 0 }

    init(filename: String, bytesSent: Int64, totalBytes: Int64) {
        self.filename = filename
        self.bytesSent = bytesSent
        self.totalBytes = totalBytes
    }
}

/// A snapshot of config values needed for upload, captured on the MainActor.
struct UploadConfig: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let paperlessURL: String
    let apiToken: String
    let username: String
    let password: String
    let applyFolderTags: Bool
    let skipDuplicates: Bool
    let correspondentMappings: [String: String]
    let folderTagRules: [String: String]
    let filenameTagRules: [String: String]
    let filenameCorrespondentRules: [String: String]
    let documentTypeRules: [String: String]
    let postUploadAction: String
    let archiveFolderPath: String
    let extraHeaders: [String: String]

    init(
        paperlessURL: String,
        apiToken: String,
        username: String,
        password: String,
        applyFolderTags: Bool,
        skipDuplicates: Bool,
        correspondentMappings: [String: String],
        folderTagRules: [String: String],
        filenameTagRules: [String: String],
        filenameCorrespondentRules: [String: String],
        documentTypeRules: [String: String],
        postUploadAction: String,
        archiveFolderPath: String,
        extraHeaders: [String: String] = [:]
    ) {
        self.paperlessURL = paperlessURL
        self.apiToken = apiToken
        self.username = username
        self.password = password
        self.applyFolderTags = applyFolderTags
        self.skipDuplicates = skipDuplicates
        self.correspondentMappings = correspondentMappings
        self.folderTagRules = folderTagRules
        self.filenameTagRules = filenameTagRules
        self.filenameCorrespondentRules = filenameCorrespondentRules
        self.documentTypeRules = documentTypeRules
        self.postUploadAction = postUploadAction
        self.archiveFolderPath = archiveFolderPath
        self.extraHeaders = extraHeaders
    }

    var description: String {
        "UploadConfig(url: \(Logger.safeURLString(paperlessURL)), tags: \(applyFolderTags), skipDupes: \(skipDuplicates))"
    }

    var debugDescription: String {
        "UploadConfig(url: \(Logger.safeURLString(paperlessURL)), tags: \(applyFolderTags), "
            + "skipDupes: \(skipDuplicates), token: [REDACTED], user: [REDACTED])"
    }
}

protocol APITokenPersisting: Sendable {
    func persistAPIToken(_ token: String) async
    /// Stores `token` only while the stored token still equals `expected`; a nil `expected` stores unconditionally.
    func persistAPIToken(_ token: String, ifStoredTokenIs expected: String?) async
}

extension APITokenPersisting {
    func persistAPIToken(_ token: String, ifStoredTokenIs expected: String?) async { await persistAPIToken(token) }
}

/// Returns true when two URLs share an origin (scheme, host, effective port).
///
/// Host comparison is case-insensitive because DNS names are; scheme and port must match
/// exactly. An HTTPS→HTTP downgrade is never same-origin. Any nil component fails closed.
///
/// This is the single origin check used by every redirect delegate in this file. Redirects
/// that leave the origin must be refused rather than followed: 307/308 preserve the request
/// method *and body*, so a hostile or compromised server can otherwise have URLSession replay
/// credentials to a host of its choosing.
func isSameOrigin(_ lhs: URL?, _ rhs: URL?) -> Bool {
    guard let lhs, let rhs else { return false }

    func effectivePort(for url: URL) -> Int? {
        if let port = url.port { return port }
        switch url.scheme?.lowercased() {
        case "https": return 443
        case "http": return 80
        default: return nil
        }
    }

    guard let lhsHost = lhs.host?.lowercased(), let rhsHost = rhs.host?.lowercased(),
        let lhsScheme = lhs.scheme?.lowercased(), let rhsScheme = rhs.scheme?.lowercased(),
        let lhsPort = effectivePort(for: lhs), let rhsPort = effectivePort(for: rhs)
    else { return false }

    return lhsHost == rhsHost && lhsScheme == rhsScheme && lhsPort == rhsPort
}

/// Rejects a connection-test response that did not come from a healthy Paperless API.
///
/// Separated from the request itself because the interesting cases are all diagnostic: telling a
/// user "an SSO proxy is intercepting this" is far more actionable than "not a Paperless server".
private func validateConnectionTestResponse(_ response: HTTPURLResponse, body: Data) throws {
    switch response.statusCode {
    case 200...299:
        break
    case 301, 302, 307, 308:
        // Cross-domain redirect was blocked by PinningSessionDelegate.
        // This typically means an SSO proxy (e.g., Authentik) is intercepting the request.
        throw NetworkError.badRequest(
            "Server is behind an SSO proxy — API token not accepted. "
                + "Configure proxy to allow token passthrough or use direct URL."
        )
    case 401:
        throw NetworkError.unauthorized
    case 403:
        throw NetworkError.forbidden
    default:
        throw NetworkError.serverError(response.statusCode)
    }

    // Verify Content-Type is JSON before attempting to parse. A proxy or auth middleware
    // can intercept the request and return a 200 HTML login page, which would otherwise
    // silently fail the JSON check with a misleading "not a Paperless server" error.
    let contentType = response.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
    guard contentType.contains("application/json") else {
        // The body is expected content (an SSO proxy's login page, most commonly) and the caller
        // turns this into a typed, handled NetworkError immediately below -- logging the snippet
        // at error/warning level would flag routine, already-handled traffic as a bug in this app.
        Logger.debug(
            "Connection test: non-JSON response (Content-Type: '\(contentType)', \(body.count) bytes).",
            log: .network
        )
        throw NetworkError.badRequest(
            "Server returned a non-JSON response — a proxy or login page may be intercepting the request"
        )
    }
}

/// A token store used only for the lifetime of one connection test — there is nothing durable to
/// persist a freshly-obtained token into here, unlike a real sync's `KeychainAPITokenStore`.
private struct EphemeralTokenStore: APITokenPersisting {
    func persistAPIToken(_ token: String) async {}
}

func testPaperlessConnection(
    url: URL,
    token: String,
    extraHeaders: [String: String],
    username: String = "",
    password: String = "",
    allowSelfSigned: Bool = false,
    pinnedSHA256: String = ""
) async throws -> String {
    try validateURLScheme(url)
    if InsecureHTTPPolicy.blocks(url) {
        throw NetworkError.badRequest(InsecureHTTPPolicy.blockedMessage)
    }
    var resolvedToken = token

    // No token configured but username/password are: obtain one through the same credential
    // path (and with the same custom headers) a live sync would use, rather than only ever
    // trying a bare token and reporting "unauthorized" when the user configured credentials.
    if resolvedToken.isEmpty && !username.isEmpty && !password.isEmpty {
        let credentialTransport = PaperlessTransport(
            tokenStore: EphemeralTokenStore(),
            pinnedSHA256: pinnedSHA256,
            selfSignedURL: allowSelfSigned ? url : nil
        )
        resolvedToken = try await credentialTransport.authenticateWithCredentials(
            baseURL: url,
            username: username,
            password: password,
            extraHeaders: extraHeaders
        )
    }

    // Share TLS trust evaluation (pinning / self-signed) and redirect header re-application with
    // every other request the app makes, via the same PinningSessionDelegate PaperlessTransport
    // uses, rather than a second, divergent implementation of the same policy.
    let connectionSession = makePinnedSession(
        pinnedSHA256: pinnedSHA256,
        selfSignedURL: allowSelfSigned ? url : nil,
        timeoutRequest: 10,
        timeoutResource: 10
    )
    // A delegate-bearing URLSession retains its delegate *and itself* until invalidated. Without
    // this, every press of "Test Connection" permanently leaks a session, a delegate holding the
    // API token, and a connection pool. There are eight exit paths below; `defer` covers them all.
    defer { connectionSession.finishTasksAndInvalidate() }

    // Go directly to /api/documents/ — it's an authenticated endpoint that proves both server
    // identity (returns Paperless-specific JSON) and token validity in a single round-trip.
    // /api/ was removed because Paperless-ngx ≥ 2.x redirects it to schema/view/ which does
    // not contain the expected endpoint keys.
    let documentsURL = url.appendingPathComponent("api/documents/")
    guard var components = URLComponents(url: documentsURL, resolvingAgainstBaseURL: false) else {
        throw NetworkError.invalidURL
    }
    components.queryItems = [URLQueryItem(name: "page_size", value: "1")]
    guard let docsURL = components.url else { throw NetworkError.invalidURL }

    var docsRequest = URLRequest(url: docsURL)
    applyPaperlessHeaders(to: &docsRequest, token: resolvedToken, extraHeaders: extraHeaders)

    let (docsData, docsResponse) = try await connectionSession.data(for: docsRequest)
    guard let docsHTTP = docsResponse as? HTTPURLResponse else {
        throw NetworkError.badRequest("Invalid response")
    }

    try validateConnectionTestResponse(docsHTTP, body: docsData)

    guard let docsJSON = try? JSONSerialization.jsonObject(with: docsData) as? [String: Any],
          let count = docsJSON["count"] as? Int else {
        Logger.warning("Connection test failed: response is not valid Paperless JSON", log: .network)
        throw NetworkError.notPaperlessServer
    }

    return "Connected · \(count) document\(count == 1 ? "" : "s") on server"
}

// MARK: - Session and header helpers (module-level, callable from actor init)

/// URLSessionDelegate that enforces certificate pinning and/or accepts self-signed certificates.
///
/// Behaviour matrix:
/// - `pinnedSHA256` non-empty  → compare leaf-cert and public-key SHA-256; cancel if neither matches.
/// - `selfSignedURL` (https only) host/port → accept any certificate; other hosts are validated.
/// - neither set               → fall through to system validation.
///
/// Also refuses cross-origin redirects. This delegate backs the session that carries every
/// authenticated request and every upload, including the password-for-token exchange, whose
/// credentials live in the request *body*. 307/308 preserve method and body, so without this
/// URLSession will happily replay a cleartext password to whatever host a server names in
/// `Location`. Conforming to `URLSessionTaskDelegate` is what makes the callback fire at all.
final class PinningSessionDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate, Sendable {
    private let pinnedSHA256: String
    private let selfSignedURL: URL?

    init(pinnedSHA256: String, selfSignedURL: URL? = nil) {
        self.pinnedSHA256 = pinnedSHA256
        self.selfSignedURL = selfSignedURL
    }

    /// True when the challenge comes from the one host and port allowed to present any certificate.
    private func allowsSelfSigned(_ space: URLProtectionSpace) -> Bool {
        guard let url = selfSignedURL, url.scheme?.lowercased() == "https", let host = url.host else { return false }
        return space.host.caseInsensitiveCompare(host) == .orderedSame && space.port == url.port ?? 443
    }

    enum TrustDecision: Equatable {
        case acceptAny, system, comparePin, reject
    }

    /// True when `pin` equals the SHA-256 of the whole certificate or of its public key.
    static func pinMatches(pin: String, certificateDER: Data) -> Bool {
        let wanted = pin.lowercased()
        let whole = CryptoKit.SHA256.hash(data: certificateDER).map { String(format: "%02x", $0) }.joined()
        if whole == wanted { return true }
        return CertificateValidator.publicKeySHA256Hex(ofCertificateDER: certificateDER) == wanted
    }

    /// Maps the TLS policy to a decision; a non-empty pin that is not 64 hex chars can never match
    /// a real fingerprint, so it rejects rather than degrading to system or self-signed trust.
    static func decision(pinnedSHA256: String, allowSelfSigned: Bool) -> TrustDecision {
        if pinnedSHA256.isEmpty { return allowSelfSigned ? .acceptAny : .system }
        let isHex = pinnedSHA256.count == 64 && pinnedSHA256.allSatisfy { $0.isHexDigit }
        return isHex ? .comparePin : .reject
    }

    // periphery:ignore:parameters session,response
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard isSameOrigin(task.originalRequest?.url, request.url) else {
            Logger.warning(
                "Blocked cross-origin redirect to host '\(request.url?.host ?? "unknown")' — "
                    + "refusing to replay the request.",
                log: .network
            )
            completionHandler(nil)
            return
        }

        // Same-origin: URLSession strips Authorization and other sensitive headers on redirect by
        // default (RFC 7235). A Paperless install behind a reverse proxy can 302 to normalize the
        // URL (http -> https, a missing trailing slash), which would otherwise silently drop the
        // token and the SSO-bypass header on every redirected request. Re-apply everything from
        // the original request except hop-by-hop headers, which describe *this* connection and
        // must not be carried across it.
        var mutable = request
        let hopByHopHeaders: Set<String> = [
            "content-length", "host", "connection", "transfer-encoding",
            "upgrade", "proxy-authenticate", "proxy-authorization", "te", "trailer", "keep-alive"
        ]
        // Body descriptors only apply when the redirect keeps the original method and body.
        let bodyHeaders: Set<String> = ["content-type", "content-encoding", "content-language"]
        let original = task.originalRequest
        let dropsBody = original?.httpMethod != request.httpMethod
            || (request.httpBody == nil && request.httpBodyStream == nil)
        for (name, value) in original?.allHTTPHeaderFields ?? [:] where !hopByHopHeaders.contains(name.lowercased()) {
            if dropsBody && bodyHeaders.contains(name.lowercased()) { continue }
            mutable.setValue(value, forHTTPHeaderField: name)
        }
        completionHandler(mutable)
    }

    // periphery:ignore:parameters session
    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let serverTrust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        let allowSelfSigned = allowsSelfSigned(challenge.protectionSpace)
        let trustDecision = Self.decision(pinnedSHA256: pinnedSHA256, allowSelfSigned: allowSelfSigned)
        if trustDecision == .reject {
            Logger.warning("Certificate pinning: configured pin is not a valid SHA-256 — cancelling.", log: .network)
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }

        if trustDecision == .comparePin {
            // Certificate pinning: compare leaf-cert SHA-256 against pinned value.
            // Fail closed: a nil or empty certificate chain means there is nothing to compare the
            // pin against, so the challenge is cancelled rather than allowed to proceed.
            guard let leafCert = CertificateValidator.leafCertificate(from: serverTrust) else {
                Logger.warning("Certificate pinning: unable to get leaf certificate — cancelling.", log: .network)
                completionHandler(.cancelAuthenticationChallenge, nil)
                return
            }
            let certData = SecCertificateCopyData(leafCert) as Data
            let digest = CryptoKit.SHA256.hash(data: certData)
            let hexFingerprint = digest.map { String(format: "%02x", $0) }.joined()
            if Self.pinMatches(pin: pinnedSHA256, certificateDER: certData) {
                completionHandler(.useCredential, URLCredential(trust: serverTrust))
            } else {
                Logger.warning(
                    "Certificate pinning mismatch: expected \(pinnedSHA256), got \(hexFingerprint) — cancelling.",
                    log: .network
                )
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
        } else if allowSelfSigned {
            // Self-signed mode: accept the server's certificate unconditionally.
            completionHandler(.useCredential, URLCredential(trust: serverTrust))
        } else {
            // Default system TLS validation.
            completionHandler(.performDefaultHandling, nil)
        }
    }
}

/// Creates a URLSession with certificate pinning/self-signed support via `PinningSessionDelegate`.
/// Degrades gracefully to system validation when both `pinnedSHA256` is empty and
/// `selfSignedURL` is nil.
func makePinnedSession(
    pinnedSHA256: String,
    selfSignedURL: URL?,
    timeoutRequest: TimeInterval,
    timeoutResource: TimeInterval
) -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = timeoutRequest
    config.timeoutIntervalForResource = timeoutResource
    config.tlsMinimumSupportedProtocolVersion = .TLSv12
    let delegate = PinningSessionDelegate(pinnedSHA256: pinnedSHA256, selfSignedURL: selfSignedURL)
    return URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
}

/// Percent-encodes a query value so `+`, `&`, `=` and non-ASCII reach the server literally
/// (URLComponents leaves `+` raw, which Django decodes as a space).
func percentEncodedQueryValue(_ value: String) -> String {
    let unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    return value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
}

func applySafeCustomHeaders(_ headers: [String: String], to request: inout URLRequest) {
    for (key, value) in headers where !ConnectionSettings.reservedHeaderNames.contains(key.lowercased()) {
        request.setValue(value, forHTTPHeaderField: key)
    }
}

func applyPaperlessHeaders(to request: inout URLRequest, token: String, extraHeaders: [String: String]) {
    request.setValue("PaperlessSync/1.0 (macOS)", forHTTPHeaderField: "User-Agent")
    // Some SSO proxies default to an HTML response for a request that doesn't explicitly ask for
    // JSON, which is exactly the "looks like success, is actually a login page" failure mode this
    // codebase spends a lot of effort detecting after the fact. Asking for it up front costs nothing.
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    if !token.isEmpty {
        request.setValue("Token \(token)", forHTTPHeaderField: "Authorization")
    }
    applySafeCustomHeaders(extraHeaders, to: &request)
}
