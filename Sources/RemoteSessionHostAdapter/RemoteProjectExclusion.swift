import Foundation

/// Projects whose workers never run on another Mac (delegation sample): every own project may,
/// customer projects (`Websites-Shops`) and CustomerA/CustomerB may not; the user's setting only adds entries. This
/// type matches them against the worktree and its repository, so a worktree created outside the
/// customer folder still belongs to its customer repository.
public enum RemoteProjectExclusion {
    public static let defaultEntries = ["Websites-Shops", "CustomerA", "CustomerB"]

    /// The user's setting adds to the fixed entries; no setting lets a customer project through.
    public static func entries(adding configured: [String]?) -> [String] {
        defaultEntries + (configured ?? [])
    }

    /// True when any component of any path is an entry, or carries an entry as a whole word
    /// (`customer-a-vtw`, `customer-b_jobs`, `Kunde CustomerA`), ignoring case. An empty entry matches nothing.
    public static func excludes(paths: [String], entries: [String] = defaultEntries) -> Bool {
        let words = Set(entries.map { $0.lowercased().trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
        guard !words.isEmpty else { return false }
        return paths.contains { path in
            path.split(separator: "/").contains { component in
                let name = component.lowercased()
                if words.contains(name) {
                    return true
                }
                return name.split(whereSeparator: { "-_. ".contains($0) }).contains { words.contains(String($0)) }
            }
        }
    }
}
