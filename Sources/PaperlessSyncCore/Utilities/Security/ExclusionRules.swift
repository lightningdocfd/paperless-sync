// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// A built-in group of files the user skips or uploads with one switch. Being in `ExclusionRules.categories`
/// always means "skip", so a type's Upload switch is on while its category is absent.
enum ExclusionCategory: String, CaseIterable, Codable, Sendable, Identifiable {
    case pdf
    case images
    case wordProcessing
    case spreadsheets
    case presentations
    case text
    case otherTypes
    case archives
    case audioVideo
    case email
    case temporaryFiles
    case systemFiles
    case developerFolders

    /// The section of the What to Upload pane a category is listed in.
    enum Group: Sendable { case upload, notSupportedYet, alwaysSkip }

    var id: String { rawValue }

    var group: Group {
        switch self {
        case .pdf, .images, .wordProcessing, .spreadsheets, .presentations, .text, .otherTypes: return .upload
        case .archives, .audioVideo, .email: return .notSupportedYet
        case .temporaryFiles, .systemFiles, .developerFolders: return .alwaysSkip
        }
    }

    static func inGroup(_ group: Group) -> [ExclusionCategory] { allCases.filter { $0.group == group } }

    var displayName: String {
        switch self {
        case .pdf: return "PDF"
        case .images: return "Images"
        case .wordProcessing: return "Word Processing"
        case .spreadsheets: return "Spreadsheets"
        case .presentations: return "Presentations"
        case .text: return "Text & Markdown"
        case .otherTypes: return "Other Types"
        case .archives: return "Archives"
        case .audioVideo: return "Audio & Video"
        case .email: return "Email"
        case .temporaryFiles: return "Temporary Files"
        case .systemFiles: return "System Files"
        case .developerFolders: return "Developer Folders"
        }
    }

    var icon: String {
        switch self {
        case .pdf: return "doc.richtext"
        case .images: return "photo"
        case .wordProcessing: return "doc.text"
        case .spreadsheets: return "tablecells"
        case .presentations: return "play.rectangle"
        case .text: return "text.alignleft"
        case .otherTypes: return "questionmark.folder"
        case .archives: return "archivebox"
        case .audioVideo: return "film"
        case .email: return "envelope"
        case .temporaryFiles: return "clock"
        case .systemFiles: return "gear"
        case .developerFolders: return "hammer"
        }
    }

    /// Lowercase extensions without the dot; matched as a filename suffix, so "tar.gz" works.
    var extensions: [String] {
        self == .temporaryFiles ? ["tmp", "temp"] : UploadType.extensions(of: self)
    }

    /// Folder names matched as whole path components below the watch root, case-insensitively.
    var folderNames: [String] {
        switch self {
        case .systemFiles: return [".Spotlight-V100", ".Trashes"]
        case .developerFolders:
            return [".git", ".svn", ".hg", "node_modules", "venv", "__pycache__",
                    ".idea", ".vscode", "build", "dist", "target"]
        default: return []
        }
    }

    /// fnmatch patterns matched against the filename only, case-insensitively.
    var filenamePatterns: [String] {
        switch self {
        case .temporaryFiles: return ["~$*", ".~lock.*"]
        case .systemFiles: return [".DS_Store", "Thumbs.db", "desktop.ini", "._*"]
        default: return []
        }
    }

    /// The patterns the old preset menu appended one by one; migration folds a full set back into this category.
    var legacyPresetPatterns: [String] {
        switch self {
        case .archives: return ["*.zip", "*.tar", "*.gz", "*.rar", "*.7z", "*.bz2"]
        case .temporaryFiles: return [".tmp", ".temp", "~$*", ".~lock.*"]
        case .systemFiles: return [".DS_Store", "Thumbs.db", "desktop.ini", "._*", ".Spotlight-V100", ".Trashes"]
        case .developerFolders:
            return [".git", ".svn", ".hg", "node_modules", "venv", "__pycache__",
                    ".idea", ".vscode", "build", "dist", "target"]
        case .images: return [".jpg", ".jpeg", ".png", ".gif", ".bmp", ".tiff", ".svg", ".webp", ".heic"]
        case .audioVideo:
            return [".mp3", ".wav", ".aac", ".flac", ".mp4", ".mov", ".avi", ".mkv", ".wmv", ".m4a", ".m4v"]
        default: return []
        }
    }

    /// Human-readable contents for the info popover.
    var summary: String {
        var parts: [String] = []
        if !extensions.isEmpty { parts.append("Extensions: " + extensions.joined(separator: ", ")) }
        if !folderNames.isEmpty { parts.append("Folders named: " + folderNames.joined(separator: ", ")) }
        if !filenamePatterns.isEmpty {
            parts.append("Files named: " + filenamePatterns.joined(separator: ", "))
        }
        if let note { parts.append(note) }
        return parts.joined(separator: "\n")
    }
}

extension ExclusionCategory {
    /// What the popover adds to the list of extensions.
    private var note: String? {
        switch self {
        case .wordProcessing, .presentations: return "Your Paperless-ngx server needs the Tika add-on to read these."
        case .spreadsheets: return "Your Paperless-ngx server needs the Tika add-on to read all of these except csv."
        case .text: return "The server may refuse a Markdown file that contains some kinds of code or HTML."
        case .otherTypes:
            return "Files with a missing or unusual extension whose contents turn out to be a type that is on, "
                + "such as a PDF saved without .pdf. Anything else is skipped."
        default: return nil
        }
    }
}

/// How a custom rule's `value` is interpreted.
enum CustomExclusionKind: String, CaseIterable, Codable, Sendable {
    /// Value is an extension without the dot ("bak", "tar.gz"); matches a filename suffix.
    case fileExtension
    /// Value is one folder name; matches any whole path component below the watch root.
    case folderName
    /// Value is an absolute folder path; matches everything inside it.
    case specificFolder
    /// Value is an fnmatch pattern; matched against the filename, or against the
    /// root-relative path when the value contains "/".
    case filenamePattern
    /// Value is literal text; matches when the filename contains it. Kept for migrated rules.
    case nameContains

    var displayName: String {
        switch self {
        case .fileExtension: return "Extension"
        case .folderName: return "Folder name"
        case .specificFolder: return "Specific folder"
        case .filenamePattern: return "Filename pattern"
        case .nameContains: return "Name contains"
        }
    }
}

struct CustomExclusionRule: Codable, Hashable, Sendable, Identifiable {
    var id: UUID
    var kind: CustomExclusionKind
    var value: String
    /// Set by migration when the old pattern's meaning was ambiguous; cleared when the user confirms it.
    var needsReview: Bool

    init(id: UUID = UUID(), kind: CustomExclusionKind, value: String, needsReview: Bool = false) {
        self.id = id
        self.kind = kind
        self.value = value
        self.needsReview = needsReview
    }

    private enum CodingKeys: String, CodingKey { case id, kind, value, needsReview }

    /// Only `kind` and `value` are required; a missing id or review flag gets a default.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        kind = try container.decode(CustomExclusionKind.self, forKey: .kind)
        value = try container.decode(String.self, forKey: .value)
        needsReview = try container.decodeIfPresent(Bool.self, forKey: .needsReview) ?? false
    }
}

/// The user's complete exclusion configuration, persisted as JSON under `SyncSettings.Keys.exclusionRules`.
struct ExclusionRules: Codable, Equatable, Sendable {
    var categories: Set<ExclusionCategory>
    var customRules: [CustomExclusionRule]

    init(categories: Set<ExclusionCategory> = [], customRules: [CustomExclusionRule] = []) {
        self.categories = categories
        self.customRules = customRules
    }

    /// Types the app cannot upload yet start switched off, so support added later never starts uploads by itself.
    static let notSupportedYet = Set(ExclusionCategory.inGroup(.notSupportedYet))

    static let defaultRules = ExclusionRules(
        categories: notSupportedYet.union([.systemFiles, .temporaryFiles]))

    /// True when no type the app can upload is switched on. Other Types alone uploads nothing, because a file
    /// it lets through must still turn out to be a type that is on.
    var skipsEveryFileType: Bool {
        categories.isSuperset(of: ExclusionCategory.inGroup(.upload).filter { $0 != .otherTypes })
    }

    /// What matching depends on; rule ids and review flags are excluded so editing them restarts nothing.
    var matchingKey: [String] {
        categories.map { "c:" + $0.rawValue }.sorted()
            + customRules.map { "r:\($0.kind.rawValue):\($0.value.lowercased())" }.sorted()
    }

    /// 2: written since every file type has a category. Older rules, or rules an older build has edited, lack the key.
    private static let currentVersion = 2

    private enum CodingKeys: String, CodingKey { case version, categories, customRules }

    /// Drops categories and rules this build does not know, so rules written by a newer build still load.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawCategories = try container.decodeIfPresent([String].self, forKey: .categories) ?? []
        categories = Set(rawCategories.compactMap(ExclusionCategory.init(rawValue:)))
        let rawRules = try container.decodeIfPresent([LossyRule].self, forKey: .customRules) ?? []
        customRules = rawRules.compactMap(\.rule)
        let version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
        if version < 2 { categories.formUnion(Self.notSupportedYet) }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.currentVersion, forKey: .version)
        try container.encode(categories, forKey: .categories)
        try container.encode(customRules, forKey: .customRules)
    }

    private struct LossyRule: Decodable {
        let rule: CustomExclusionRule?
        init(from decoder: Decoder) throws { rule = try? CustomExclusionRule(from: decoder) }
    }

    /// The list a fresh install stored before rules existed; migrates to `defaultRules`.
    static let legacyDefaultPatterns = [".DS_Store", "tmp"]
}

/// Why a path was excluded, for the tester and logs.
enum ExclusionReason: Equatable, Sendable {
    /// .DS_Store, .localized, AppleDouble "._" files and unfinished browser downloads, always skipped.
    case systemJunk
    case category(ExclusionCategory)
    case custom(CustomExclusionRule)
    /// No rule excludes the file, but the app cannot upload its type.
    case unsupportedType

    /// Starts the stored reason of every row a rule skipped; a later scan that allows the file requeues it.
    static let skippedPrefix = "Excluded by rule: "
    /// Starts the reason versions up to 1.0.3 stored for a type they could not upload.
    static let oldUnsupportedPrefix = "Unsupported file type: Paperless-ngx rejects"

    /// True when a scan that allows the file queues it again.
    static func isReopened(skippedReason: String?) -> Bool {
        guard let skippedReason else { return false }
        return skippedReason.hasPrefix(skippedPrefix) || skippedReason.hasPrefix(oldUnsupportedPrefix)
            || skippedReason == QueueRepository.symlinkSkipReason
    }

    /// True when a file-type switch, not a rule about names or folders, is the reason.
    var isFileType: Bool {
        guard case .category(let category) = self else { return false }
        return category.group != .alwaysSkip
    }

    var displayText: String {
        switch self {
        case .systemJunk: return "System file (always skipped)"
        case .category(let category) where category.group == .alwaysSkip: return category.displayName
        case .category(let category): return "\(category.displayName) turned off"
        case .custom(let rule): return "\(rule.kind.displayName): \(rule.value)"
        case .unsupportedType: return "Unsupported file type"
        }
    }
}
