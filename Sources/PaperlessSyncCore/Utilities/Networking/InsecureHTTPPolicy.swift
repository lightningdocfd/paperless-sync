// SPDX-License-Identifier: GPL-3.0-only
//
//  InsecureHTTPPolicy.swift
//  Refuses to send the API token or credentials over plain http:// to a non-local host.

import Foundation
import PaperlessSyncShared
import Synchronization

enum InsecureHTTPPolicy {
    private static let allowed = Mutex(false)

    /// Mirrors the `allowInsecureHTTP` vault setting; ConnectionSettings keeps it current.
    static var isAllowed: Bool {
        get { allowed.withLock { $0 } }
        set { allowed.withLock { $0 = newValue } }
    }

    static let blockedMessage =
        "The server URL uses http:// on a non-local host, so the API token and credentials were not sent. "
        + "Use https://, or enable \"Allow insecure HTTP\" in Connection settings."

    /// True for localhost, 127.0.0.1, ::1 and *.localhost.
    static func isLocalHost(_ host: String?) -> Bool {
        let host = host?.lowercased() ?? ""
        return host == "localhost" || host == "127.0.0.1" || host == "::1" || host.hasSuffix(".localhost")
    }

    /// True when the URL is plain http:// to a host that is not local.
    static func isInsecureRemote(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "http" && !isLocalHost(url.host)
    }

    /// True when a token-bearing request to this URL must be refused.
    static func blocks(_ url: URL, allowInsecure: Bool = isAllowed) -> Bool {
        !allowInsecure && isInsecureRemote(url)
    }

    /// Throws `.forbidden` (an auth-class failure: no retry spent, user must fix settings) when blocked.
    static func enforce(_ url: URL?) throws {
        guard let url, blocks(url) else { return }
        Logger.error("Request blocked: plain HTTP to remote host '\(url.host ?? "")' with credentials.", log: .network)
        throw NetworkError.forbidden
    }
}
