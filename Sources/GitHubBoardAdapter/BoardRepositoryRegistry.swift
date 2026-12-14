import Foundation

/// Stable identity of the allowlisted repositories (#31). GitHub keeps a repository's `databaseId`
/// across a rename, while `nameWithOwner` changes. An id is adopted only while it carries an
/// allowlisted name; afterwards its current name is admitted too and its earlier names stay known, so
/// the board and the folder lookup follow a rename without editing `board.json` or the `origin` URL.
/// An id ever seen under an excluded name (ASF/Sixt, customer repositories) is refused for good.
struct BoardRepositoryRegistry: Equatable, Sendable {
    /// Lowercased names per id, the current one last.
    private(set) var namesByID: [Int: [String]] = [:]
    private(set) var refusedIDs: Set<Int> = []
    /// Configured names already resolved once; an unresolvable name is not asked again every pass.
    var attempted: Set<String> = []

    /// Records that `id` is called `name` now. An unknown id is kept only under an allowlisted name.
    mutating func observe(id: Int, name: String, allowlist: BoardRepositoryAllowlist) {
        let lowered = name.lowercased()
        guard BoardRepositoryAllowlist.isWellFormed(lowered), !refusedIDs.contains(id) else { return }
        guard !BoardRepositoryAllowlist.isExcluded(lowered) else {
            refusedIDs.insert(id)
            namesByID[id] = nil
            return
        }
        if var names = namesByID[id] {
            guard names.last != lowered else { return }
            names.removeAll { $0 == lowered }
            names.append(lowered)
            namesByID[id] = names
        } else if allowlist.allows(lowered) {
            namesByID[id] = [lowered]
        }
    }

    /// A configured name GitHub resolved (through its rename redirect) to `id` and its current name.
    mutating func adopt(id: Int, configured: String, current: String, allowlist: BoardRepositoryAllowlist) {
        observe(id: id, name: configured, allowlist: allowlist)
        observe(id: id, name: current, allowlist: allowlist)
    }

    /// Forgets what a changed list no longer names (TC#168), so a removed repository loses its admission; a
    /// rename chain stays while any of its names is listed, and a refused id stays refused. A name without a
    /// known id is asked again: its answer may still be on the way to the earlier adapter, or had failed.
    mutating func restrict(to allowlist: BoardRepositoryAllowlist) {
        namesByID = namesByID.filter { $0.value.contains(where: allowlist.allows) }
        attempted = attempted.filter { allowlist.allows($0) && knows($0) }
    }

    /// Admits an allowlisted name, or the current name of an adopted id. A known id admits only its
    /// current name, so a stale entry under an earlier name cannot address another repository.
    func allows(_ name: String, id: Int? = nil, allowlist: BoardRepositoryAllowlist) -> Bool {
        let lowered = name.lowercased()
        guard BoardRepositoryAllowlist.isWellFormed(lowered), !BoardRepositoryAllowlist.isExcluded(lowered)
        else { return false }
        if let id {
            if refusedIDs.contains(id) {
                return false
            }
            if let names = namesByID[id] {
                return names.last == lowered
            }
        }
        return allowlist.allows(lowered) || namesByID.values.contains { $0.last == lowered }
    }

    /// Every name the repository called `name` had, current first; just `name` when it is unknown.
    func knownNames(of name: String) -> [String] {
        let lowered = name.lowercased()
        // A name GitHub reused after a rename belongs to the repository that carries it now.
        let ordered = namesByID.sorted { $0.key < $1.key }.map(\.value)
        guard let names = ordered.first(where: { $0.last == lowered }) ?? ordered.first(where: { $0.contains(lowered) })
        else { return [lowered] }
        return names.reversed()
    }

    func knows(_ name: String) -> Bool {
        let lowered = name.lowercased()
        return namesByID.values.contains { $0.contains(lowered) }
    }
}
