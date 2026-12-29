// SPDX-License-Identifier: GPL-3.0-only
@testable import PaperlessSyncCore
import XCTest

final class SyncRoutingGlobTests: XCTestCase {
    private func decide(pattern: String, fileName: String) -> SyncRoutingDecision {
        SyncRouting.decide(
            filePath: "/watch/" + fileName,
            watchPaths: ["/watch"],
            exclusions: ExclusionEvaluator(rules: ExclusionRules(), watchRoots: ["/watch"]),
            applyFolderTags: false,
            rootCorrespondentMappings: [:],
            folderTagRules: [:],
            filenameTagRules: [pattern: "tag"],
            filenameCorrespondentRules: [pattern: "sender"],
            documentTypeRules: [pattern: "type"]
        )
    }

    private let matched = SyncRoutingDecision(tags: ["tag"], correspondent: "sender", documentType: "type")
    private let unmatched = SyncRoutingDecision(tags: [], correspondent: nil, documentType: nil)

    func testGlobMatchesAcrossUnicodeNormalizationForms() {
        let composed = "Caf\u{00E9}"
        let decomposed = "Cafe\u{0301}"
        XCTAssertEqual(decide(pattern: composed + "*", fileName: decomposed + "-invoice.pdf"), matched)
        // A different word: the compiled-pattern cache compares keys canonically, so reusing "Café*" would skip compiling.
        XCTAssertEqual(decide(pattern: "Jalapen\u{0303}o*", fileName: "Jalape\u{00F1}o-invoice.pdf"), matched)
    }

    func testUnaccentedLetterBeforeWildcardDoesNotMatchAccentedName() {
        for fileName in ["Caf\u{00E9}-invoice.pdf", "Cafe\u{0301}-invoice.pdf"] {
            XCTAssertEqual(decide(pattern: "Cafe*", fileName: fileName), unmatched)
            XCTAssertEqual(decide(pattern: "Caf*", fileName: fileName), matched)
        }
    }

    func testGlobIgnoresCaseOfAccentedLetters() {
        XCTAssertEqual(decide(pattern: "CAF\u{00C9}*", fileName: "caf\u{00E9}-invoice.pdf"), matched)
    }

    func testGlobWithLongStarRunStillMatches() {
        XCTAssertEqual(decide(pattern: String(repeating: "*", count: 40) + "invoice*", fileName: "a-invoice.pdf"), matched)
    }

    func testReusedPatternIsEvaluatedAgainstEachFileName() {
        for pattern in ["inv*", "voice"] {
            XCTAssertEqual(decide(pattern: pattern, fileName: "invoice.pdf"), matched)
            XCTAssertEqual(decide(pattern: pattern, fileName: "letter.pdf"), unmatched)
            XCTAssertEqual(decide(pattern: pattern, fileName: "INVOICE-2.pdf"), matched)
        }
    }

    func testUnsafeGlobNeverMatches() {
        let tooManyStars = String(repeating: "a*", count: 65)
        XCTAssertEqual(decide(pattern: tooManyStars, fileName: String(repeating: "a", count: 70)), unmatched)
        let tooLong = String(repeating: "?", count: 1025) + "*"
        XCTAssertEqual(decide(pattern: tooLong, fileName: String(repeating: "a", count: 1030)), unmatched)
    }
}
