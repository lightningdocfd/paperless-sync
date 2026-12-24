@testable import PaperlessSyncCore
// SPDX-License-Identifier: GPL-3.0-only
import Testing

struct SyncRoutingCollisionNameTests {
    @Test func appendsExtensionWhenPresent() {
        #expect(SyncRouting.collisionFileName(baseName: "scan", ext: "pdf", suffix: "ab12cd34") == "scan-ab12cd34.pdf")
    }

    @Test func omitsTrailingDotForExtensionlessFile() {
        #expect(SyncRouting.collisionFileName(baseName: "README", ext: "", suffix: "ab12cd34") == "README-ab12cd34")
    }
}
