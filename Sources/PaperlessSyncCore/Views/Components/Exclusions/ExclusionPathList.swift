// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI

/// A disclosure group of paths with reasons, capped so a huge result stays responsive.
struct ExclusionPathList: View {
    static let displayCap = 500
    let title: String
    let entries: [ExclusionVerdictEntry]
    var roots: [String] = []

    var body: some View {
        DisclosureGroup("\(title) (\(entries.count))") {
            if entries.isEmpty {
                Text("None").font(.caption).foregroundStyle(.secondary)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(entries.prefix(Self.displayCap).enumerated()), id: \.offset) { _, entry in
                            row(entry)
                        }
                        if entries.count > Self.displayCap {
                            Text("and \(entries.count - Self.displayCap) more")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 160)
            }
        }
    }

    private func row(_ entry: ExclusionVerdictEntry) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(Self.displayPath(entry.path, roots: roots))
                .help(entry.path)
                .font(.system(.caption, design: .monospaced))
                .lineLimit(1).truncationMode(.middle)
            Text(entry.reason.displayText).font(.caption2).foregroundStyle(.secondary)
        }
    }
}

extension ExclusionPathList {
    /// Shows a path as "<watch folder name>/<path inside it>", falling back to a ~-abbreviated path.
    /// Scans report resolved paths, so a root that is or sits behind a symlink is matched in both forms
    /// and keeps its configured name, as folder tags do.
    nonisolated static func displayPath(_ path: String, roots: [String]) -> String {
        let match = roots
            .flatMap { root -> [(prefix: String, name: String)] in
                let configured = root.hasSuffix("/") ? String(root.dropLast()) : root
                let name = (configured as NSString).lastPathComponent
                return ([configured] + FileMonitor.canonicalRoots([configured])).map { (prefix: $0, name: name) }
            }
            .filter { path.hasPrefix($0.prefix + "/") }
            .max { $0.prefix.count < $1.prefix.count }
        guard let match else { return (path as NSString).abbreviatingWithTildeInPath }
        return match.name + path.dropFirst(match.prefix.count)
    }
}

#Preview {
    ExclusionPathList(title: "Will stop uploading", entries: [
        .init(path: "/Users/Test_User/a.zip", reason: .category(.archives))
    ]).padding().frame(width: 560)
}
