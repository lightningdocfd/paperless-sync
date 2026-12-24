// SPDX-License-Identifier: GPL-3.0-only
import Testing

@testable import PaperlessSyncCore

struct NotificationModeTests {
    @Test(arguments: [
        ("success", NotificationMode.success),
        ("failure", .failure),
        ("both", .both)
    ])
    func rawValueRoundTrips(raw: String, expected: NotificationMode) {
        #expect(NotificationMode(rawValue: raw) == expected)
    }

    @Test func invalidRawValueIsNil() {
        #expect(NotificationMode(rawValue: "invalid") == nil)
    }

    @Test(arguments: [
        (NotificationMode.success, "Success Only"),
        (.failure, "Failure Only"),
        (.both, "Both")
    ])
    func labels(mode: NotificationMode, label: String) {
        #expect(mode.label == label)
    }

    @Test func allCasesCoversEveryMode() {
        #expect(Set(NotificationMode.allCases) == [.success, .failure, .both])
    }
}
