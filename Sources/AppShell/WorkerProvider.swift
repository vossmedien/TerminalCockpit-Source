import CoreDomain
import Foundation
import PersistenceAPI

enum WorkerProvider: String {
    case deepseek, codex, claude
    /// Free OpenCode Zen models, for workers of any class outside customer projects (ADR 0039).
    case opencode
    /// Google AI · Antigravity CLI (`agy`) accounts and Gemini/hosted models (ADR 0072, TC#297).
    case antigravity

    /// No provider (nil, empty, "auto") is the Codex default; xAI accounts are Codex CLI profiles, so
    /// an "xai" worker launches on the Codex path. Any other unknown name is nil: it was once mapped to
    /// Codex, which would have started a Codex worker for a requested provider the Cockpit cannot run.
    init?(_ text: String?) {
        let name = text?.lowercased().trimmingCharacters(in: .whitespaces) ?? ""
        if ["", "auto", "xai"].contains(name) {
            self = .codex
        } else if let known = Self(rawValue: name) {
            self = known
        } else {
            return nil
        }
    }

    /// The provider a request names, or a refusal before any account, worktree or process exists.
    static func requested(_ text: String?) throws -> Self {
        guard let provider = Self(text) else {
            let name = text ?? "-"
            throw WorkerUnavailable(reason: String(
                localized: "Anbieter \(name) ist unbekannt; codex, claude, deepseek, opencode oder antigravity wählen.",
                bundle: .main,
            ) + " " + String(localized: "Nichts gestartet.", bundle: .main))
        }
        return provider
    }

    var runtimeProvider: RuntimeProviderID {
        switch self {
        case .deepseek: .deepSeek
        case .codex: .codex
        case .claude: .claude
        case .opencode: .openCode
        case .antigravity: .antigravity
        }
    }

    init?(_ provider: RuntimeProviderID) {
        switch provider {
        case .codex, .xAI: self = .codex
        case .deepSeek: self = .deepseek
        case .claude: self = .claude
        case .openCode: self = .opencode
        case .antigravity: self = .antigravity
        default: return nil
        }
    }

    var title: String {
        RuntimeProviderDescriptor.resolved(runtimeProvider).shortLabel
    }
}

enum OrchestratorActionError: LocalizedError {
    case projectUnknown(String)
    case providerUnavailable(String)
    case contractIncomplete([String])
    case overlappingWorker(WriterOverlap)
    case reservedHandoffID(String)
    case openCodeAccountMissing

    var errorDescription: String? {
        switch self {
        case let .projectUnknown(name):
            String(localized: "Projekt „\(name)“ ist im Cockpit nicht bekannt.", bundle: .main)
        case let .providerUnavailable(provider):
            String(localized: "Kein nutzbarer \(provider)-Account für eine neue Session.", bundle: .main)
        case let .contractIncomplete(missing):
            Self.incomplete(missing.joined(separator: ", "))
        case let .overlappingWorker(overlap):
            Self.overlapping(overlap)
        case let .reservedHandoffID(id):
            String(
                localized: "Die handoff_id „\(id)“ ist für das Cockpit reserviert; bitte eine andere wählen.",
                bundle: .main,
            )
        case .openCodeAccountMissing:
            String(
                localized: """
                Kein angemeldetes OpenCode-Konto für diesen Worker. Unter Accounts ein OpenCode-Konto \
                anlegen und anmelden; nichts gestartet.
                """, bundle: .main,
            )
        }
    }

    private static func incomplete(_ list: String) -> String {
        String(localized: "Der Worker-Auftrag ist unvollständig, es fehlt: \(list).", bundle: .main)
    }

    /// Names the owner's whole claim beside the intersection: a folder claim such as `docs/` otherwise
    /// read like the new delegation colliding with itself.
    private static func overlapping(_ overlap: WriterOverlap) -> String {
        let owner = overlap.ownerSession.map { "Session \($0)" }
            ?? String(localized: "unbekannte Session", bundle: .main)
        let claimed = overlap.ownerFiles.isEmpty
            ? String(localized: "unbekannter Umfang (keine Dateiliste)", bundle: .main)
            : overlap.ownerFiles.joined(separator: ", ")
        let shared = overlap.shared.isEmpty
            ? String(localized: "keine einzelne Datei, eine der Dateilisten ist leer", bundle: .main)
            : overlap.shared.joined(separator: ", ")
        return String(
            localized: "Im Projekt „\(overlap.project)“ schreibt schon \(owner) (Claim \(overlap.claimID)).",
            bundle: .main,
        ) + " " + String(localized: "Beansprucht: \(claimed).", bundle: .main)
            + " " + String(localized: "Überschneidung mit dieser Delegation: \(shared).", bundle: .main)
            + " " + String(localized: "Ein zweiter braucht eigene Dateien ohne Überschneidung.", bundle: .main)
    }
}

/// The running writer a new delegation collides with, as the refusal names it.
struct WriterOverlap: Equatable {
    let claimID: String
    let ownerSession: String?
    let project: String
    let ownerFiles: [String]
    let shared: [String]
}

extension CockpitRootView {
    /// The new tile starts in the background; the user keeps what they are looking at.
    func announceBackgroundWorker(in project: PersistedProject, name: String) {
        projectNotice = ProjectNotice(
            title: String(localized: "Neue Session gestartet", bundle: .main),
            message: String(localized: "\(project.name): \(name) arbeitet im Hintergrund.", bundle: .main),
        )
    }
}
