// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// A release version such as `1.2.0` or `v1.3.0-beta.1`, compared number by number.
struct AppVersion: Comparable {
    private let numbers: [Int]
    let isPrerelease: Bool

    /// Nil unless the text is dot-separated numbers, optionally with a leading `v`, a `-pre-release`
    /// suffix and `+build` metadata.
    init?(_ text: String) {
        var rest = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines))
        if rest.first == "v" || rest.first == "V" { rest = rest.dropFirst() }
        rest = rest.prefix { $0 != "+" }
        let parts = rest.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard let core = parts.first, parts.count == 1 || !parts[parts.count - 1].isEmpty else { return nil }
        let fields = core.split(separator: ".", omittingEmptySubsequences: false)
        let parsed = fields.compactMap { field in
            field.allSatisfy { $0.isASCII && $0.isNumber } ? Int(field) : nil
        }
        guard !fields.isEmpty, parsed.count == fields.count else { return nil }
        // Trailing zeros carry no meaning: 1.2 and 1.2.0 are the same release.
        var trimmed = parsed
        while trimmed.last == 0 { trimmed.removeLast() }
        numbers = trimmed
        isPrerelease = parts.count == 2
    }

    /// A pre-release sorts before the release with the same numbers; two pre-releases of it rank equal.
    static func < (lhs: AppVersion, rhs: AppVersion) -> Bool {
        if lhs.numbers != rhs.numbers { return lhs.numbers.lexicographicallyPrecedes(rhs.numbers) }
        return lhs.isPrerelease && !rhs.isPrerelease
    }
}
