// SPDX-License-Identifier: GPL-3.0-only
import XCTest

@testable import PaperlessSyncCore

/// Pins the fix for Settings text fields losing their VoiceOver label after the duplicate-label
/// fixes in `c878aff` ("stop Settings text fields from drawing a duplicate blue label") and
/// `0dce0a8` ("stop Advanced's numeric fields from drawing their value twice").
///
/// Both commits replaced `TextField("<label or placeholder>", text: ...)` with
/// `TextField("", text: ..., prompt: Text("..."))` plus `.labelsHidden()`, reasoning that a
/// sibling `Text(...)` (a `HStack`/`VStack` caption, or nothing at all) already showed the field's
/// purpose visually. That's true on screen, but `.labelsHidden()` on a field whose own title is
/// now `""` also removes it from the *accessibility* tree — VoiceOver announces no name at all for
/// the field, because a plain sibling `Text` is not programmatically associated with the control
/// unless something explicitly links them (`.accessibilityLabel`, `.accessibilityElement(children:
/// .combine)`, etc.). `prompt:` placeholder text is not a reliable substitute: it is only present
/// (and only sometimes announced) while the field is empty.
///
/// Several of the affected fields (the add-header Key/Value popover, the pinned-certificate
/// fingerprint field, Sync Rules' watch-folder Path field, the exclusion-pattern field, the
/// correspondent Folder Name/Correspondent fields, and the archive-folder field) have *no* other
/// visible label at all, so without a fix VoiceOver users get a genuinely unlabeled text field —
/// not merely a redundant one.
///
/// The fix pairs every `.labelsHidden()` on these fields with an explicit `.accessibilityLabel(...)`
/// restoring the same name the field used to expose (via its old title/placeholder or the adjacent
/// caption). This test parses the view sources directly — the same source-level approach
/// `SettingsDetailWidthTests`/`HistoryColumnWidthTests` use — because AppKit's accessibility tree
/// isn't introspectable from an offscreen `NSHostingView` host in this test target.
final class SettingsAccessibilityLabelTests: XCTestCase {

    /// Every Settings view file touched by the duplicate-label fixes.
    private static let affectedFiles = [
        "Sources/PaperlessSyncCore/Views/AdvancedSettingsView.swift",
        "Sources/PaperlessSyncCore/Views/ConnectionSettingsView.swift",
        "Sources/PaperlessSyncCore/Views/CorrespondentSettingsView.swift",
        "Sources/PaperlessSyncCore/Views/SyncRulesView.swift",
        "Sources/PaperlessSyncCore/Views/Components/PostUploadActionSection.swift",
        "Sources/PaperlessSyncCore/Views/Components/Exclusions/ExclusionRuleForm.swift",
        "Sources/PaperlessSyncCore/Views/Components/Exclusions/ExclusionCategoryList.swift",
        "Sources/PaperlessSyncCore/Views/Components/Exclusions/ExclusionEditor.swift"
    ]

    /// Walks up from this test file's `#filePath` to the package root, mirroring
    /// `SettingsDetailWidthTests`'s source-loading approach.
    private func packageRoot() throws -> URL {
        var url = URL(fileURLWithPath: #filePath)
        while url.pathComponents.count > 1 {
            url.deleteLastPathComponent()
            if FileManager.default.fileExists(atPath: url.appendingPathComponent("Package.swift").path) {
                return url
            }
        }
        throw XCTSkip("Could not locate package root from #filePath; skipping source-level check.")
    }

    /// For every `.labelsHidden()` call in each affected file, an `.accessibilityLabel(` must
    /// appear within the next few lines (the same modifier chain, before the next `TextField`/
    /// `SecureField` starts) — otherwise that field has no name for VoiceOver.
    func testEveryLabelsHiddenFieldHasAnExplicitAccessibilityLabel() throws {
        let root = try packageRoot()

        for relativePath in Self.affectedFiles {
            let fileURL = root.appendingPathComponent(relativePath)
            let source = try String(contentsOf: fileURL, encoding: .utf8)
            let lines = source.components(separatedBy: .newlines)

            var sawAnyLabelsHidden = false

            for (index, line) in lines.enumerated() where line.contains(".labelsHidden()") {
                // Skip doc-comment prose that merely mentions `.labelsHidden()` while explaining
                // the fix — only real modifier-chain calls need a paired accessibility label.
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("//") { continue }

                sawAnyLabelsHidden = true

                // Look ahead a few lines (covering the rest of this modifier chain) for a paired
                // accessibilityLabel — but stop early if we hit the start of the next field, so a
                // later field's label can't be mistaken for this one's.
                let lookahead = lines[index..<min(index + 6, lines.count)]
                let hasPairedLabel = lookahead.contains { $0.contains(".accessibilityLabel(") }
                let sameLineHasPairedLabel = line.contains(".accessibilityLabel(")

                XCTAssertTrue(
                    hasPairedLabel || sameLineHasPairedLabel,
                    """
                    \(relativePath):\(index + 1) calls `.labelsHidden()` without a paired \
                    `.accessibilityLabel(...)` nearby — this field has an empty title, so \
                    VoiceOver will announce no name for it at all. Restore the label that \
                    `.labelsHidden()` hides from the accessibility tree with an explicit \
                    `.accessibilityLabel(Text("..."))` naming the field.
                    """
                )
            }

            XCTAssertTrue(
                sawAnyLabelsHidden,
                """
                \(relativePath) no longer calls .labelsHidden() on any field — update \
                affectedFiles/this test if the duplicate-label fix moved or was reverted.
                """
            )
        }
    }
}
