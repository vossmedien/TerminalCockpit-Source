import Foundation

/// The sidebar group of a project from its folder: the first folder below the projects root is the
/// group, the folders between that and the project form its section. Nothing is fixed in code: the
/// root is the common parent of all projects unless set in the settings, grouping by folders can
/// be switched off, and a group set on a project itself always wins.
struct ProjectFolderCategory: Equatable {
    let group: String
    let section: String?

    static let enabledKey = "cockpit.sidebar.group-by-folders"
    static let rootKey = "cockpit.sidebar.projects-root"

    static func of(path: String, root: String) -> Self? {
        let parts = components(path)
        let rootParts = components(root)
        guard parts.count > rootParts.count + 1, Array(parts.prefix(rootParts.count)) == rootParts else {
            return nil
        }
        let group = parts[rootParts.count]
        let area = Array(parts[(rootParts.count + 1) ..< (parts.count - 1)])
        return .init(group: readable(group), section: area.isEmpty ? nil : sectionTitle(area))
    }

    /// The deepest folder that holds nine in ten projects' parent folders. A few projects elsewhere
    /// (a test fixture in a temporary folder) must not dissolve every group; they go to the
    /// fallback. A plain majority would descend into the biggest group instead.
    static func commonRoot(of paths: [String]) -> String? {
        let parents = paths.map { Array(components($0).dropLast()) }
        guard parents.count > 1 else { return nil }
        let quorum = max(2, Int((Double(parents.count) * 0.9).rounded(.up)))
        var common: [String] = []
        while true {
            let next = parents.filter { $0.count > common.count && Array($0.prefix(common.count)) == common }
                .map { $0[common.count] }
            let counts = Dictionary(next.map { ($0, 1) }, uniquingKeysWith: +)
            guard let (folder, count) = counts.max(by: { $0.value < $1.value }), count >= quorum else { break }
            common.append(folder)
        }
        guard common.count > 1 else { return nil }
        return NSString.path(withComponents: common)
    }

    /// "Apple/macOS" → "Apple · macOS", "Shopware/6" → "Shopware 6".
    static func sectionTitle(_ folders: [String]) -> String {
        var words: [String] = []
        for folder in folders.prefix(2) {
            if folder.allSatisfy(\.isNumber), let last = words.popLast() {
                words.append("\(last) \(folder)")
            } else {
                words.append(readable(folder))
            }
        }
        return words.joined(separator: " · ")
    }

    static func readable(_ folder: String) -> String {
        folder.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ")
    }

    private static func components(_ path: String) -> [String] {
        URL(fileURLWithPath: path).standardizedFileURL.pathComponents
    }
}
