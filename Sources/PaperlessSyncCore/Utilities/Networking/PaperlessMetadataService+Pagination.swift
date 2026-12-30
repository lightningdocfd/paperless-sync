// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import OSLog
import PaperlessSyncShared

extension PaperlessMetadataService {
    /// Rebuilds a server-provided pagination URL against the configured origin and subpath.
    ///
    /// Behind a reverse proxy DRF's `next` often names another scheme/host and may omit the
    /// install subpath. Only `next`'s endpoint path and its `page`/`page_size` items are kept, under
    /// `baseURL`'s scheme, host, port and subpath, so a spoofed `next` cannot redirect a request.
    func resolvePaginationURL(_ next: String?, baseURL: URL) throws -> URL? {
        guard let next, !next.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }

        guard let resolved = URL(string: next, relativeTo: baseURL)?.absoluteURL,
              let nextComponents = URLComponents(url: resolved, resolvingAgainstBaseURL: false),
              var rebuilt = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
        else {
            throw NetworkError.badRequest("Invalid pagination URL")
        }

        let basePath = baseURL.path.hasSuffix("/") ? String(baseURL.path.dropLast()) : baseURL.path
        var tail = nextComponents.path
        if !basePath.isEmpty, tail.hasPrefix(basePath + "/") { tail = String(tail.dropFirst(basePath.count)) }
        rebuilt.path = basePath + (tail.hasPrefix("/") ? tail : "/" + tail)
        rebuilt.queryItems = nextComponents.queryItems?.filter { $0.name == "page" || $0.name == "page_size" }

        guard let rebuiltURL = rebuilt.url else {
            throw NetworkError.badRequest("Invalid pagination URL")
        }
        return rebuiltURL
    }

    static let maxPaginationPages = 10_000

    func retire() { isRetired = true }

    /// Next page URL, or nil at the end; throws when `next` repeats a visited URL or the page cap is hit.
    func nextPageURL(
        _ next: String?, baseURL: URL, visited: inout Set<URL>, pages: inout Int, what: String
    ) throws -> URL? {
        guard let url = try resolvePaginationURL(next, baseURL: baseURL) else { return nil }
        if isRetired { throw CancellationError() }
        pages += 1
        if pages >= Self.maxPaginationPages || !visited.insert(url).inserted {
            Logger.warning("Aborting \(what) pagination: repeated next URL or page cap reached", log: .network)
            throw NetworkError.badRequest("Pagination for \(what) did not terminate (repeated next URL or page cap)")
        }
        return url
    }
}
