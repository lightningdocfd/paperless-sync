// SPDX-License-Identifier: GPL-3.0-only

/// A one-step choice in the What to Upload pane. It sets the file-type switches and leaves every other rule alone.
enum UploadPreset: String, CaseIterable, Identifiable, Sendable {
    case allSupported
    case everythingButImages
    case pdfOnly

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .allSupported: return "All Supported Types"
        case .everythingButImages: return "Everything but Images"
        case .pdfOnly: return "PDF Only"
        }
    }

    /// The file types this preset switches off.
    var skipped: Set<ExclusionCategory> {
        let supported = Set(ExclusionCategory.inGroup(.upload))
        switch self {
        case .allSupported: return ExclusionRules.notSupportedYet
        case .everythingButImages: return ExclusionRules.notSupportedYet.union([.images])
        case .pdfOnly: return ExclusionRules.notSupportedYet.union(supported.subtracting([.pdf]))
        }
    }

    /// The preset `rules` match exactly; nil for any other mix of switches.
    static func matching(_ rules: ExclusionRules) -> UploadPreset? {
        let skipped = rules.categories.filter { $0.group != .alwaysSkip }
        return allCases.first { $0.skipped == skipped }
    }

    @MainActor func apply(to editor: any ExclusionRulesEditing) {
        for category in ExclusionCategory.allCases where category.group != .alwaysSkip {
            editor.setCategory(category, enabled: skipped.contains(category))
        }
    }
}
