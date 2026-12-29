// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing

/// Checks credential handling and job permissions in the CI workflows.
struct WorkflowHardeningTests {
    private static let rootURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private static func workflow(_ path: String) throws -> String {
        try String(contentsOf: rootURL.appendingPathComponent(path), encoding: .utf8)
    }

    /// Text of each job under `jobs:`, split at the two-space-indented job names.
    private static func jobs(in text: String) -> [String] {
        var jobs: [String] = []
        let body = text.components(separatedBy: "\njobs:\n").last ?? ""
        for line in body.components(separatedBy: "\n") {
            if line.range(of: #"^  [A-Za-z0-9_-]+:"#, options: .regularExpression) != nil { jobs.append("") }
            if !jobs.isEmpty { jobs[jobs.count - 1] += line + "\n" }
        }
        return jobs
    }

    /// A token in the clone URL is stored in `.git/config`, where the tested code can read it.
    @Test func giteaCloneURLCarriesNoCredentials() throws {
        let text = try Self.workflow(".gitea/workflows/ci.yml")
        #expect(text.contains("git clone"))
        #expect(text.range(of: #"https?://[^/"\n]*@"#, options: .regularExpression) == nil)
    }

    @Test func releaseJobsThatRunRepositoryCodeCannotWrite() throws {
        let text = try Self.workflow(".github/workflows/release.yml")
        // A job without its own block inherits the workflow-level one, so that must be exactly read-only.
        let header = (text.components(separatedBy: "\njobs:\n").first ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(header.hasSuffix("\npermissions:\n  contents: read"))
        let jobs = Self.jobs(in: text)
        let running = jobs.filter { $0.contains("swift test") || $0.contains("./scripts/") }
        #expect(!running.isEmpty)
        #expect(running.allSatisfy { !$0.contains(": write") })
        #expect(jobs.contains { $0.contains("gh release create") && $0.contains("contents: write") })
    }
}
