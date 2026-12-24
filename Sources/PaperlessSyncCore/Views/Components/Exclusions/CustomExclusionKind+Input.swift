// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// Per-kind placeholder text, help lines, normalization and validation for the rule form.
extension CustomExclusionKind {
    var placeholder: String {
        switch self {
        case .fileExtension: return "bak or tar.gz"
        case .folderName: return "node_modules"
        case .specificFolder: return "No folder chosen"
        case .filenamePattern: return "~$* or drafts/*.pdf"
        case .nameContains: return "Draft"
        }
    }

    var helpText: String {
        switch self {
        case .fileExtension: return "Files ending in this extension. A leading dot is ignored."
        case .folderName: return "Any folder with exactly this name, at any depth."
        case .specificFolder: return "One folder and everything inside it."
        case .filenamePattern: return "Wildcards: * and ?. Use ** to span folders in patterns containing /."
        case .nameContains: return "Files whose name contains this text."
        }
    }

    /// The value as it will be stored: trimmed, and without a leading dot for extensions.
    func normalized(_ value: String) -> String {
        var result = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if self == .fileExtension {
            if result.hasPrefix("*.") { result.removeFirst(1) }
            while result.hasPrefix(".") { result.removeFirst() }
        }
        return result
    }

    /// A message describing why `value` cannot be saved, or nil when it is valid.
    func validationError(for value: String) -> String? {
        let text = normalized(value)
        if text.isEmpty { return self == .specificFolder ? "Choose a folder." : "Enter a value." }
        switch self {
        case .filenamePattern: return ExclusionEvaluator.editorValidationError(forPattern: text)
        case .folderName: return text.contains("/") ? "A folder name cannot contain /." : nil
        case .specificFolder:
            var isDirectory: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: text, isDirectory: &isDirectory)
            return text.hasPrefix("/") && exists && isDirectory.boolValue ? nil : "Choose an existing folder."
        case .fileExtension:
            if text.hasSuffix(".") { return "An extension cannot end with a dot." }
            return text.contains(where: { "/*?[ ".contains($0) }) ? "An extension cannot contain /, spaces or wildcards." : nil
        case .nameContains: return nil
        }
    }
}
