// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing

@testable import PaperlessSyncCore

struct UploadTypeTests {
    private static let root = "/Users/Test_User/Scans"

    private static func evaluator(
        skipping categories: Set<ExclusionCategory>, custom: [CustomExclusionRule] = []
    ) -> ExclusionEvaluator {
        ExclusionEvaluator(rules: ExclusionRules(categories: categories, customRules: custom), watchRoots: [root])
    }

    private static func makeFile(_ name: String, _ bytes: [UInt8]) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("upload-type-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent(name)
        try Data(bytes).write(to: file)
        return file
    }

    // MARK: - Catalog

    @Test func noExtensionIsDeclaredTwice() {
        let extensions = UploadType.all.flatMap(\.extensions)
        #expect(Set(extensions).count == extensions.count)
        #expect(extensions.allSatisfy { $0 == $0.lowercased() && !$0.contains(".") })
    }

    @Test(arguments: UploadType.all.filter { $0.mimeType != nil }.flatMap(\.extensions))
    func everySupportedExtensionIsUploadedAsItsOwnCategory(_ ext: String) {
        let verdict = UploadTypeDetector.verdict(for: URL(fileURLWithPath: "/nonexistent/a.\(ext)"))
        guard case .supported(let mime) = verdict else {
            Issue.record("\(ext) is refused")
            return
        }
        #expect(UploadType.category(forMIMEType: mime) == UploadType.category(forFilename: "a.\(ext)"))
    }

    @Test(arguments: [("a.md", "text/plain"), ("a.markdown", "text/plain"), ("a.csv", "text/csv"),
                      ("a.heic", "image/heic"), ("a.bmp", "image/bmp"), ("A.PDF", "application/pdf")])
    func newAndUppercaseExtensionsMapToTheTypePaperlessReads(name: String, mime: String) {
        #expect(UploadTypeDetector.verdict(for: URL(fileURLWithPath: "/nonexistent/\(name)")) == .supported(mimeType: mime))
    }

    @Test(arguments: ["zip", "mp4", "eml", "json", "js", "epub", "pages"])
    func typesPaperlessSyncCannotSendAreRefused(_ ext: String) {
        #expect(UploadTypeDetector.verdict(for: URL(fileURLWithPath: "/nonexistent/a.\(ext)")) == .unsupported)
    }

    @Test(arguments: ["md", "csv"])
    func aScriptNamedAsTextIsStillBlocked(_ ext: String) throws {
        let file = try Self.makeFile("a.\(ext)", Array("#!/bin/sh\n".utf8))
        #expect(UploadTypeDetector.verdict(for: file) == .executable(label: "Script"))
    }

    // MARK: - Switches

    @Test(arguments: ExclusionCategory.inGroup(.upload).filter { $0 != .otherTypes })
    func aTypeSwitchSkipsExactlyItsOwnExtensions(_ category: ExclusionCategory) {
        let evaluator = Self.evaluator(skipping: [category])
        for type in UploadType.all {
            for ext in type.extensions {
                let excluded = evaluator.shouldExclude(path: "\(Self.root)/a.\(ext.uppercased())")
                #expect(excluded == (type.category == category), "\(ext)")
            }
        }
    }

    @Test(arguments: [("a.js", true), ("README", true), ("a.pdf.part", true), ("v1.2", true),
                      ("a.pdf", false), ("b.zip", false)])
    func otherTypesSkipsOnlyNamesWithNoKnownExtension(name: String, excluded: Bool) {
        #expect(Self.evaluator(skipping: [.otherTypes]).shouldExclude(path: "\(Self.root)/\(name)") == excluded)
    }

    @Test func typeSwitchesNeverHideAFolder() {
        let everything = Self.evaluator(skipping: Set(ExclusionCategory.allCases))
        for name in ["Invoices", "Taxes.pdf", "v1.2"] {
            #expect(!everything.shouldExcludeDirectory(path: "\(Self.root)/\(name)"))
            #expect(!everything.shouldPruneDirectory(path: "\(Self.root)/\(name)"))
        }
        #expect(everything.shouldExcludeDirectory(path: "\(Self.root)/node_modules/x"))
    }

    @Test func aCustomRuleStillNarrowsATypeThatIsOn() {
        let rule = CustomExclusionRule(kind: .fileExtension, value: "gif")
        #expect(Self.evaluator(skipping: [], custom: [rule]).reason(forPath: "\(Self.root)/a.gif") == .custom(rule))
    }

    // MARK: - Contents

    @Test func aPDFWithoutAnExtensionFollowsThePDFSwitch() throws {
        let file = try Self.makeFile("Scan 14", Array("%PDF-1.7 x".utf8))
        #expect(Self.evaluator(skipping: []).reason(forLocalFile: file.path) == nil)
        #expect(Self.evaluator(skipping: [.pdf]).reason(forLocalFile: file.path) == .category(.pdf))
        #expect(Self.evaluator(skipping: [.otherTypes]).reason(forLocalFile: file.path) == .category(.otherTypes))
    }

    @Test(arguments: [("app.js", "let a = 1"), ("tool", "#!/bin/sh"), ("a.zip", "PK"), ("note.eml", "From: a")])
    func unsupportedContentsAreNamedAsSuch(name: String, contents: String) throws {
        let file = try Self.makeFile(name, Array(contents.utf8))
        #expect(Self.evaluator(skipping: []).reason(forLocalFile: file.path) == .unsupportedType)
    }

    @Test func aMissingEmptyOrFolderPathIsLeftToTheLaterSteps() throws {
        let empty = try Self.makeFile("empty", [])
        let paths = [empty.path, empty.deletingLastPathComponent().path, "/nonexistent/thing"]
        for path in paths { #expect(FileTypeProbe.probe(path: path) == .unreadable) }
    }

    // MARK: - Presets

    @MainActor @Test(arguments: UploadPreset.allCases)
    func aPresetRoundTripsAndLeavesOtherRulesAlone(_ preset: UploadPreset) {
        let rule = CustomExclusionRule(kind: .folderName, value: "old")
        let draft = ExclusionDraft(ExclusionRules(categories: [.developerFolders, .pdf, .text], customRules: [rule]))
        preset.apply(to: draft)
        #expect(UploadPreset.matching(draft.exclusionRules) == preset)
        #expect(draft.exclusionRules.categories.contains(.developerFolders))
        #expect(draft.exclusionRules.customRules == [rule])
    }

    @Test func pdfOnlySkipsEverythingElse() {
        let evaluator = Self.evaluator(skipping: UploadPreset.pdfOnly.skipped)
        #expect(!evaluator.shouldExclude(path: "\(Self.root)/a.pdf"))
        for name in ["a.docx", "a.md", "a.heic", "a.js", "a.zip", "README"] {
            #expect(evaluator.shouldExclude(path: "\(Self.root)/\(name)"), "\(name)")
        }
    }

    @Test func aMixedChoiceMatchesNoPreset() {
        #expect(UploadPreset.matching(ExclusionRules(categories: [.pdf])) == nil)
        #expect(UploadPreset.matching(.defaultRules) == .allSupported)
    }

    @Test func switchingEveryTypeOffUploadsNothing() {
        let rules = ExclusionRules(categories: Set(ExclusionCategory.inGroup(.upload)))
        #expect(rules.skipsEveryFileType)
        #expect(!ExclusionRules.defaultRules.skipsEveryFileType)
        for name in ["a.pdf", "a.xyz", "README"] {
            #expect(ExclusionEvaluator(rules: rules, watchRoots: [Self.root]).shouldExclude(path: "\(Self.root)/\(name)"))
        }
    }

    // MARK: - Stored rules

    @Test func rulesFromAnOlderVersionKeepTheirMeaning() throws {
        let json = #"{"categories":["images","systemFiles"],"customRules":[]}"#
        let rules = try JSONDecoder().decode(ExclusionRules.self, from: Data(json.utf8))
        #expect(rules.categories == [.images, .systemFiles, .archives, .audioVideo, .email])
    }

    @Test func aTypeSwitchedOnBeforeItIsSupportedStaysOn() throws {
        let chosen = ExclusionRules(categories: [.images])
        let decoded = try JSONDecoder().decode(ExclusionRules.self, from: JSONEncoder().encode(chosen))
        #expect(decoded == chosen)
        #expect(!decoded.categories.contains(.archives))
    }

    @Test func aTypeSwitchRestartsTheMonitor() {
        #expect(ExclusionRules(categories: [.pdf]).matchingKey != ExclusionRules().matchingKey)
    }

    // MARK: - Preview

    @Test func previewSeparatesUploadedQueuedAndUnsupportedFiles() {
        let names = ["done.jpg", "queued.jpg", "loose.jpg", "app.js", "scan", "new.docx", "keep.pdf"]
        let path = { (name: String) in "\(Self.root)/\(name)" }
        let facts = ExclusionScanFacts(
            probes: [path("app.js"): .unsupported, path("scan"): .type(.pdf)],
            uploaded: [path("done.jpg")], queued: [path("queued.jpg")])
        let result = ExclusionTester.compare(
            current: ExclusionRules(categories: [.wordProcessing]), proposed: ExclusionRules(categories: [.images]),
            files: names.map(path), roots: [Self.root], facts: facts)
        #expect(result.uploadedCount == 1)
        #expect(result.newlyExcluded.map(\.path) == [path("queued.jpg"), path("loose.jpg")])
        #expect(result.newlyExcludedInQueue == 1)
        #expect(result.newlyIncluded.map(\.path) == [path("new.docx")])
        #expect(result.stillExcluded == [.init(path: path("app.js"), reason: .unsupportedType)])
        #expect(result.includedCount == 3)
    }

    @Test func reasonsAreCountedMostCommonFirst() {
        let entries: [ExclusionVerdictEntry] = [
            .init(path: "a", reason: .unsupportedType), .init(path: "b", reason: .category(.images)),
            .init(path: "c", reason: .category(.images))
        ]
        let counts = ExclusionComparison.reasonCounts(entries)
        #expect(counts.map { $0.reason } == ["Images turned off", "Unsupported file type"])
        #expect(counts.map { $0.count } == [2, 1])
    }

    @Test func gatheredFactsComeFromTheFilesAndTheQueue() throws {
        let file = try Self.makeFile("Scan 15", Array("%PDF-1.7".utf8))
        let db = DatabaseManager(path: ":memory:")
        try db.open()
        defer { db.close() }
        let repo = CompositeSyncRepository(dbManager: db)
        _ = try repo.addFile(file.path, fileSize: 8, initialStatus: .pending, skippedReason: nil)
        let facts = ExclusionScanFacts.gather(files: [file.path], repository: repo)
        #expect(facts.probe(file.path) == .type(.pdf))
        #expect(facts.queued == [file.path])
        #expect(facts.uploaded.isEmpty)
    }
}
