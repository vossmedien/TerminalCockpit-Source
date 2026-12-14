import CoreDomain
import Foundation
import Synchronization

/// The briefing sections a `Bereit` issue must carry (board plan §6.1), in template order.
public enum BoardBriefing {
    public static let requiredSections = [
        "Nutzerwortlaut", "Ergebnis", "E2E-Schritt", "Reproduktion vorher", "Umfang",
        "Abhängigkeiten", "Entscheidungen", "Risiko und Prüfung",
    ]

    /// Required sections that are absent or empty in the issue body, in template order. A heading
    /// is a line `## <name>`; its text runs to the next `## ` heading. Only whitespace counts as empty.
    public static func missingSections(in body: String?) -> [String] {
        let filled = filledSections(in: body ?? "")
        return requiredSections.filter { !filled.contains($0.lowercased()) }
    }

    /// German refusal text for the transition to `Bereit`; nil when the briefing is complete.
    public static func refusal(missing: [String]) -> String? {
        guard !missing.isEmpty else { return nil }
        let noun = missing.count == 1
            ? "Pflichtabschnitt fehlt oder ist leer" : "Pflichtabschnitte fehlen oder sind leer"
        return "Nicht „Bereit“: \(noun) im Briefing: " + missing.map { "„\($0)“" }.joined(separator: ", ")
    }

    /// TC#303/TC#333: the one reader of a board start's files. The relative file or folder paths `## Umfang`
    /// names before `Nicht anfassen`/`Nicht-Ziele`: a backticked token without spaces that holds a folder or
    /// ends in a file extension (board plan §6.1), and in the prose a path a file extension or a folder marks.
    /// Whole-repository tokens (`/`, `.`, `./`) and paths above the repository are never a file, nor
    /// duplicates (first spelling kept); empty when the scope names none. TC#358: an appended scope counts as
    /// well (`scopeSections`), since the rule "nur anhängen" puts the file allowlist after the first "## Umfang".
    public static func ownedFiles(in body: String?) -> [String] {
        var seen = Set<String>(), result: [String] = []
        for section in scopeSections(in: body ?? "") {
            let parts = beforeNonGoals(in: section).components(separatedBy: "`")
            for (index, part) in parts.enumerated() {
                let quoted = !index.isMultiple(of: 2) && index < parts.count - 1
                let candidates = quoted
                    ? [quotedPath(part)]
                    : part.split(whereSeparator: { $0.isWhitespace || $0 == "," || $0 == ";" }).map {
                        prosePath(String($0))
                    }
                for path in candidates.compactMap(\.self) where seen.insert(path.lowercased()).inserted {
                    result.append(path)
                }
            }
        }
        return result
    }

    /// TC#358: every scope of the body in order: a `## ` or `### ` heading "Umfang", "Umfang (…)" or "Betroffene
    /// Dateien …" (the board triage's supplement), each up to the next heading of its level or above.
    private static func scopeSections(in body: String) -> [String] {
        var sections: [String] = [], lines: [Substring] = [], level: Int?
        func close() {
            if level != nil, !lines.isEmpty {
                sections.append(lines.joined(separator: "\n"))
            }
            lines = []
            level = nil
        }
        for line in body.split(separator: "\n", omittingEmptySubsequences: false) {
            guard let heading = heading(line) else {
                if level != nil {
                    lines.append(line)
                }
                continue
            }
            if let current = level, heading.level > current {
                lines.append(line)
                continue
            }
            close()
            let name = heading.name
            if name == "umfang" || name.hasPrefix("umfang ") || name.hasPrefix("umfang(")
                || name.hasPrefix("betroffene dateien") {
                level = heading.level
            }
        }
        close()
        return sections
    }

    private static func heading(_ line: Substring) -> (level: Int, name: String)? {
        for level in [2, 3] where line.hasPrefix(String(repeating: "#", count: level) + " ") {
            return (level, line.dropFirst(level + 1).trimmingCharacters(in: .whitespaces).lowercased())
        }
        return nil
    }

    /// TC#333: a board start's write claim, the files the briefing's "## Umfang" names; nil without any.
    /// The admission reads an empty claim, `/` or `.` as "holds everything", so none of them is claimed.
    /// TC#344: a briefing whose result or E2E step names a deploy or host state adds the live criterion
    /// (`LiveEndState.criterion`), so its acceptance needs the observed live end state.
    public static func contract(ownedFiles: [String], body: String? = nil) -> DelegationContract? {
        let named = ["ergebnis", "e2e-schritt"].compactMap { sectionText(named: $0, in: body ?? "") }
        let live = LiveEndState.isRequired(by: named) ? [LiveEndState.criterion] : []
        let contract = DelegationContract(
            acceptanceCriteria: ["Das Ergebnis aus „## Ergebnis“ ist mit dem „## E2E-Schritt“ am Kandidaten belegt."]
                + live,
            ownedFiles: ownedFiles.filter { !isWholeRepository($0) },
            nonGoals: ["Was „## Umfang“ unter „Nicht anfassen“ nennt."],
            stopCondition: "Ergebnis belegt, oder eine Datei außerhalb von „## Umfang“ wird nötig: dann melden.",
        )
        return contract.ownedFiles.isEmpty ? nil : contract
    }

    /// Why a board start without files does not start, on the ticket and at the click.
    public static let scopeMissingRefusal = "Nicht gestartet: „## Umfang“ nennt keine Datei und keinen Ordner "
        + "(Datei-Allowlist). Ohne Dateiliste legt der Board-Start keinen Schreib-Claim an; "
        + "die Allowlist im Briefing ergänzen und erneut starten."

    /// A board start's briefing refusal: missing sections first, then a scope without files. The latter also
    /// goes to the ticket once per issue and run, so the overdue start does not fail silently; a failed comment
    /// is tried again on the next start.
    public static func refusal(
        missing: [String], files: [String], on reference: BoardIssueReference, board: any BoardPort,
    ) async -> String? {
        if let refusal = refusal(missing: missing) {
            return refusal
        }
        guard contract(ownedFiles: files) == nil else { return nil }
        if scopeNoted.withLock({ $0.insert(reference).inserted }) {
            do {
                try await board.comment(on: reference, text: scopeMissingRefusal)
            } catch {
                scopeNoted.withLock { _ = $0.remove(reference) }
            }
        }
        return scopeMissingRefusal
    }

    private static let scopeNoted = Mutex<Set<BoardIssueReference>>([])

    /// `/`, `.`, `./` and blanks name the whole repository: a claim of them would overlap every other claim.
    private static func isWholeRepository(_ path: String) -> Bool {
        ["", "."].contains(path.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")))
    }

    private static func sectionText(named heading: String, in body: String) -> String? {
        var lines: [Substring] = []
        var active = false
        for line in body.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("## ") {
                if active {
                    break
                }
                active = line.dropFirst(3).trimmingCharacters(in: .whitespaces).lowercased() == heading
            } else if active {
                lines.append(line)
            }
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    private static func beforeNonGoals(in text: String) -> String {
        let lowered = text.lowercased()
        let markers = ["nicht anfassen", "nicht-ziele", "nicht ziele", "außerhalb des umfangs"]
        let cut = markers.compactMap { lowered.range(of: $0)?.lowerBound }.min()
        guard let cut else { return text }
        return String(text[..<cut])
    }

    /// A backticked token: without spaces or scheme, holding a folder or ending in a letter extension.
    private static func quotedPath(_ raw: String) -> String? {
        let token = raw.trimmingCharacters(in: .whitespaces)
        let path = token.hasPrefix("./") ? String(token.dropFirst(2)) : token
        guard !path.isEmpty, !path.contains(where: \.isWhitespace), !path.contains("://"),
              !path.contains(".."), !isWholeRepository(path) else { return nil }
        if path.contains("/") {
            return path
        }
        guard let dot = path.lastIndex(of: "."), path[path.index(after: dot)...].first?.isLetter == true else {
            return nil
        }
        return path
    }

    /// A path in the prose: a folder (`a/b/`, three segments) or a name with a known file extension.
    private static func prosePath(_ raw: String) -> String? {
        var token = raw.trimmingCharacters(in: CharacterSet(charactersIn: "()[]{}<>\"'„“‚‘•*:"))
        while token.hasPrefix("- ") || token.hasPrefix("./") {
            token = String(token.dropFirst(2))
        }
        token = token.trimmingCharacters(in: CharacterSet(charactersIn: ".,:;!?\"'„“‚‘()[]{}<>"))
        guard !token.isEmpty, !token.contains("://"), !token.hasPrefix("/"), !token.hasPrefix("#"),
              !token.hasPrefix("@"), !token.contains(".."), isProsePath(token) else {
            return nil
        }
        return token
    }

    private static func isProsePath(_ token: String) -> Bool {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "/._+-"))
        guard token.unicodeScalars.allSatisfy(allowed.contains) else { return false }
        guard token.contains("/") else { return hasFileExtension(token) }
        let parts = token.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 2, !parts[0].isEmpty else { return false }
        if token.hasSuffix("/") {
            return parts.dropLast().allSatisfy { !$0.isEmpty }
        }
        guard !parts.contains(where: \.isEmpty) else { return false }
        return parts.count >= 3 || hasFileExtension(String(parts.last ?? ""))
    }

    private static func hasFileExtension(_ name: String) -> Bool {
        guard let dot = name.lastIndex(of: "."), dot > name.startIndex else { return false }
        let stem = name[..<dot]
        let ext = String(name[name.index(after: dot)...]).lowercased()
        guard stem.count >= 2, stem.first?.isLetter == true || stem.first == "_" else { return false }
        return knownFileExtensions.contains(ext)
    }

    private static let knownFileExtensions: Set<String> = [
        "c", "cc", "cpp", "css", "go", "h", "hpp", "html", "java", "js", "json", "jsx", "kt", "less", "m",
        "md", "mjs", "mm", "php", "plist", "py", "rb", "rs", "scss", "sh", "sql", "svelte", "swift", "toml",
        "ts", "tsx", "twig", "vue", "xcconfig", "xml", "yaml", "yml", "zsh",
    ]

    private static func filledSections(in body: String) -> Set<String> {
        var filled = Set<String>()
        var current: String?
        var hasText = false
        func close() {
            if let current, hasText {
                filled.insert(current)
            }
        }
        for line in body.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("## ") {
                close()
                current = line.dropFirst(3).trimmingCharacters(in: .whitespaces).lowercased()
                hasText = false
            } else if !line.trimmingCharacters(in: .whitespaces).isEmpty {
                hasText = true
            }
        }
        close()
        return filled
    }
}
