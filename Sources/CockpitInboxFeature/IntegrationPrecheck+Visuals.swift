import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

extension IntegrationPrecheck {
    struct VisualRecord: Equatable, Sendable {
        let journey: String
        let candidate: String
        let result: String
    }

    /// `Sichtbeleg: <Journey> | <Kandidat/Build> | <Ergebnis>` lines; the journey may itself contain `|`.
    static func visualRecords(in text: String) -> [VisualRecord] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let line = line.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "-*•")))
            guard line.lowercased().hasPrefix(visualRecordPrefix.lowercased()) else { return nil }
            let parts = line.dropFirst(visualRecordPrefix.count).split(separator: "|", omittingEmptySubsequences: false)
            guard parts.count >= 3 else { return nil }
            let fields = ([parts.dropLast(2).joined(separator: "|")[...]] + parts.suffix(2))
                .map { $0.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "`"))) }
            guard !fields.contains(where: \.isEmpty) else { return nil }
            return VisualRecord(journey: fields[0], candidate: fields[1], result: fields[2])
        }
    }

    /// Ceiling: a name heuristic (views, strings, assets, web front ends); a UI change in a file without
    /// such a name stays unflagged. Upgrade path: a per-project UI path list in the contract.
    static func isUserInterface(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent
        let ext = (name as NSString).pathExtension.lowercased()
        return (path.hasPrefix("Sources/") && ext == "swift" && name.contains("View"))
            || ext == "xcstrings" || path.contains(".xcassets/") || path.hasPrefix("web/")
            || ["tsx", "jsx", "css", "scss", "html", "vue", "svelte"].contains(ext)
    }

    /// Nil when no UI file changed; otherwise "prüfen" without a visual record. Never blocks.
    static func visualCheck(changed: [String], records: [VisualRecord]) -> Check? {
        let ui = changed.filter(isUserInterface)
        guard !ui.isEmpty else { return nil }
        let data = LeadStateDigest.inlineData
        guard !records.isEmpty else {
            return Check(.check, "Sicht prüfen", [
                "prüfen: \(ui.count) UI-Datei(en) geändert, kein Sichtbeleg "
                    + "„\(visualRecordPrefix) Journey | Kandidat/Build | Ergebnis“",
            ])
        }
        let evidence = records.prefix(2).map {
            "Sichtbeleg: \(data($0.journey)) @\(data($0.candidate)) → \(data($0.result))"
        }
        return Check(.passed, "Sicht belegt", evidence)
    }
}
