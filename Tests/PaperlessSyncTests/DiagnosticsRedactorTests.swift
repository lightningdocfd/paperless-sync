// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing

@testable import PaperlessSyncCore
@testable import PaperlessSyncShared

struct DiagnosticsRedactorTests {
    private let redactor = DiagnosticsRedactor()

    @Test func filePathKeepsOnlyTheExtension() {
        let shown = redactor.filePath("/Users/Test_User/Documents/Tax Return 2025.pdf")
        #expect(shown.hasPrefix("file-") && shown.hasSuffix(".pdf"))
        #expect(!shown.contains("Tax") && !shown.contains("someone"))
        #expect(shown == redactor.filePath("/Users/Test_User/Documents/Tax Return 2025.pdf"), "Deterministic")
        #expect(shown != redactor.filePath("/Users/Test_User/Documents/Tax Return 2024.pdf"))
    }

    @Test func folderPathBecomesAHash() {
        let shown = redactor.folderPath("/Users/Test_User/Scans")
        #expect(shown.hasPrefix("folder-") && !shown.contains("Scans") && !shown.contains("someone"))
    }

    @Test func serverURLKeepsSchemeHostHashAndPortFlagOnly() {
        let shown = redactor.serverURL("https://admin:pw@paperless.home.example:8443/sub")
        #expect(shown.hasPrefix("https://host-") && shown.hasSuffix("(custom port: yes)"))
        for leak in ["paperless", "home.example", "8443", "/sub", "admin", "pw@"] { #expect(!shown.contains(leak)) }
        #expect(redactor.serverURL("https://paperless.home.example/x").hasSuffix("(custom port: no)"))
        #expect(redactor.serverURL("https://a.example") != redactor.serverURL("https://b.example"))
        #expect(redactor.serverURL("") == "")
    }

    @Test(arguments: [
        ("Upload of /Users/Test_User/Docs/Tax Return 2025.pdf failed: HTTP 500", ["someone", "Tax Return", "Docs"]),
        ("POST https://paperless.home.example:8443/sub/api/x returned 502", ["paperless", "8443", "/sub"]),
        ("Cannot reach paperless.home.example:8443/sub (timed out)", ["paperless", "8443", "/sub"]),
        ("Moved ~/Documents/Private Stuff/a.pdf to /Volumes/NAS/Archive Box/a.pdf", ["Private", "NAS", "Archive"]),
        ("saw .../Tax Return 2025.pdf: timeout", ["Tax", "Return"]),
        ("open file:///Users/Test_User/Secret/x.pdf failed", ["someone", "Secret"]),
        ("no read access to /Users/Test_User/Inbox (check Full Disk Access)", ["someone", "Inbox"])
    ] as [(String, [String])])
    func textRemovesPathsFilenamesAndHosts(_ input: String, _ leaks: [String]) {
        let out = redactor.text(input)
        for leak in leaks { #expect(!out.contains(leak), "\(leak) leaked: \(out)") }
    }

    @Test func textKeepsStatusCodesAndProse() {
        let out = redactor.text("Rejected with HTTP 400/413 after 3 retries; and/or 2026/12/11")
        #expect(out == "Rejected with HTTP 400/413 after 3 retries; and/or 2026/12/11")
    }

    @Test func textMasksAConfiguredHostEvenWithoutAScheme() {
        let known = DiagnosticsRedactor(knownHosts: ["paperless.home.example"])
        let out = known.text("DNS lookup failed for Paperless.Home.Example")
        #expect(!out.lowercased().contains("paperless"))
        #expect(out.hasPrefix("DNS lookup failed for host-"))
    }

    @Test func samePathGivesSameTokenInTextAndFields() {
        let out = redactor.text("failed /tmp/a b/report.pdf: boom")
        #expect(out.contains(redactor.filePath("/tmp/a b/report.pdf")))
        #expect(out.hasSuffix(": boom"))
    }

    @Test(arguments: [
        ("moved /Users/Test_User/St.Mary's School/x.pdf now", ["Mary", "School"]),
        ("moved /Users/Test_User/v1.final notes/a.pdf now", ["final", "notes"]),
        ("moved /Users/Test_User/St.Mary's Notes/ward round.docx: boom", ["Mary", "Notes", "ward", "round"])
    ] as [(String, [String])])
    func dottedFolderComponentsDoNotEndThePathEarly(_ input: String, _ leaks: [String]) {
        let out = redactor.text(input)
        for leak in leaks { #expect(!out.contains(leak), "\(leak) leaked: \(out)") }
    }

    @Test(arguments: [
        ("Post-upload action failed: \u{201C}Tax Return 2025.pdf\u{201D} couldn\u{2019}t be moved", ["Tax", "Return"]),
        ("could not move 'Tax Return 2025.pdf' to \"Archive Box\"", ["Tax", "Return", "Archive", "Box"]),
        ("Not consuming scan2025.pdf: boom", ["scan2025"])
    ] as [(String, [String])])
    func quotedStringsAndBareFilenamesAreRedacted(_ input: String, _ leaks: [String]) {
        let out = redactor.text(input)
        for leak in leaks { #expect(!out.contains(leak), "\(leak) leaked: \(out)") }
    }
}
