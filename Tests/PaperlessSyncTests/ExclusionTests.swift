// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing

@testable import PaperlessSyncCore

struct ExclusionTests {
    @Test("fnmatch matches case-insensitively", arguments: [
        ("*.tmp", "scratch.tmp"),
        ("*.tmp", "SCRATCH.TMP"),
        ("~$*", "~$tempfile.docx"),
        (".DS_Store", ".DS_Store")
    ])
    func fnmatchMatches(pattern: String, name: String) {
        #expect(fnmatch(pattern, name, FNM_CASEFOLD) == 0)
    }

    @Test("fnmatch rejects non-matching names", arguments: [
        ("*.tmp", "scratch.pdf"),
        ("~$*", "tempfile.docx")
    ])
    func fnmatchRejects(pattern: String, name: String) {
        #expect(fnmatch(pattern, name, FNM_CASEFOLD) != 0)
    }
}
