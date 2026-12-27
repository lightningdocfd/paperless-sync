// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// A checkbox in the File Types card. Lists only extensions the app can upload (see
/// `PaperlessTransport.mimeType(for:)`), which is why there is no group for email.
enum FileTypeGroup: String, CaseIterable, Identifiable, Sendable {
    case pdf
    case word
    case spreadsheets
    case presentations
    case text
    case images

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .pdf: return "PDF"
        case .word: return "Word"
        case .spreadsheets: return "Spreadsheets"
        case .presentations: return "Presentations"
        case .text: return "Plain text"
        case .images: return "Images"
        }
    }

    var extensions: [String] {
        switch self {
        case .pdf: return ["pdf"]
        case .word: return ["doc", "docx", "odt", "rtf"]
        case .spreadsheets: return ["xls", "xlsx", "ods"]
        case .presentations: return ["ppt", "pptx", "odp"]
        case .text: return ["txt"]
        case .images: return ["jpg", "jpeg", "png", "gif", "tif", "tiff", "webp"]
        }
    }
}

/// The File Types card's unsaved choice: whole groups plus a typed list for everything else.
struct FileTypeSelection: Equatable, Sendable {
    var groups: Set<FileTypeGroup> = []
    var other = ""

    init() {}

    /// A group is checked only when all its extensions are listed; a partial group stays in `other`,
    /// so showing a stored list never widens it.
    init(extensions: [String]) {
        groups = Set(FileTypeGroup.allCases.filter { $0.extensions.allSatisfy(extensions.contains) })
        let covered = groups.flatMap(\.extensions)
        other = extensions.filter { !covered.contains($0) }.joined(separator: ", ")
    }

    /// The normalized list to store, without duplicates. Empty means every type.
    var extensions: [String] {
        let grouped = FileTypeGroup.allCases.filter(groups.contains).flatMap(\.extensions)
        return grouped + ExclusionRules.extensionList(from: other).filter { !grouped.contains($0) }
    }
}
