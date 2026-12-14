import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

/// Enqueue precheck for the XcodeGen project. Every target lists its Swift files explicitly in the
/// generated `project.pbxproj` (no folder-synchronized groups), so a branch that adds or deletes a Swift
/// file under a `sources:` path without regenerating the project fails `generate-project.sh --check`
/// only after the candidate is assembled. This static check finds that case at enqueue time.
/// Ceiling: files are matched by name, so a rename between two files with the same name in one project
/// is not noticed; the later `--check` in the candidate build remains the authority.
extension ReleaseCandidateAssembler {
    func verifyProjectFile(tip: String, base: String) async throws {
        let root = store.projectRoot
        guard let spec = try await show("\(tip):project.yml", in: root) else { return }
        let sourceRoots = Self.sourcePaths(inSpec: spec)
        let top = try await git(["ls-tree", "--name-only", "-z", tip], in: root)
        let projectFolder = Self.text(top.stdout).split(separator: "\0").map(String.init)
            .first { $0.hasSuffix(".xcodeproj") }
        guard !sourceRoots.isEmpty, let projectFolder else { return }
        let projectFile = projectFolder + "/project.pbxproj"
        guard let pbxproj = try await show("\(tip):\(projectFile)", in: root) else { return }

        let diff = try await git(
            ["diff", "--name-only", "--no-renames", "--diff-filter=AD", "-z", "\(base)...\(tip)", "--"] + sourceRoots,
            in: root,
        )
        let changed = Set(Self.text(diff.stdout).split(separator: "\0").map { String($0).swiftFileName }
            .filter { $0.hasSuffix(".swift") })
        guard !changed.isEmpty else { return }

        let listing = try await git(["ls-tree", "-r", "--name-only", "-z", tip, "--"] + sourceRoots, in: root)
        var present: [String: Int] = [:]
        for path in Self.text(listing.stdout).split(separator: "\0") {
            present[String(path).swiftFileName, default: 0] += 1
        }
        let missing = changed.filter { Self.projectReferences(pbxproj, name: $0) < present[$0, default: 0] }.sorted()
        let stale = changed.filter { Self.projectReferences(pbxproj, name: $0) > present[$0, default: 0] }.sorted()
        guard !missing.isEmpty || !stale.isEmpty else { return }
        var parts: [String] = []
        if !missing.isEmpty {
            parts.append("Swift-Dateien ohne Eintrag: " + missing.joined(separator: ", "))
        }
        if !stale.isEmpty {
            parts.append("gelöschte Dateien noch eingetragen: " + stale.joined(separator: ", "))
        }
        throw ReleaseChannelError.git(
            "\(projectFile) passt nicht zu den Swift-Dateien des Branchs (" + parts.joined(separator: "; ")
                + "). Scripts/generate-project.sh in einem Ordner namens TerminalCockpit ausführen und "
                + "project.pbxproj mitcommitten.",
        )
    }

    /// `sources:` entries of the XcodeGen spec; `- path:` appears nowhere else in the spec.
    static func sourcePaths(inSpec spec: String) -> [String] {
        spec.split(whereSeparator: \.isNewline).compactMap { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("- path:") else { return nil }
            let value = trimmed.dropFirst("- path:".count).trimmingCharacters(in: .whitespaces)
            return value.isEmpty || value == "." || value.hasPrefix("/") || value.contains("..") ? nil : value
        }
    }

    /// Number of file references in the project that point at a file with this name.
    static func projectReferences(_ pbxproj: String, name: String) -> Int {
        let plain = "path = \(name);"
        let quoted = "path = \"\(name)\";"
        return pbxproj.split(whereSeparator: \.isNewline).count {
            $0.contains("isa = PBXFileReference") && ($0.contains(plain) || $0.contains(quoted))
        }
    }

    /// File content at `spec`, or nil when the object does not exist.
    private func show(_ spec: String, in directory: URL) async throws -> String? {
        let result = try await git(["show", spec], in: directory)
        return result.status == 0 ? Self.text(result.stdout) : nil
    }
}

private extension String {
    var swiftFileName: String {
        String(split(separator: "/").last ?? Substring(self))
    }
}
