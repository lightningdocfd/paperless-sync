// SPDX-License-Identifier: GPL-3.0-only
import CryptoKit
import Foundation

/// Turns paths, filenames, folder names and server hosts into short salted hashes for the diagnostics bundle.
///
/// Tokens are stable within one redactor and differ between redactors: the salt is random per instance and never stored.
package struct DiagnosticsRedactor: Sendable {
    private let knownHosts: [String]
    private let knownHostPatterns: [NSRegularExpression]
    private let knownNamePattern: NSRegularExpression?
    private let salt: Data

    /// `knownHosts` are the configured server hosts and `knownNames` the file and folder names of this export;
    /// any mention of one in free text is hashed. A nil `salt` draws a fresh random one.
    package init(knownHosts: [String] = [], knownNames: [String] = [], salt: Data? = nil) {
        self.knownHosts = knownHosts
        self.salt = salt ?? Data((0..<32).map { _ in UInt8.random(in: .min ... .max) })
        knownNamePattern = Self.namePattern(for: knownNames)
        knownHostPatterns = knownHosts
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .compactMap {
                try? NSRegularExpression(
                    pattern: NSRegularExpression.escapedPattern(for: $0) + #"(?::\d{1,5})?(?:/[^\s"'<>\])]*)?"#,
                    options: [.caseInsensitive])
            }
    }

    /// The same redactor (same salt, so tokens still agree) that also masks `names` wherever they appear.
    package func addingKnownNames(_ names: [String]) -> DiagnosticsRedactor {
        DiagnosticsRedactor(knownHosts: knownHosts, knownNames: names, salt: salt)
    }

    private static func namePattern(for names: [String]) -> NSRegularExpression? {
        var seen = Set<String>()
        let usable = names
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count >= 3 && seen.insert($0.lowercased()).inserted }
            .sorted { $0.count > $1.count }
        guard !usable.isEmpty else { return nil }
        let alternation = usable.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
        return try? NSRegularExpression(pattern: alternation, options: [.caseInsensitive])
    }

    // MARK: - Tokens

    /// Six hex characters of the HMAC-SHA256 of `value` under this redactor's salt.
    func shortHash(_ value: String) -> String {
        HMAC<SHA256>.authenticationCode(for: Data(value.utf8), using: SymmetricKey(data: salt))
            .prefix(3).map { String(format: "%02x", $0) }.joined()
    }

    /// A custom header name can name the server's owner or proxy, so only its hash is exported.
    package func headerName(_ name: String) -> String { "header-\(shortHash(name.lowercased()))" }

    /// A salted hash of a Wi-Fi name, so it cannot be recovered with a dictionary of network names.
    package func networkID(_ id: String) -> String { "network-\(shortHash(id))" }

    /// `file-<hash>` plus the extension, so the file type survives and the name does not.
    package func filePath(_ path: String) -> String {
        guard !path.isEmpty else { return "" }
        let ext = (path as NSString).pathExtension
        let keep = Self.isPlainExtension(ext) ? ".\(ext)" : ""
        return "file-\(shortHash(path))\(keep)"
    }

    package func folderPath(_ path: String) -> String {
        path.isEmpty ? "" : "folder-\(shortHash(path))"
    }

    /// Scheme, a short host hash and whether the port is non-default; nothing else of the URL.
    package func serverURL(_ rawURL: String) -> String {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        guard let parts = URLComponents(string: trimmed), let scheme = parts.scheme, let host = parts.host,
              !host.isEmpty
        else { return "[UNPARSEABLE URL]" }
        let defaultPort = scheme.lowercased() == "https" ? 443 : 80
        let custom = parts.port.map { $0 != defaultPort } ?? false
        return "\(scheme)://\(hostToken(host)) (custom port: \(custom ? "yes" : "no"))"
    }

    private func hostToken(_ host: String) -> String { "host-\(shortHash(host.lowercased()))" }

    private static func isPlainExtension(_ ext: String) -> Bool {
        guard let first = ext.unicodeScalars.first, ext.count <= 8 else { return false }
        return CharacterSet.letters.contains(first) && ext.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) }
    }

    // MARK: - Free text

    private static let urlRegex = try? NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9+.-])(?!file:)[A-Za-z][A-Za-z0-9+.-]*://[^\s"'<>\])\x{201C}\x{201D}]+"#)
    private static let hostPortRegex = try? NSRegularExpression(
        pattern: #"\b((?:[A-Za-z0-9-]+\.)+[A-Za-z0-9-]+):\d{2,5}\b(?:/[^\s"'<>\])]*)?"#)
    private static let anchorRegex = try? NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9_.])\.\.\./|(?:(?<=file://)|(?<![A-Za-z0-9_.:/~-]))(?:~/|/(?=[^\s/])(?!api/))"#)
    // The text a path cannot extend past: a quote, a newline, a "]" before whitespace, or the start of a second path or URL.
    private static let hardBoundaryRegex = try? NSRegularExpression(
        pattern: #"["\x{201C}\x{201D}\n\r]|\](?=\s|$)|[ \t]+(?=~?/|\S*://)"#)
    // Softer end for a path with no file extension: a parenthesis, colon or comma after a space, or ": ".
    private static let softBoundaryRegex = try? NSRegularExpression(pattern: #"\s[(:;,]|:\s|;\s|,\s"#)
    private static let extensionRegex = try? NSRegularExpression(
        pattern: #"\.([A-Za-z][A-Za-z0-9]{0,7})(?=$|[\s:;,)\]"\x{201D}]|['\x{2019}](?![A-Za-z]))"#)
    private static let tokenRegex = try? NSRegularExpression(
        pattern: #"\b(?:file|folder|host|url|name)-[0-9a-f]{6}(?:\.[A-Za-z0-9]{1,8})?(?![A-Za-z0-9])"#)
    // Quoted text in double, curly-double, single or curly-single quotes; a single quote beside a letter is an apostrophe.
    private static let quotedRegex = try? NSRegularExpression(
        pattern: #""([^"\n]{1,200})"|\x{201C}([^\x{201D}\n]{1,200})\x{201D}"#
            + #"|(?<![\p{L}\p{N}])'([^'\n]{1,200})'(?![\p{L}\p{N}])|\x{2018}([^\x{2019}\n]{1,200})\x{2019}"#)
    // A SHA-256 in hex: a certificate fingerprint can be looked up in Certificate Transparency logs.
    // It may also start right after a token, whose last character is hex.
    private static let digestRegex = try? NSRegularExpression(
        pattern: #"(?:(?<![0-9A-Fa-f])|(?<=(?:file|folder|host|url|name)-[0-9a-f]{6}))"#
            + #"[0-9A-Fa-f]{64}(?![0-9A-Fa-f])"#)
    // The last pass takes any trailing 64 hex: an earlier rule can leave other hex in front of a digest.
    private static let digestTailRegex = try? NSRegularExpression(pattern: #"[0-9A-Fa-f]{64}(?![0-9A-Fa-f])"#)
    private static let knownExtensions = [
        "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "txt", "rtf", "csv", "png", "jpg", "jpeg", "gif", "tif", "tiff",
        "heic", "bmp", "webp", "md", "markdown", "pages", "numbers", "key", "odt", "ods", "odp", "zip", "eml", "msg",
        "html", "htm", "xml", "json", "log"
    ]
    private static let bareFilenameRegex = try? NSRegularExpression(
        pattern: #"(?<![\w./-])[^\s"'<>/\\:;,()\[\]{}\x{201C}\x{201D}\x{2018}\x{2019}]+?\.(?:"#
            + knownExtensions.joined(separator: "|") + #")(?![A-Za-z0-9])"#,
        options: [.caseInsensitive])

    /// The single redactor for free text: credentials, URLs, bare hosts, every path and filename, then any SHA-256 digest left.
    package func text(_ input: String) -> String {
        var out = Logger.redact(input)
        out = replaceURLs(in: out)
        out = replaceHostPorts(in: out)
        for pattern in knownHostPatterns {
            let digests = protectedDigests(in: out)
            out = replaceMatches(of: pattern, in: out) { match, source in
                if Self.isInside(match.range, digests) { return source.substring(with: match.range) }
                return hostToken(Self.hostPart(source.substring(with: match.range)))
            }
        }
        out = replacePaths(in: out)
        out = replaceKnownNames(in: out)
        out = replaceQuoted(in: out)
        // Digests go last, so a name or path holding one is hashed whole.
        return replaceDigests(in: replaceBareFilenames(in: out))
    }

    /// The digests no known host or name runs partway into; a cut digest is never hashed, so it protects nothing.
    private func protectedDigests(in text: String) -> [NSRange] {
        let full = NSRange(location: 0, length: (text as NSString).length)
        let digests = Self.digestRegex?.matches(in: text, range: full).map(\.range) ?? []
        guard !digests.isEmpty else { return [] }
        let known = (knownHostPatterns + [knownNamePattern].compactMap { $0 })
            .flatMap { $0.matches(in: text, range: full).map(\.range) }
        return digests.filter { digest in
            !known.contains { match in
                let shared = NSIntersectionRange(digest, match).length
                return shared > 0 && shared < match.length
            }
        }
    }

    /// True for a match that would cut a piece out of a digest and leave the rest readable.
    private static func isInside(_ range: NSRange, _ digests: [NSRange]) -> Bool {
        digests.contains { range.length < $0.length && NSIntersectionRange($0, range).length == range.length }
    }

    private func replaceDigests(in text: String) -> String {
        guard let regex = Self.digestTailRegex else { return text }
        return replaceMatches(of: regex, in: text) { match, source in
            "sha256-\(shortHash(source.substring(with: match.range).lowercased()))"
        }
    }

    private static func isToken(_ text: String) -> Bool {
        guard let regex = tokenRegex else { return false }
        let range = NSRange(location: 0, length: (text as NSString).length)
        return regex.firstMatch(in: text, range: range)?.range == range
    }

    /// Every configured file or folder name, longest first and case-insensitively, outside already-hashed tokens.
    private func replaceKnownNames(in text: String) -> String {
        guard let pattern = knownNamePattern, let tokens = Self.tokenRegex else { return text }
        let full = NSRange(location: 0, length: (text as NSString).length)
        let tokenRanges = tokens.matches(in: text, range: full).map(\.range)
        let digests = protectedDigests(in: text)
        return replaceMatches(of: pattern, in: text) { match, source in
            let shown = source.substring(with: match.range)
            if Self.isInside(match.range, digests)
                || tokenRanges.contains(where: { NSIntersectionRange($0, match.range).length > 0 }) { return shown }
            return "name-\(shortHash(shown.lowercased()))"
        }
    }

    /// Text inside quotes is a name in practice ("Tax Return.pdf" could not be moved), so it is hashed whole.
    private func replaceQuoted(in text: String) -> String {
        guard let regex = Self.quotedRegex else { return text }
        return replaceMatches(of: regex, in: text) { match, source in
            let whole = source.substring(with: match.range)
            guard let group = (1...4).map({ match.range(at: $0) }).first(where: { $0.location != NSNotFound }) else {
                return whole
            }
            let inner = source.substring(with: group)
            let shown = inner.trimmingCharacters(in: .whitespacesAndNewlines)
            guard shown.contains(where: \.isLetter), shown != "[REDACTED]", !Self.isToken(shown) else { return whole }
            let open = source.substring(with: NSRange(location: match.range.location, length: 1))
            let close = source.substring(with: NSRange(location: match.range.location + match.range.length - 1, length: 1))
            return open + "name-\(shortHash(inner.lowercased()))" + close
        }
    }

    /// An unquoted `name.ext` with a common document extension; the extension is kept, the name hashed.
    private func replaceBareFilenames(in text: String) -> String {
        guard let regex = Self.bareFilenameRegex else { return text }
        return replaceMatches(of: regex, in: text) { match, source in
            let found = source.substring(with: match.range)
            if Self.isToken(found) { return found }
            let ext = (found as NSString).pathExtension
            return "name-\(shortHash(found.lowercased()))" + (ext.isEmpty ? "" : "." + ext)
        }
    }

    private static func hostPart(_ matched: String) -> String {
        let head = matched.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? matched
        return head.split(separator: ":", maxSplits: 1).first.map(String.init) ?? head
    }

    private func replaceURLs(in text: String) -> String {
        guard let regex = Self.urlRegex else { return text }
        return replaceMatches(of: regex, in: text) { match, source in
            var found = source.substring(with: match.range)
            var tail = ""
            while let last = found.last, ".,;:".contains(last) {
                tail = String(last) + tail
                found.removeLast()
            }
            guard let host = URLComponents(string: found)?.host, !host.isEmpty else { return "url-\(shortHash(found))" + tail }
            let scheme = found.prefix { $0 != ":" }
            return "\(scheme)://\(hostToken(host))" + tail
        }
    }

    private func replaceHostPorts(in text: String) -> String {
        guard let regex = Self.hostPortRegex else { return text }
        return replaceMatches(of: regex, in: text) { match, source in
            hostToken(source.substring(with: match.range(at: 1)))
        }
    }

    private func replacePaths(in text: String) -> String {
        guard let anchors = Self.anchorRegex, let hard = Self.hardBoundaryRegex,
              let soft = Self.softBoundaryRegex, let extensions = Self.extensionRegex
        else { return text }
        let source = text as NSString
        var output = ""
        var cursor = 0
        var searchFrom = 0
        while searchFrom < source.length {
            let rest = NSRange(location: searchFrom, length: source.length - searchFrom)
            guard let anchor = anchors.firstMatch(in: text, range: rest) else { break }
            let bodyStart = anchor.range.location + anchor.range.length
            let bodyRange = NSRange(location: bodyStart, length: source.length - bodyStart)
            let hardEnd = hard.firstMatch(in: text, range: bodyRange)?.range.location ?? source.length
            let hardRange = NSRange(location: bodyStart, length: hardEnd - bodyStart)
            var end = hardEnd
            var ext = ""
            // The extension is the first ".ext" with no "/" after it: a dotted folder name has a path separator later.
            let extMatch = extensions.matches(in: text, options: [.withTransparentBounds], range: hardRange).first {
                let tailStart = $0.range.location + $0.range.length
                let tail = NSRange(location: tailStart, length: hardEnd - tailStart)
                return !source.substring(with: tail).contains("/")
            }
            if let extMatch {
                end = extMatch.range.location + extMatch.range.length
                ext = source.substring(with: extMatch.range)
            } else if let softMatch = soft.firstMatch(in: text, range: hardRange) {
                end = softMatch.range.location
            }
            let matched = source.substring(with: NSRange(location: anchor.range.location, length: end - anchor.range.location))
            output += source.substring(with: NSRange(location: cursor, length: anchor.range.location - cursor))
            output += ext.isEmpty ? "folder-\(shortHash(matched))" : "file-\(shortHash(matched))\(ext)"
            cursor = end
            searchFrom = max(end, anchor.range.location + 1)
        }
        output += source.substring(from: cursor)
        return output
    }

    private func replaceMatches(
        of regex: NSRegularExpression, in text: String, _ replacement: (NSTextCheckingResult, NSString) -> String
    ) -> String {
        let source = text as NSString
        var output = ""
        var cursor = 0
        for match in regex.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            output += source.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            output += replacement(match, source)
            cursor = match.range.location + match.range.length
        }
        return output + source.substring(from: cursor)
    }
}
