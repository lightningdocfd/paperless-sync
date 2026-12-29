// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing
import UniformTypeIdentifiers

@testable import PaperlessSyncCore
import PaperlessSyncShared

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
                      ("a.heic", "image/heic"), ("a.text", "text/plain"), ("a.bmp", "image/bmp"), ("A.PDF", "application/pdf")])
    func newAndUppercaseExtensionsMapToTheTypePaperlessReads(name: String, mime: String) {
        #expect(UploadTypeDetector.verdict(for: URL(fileURLWithPath: "/nonexistent/\(name)")) == .supported(mimeType: mime))
    }

    @Test(arguments: ["zip", "mp4", "eml", "json", "js", "epub", "pages"])
    func typesPaperlessSyncCannotSendAreRefused(_ ext: String) {
        #expect(UploadTypeDetector.verdict(for: URL(fileURLWithPath: "/nonexistent/a.\(ext)")) == .unsupported)
    }

    /// macOS maps each of these to a type on the allowlist, but no switch lists them.
    @Test(arguments: ["dot", "xlt", "xlw", "pot", "pps", "jpe"])
    func anExtensionAliasAloneDoesNotAdmitAFile(_ ext: String) {
        #expect(UTType(filenameExtension: ext)?.preferredMIMEType.map(UploadType.allowedMIMETypes.contains) == true)
        // Text, and the OLE2 signature of a legacy Office file, which the detector does not identify.
        for header in [Array("digraph g {}".utf8), [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]] {
            #expect(UploadTypeDetector.verdict(header: header, pathExtension: ext) == .unsupported)
        }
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
                      ("a.pdf", false), ("b.zip", false), ("a.text", false)])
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

    @Test(arguments: [
        ("GIF89a......", UploadTypeDetector.Verdict.supported(mimeType: "image/gif")),
        ("II*\0........", .supported(mimeType: "image/tiff")),
        ("RIFF....WEBP", .supported(mimeType: "image/webp")),
        ("RIFF....WAVE", .unsupported),
        ("\0\0\0\u{18}ftypheic", .supported(mimeType: "image/heic")),
        ("\0\0\0\u{18}ftypisom", .unsupported),
        ("BM....\0\0\0\0..", .supported(mimeType: "image/bmp")),
        ("BMW service ", .unsupported),
        ("{\\rtf1\\ansi..", .supported(mimeType: "application/rtf"))
    ])
    func contentsDecideTheTypeOfAFileWithNoExtension(header: String, verdict: UploadTypeDetector.Verdict) {
        #expect(UploadTypeDetector.verdict(header: Array(header.utf8), pathExtension: "") == verdict)
    }

    @Test(arguments: [("", true), ("tiff", true), ("svs", true), ("nef", false), ("dng", false)])
    func aTIFFCountsUnlessTheNameIsACameraRawFormat(ext: String, supported: Bool) {
        let verdict = UploadTypeDetector.verdict(header: Array("II*\0........".utf8), pathExtension: ext)
        #expect(verdict == (supported ? .supported(mimeType: "image/tiff") : .unsupported))
    }

    @Test func aPipeOrALinkIsNeverOpened() throws {
        let target = try Self.makeFile("Scan", Array("%PDF-1.7".utf8))
        let folder = target.deletingLastPathComponent()
        let pipe = folder.appendingPathComponent("pipe").path
        #expect(mkfifo(pipe, 0o600) == 0)
        // With both ends open here, a probe that opens the pipe fails the test instead of hanging it.
        let descriptor = open(pipe, O_RDWR | O_NONBLOCK)
        defer { close(descriptor) }
        #expect(write(descriptor, "%PDF-1.7", 8) == 8)
        #expect(FileTypeProbe.probe(path: pipe) == .unreadable)
        let link = folder.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        #expect(FileTypeProbe.probe(path: link.path) == .unreadable)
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
        let draft = ExclusionDraft(ExclusionRules(categories: [.developerFolders, .pdf, .text, .email], customRules: [rule]))
        preset.apply(to: draft)
        #expect(UploadPreset.matching(draft.exclusionRules) == preset)
        #expect(draft.exclusionRules.categories.isSuperset(of: [.developerFolders, .email]))
        #expect(draft.exclusionRules.customRules == [rule])
    }

    @Test func pdfOnlySkipsEverythingElse() {
        let evaluator = Self.evaluator(skipping: UploadPreset.pdfOnly.skipped)
        #expect(!evaluator.shouldExclude(path: "\(Self.root)/a.pdf"))
        for name in ["a.docx", "a.md", "a.heic", "a.js", "README"] {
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
        #expect(ExclusionRules(categories: rules.categories.subtracting([.otherTypes])).skipsEveryFileType)
        #expect(!ExclusionRules.defaultRules.skipsEveryFileType)
        for name in ["a.pdf", "a.xyz", "README"] {
            #expect(ExclusionEvaluator(rules: rules, watchRoots: [Self.root]).shouldExclude(path: "\(Self.root)/\(name)"))
        }
    }

    @Test(arguments: UploadType.all.filter { $0.mimeType != nil }.flatMap(\.extensions))
    func diagnosticsHideTheNameOfEveryUploadedType(_ ext: String) {
        #expect(!DiagnosticsRedactor().text("Skipped divorce-papers.\(ext) today").contains("divorce"))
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
}
