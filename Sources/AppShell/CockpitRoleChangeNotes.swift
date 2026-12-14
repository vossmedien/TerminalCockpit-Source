import CoreDomain
import CryptoKit
import Foundation
import InstructionFeature

/// A changed role file reaches the sessions already running with it. Role files are read at every start and
/// resume (D2b); a running session kept its old text until then. Now each change of a global role file
/// (`_Organisation/Codex/roles/<ROLE>.md`), a project's `.cockpit/<ROLE>.md` or a project's `AGENTS.md`
/// brings the running sessions of that role or project one short note with the changed lines, once per
/// change: the stored state (`role-changes.json`) moves on only after the notes were queued. A file that is
/// already there when it is first seen is recorded without a note; a file that only appears later is a
/// change like any other and reaches the sessions already running without it. The orchestrator reads its
/// file at every prompt anyway.
enum CockpitRoleChangeNotes {
    /// One watched file and whom it concerns.
    struct Watch: Equatable, Sendable {
        var path: String
        /// The role whose sessions hear of it; nil for a project's `AGENTS.md` (every session there).
        var role: CockpitRole?
        /// The project whose sessions hear of it; nil for a global role file (every project).
        var projectID: ProjectID?
        var name: String
    }

    struct Seen: Codable, Equatable, Sendable {
        var digest: String
        /// Kept for the next diff; a file over `keptBytes` keeps only its digest.
        var text: String?
        /// Missing at the last pass: a checkout that rewrites the file can catch one pass without it.
        var missing: Bool?
    }

    struct Change: Equatable, Sendable {
        var watch: Watch
        var digest: String
        var core: [String]
    }

    /// One pass over the watched files: the changes, the state after them and the files' dates.
    struct Pass: Sendable {
        var changes: [Change]
        var seen: [String: Seen]
        var stamps: [String: Date]
        var changed: Bool
    }

    nonisolated static let keptBytes = 256 * 1024
    nonisolated static let coreLines = 8
    nonisolated static let lineLength = 160
    nonisolated static let noteBudget = 1500
    nonisolated static let excerptContext = 60
    nonisolated static let interval: TimeInterval = 60

    nonisolated static var stateFile: URL {
        OpenCodeSessionSupport.applicationSupport.appending(path: "role-changes.json")
    }

    nonisolated static func watches(projects: [(id: ProjectID, name: String, path: String)]) -> [Watch] {
        var watches = CockpitRole.allCases.map { role in
            Watch(
                path: CockpitRoleFiles.standardDirectory.appending(path: role.fileName).path,
                role: role, projectID: nil, name: "roles/\(role.fileName)",
            )
        }
        for project in projects {
            let root = URL(fileURLWithPath: project.path, isDirectory: true)
            watches.append(.init(
                path: root.appending(path: "AGENTS.md").path, role: nil, projectID: project.id,
                name: "\(project.name)/AGENTS.md",
            ))
            for role in [CockpitRole.lead, .worker] {
                watches.append(.init(
                    path: root.appending(path: ".cockpit/\(role.fileName)").path, role: role,
                    projectID: project.id, name: "\(project.name)/.cockpit/\(role.fileName)",
                ))
            }
        }
        return watches
    }

    nonisolated static let emptyDigest = digest("")

    nonisolated static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// The changes since `seen`, and the state after them. A missing file reads as empty: removing a
    /// project addition is a change, and an absent file is remembered as empty so that its creation is one.
    nonisolated static func changes(
        _ watches: [Watch], seen: [String: Seen], silent: Bool = false, read: (String) -> String?,
    ) -> (changes: [Change], seen: [String: Seen]) {
        var next = seen
        var changes: [Change] = []
        for watch in watches {
            let text = read(watch.path)
            // Absence is a state too: without it a role file created after the first pass would never be
            // noted, because the creation would take the silent first-sighting branch instead.
            guard text != nil || seen[watch.path] != nil else {
                next[watch.path] = Seen(digest: emptyDigest, text: "")
                continue
            }
            // A file gone for one pass only is a rewrite in progress; gone twice in a row it was removed.
            // A silent pass (the run's first) takes the absence as it is: nobody started with that file.
            if !silent, text == nil, var previous = seen[watch.path], previous.missing != true,
               previous.digest != emptyDigest {
                previous.missing = true
                next[watch.path] = previous
                continue
            }
            let current = text ?? ""
            let digest = digest(current)
            let stored = Seen(digest: digest, text: current.utf8.count <= keptBytes ? current : nil)
            guard let previous = seen[watch.path] else {
                next[watch.path] = stored
                continue
            }
            guard previous.digest != digest else {
                if previous.missing == true {
                    next[watch.path] = stored
                }
                continue
            }
            next[watch.path] = stored
            let core = core(old: previous.text, new: current)
            if !core.isEmpty {
                changes.append(.init(watch: watch, digest: digest, core: core))
            }
        }
        return (changes, next)
    }

    /// The changed lines, added ones marked „+“, removed ones „−“; blank and whitespace-only changes count
    /// for nothing. Without a kept old text only the fact of the change is known.
    nonisolated static func core(old: String?, new: String) -> [String] {
        guard let old else { return ["(geändert; der alte Stand war zu groß für einen Vergleich)"] }
        let lines: (String) -> [String] = { text in
            text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
        }
        var entries: [(added: Bool, line: String)] = []
        for change in lines(new).difference(from: lines(old)) {
            switch change {
            case let .insert(_, line, _): entries.append((true, line))
            case let .remove(_, line, _): entries.append((false, line))
            }
        }
        let shown = entries.prefix(coreLines).map { entry -> String in
            let others = entries.filter { $0.added != entry.added }.map(\.line)
            return (entry.added ? "+ " : "− ") + excerpt(entry.line, against: others)
        }
        guard entries.count > coreLines else { return shown }
        return shown + ["… und \(entries.count - coreLines) weitere Zeilen"]
    }

    /// The part of a long line that differs from its best counterpart among the other side's changes, with
    /// a little context; a line without a counterpart shows its beginning. At most `lineLength - 2` characters.
    nonisolated static func excerpt(_ line: String, against others: [String]) -> String {
        let chars = Array(line)
        let width = lineLength - 2
        guard chars.count > width else { return line }
        let span = changedSpan(chars, against: others)
        let limit = width - 2
        var start = max(0, span.lowerBound - excerptContext)
        if start + limit < span.upperBound {
            start = span.lowerBound
        }
        let end = min(chars.count, start + limit)
        return (start > 0 ? "…" : "") + String(chars[start ..< end]) + (end < chars.count ? "…" : "")
    }

    nonisolated static func changedSpan(_ chars: [Character], against others: [String]) -> Range<Int> {
        var best = 0 ..< chars.count
        var bestShared = 0
        for other in others.prefix(200) {
            let partner = Array(other)
            let prefix = commonPrefix(chars, partner)
            let suffix = commonSuffix(chars, partner, limit: min(chars.count, partner.count) - prefix)
            if prefix + suffix > bestShared {
                bestShared = prefix + suffix
                best = prefix ..< max(prefix, chars.count - suffix)
            }
        }
        return best
    }

    nonisolated static func commonPrefix(_ chars: [Character], _ other: [Character]) -> Int {
        var count = 0
        while count < chars.count, count < other.count, chars[count] == other[count] {
            count += 1
        }
        return count
    }

    nonisolated static func commonSuffix(_ chars: [Character], _ other: [Character], limit: Int) -> Int {
        var count = 0
        while count < limit, chars[chars.count - 1 - count] == other[other.count - 1 - count] {
            count += 1
        }
        return count
    }

    nonisolated static func note(_ change: Change) -> String {
        let head = "[Cockpit] Regeländerung in \(change.watch.name), "
            + "gilt ab jetzt auch für dich (\(change.watch.path)):"
        let body = ([head] + change.core).joined(separator: "\n")
        guard body.count > noteBudget else { return body }
        return head + "\nLies \(change.watch.path) jetzt vollständig neu."
    }

    nonisolated static func load() -> [String: Seen]? {
        guard let data = try? Data(contentsOf: stateFile) else { return [:] }
        return try? JSONDecoder().decode([String: Seen].self, from: data)
    }

    nonisolated static func save(_ seen: [String: Seen]) {
        guard let data = try? JSONEncoder().encode(seen) else { return }
        try? data.write(to: stateFile, options: .atomic)
    }

    nonisolated static func readFile(_ path: String) -> String? {
        try? String(contentsOfFile: path, encoding: .utf8)
    }
}
