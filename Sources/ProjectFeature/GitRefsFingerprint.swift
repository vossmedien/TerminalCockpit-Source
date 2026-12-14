import Foundation

/// A cheap stat-only fingerprint of a repository's refs: `HEAD`, `packed-refs` and every loose ref
/// (sizes and modification times). Git rewrites one of these on every ref update, so an unchanged
/// fingerprint means a ref-only answer (merged, integrated) cannot have changed and no `git` process
/// is needed. Nil when `.git` is not a directory (linked worktree, bare or missing) or refs use reftable: callers then
/// ask Git.
/// Ceiling: a full walk of the loose refs per call; fine for hundreds of refs, not for huge monorepos.
public enum GitRefsFingerprint {
    public static func of(repository: URL) -> String? {
        let git = repository.appending(path: ".git")
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: git.path, isDirectory: &isDirectory), isDirectory.boolValue
        else { return nil }
        // Reftable keeps every ref in `.git/reftable`; loose files would never change there.
        guard !FileManager.default.fileExists(atPath: git.appending(path: "reftable").path) else { return nil }
        var parts = [stamp(git.appending(path: "HEAD")), stamp(git.appending(path: "packed-refs"))]
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        guard let refs = FileManager.default.enumerator(
            at: git.appending(path: "refs"), includingPropertiesForKeys: keys,
        ) else { return nil }
        for case let url as URL in refs {
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true
            else { continue }
            let time = values.contentModificationDate?.timeIntervalSince1970 ?? 0
            parts.append("\(url.path)|\(values.fileSize ?? -1)|\(time)")
        }
        return parts.sorted().joined(separator: "\n")
    }

    private static func stamp(_ url: URL) -> String {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return url.path + "|-"
        }
        let time = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(url.path)|\((attributes[.size] as? NSNumber)?.intValue ?? -1)|\(time)"
    }
}
