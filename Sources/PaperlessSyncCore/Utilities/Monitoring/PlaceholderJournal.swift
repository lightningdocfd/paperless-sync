// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// The on-disk form of the deferred placeholder list: one JSON change per line, appended as the list
/// changes and rewritten in full only when the changes outgrow the list.
struct PlaceholderJournal {
    struct Change: Codable {
        let path: String
        let added: Bool
    }

    /// What a journal held when read; `damaged` when a line was cut off or unreadable.
    struct Contents {
        var paths = Set<String>()
        var lines = 0
        var damaged = false
    }

    let url: URL

    var exists: Bool { FileManager.default.fileExists(atPath: url.path) }

    func load() -> Contents {
        // A file that exists but cannot be read is damaged: appending to it could corrupt it.
        guard let data = try? Data(contentsOf: url) else { return Contents(damaged: exists) }
        // A file holding one JSON array of paths is read too, then rewritten in journal form.
        if let paths = try? JSONDecoder().decode([String].self, from: data) {
            return Contents(paths: Set(paths), damaged: true)
        }
        var contents = Contents(damaged: !data.isEmpty && data.last != UInt8(ascii: "\n"))
        let decoder = JSONDecoder()
        for line in data.split(separator: UInt8(ascii: "\n")) {
            guard let change = try? decoder.decode(Change.self, from: Data(line)) else {
                contents.damaged = true
                continue
            }
            contents.lines += 1
            if change.added { contents.paths.insert(change.path) } else { contents.paths.remove(change.path) }
        }
        return contents
    }

    /// One change per path holding its final state, so a cut-off write cannot keep a removal and lose
    /// the addition that followed it.
    static func coalesced(_ changes: [Change]) -> [Change] {
        Dictionary(changes.map { ($0.path, $0.added) }, uniquingKeysWith: { $1 })
            .map { Change(path: $0.key, added: $0.value) }
    }

    func append(_ changes: [Change]) throws {
        let handle = try FileHandle(forWritingTo: url)
        do {
            try handle.seekToEnd()
            try handle.write(contentsOf: try Self.encode(changes))
        } catch {
            try? handle.close()
            throw error
        }
        // A delayed write error surfaces here and must fail the save.
        try handle.close()
    }

    /// Atomically replaces the journal with one line per remembered path.
    func rewrite(_ paths: [String]) throws {
        try Self.encode(paths.map { Change(path: $0, added: true) }).write(to: url, options: .atomic)
    }

    private static func encode(_ changes: [Change]) throws -> Data {
        let encoder = JSONEncoder()
        var data = Data()
        for change in changes {
            data.append(try encoder.encode(change))
            data.append(UInt8(ascii: "\n"))
        }
        return data
    }
}
