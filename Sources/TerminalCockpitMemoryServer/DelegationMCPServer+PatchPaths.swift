import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature

/// TC#386 stage 2: a worker names the paths of a patch it hands over (`patch_paths`), and a delegation warns
/// when a named patch touches paths that `owned_files` does not cover. The warning never refuses.
extension DelegationMCPServer {
    static let patchPathsHintPrefix = "patch_paths: "

    /// `patch_paths` has no field of its own in the stored report: it becomes one machine-readable hint
    /// (`patch_paths: a, b`), so the lead reads it with the report. Invalid paths are refused before anything is
    /// written.
    static func foldingPatchPaths(_ arguments: [String: Any]) throws -> [String: Any] {
        guard let raw = arguments["patch_paths"] else { return arguments }
        guard let list = raw as? [Any] else { throw DelegationToolError.invalid("patch_paths") }
        var paths: [String] = []
        for item in list {
            guard let path = (item as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty,
                  !path.hasPrefix("/"), !path.contains(","), !path.split(separator: "/").contains("..") else {
                throw DelegationToolError.invalid("patch_paths")
            }
            if !paths.contains(path) {
                paths.append(path)
            }
        }
        var result = arguments
        result["patch_paths"] = nil
        guard !paths.isEmpty else { return result }
        let hints = (arguments["hints"] as? [Any]) ?? []
        result["hints"] = hints + [patchPathsHintPrefix + paths.joined(separator: ", ")]
        return result
    }

    /// The `.patch`/`.diff` files named in `owned_files` or in the task text.
    static func namedPatches(_ request: DelegationRequest) -> [String] {
        var names = request.contract?.ownedFiles ?? []
        names += request.task.split(whereSeparator: { $0.isWhitespace || "\"'`()[],;:".contains($0) })
            .map(String.init)
        var result: [String] = []
        for name in names where name.hasSuffix(".patch") || name.hasSuffix(".diff") {
            if !result.contains(name) {
                result.append(name)
            }
        }
        return result
    }

    /// Empty when every path of every readable named patch lies inside `owned_files`.
    static func patchPathsWarning(for request: DelegationRequest) -> String {
        let owned = request.contract?.ownedFiles ?? []
        let base = URL(fileURLWithPath: request.targetProject ?? request.workingDirectory)
        var uncovered: [String] = []
        for patch in namedPatches(request) {
            guard !patch.hasPrefix("/"), !patch.split(separator: "/").contains(".."),
                  let data = try? Data(contentsOf: base.appending(path: patch)),
                  let text = String(data: data, encoding: .utf8) else { continue }
            for path in WorktreeAllowlist.patchPaths(in: text)
                where DelegationContract.overlapping([path], owned).isEmpty && !uncovered.contains(path) {
                uncovered.append(path)
            }
        }
        guard !uncovered.isEmpty else { return "" }
        return " Warnung: Der Patch nennt Pfade außerhalb von owned_files: \(uncovered.joined(separator: ", ")). "
            + "Nur ein owned .patch/.diff übernimmt seine Pfade in die Allowlist (TC#386); sonst sperrt "
            + "Pre-Commit sie. Nimm die Pfade in owned_files auf."
    }
}
