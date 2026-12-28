// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import PaperlessSyncShared

enum UpdateStatus: Equatable {
    case upToDate
    case updateAvailable(version: String, page: URL)
    case failed(UpdateFailure)
}

enum UpdateFailure: Equatable {
    case offline
    case rateLimited(retryAt: Date?)
    case noRelease
    case badResponse
    case unknownInstalledVersion

    var message: String {
        switch self {
        case .offline: return "GitHub could not be reached. Check your internet connection."
        case .rateLimited(let retryAt):
            let when = retryAt.map { "after \($0.formatted(date: .omitted, time: .shortened))" } ?? "later"
            return "GitHub's request limit for your network is used up. Try again \(when)."
        case .noRelease: return "No published release was found."
        case .badResponse: return "GitHub's answer could not be read."
        case .unknownInstalledVersion: return "This build has no version number to compare."
        }
    }
}

private struct GitHubRelease: Decodable {
    let tagName: String
    let htmlURL: String?
    /// A draft or a pre-release.
    let isUnpublished: Bool

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case htmlURL = "html_url"
        case draft, prerelease
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        tagName = try values.decode(String.self, forKey: .tagName)
        htmlURL = try values.decodeIfPresent(String.self, forKey: .htmlURL)
        let draft = try values.decodeIfPresent(Bool.self, forKey: .draft) ?? false
        let prerelease = try values.decodeIfPresent(Bool.self, forKey: .prerelease) ?? false
        isUnpublished = draft || prerelease
    }
}

/// Asks GitHub for the latest release. Runs only when the user presses the button, and sends
/// nothing about the user, the Mac or the installed version.
struct UpdateChecker: Sendable {
    typealias Fetch = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    var fetch: Fetch = UpdateChecker.send

    func check(installedVersion: String?) async -> UpdateStatus {
        guard let installed = installedVersion.flatMap(AppVersion.init) else { return .failed(.unknownInstalledVersion) }
        do {
            let (data, response) = try await fetch(Self.request())
            guard let http = response as? HTTPURLResponse else { return .failed(.badResponse) }
            let status = Self.evaluate(data: data, response: http, installed: installed)
            if case .failed = status {
                Logger.info("Update check failed with HTTP \(http.statusCode)", log: .network)
            }
            return status
        } catch {
            Logger.info("Update check could not connect (code \((error as NSError).code))", log: .network)
            return .failed(.offline)
        }
    }

    static func request() -> URLRequest {
        var request = URLRequest(url: ProjectLinks.latestReleaseAPI, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("PaperlessSync", forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        // URLSession would otherwise send the user's preferred languages.
        request.setValue("en", forHTTPHeaderField: "Accept-Language")
        return request
    }

    static func evaluate(data: Data, response: HTTPURLResponse, installed: AppVersion) -> UpdateStatus {
        switch response.statusCode {
        case 200: break
        case 404: return .failed(.noRelease)
        case 403, 429: return .failed(rateLimit(response) ?? .badResponse)
        default: return .failed(.badResponse)
        }
        guard data.count <= 1_000_000, let release = try? JSONDecoder().decode(GitHubRelease.self, from: data),
              let latest = AppVersion(release.tagName)
        else { return .failed(.badResponse) }
        // `/releases/latest` leaves drafts and pre-releases out; never offer one if that changes.
        if release.isUnpublished || latest.isPrerelease { return .failed(.noRelease) }
        guard installed < latest else { return .upToDate }
        let page = release.htmlURL.flatMap(URL.init(string:)).flatMap { ProjectLinks.isReleasePage($0) ? $0 : nil }
        let tag = release.tagName.trimmingCharacters(in: .whitespacesAndNewlines)
        let version = tag.lowercased().hasPrefix("v") ? String(tag.dropFirst()) : tag
        return .updateAvailable(version: version, page: page ?? ProjectLinks.releases)
    }

    /// Nil when a 403 is not about the request limit. A 429 always is.
    private static func rateLimit(_ response: HTTPURLResponse) -> UpdateFailure? {
        let seconds = { (name: String) in response.value(forHTTPHeaderField: name).flatMap { TimeInterval($0) } }
        if let delay = seconds("Retry-After") { return .rateLimited(retryAt: Date(timeIntervalSinceNow: delay)) }
        if response.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0" {
            return .rateLimited(retryAt: seconds("X-RateLimit-Reset").map(Date.init(timeIntervalSince1970:)))
        }
        return response.statusCode == 429 ? .rateLimited(retryAt: nil) : nil
    }

    private static let send: Fetch = { request in
        let session = URLSession(configuration: .ephemeral, delegate: UpdateRedirectPolicy(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        return try await session.data(for: request)
    }
}

/// Follows redirects only within `https://api.github.com`, which GitHub uses for renamed repositories.
final class UpdateRedirectPolicy: NSObject, URLSessionTaskDelegate, Sendable {
    static func allows(_ url: URL?) -> Bool {
        url?.scheme == "https" && url?.host == ProjectLinks.latestReleaseAPI.host
    }

    // periphery:ignore:parameters session,task,response
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(Self.allows(request.url) ? request : nil)
    }
}
