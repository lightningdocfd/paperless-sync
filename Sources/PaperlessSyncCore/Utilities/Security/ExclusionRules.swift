// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// A built-in group of exclusions the user turns on as a single entry.
enum ExclusionCategory: String, CaseIterable, Codable, Sendable, Identifiable {
    case archives
    case temporaryFiles
    case systemFiles
    case developerFolders
    case images
    case audioVideo

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .archives: return "Archives"
        case .temporaryFiles: return "Temporary Files"
        case .systemFiles: return "System Files"
        case .developerFolders: return "Developer Folders"
        case .images: return "Images"
        case .audioVideo: return "Audio & Video"
        }
    }

    var icon: String {
        switch self {
        case .archives: return "archivebox"
        case .temporaryFiles: return "clock"
        case .systemFiles: return "gear"
        case .developerFolders: return "hammer"
        case .images: return "photo"
        case .audioVideo: return "film"
        }
    }

    /// Lowercase extensions without the dot; matched as a filename suffix, so "tar.gz" works.
    var extensions: [String] {
        switch self {
        case .archives: return ["zip", "tar", "gz", "rar", "7z", "bz2"]
        case .temporaryFiles: return ["tmp", "temp"]
        case .systemFiles, .developerFolders: return []
        case .images: return ["jpg", "jpeg", "png", "gif", "bmp", "tiff", "svg", "webp", "heic"]
        case .audioVideo:
            return ["mp3", "wav", "aac", "flac", "m4a", "mp4", "mov", "avi", "mkv", "wmv", "m4v"]
        }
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
        return parts.joined(separator: "\n")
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
    /// When not empty, only files with one of these extensions are uploaded. Normalized, without dots.
    var allowedExtensions: [String]

    init(
        categories: Set<ExclusionCategory> = [], customRules: [CustomExclusionRule] = [],
        allowedExtensions: [String] = []
    ) {
        self.categories = categories
        self.customRules = customRules
        self.allowedExtensions = allowedExtensions
    }

    /// Reads a typed list such as "pdf, .DOCX *.png" into lowercased extensions without duplicates.
    static func extensionList(from text: String) -> [String] {
        var result: [String] = []
        for word in text.lowercased().split(whereSeparator: { $0 == "," || $0 == ";" || $0.isWhitespace }) {
            let name = String(word.drop(while: { $0 == "*" || $0 == "." }))
            if !name.isEmpty, !result.contains(name) { result.append(name) }
        }
        return result
    }

    static let defaultRules = ExclusionRules(categories: [.systemFiles, .temporaryFiles])

    /// What matching depends on; rule ids and review flags are excluded so editing them restarts nothing.
    var matchingKey: [String] {
        categories.map { "c:" + $0.rawValue }.sorted()
            + customRules.map { "r:\($0.kind.rawValue):\($0.value.lowercased())" }.sorted()
            + allowedExtensions.map { "a:" + $0 }.sorted()
    }

    private enum CodingKeys: String, CodingKey { case categories, customRules, allowedExtensions }

    /// Drops categories and rules this build does not know, so rules written by a newer build still load.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawCategories = try container.decodeIfPresent([String].self, forKey: .categories) ?? []
        categories = Set(rawCategories.compactMap(ExclusionCategory.init(rawValue:)))
        let rawRules = try container.decodeIfPresent([LossyRule].self, forKey: .customRules) ?? []
        customRules = rawRules.compactMap(\.rule)
        allowedExtensions = try container.decodeIfPresent([String].self, forKey: .allowedExtensions) ?? []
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
    /// The file's extension is not in the "only upload" list.
    case fileTypeNotAllowed

    var displayText: String {
        switch self {
        case .systemJunk: return "System file (always skipped)"
        case .category(let category): return category.displayName
        case .custom(let rule): return "\(rule.kind.displayName): \(rule.value)"
        case .fileTypeNotAllowed: return "File type is not in the upload list"
        }
    }
}
