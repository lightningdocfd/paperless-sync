// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing

@testable import PaperlessSyncCore

struct AllowedFileTypesTests {
    private static func evaluator(_ allowed: [String], custom: [CustomExclusionRule] = []) -> ExclusionEvaluator {
        ExclusionEvaluator(
            rules: ExclusionRules(customRules: custom, allowedExtensions: allowed), watchRoots: ["/Users/u/Scans"])
    }

    @Test func typedListIsNormalized() {
        #expect(ExclusionRules.extensionList(from: " .PDF, *.docx;pdf  tar.gz , ") == ["pdf", "docx", "tar.gz"])
        #expect(ExclusionRules.extensionList(from: " , *. ").isEmpty)
    }

    @Test(arguments: [
        ("a.pdf", false), ("SCAN 2.PDF", false), ("v1.2.pdf", false),
        ("a.js", true), ("readme", true), ("mypdf", true), ("a.pdf.zip", true)
    ])
    func onlyListedTypesPass(name: String, excluded: Bool) {
        #expect(Self.evaluator(["pdf"]).shouldExclude(path: "/Users/u/Scans/sub/\(name)") == excluded)
    }

    @Test func emptyListAllowsEverything() {
        #expect(!Self.evaluator([]).shouldExclude(path: "/Users/u/Scans/a.js"))
    }

    @Test func exclusionRulesStillApply() {
        let rule = CustomExclusionRule(kind: .nameContains, value: "draft")
        let evaluator = Self.evaluator(["pdf"], custom: [rule])
        #expect(evaluator.reason(forPath: "/Users/u/Scans/draft.pdf") == .custom(rule))
        #expect(evaluator.reason(forPath: "/Users/u/Scans/a.js") == .fileTypeNotAllowed)
    }

    @Test func foldersAreNeverHiddenByTheList() {
        let evaluator = Self.evaluator(["pdf"])
        #expect(!evaluator.shouldExcludeDirectory(path: "/Users/u/Scans/Invoices"))
        #expect(!evaluator.shouldPruneDirectory(path: "/Users/u/Scans/Invoices"))
        #expect(!evaluator.excludesFolderComponent("Invoices"))
    }

    @Test func listIsPersistedAndRestartsMatching() throws {
        let rules = ExclusionRules(allowedExtensions: ["pdf"])
        let decoded = try JSONDecoder().decode(ExclusionRules.self, from: JSONEncoder().encode(rules))
        #expect(decoded == rules)
        #expect(rules.matchingKey != ExclusionRules().matchingKey)
    }

    @Test func severalGroupsAndTypedExtensionsCombine() {
        var selection = FileTypeSelection()
        #expect(selection.extensions.isEmpty)
        selection.groups = [.text, .pdf]
        selection.other = ".EPUB, pdf"
        #expect(selection.extensions == ["pdf", "txt", "epub"])
    }

    @Test func storedListFillsTheCheckboxesWithoutWidening() {
        let stored = ["docx", "pdf", "epub", "xls", "ods", "xlsx"]
        let selection = FileTypeSelection(extensions: stored)
        #expect(selection.groups == [.pdf, .spreadsheets])
        #expect(selection.other == "docx, epub")
        #expect(Set(selection.extensions) == Set(stored))
    }

    @MainActor @Test(arguments: FileTypeGroup.allCases)
    func everyOfferedTypeCanBeUploaded(group: FileTypeGroup) throws {
        let transport = PaperlessTransport(tokenStore: ConnectionSettings(syncRepo: MockQueueRepository()))
        for ext in group.extensions {
            _ = try transport.mimeType(for: URL(fileURLWithPath: "/nonexistent/a.\(ext)"))
        }
    }

    @Test func excludedExtensionsAreReported() {
        let rules = ExclusionRules(
            categories: [.images],
            customRules: [
                CustomExclusionRule(kind: .fileExtension, value: "docx"),
                CustomExclusionRule(kind: .filenamePattern, value: "*.TXT"),
                CustomExclusionRule(kind: .filenamePattern, value: "draft*.pdf")
            ])
        let evaluator = ExclusionEvaluator(rules: rules, watchRoots: [])
        let checked = ["jpg", "docx", "txt", "pdf", "tif"]
        #expect(checked.filter(evaluator.excludesExtension) == ["jpg", "docx", "txt"])
    }

    @Test func rulesStoredBeforeTheListStillLoad() throws {
        let data = Data(#"{"categories":[],"customRules":[]}"#.utf8)
        #expect(try JSONDecoder().decode(ExclusionRules.self, from: data).allowedExtensions.isEmpty)
    }
}
