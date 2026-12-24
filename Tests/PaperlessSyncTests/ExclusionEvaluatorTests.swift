// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing

@testable import PaperlessSyncCore

struct ExclusionEvaluatorTests {
    private static let root = "/Users/Test_User/Scans"

    private static func evaluator(
        categories: Set<ExclusionCategory> = [],
        custom: [CustomExclusionRule] = [],
        roots: [String] = [root]
    ) -> ExclusionEvaluator {
        ExclusionEvaluator(rules: ExclusionRules(categories: categories, customRules: custom), watchRoots: roots)
    }

    private static func rule(_ kind: CustomExclusionKind, _ value: String) -> CustomExclusionRule {
        CustomExclusionRule(kind: kind, value: value)
    }

    // MARK: - Categories

    struct CategoryCase: Sendable, CustomTestStringConvertible {
        let category: ExclusionCategory
        let path: String
        let excluded: Bool
        var testDescription: String { "\(category.rawValue) \(path)" }
    }

    static let categoryCases: [CategoryCase] = [
        .init(category: .archives, path: "/Users/Test_User/Scans/a.zip", excluded: true),
        .init(category: .archives, path: "/Users/Test_User/Scans/a.tar.gz", excluded: true),
        .init(category: .archives, path: "/Users/Test_User/Scans/a.7z", excluded: true),
        .init(category: .archives, path: "/Users/Test_User/Scans/a.pdf", excluded: false),
        .init(category: .temporaryFiles, path: "/Users/Test_User/Scans/x.tmp", excluded: true),
        .init(category: .temporaryFiles, path: "/Users/Test_User/Scans/~$report.docx", excluded: true),
        .init(category: .temporaryFiles, path: "/Users/Test_User/Scans/.~lock.report.odt#", excluded: true),
        .init(category: .temporaryFiles, path: "/Users/Test_User/Scans/invoice.pdf.crdownload", excluded: true),
        .init(category: .temporaryFiles, path: "/Users/Test_User/Scans/invoice.pdf.part", excluded: true),
        .init(category: .temporaryFiles, path: "/Users/Test_User/Scans/invoice.pdf.opdownload", excluded: true),
        .init(category: .temporaryFiles, path: "/Users/Test_User/Scans/invoice.pdf.download", excluded: true),
        .init(category: .temporaryFiles, path: "/Users/Test_User/Scans/template.pdf", excluded: false),
        .init(category: .systemFiles, path: "/Users/Test_User/Scans/Thumbs.db", excluded: true),
        .init(category: .systemFiles, path: "/Users/Test_User/Scans/desktop.ini", excluded: true),
        .init(category: .systemFiles, path: "/Users/Test_User/Scans/.Trashes/501/a.pdf", excluded: true),
        .init(category: .systemFiles, path: "/Users/Test_User/Scans/notes.pdf", excluded: false),
        .init(category: .developerFolders, path: "/Users/Test_User/Scans/node_modules/x.pdf", excluded: true),
        .init(category: .developerFolders, path: "/Users/Test_User/Scans/app/build/out.pdf", excluded: true),
        .init(category: .developerFolders, path: "/Users/Test_User/Scans/Target receipt.pdf", excluded: false),
        .init(category: .developerFolders, path: "/Users/Test_User/Scans/build.pdf", excluded: false),
        .init(category: .images, path: "/Users/Test_User/Scans/p.JPG", excluded: true),
        .init(category: .images, path: "/Users/Test_User/Scans/p.heic", excluded: true),
        .init(category: .images, path: "/Users/Test_User/Scans/p.pdf", excluded: false),
        .init(category: .audioVideo, path: "/Users/Test_User/Scans/m.MP4", excluded: true),
        .init(category: .audioVideo, path: "/Users/Test_User/Scans/m.flac", excluded: true),
        .init(category: .audioVideo, path: "/Users/Test_User/Scans/m.pdf", excluded: false)
    ]

    @Test(arguments: categoryCases)
    func categoryMatching(_ testCase: CategoryCase) {
        let enabled = Self.evaluator(categories: [testCase.category])
        #expect(enabled.shouldExclude(path: testCase.path) == testCase.excluded)
        let disabled = Self.evaluator()
        #expect(!disabled.shouldExclude(path: testCase.path))
    }

    @Test func categoryReasonNamesTheCategory() {
        let evaluator = Self.evaluator(categories: [.archives])
        #expect(evaluator.reason(forPath: "/Users/Test_User/Scans/a.zip") == .category(.archives))
    }

    // MARK: - Custom kinds

    struct CustomCase: Sendable, CustomTestStringConvertible {
        let kind: CustomExclusionKind
        let value: String
        let path: String
        let excluded: Bool
        var testDescription: String { "\(kind.rawValue) '\(value)' \(path)" }
    }

    static let customCases: [CustomCase] = [
        .init(kind: .fileExtension, value: "bak", path: "/Users/Test_User/Scans/a.bak", excluded: true),
        .init(kind: .fileExtension, value: ".BAK", path: "/Users/Test_User/Scans/a.bak", excluded: true),
        .init(kind: .fileExtension, value: "bak", path: "/Users/Test_User/Scans/a.bakery", excluded: false),
        .init(kind: .fileExtension, value: "bak", path: "/Users/Test_User/Scans/abak", excluded: false),
        .init(kind: .fileExtension, value: "tar.gz", path: "/Users/Test_User/Scans/a.tar.gz", excluded: true),
        .init(kind: .fileExtension, value: "tar.gz", path: "/Users/Test_User/Scans/a.gz", excluded: false),
        .init(kind: .folderName, value: "Drafts", path: "/Users/Test_User/Scans/drafts/a.pdf", excluded: true),
        .init(kind: .folderName, value: "drafts", path: "/Users/Test_User/Scans/x/Drafts/y/a.pdf", excluded: true),
        .init(kind: .folderName, value: "drafts/", path: "/Users/Test_User/Scans/drafts/a.pdf", excluded: true),
        .init(kind: .folderName, value: "drafts", path: "/Users/Test_User/Scans/drafts2/a.pdf", excluded: false),
        .init(kind: .folderName, value: "drafts", path: "/Users/Test_User/Scans/drafts", excluded: false),
        .init(kind: .specificFolder, value: "/Users/Test_User/Private", path: "/Users/Test_User/Private/a.pdf", excluded: true),
        .init(kind: .specificFolder, value: "/Users/Test_User/Private/", path: "/Users/Test_User/private/x/a.pdf", excluded: true),
        .init(kind: .specificFolder, value: "/Users/Test_User/Private", path: "/Users/Test_User/PrivateX/a.pdf", excluded: false),
        .init(kind: .specificFolder, value: "/Users/Test_User/Private", path: "/Users/Test_User/Other/Private/a.pdf", excluded: false),
        .init(kind: .filenamePattern, value: "IMG_????.jpg", path: "/Users/Test_User/Scans/img_1234.JPG", excluded: true),
        .init(kind: .filenamePattern, value: "IMG_????.jpg", path: "/Users/Test_User/Scans/IMG_123.jpg", excluded: false),
        .init(kind: .filenamePattern, value: "temp[0-9].*", path: "/Users/Test_User/Scans/temp5.txt", excluded: true),
        .init(kind: .filenamePattern, value: "temp[0-9].*", path: "/Users/Test_User/Scans/temperature.txt", excluded: false),
        .init(kind: .filenamePattern, value: "invoices/*.txt", path: "/Users/Test_User/Scans/invoices/a.txt", excluded: true),
        .init(kind: .filenamePattern, value: "invoices/*.txt", path: "/Users/Test_User/Scans/invoices/deep/a.txt", excluded: false),
        .init(kind: .filenamePattern, value: "invoices/*.txt", path: "/Users/Test_User/Scans/a.txt", excluded: false),
        .init(kind: .filenamePattern, value: "/Users/Test_User/Scans/x/*.txt", path: "/Users/Test_User/Scans/x/a.txt", excluded: true),
        .init(kind: .nameContains, value: "Draft", path: "/Users/Test_User/Scans/my DRAFT v2.pdf", excluded: true),
        .init(kind: .nameContains, value: "Draft", path: "/Users/Test_User/Draft/final.pdf", excluded: false)
    ]

    @Test(arguments: customCases)
    func customRuleMatching(_ testCase: CustomCase) {
        let evaluator = Self.evaluator(custom: [Self.rule(testCase.kind, testCase.value)])
        #expect(evaluator.shouldExclude(path: testCase.path) == testCase.excluded)
    }

    @Test func customReasonCarriesTheRule() {
        let rule = Self.rule(.nameContains, "tmp")
        let evaluator = Self.evaluator(custom: [rule])
        #expect(evaluator.reason(forPath: "/Users/Test_User/Scans/a_tmp.pdf") == .custom(rule))
    }

    // MARK: - Watch roots

    @Test func rootInsideBuildFolderDoesNotExcludeItself() {
        let evaluator = Self.evaluator(categories: [.developerFolders], roots: ["/Users/Test_User/build/Scans"])
        #expect(!evaluator.shouldExclude(path: "/Users/Test_User/build/Scans/a.pdf"))
        #expect(evaluator.shouldExclude(path: "/Users/Test_User/build/Scans/node_modules/a.pdf"))
        #expect(!evaluator.shouldPruneDirectory(path: "/Users/Test_User/build/Scans"))
        #expect(evaluator.shouldPruneDirectory(path: "/Users/Test_User/build/Scans/build"))
    }

    @Test func pathOutsideEveryRootJudgesAllParents() {
        let evaluator = Self.evaluator(categories: [.developerFolders], roots: ["/Users/Test_User/Scans"])
        #expect(evaluator.shouldExclude(path: "/Users/Test_User/build/a.pdf"))
        #expect(!evaluator.shouldExclude(path: "/Users/Test_User/docs/a.pdf"))
    }

    @Test func longestMatchingRootWins() {
        let evaluator = Self.evaluator(
            categories: [.developerFolders], roots: ["/Users/Test_User", "/Users/Test_User/build/Scans"])
        #expect(!evaluator.shouldExclude(path: "/Users/Test_User/build/Scans/a.pdf"))
    }

    @Test func rootNameIsComponentBoundarySafe() {
        let evaluator = Self.evaluator(categories: [.developerFolders], roots: ["/Users/Test_User/Scan"])
        #expect(evaluator.shouldExclude(path: "/Users/Test_User/Scans/build/a.pdf"))
    }

    // MARK: - Pruning

    @Test func pruningMatchesTheDirectoryItself() {
        let evaluator = Self.evaluator(
            categories: [.developerFolders],
            custom: [Self.rule(.specificFolder, "/Users/Test_User/Scans/Private"), Self.rule(.folderName, "Drafts")])
        #expect(evaluator.shouldPruneDirectory(path: "/Users/Test_User/Scans/node_modules"))
        #expect(evaluator.shouldPruneDirectory(path: "/Users/Test_User/Scans/a/Drafts"))
        #expect(evaluator.shouldPruneDirectory(path: "/Users/Test_User/Scans/Private"))
        #expect(evaluator.shouldPruneDirectory(path: "/Users/Test_User/Scans/Private/inner"))
        #expect(!evaluator.shouldPruneDirectory(path: "/Users/Test_User/Scans/PrivateX"))
        #expect(!evaluator.shouldPruneDirectory(path: "/Users/Test_User/Scans/docs"))
        #expect(!evaluator.shouldPruneDirectory(path: "/Users/Test_User/Scans"))
    }

    @Test func extensionAndPatternRulesNeverPruneDirectories() {
        let evaluator = Self.evaluator(
            categories: [.archives], custom: [Self.rule(.filenamePattern, "*.old"), Self.rule(.nameContains, "tmp")])
        #expect(!evaluator.shouldPruneDirectory(path: "/Users/Test_User/Scans/stuff.zip"))
        #expect(!evaluator.shouldPruneDirectory(path: "/Users/Test_User/Scans/a.old"))
        #expect(!evaluator.shouldPruneDirectory(path: "/Users/Test_User/Scans/tmp"))
    }

    // MARK: - Junk

    @Test(arguments: [".DS_Store", ".localized", "._photo.jpg", ".ds_store"])
    func systemJunkIsAlwaysSkipped(_ name: String) {
        let evaluator = Self.evaluator()
        #expect(evaluator.reason(forPath: "/Users/Test_User/Scans/\(name)") == .systemJunk)
    }

    @Test func emptyRulesExcludeOrdinaryFiles() {
        let evaluator = Self.evaluator()
        #expect(!evaluator.shouldExclude(path: "/Users/Test_User/Scans/a.pdf"))
        #expect(!evaluator.shouldExclude(path: "/any/path"))
    }

    // MARK: - Folder tags

    @Test func folderComponentExclusion() {
        let evaluator = Self.evaluator(
            categories: [.developerFolders],
            custom: [
                Self.rule(.folderName, "Drafts"), Self.rule(.nameContains, "tmp"),
                Self.rule(.filenamePattern, "old_*"), Self.rule(.filenamePattern, "a/b*"),
                Self.rule(.fileExtension, "bak")
            ])
        #expect(evaluator.excludesFolderComponent("build"))
        #expect(evaluator.excludesFolderComponent("DRAFTS"))
        #expect(evaluator.excludesFolderComponent("my_TMP_stuff"))
        #expect(evaluator.excludesFolderComponent("old_2020"))
        #expect(evaluator.excludesFolderComponent("._x"))
        #expect(!evaluator.excludesFolderComponent("Invoices"))
        #expect(!evaluator.excludesFolderComponent("b"))
        #expect(!evaluator.excludesFolderComponent("stuff.bak"))
        #expect(!evaluator.excludesFolderComponent(""))
    }

    // MARK: - Validation

    @Test func caseInsensitiveEverywhere() {
        let evaluator = Self.evaluator(custom: [
            Self.rule(.fileExtension, "PDF"), Self.rule(.folderName, "ARCHIVE"), Self.rule(.nameContains, "SECRET")
        ])
        #expect(evaluator.shouldExclude(path: "/Users/Test_User/Scans/a.pdf"))
        #expect(evaluator.shouldExclude(path: "/Users/Test_User/Scans/archive/a.txt"))
        #expect(evaluator.shouldExclude(path: "/Users/Test_User/Scans/top-secret.txt"))
    }

    static let invalidPatterns: [(String, String)] = [
        (String(repeating: "a*", count: 600), "too long"),
        ("test*.txt\0invalid", "null byte"),
        ("test\u{1}*.txt", "control character"),
        ("test\\\\\\\\\\\\file.txt", "excessive backslashes"),
        ("*[[[[[[test]*", "malformed brackets")
    ]

    @Test(arguments: invalidPatterns)
    func invalidPatternsAreRejectedAndNeverMatch(_ pattern: String, _ label: String) {
        #expect(ExclusionEvaluator.validationError(forPattern: pattern) != nil, "\(label)")
        let evaluator = Self.evaluator(custom: [Self.rule(.filenamePattern, pattern)])
        #expect(!evaluator.shouldExclude(path: "/Users/Test_User/Scans/test_anything_file.txt"))
        #expect(!evaluator.shouldExclude(path: "/Users/Test_User/Scans/anyfile.txt"))
    }

    @Test func longRunOfWildcardsIsRejectedByValidation() {
        #expect(ExclusionEvaluator.validationError(forPattern: "test***********file.txt") != nil)
    }

    @Test(arguments: ["*.pdf", "foo[12]bar", "test_*.log", "dir/**/*.txt", "IMG_????.jpg"])
    func validPatternsPassValidation(_ pattern: String) {
        #expect(ExclusionEvaluator.validationError(forPattern: pattern) == nil)
    }

    @Test func nestedGlobPatternStillMatchesBelowRoot() {
        let evaluator = Self.evaluator(custom: [Self.rule(.filenamePattern, "dir/**/*.txt")])
        #expect(evaluator.shouldExclude(path: "/Users/Test_User/Scans/dir/sub/file.txt"))
    }

    @Test func doubleStarSpansFoldersAtAnyDepth() {
        let evaluator = Self.evaluator(custom: [Self.rule(.filenamePattern, "**old/drafts**")])
        #expect(evaluator.shouldExclude(path: "/Users/Test_User/Scans/a/b/old/drafts/c/file.txt"))
        #expect(evaluator.shouldExclude(path: "/Users/Test_User/Scans/old/drafts/file.txt"))
        #expect(!evaluator.shouldExclude(path: "/Users/Test_User/Scans/old/file.txt"))
    }

    @Test func emptyAndWhitespaceValuesAreIgnored() {
        let evaluator = Self.evaluator(custom: [
            Self.rule(.nameContains, "  "), Self.rule(.fileExtension, "."), Self.rule(.folderName, "/"),
            Self.rule(.specificFolder, "relative/path"), Self.rule(.filenamePattern, "")
        ])
        #expect(!evaluator.shouldExclude(path: "/Users/Test_User/Scans/a.pdf"))
    }

    // MARK: - The reported bugs

    @Test func developerWordsExcludeFoldersNotLookalikeFilenames() {
        let evaluator = Self.evaluator(categories: [.developerFolders])
        #expect(evaluator.shouldExclude(path: "/Users/Test_User/Scans/node_modules/x.pdf"))
        #expect(!evaluator.shouldExclude(path: "/Users/Test_User/Scans/Target receipt.pdf"))
    }
}
