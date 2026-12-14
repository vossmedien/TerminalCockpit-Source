import Foundation

extension InstructionSnapshotBuilder {
    func signature(_ url: URL) -> InstructionFileSignature? {
        guard let values = try? url.resourceValues(forKeys: [
            .isRegularFileKey,
            .fileSizeKey,
            .contentModificationDateKey,
        ]),
            values.isRegularFile == true
        else { return nil }
        return InstructionFileSignature(
            size: Int64(values.fileSize ?? 0),
            modifiedAt: values.contentModificationDate,
        )
    }

    func displayPath(for url: URL, projectRoot: URL, globalRoot: URL?) -> String {
        if let globalRoot, isInside(url, root: globalRoot) {
            return "Global/" + relativePath(url, root: globalRoot)
        }
        if isInside(url, root: projectRoot) {
            return relativePath(url, root: projectRoot)
        }
        return String(localized: "Extern/…/", bundle: .main)
            + url.deletingLastPathComponent().lastPathComponent + "/" + url.lastPathComponent
    }

    func scope(for url: URL, projectRoot: URL, globalRoot: URL?) -> InstructionSourceScope {
        if let globalRoot, isInside(url, root: globalRoot) {
            return .global
        }
        if isInside(url, root: projectRoot) {
            return .project
        }
        return .external
    }

    func relativePath(_ url: URL, root: URL) -> String {
        let rootPath = normalizedPath(root)
        let path = normalizedPath(url)
        guard path != rootPath else { return url.lastPathComponent }
        return String(path.dropFirst(rootPath.count + 1))
    }

    func isInside(_ url: URL, root: URL) -> Bool {
        let rootPath = normalizedPath(root)
        let path = normalizedPath(url)
        return path == rootPath || path.hasPrefix(rootPath + "/")
    }

    func normalized(_ url: URL) -> URL {
        url.standardizedFileURL.resolvingSymlinksInPath()
    }

    func normalizedPath(_ url: URL) -> String {
        normalized(url).path
    }

    func pathKey(_ path: String) -> String {
        normalizedPath(URL(fileURLWithPath: path))
    }

    func unique<T: Hashable>(_ values: [T]) -> [T] {
        var seen = Set<T>()
        return values.filter { seen.insert($0).inserted }
    }
}
