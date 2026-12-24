// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import OSLog
import PaperlessSyncShared

/// Binary downloads (a document's preview rendition) with the same auth, refresh and proxy
/// guards as the JSON API path.
extension PaperlessTransport {
    /// A downloaded binary body and its declared MIME type.
    struct BinaryResponse: Sendable {
        let data: Data
        let mimeType: String?
    }

    /// Largest body accepted for an in-memory preview.
    static let maxPreviewBytes = 200 * 1024 * 1024

    /// GETs a binary resource, refreshing the token once on HTTP 401 when credentials exist.
    func fetchBinary(
        url: URL, config: UploadConfig, timeout: TimeInterval = 90,
        maxBytes: Int = maxPreviewBytes
    ) async throws -> BinaryResponse {
        try validateURLScheme(url)
        var currentToken = config.apiToken
        return try await withTokenRefresh(
            operation: {
                var request = URLRequest(url: url)
                applyHeaders(to: &request, token: currentToken, extraHeaders: config.extraHeaders)
                request.timeoutInterval = timeout
                try InsecureHTTPPolicy.enforce(url)
                let (bytes, response) = try await urlSession.bytes(for: request)
                let httpResp = try Self.validateBinaryResponse(response, requestURL: request.url)
                let data = try await Self.collectBody(bytes, expectedLength: httpResp.expectedContentLength, maxBytes: maxBytes)
                return BinaryResponse(data: data, mimeType: httpResp.mimeType)
            },
            onUnauthorized: {
                guard !config.username.isEmpty, !config.password.isEmpty else { throw NetworkError.unauthorized }
                guard let baseURL = URL(string: config.paperlessURL) else { throw NetworkError.invalidURL }
                Logger.info("Preview request failed (401). Attempting token refresh...", log: .network)
                currentToken = try await refreshToken(
                    baseURL: baseURL,
                    username: config.username,
                    password: config.password,
                    rejectedToken: currentToken,
                    extraHeaders: config.extraHeaders
                )
            }
        )
    }

    /// Reads a body up to `maxPreviewBytes`, refusing early on a declared length and while accumulating.
    static func collectBody(_ bytes: URLSession.AsyncBytes, expectedLength: Int64, maxBytes: Int = maxPreviewBytes) async throws -> Data {
        if expectedLength > Int64(maxBytes) { throw previewTooLarge(Int(clamping: expectedLength)) }
        var data = Data()
        if expectedLength > 0 { data.reserveCapacity(Int(min(expectedLength, 16 * 1024 * 1024))) }
        var chunk = [UInt8]()
        chunk.reserveCapacity(64 * 1024)
        for try await byte in bytes {
            chunk.append(byte)
            if chunk.count == 64 * 1024 {
                if data.count + chunk.count > maxBytes { throw previewTooLarge(data.count + chunk.count) }
                data.append(contentsOf: chunk)
                chunk.removeAll(keepingCapacity: true)
            }
        }
        if data.count + chunk.count > maxBytes { throw previewTooLarge(data.count + chunk.count) }
        data.append(contentsOf: chunk)
        return data
    }

    private static func previewTooLarge(_ size: Int) -> NetworkError {
        NetworkError.badRequest("Preview is too large to display (\(size / 1_048_576) MB)")
    }

    /// Accepts a 2xx non-HTML body; rejects proxy pages, redirects and error statuses.
    static func validateBinaryResponse(_ response: URLResponse, requestURL: URL?) throws -> HTTPURLResponse {
        guard let httpResp = response as? HTTPURLResponse else {
            throw NetworkError.badRequest("Invalid response type")
        }
        try throwIfInterceptedPage(httpResp, requestURL: requestURL)
        if httpResp.statusCode == 401 { throw NetworkError.unauthorized }
        if (300...399).contains(httpResp.statusCode) {
            throw NetworkError.badRequest(
                "Redirect detected (HTTP \(httpResp.statusCode)); possible proxy or server misconfiguration"
            )
        }
        let contentType = httpResp.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        if (200...299).contains(httpResp.statusCode), contentType.contains("text/html") {
            Logger.warning(
                "HTML response to a binary request from host '\(requestURL?.host ?? "unknown")'. Possible proxy.",
                log: .network
            )
            throw NetworkError.badRequest("Server returned a web page instead of the document (likely a login page or proxy)")
        }
        try throwForErrorStatus(httpResp.statusCode)
        return httpResp
    }
}
