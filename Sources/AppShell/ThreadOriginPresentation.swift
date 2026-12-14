import CodexAPI
import Foundation
import SessionFeature

struct ThreadOriginPresentation: Equatable {
    let title: String
    let detail: String
    let symbol: String
    let searchableText: String

    static func resolve(_ reference: ProjectSessionReference) -> Self {
        let source = sourcePresentation(reference.source)
        let family = familyPresentation(reference)
        let title = ([source.title] + (family.map { [$0.title] } ?? [])).joined(separator: " · ")
        let detail = ([String(localized: "Ursprung: \(source.detail).", bundle: .main)]
            + (family.map { [$0.detail] } ?? [])).joined(separator: " ")
        let searchableText = [
            source.title,
            source.detail,
            family?.title,
            reference.sessionID,
            reference.forkedFromThreadID,
            reference.parentThreadID,
        ]
        .compactMap(\.self)
        .joined(separator: " ")
        return Self(
            title: title,
            detail: detail,
            symbol: reference.parentThreadID != nil || reference.forkedFromThreadID == nil
                ? source.symbol : "arrow.triangle.branch",
            searchableText: searchableText,
        )
    }
}

private extension ThreadOriginPresentation {
    struct SourcePresentation {
        let title: String
        let detail: String
        let symbol: String
    }

    struct FamilyPresentation {
        let title: String
        let detail: String
    }

    static func sourcePresentation(_ source: CodexThreadOrigin) -> SourcePresentation {
        switch source {
        case .cli:
            return SourcePresentation(title: "Codex CLI", detail: "Codex CLI", symbol: "terminal")
        case .vscode:
            return SourcePresentation(
                title: "VS Code",
                detail: "Codex in VS Code",
                symbol: "chevron.left.forwardslash.chevron.right",
            )
        case .exec:
            return SourcePresentation(title: "Codex Exec", detail: "Codex Exec", symbol: "play.rectangle")
        case .appServer:
            return SourcePresentation(title: "App-Server", detail: "Codex App-Server", symbol: "server.rack")
        case let .custom(name):
            let fallbackName = String(localized: "ohne Namen", bundle: .main)
            return SourcePresentation(
                title: normalized(name, fallback: String(localized: "Eigene Quelle", bundle: .main)),
                detail: String(
                    localized: "eigene Quelle \(normalized(name, fallback: fallbackName))",
                    bundle: .main,
                ),
                symbol: "puzzlepiece.extension",
            )
        case let .subAgent(kind):
            return subAgentPresentation(kind)
        case .unknown:
            return SourcePresentation(
                title: String(localized: "Quelle unbekannt", bundle: .main),
                detail: String(localized: "nicht gemeldete Quelle", bundle: .main),
                symbol: "questionmark.circle",
            )
        }
    }

    static func subAgentPresentation(_ kind: CodexThreadOrigin.SubAgentKind) -> SourcePresentation {
        let detail = switch kind {
        case .review: String(localized: "Review", bundle: .main)
        case .compact: String(localized: "Kompaktierung", bundle: .main)
        case .memoryConsolidation: String(localized: "Memory-Konsolidierung", bundle: .main)
        case .threadSpawn: String(localized: "delegierter Thread", bundle: .main)
        case let .other(name): normalized(name, fallback: String(localized: "sonstige Aufgabe", bundle: .main))
        case .unknown: String(localized: "nicht näher bezeichnet", bundle: .main)
        }
        return SourcePresentation(
            title: String(localized: "Sub-Agent", bundle: .main),
            detail: String(localized: "Sub-Agent, \(detail)", bundle: .main),
            symbol: "person.2",
        )
    }

    static func familyPresentation(_ reference: ProjectSessionReference) -> FamilyPresentation? {
        let familyID = shortID(reference.sessionID)
        if let parent = reference.parentThreadID {
            return FamilyPresentation(
                title: String(localized: "Elternthread \(shortID(parent))", bundle: .main),
                detail: String(
                    localized: "Nativer Subagent von Thread \(shortID(parent)); Session-Familie \(familyID).",
                    bundle: .main,
                ),
            )
        }
        if let parent = reference.forkedFromThreadID {
            return FamilyPresentation(
                title: String(localized: "Fork · Familie \(familyID)", bundle: .main),
                detail: String(
                    localized: "Fork von Thread \(shortID(parent)); Session-Familie \(familyID).",
                    bundle: .main,
                ),
            )
        }
        guard reference.sessionID != reference.threadID else { return nil }
        return FamilyPresentation(
            title: String(localized: "Familie \(familyID)", bundle: .main),
            detail: String(localized: "Session-Familie \(familyID).", bundle: .main),
        )
    }

    static func normalized(_ value: String, fallback: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallback : String(trimmed.prefix(40))
    }

    static func shortID(_ value: String) -> String {
        String(value.prefix(8))
    }
}
