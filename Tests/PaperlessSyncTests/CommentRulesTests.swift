// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing

/// Scans `Sources/` for comment-rule violations: review/audit markers, change-history phrasing,
/// and overlong `///` blocks. The directory is resolved from this file's own path.
struct CommentRulesTests {
    private static let sourcesURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources", isDirectory: true)

    /// Longest allowed run of consecutive `///` lines.
    static let maxDocBlockLines = 12

    static let forbidden: [String] = [
        #"\bVuln(erability)?[ -]?[0-9X]\b"#,
        #"\b(HARDENING|Hardening)[ :#]+[0-9A-Za-z]*"#,
        #"\b[Rr]ound[ -]?[0-9]+\b"#,
        #"\badversarial[ -]review\b"#,
        #"\b(first|second|third|fourth|fifth|sixth|seventh)[ -]review\b"#,
        #"\bCrash Fix\b"#,
        #"\ban earlier version\b"#,
        #"\b[Pp]reviously\b"#,
        #"\bused to (be|run|live|call|read|hand|spawn|wipe|derive|re-derive|send|neither|reset|fire|show|each)\b"#,
        #"\b[A-D]-[0-9]{2}\b"#,
        #"\bW[0-9]-[0-9]\b"#,
        #"\bWF [0-9]+\.[0-9]+\b"#
    ]

    /// Comment text of one line (after `//` or `///`), or nil for code lines.
    static func commentText(of line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("//") else { return nil }
        return String(trimmed.drop { $0 == "/" })
    }

    static func swiftFiles() -> [URL] {
        let enumerator = FileManager.default.enumerator(at: sourcesURL, includingPropertiesForKeys: nil)
        return (enumerator?.compactMap { $0 as? URL } ?? []).filter { $0.pathExtension == "swift" }
    }

    /// Violations found in the given source text, as "line N: reason".
    static func violations(in text: String) -> [String] {
        var found: [String] = []
        var run = 0
        let lines = text.components(separatedBy: "\n")
        for (index, line) in (lines + [""]).enumerated() {
            let isDoc = line.trimmingCharacters(in: .whitespaces).hasPrefix("///")
            if isDoc {
                run += 1
            } else {
                if run > maxDocBlockLines { found.append("line \(index - run + 1): \(run)-line /// block") }
                run = 0
            }
            guard let comment = commentText(of: line) else { continue }
            for pattern in forbidden where comment.range(of: pattern, options: .regularExpression) != nil {
                found.append("line \(index + 1): matches \(pattern)")
            }
        }
        return found
    }

    @Test func sourcesDirectoryResolves() {
        #expect(Self.swiftFiles().count > 50)
    }

    @Test func sourcesHaveNoAuditMarkersOrOverlongDocBlocks() throws {
        var all: [String] = []
        for file in Self.swiftFiles() {
            let text = try String(contentsOf: file, encoding: .utf8)
            for violation in Self.violations(in: text) { all.append("\(file.lastPathComponent) \(violation)") }
        }
        #expect(all.isEmpty, "Comment rule violations:\n\(all.joined(separator: "\n"))")
    }

    @Test(arguments: [
        "// Hardening 101: path length",
        "/// Fifth adversarial-review pass found a race",
        "// Vuln 8: Reject symlinks",
        "/// Round-4 notes",
        "// previously this threw",
        "// finding A-01 fixed"
    ])
    func detectsReintroducedMarkers(line: String) {
        #expect(!Self.violations(in: line).isEmpty)
    }

    @Test func detectsOverlongDocBlock() {
        let block = (0...Self.maxDocBlockLines).map { _ in "/// text" }.joined(separator: "\n")
        #expect(!Self.violations(in: block + "\nlet x = 1").isEmpty)
    }

    @Test func allowsPresentTenseComments() {
        #expect(Self.violations(in: "/// Reads the id.\n// Skips hidden files.").isEmpty)
    }
}
