import CockpitInboxFeature
import CodexAPI
import CoreDomain
import Foundation
import ModelFeature
import SessionFeature

/// A delegation's task class → worker model and effort (ADR 0040). Precedence: an explicit model or
/// effort of the requester, then Jev's class, then the lead's `task_class`, then today's default. The
/// table is data per engine (ADR 0025) and every entry must be confirmed by the worker account's
/// catalog; an unconfirmed entry keeps today's default and says so. Ceiling: a fixed table; the
/// measurements of stage D5 adjust it.
enum WorkerTaskClassRouting {
    struct Route: Equatable {
        /// Preferred model IDs, the first one the catalog confirms wins; empty: the engine's default.
        let models: [String]
        let effort: String
    }

    /// Where the applied class came from.
    enum Source: String, Equatable {
        case requester, jev, lead, none
    }

    struct Outcome: Equatable {
        var taskClass: DelegationTaskClass?
        var source: Source
        var selection: SessionModelSelection?
        var note: String?
    }

    /// The fallback table, for when the register offers no candidate (ADR 0040). Mechanical work: Claude
    /// Haiku / Codex Luna, the cheaper GPT-6 model (docs/ORCHESTRATION_MODEL_AND_SKILL_GUIDANCE.md);
    /// routine work: Opus with medium effort, demanding work: Opus with high effort; a requester that names
    /// Codex gets the catalog's default. Other engines: no entry. Routine and demanding work is chosen by
    /// the register within Claude first (user decision 9.11.2026: a top model such as Fable for demanding
    /// work while its own week lasts), so this table names no top model.
    /// The maintained catalog's default (Opus today), standard context first; no version named here.
    static let claudeDefault = [ClaudeModelCatalog.defaultModel, ClaudeModelCatalog.defaultModel + "[1m]"]
    /// Routine Claude work runs on Sonnet 5.5 medium instead of Opus (user decision 06.12.2026, TC#315);
    /// `claudeDefault` remains the fallback only if the account catalog omits Sonnet.
    static let claudeRoutine = ["claude-sonnet-5-5", "claude-sonnet-5-5[1m]"] + claudeDefault

    static let table: [WorkerProvider: [DelegationTaskClass: Route]] = [
        .claude: [
            .mechanical: .init(models: ["claude-haiku-5-5"], effort: "low"),
            .routine: .init(models: claudeRoutine, effort: "medium"),
            .demanding: .init(models: claudeDefault, effort: "high"),
        ],
        .codex: [
            .mechanical: .init(models: ["gpt-6-luna"], effort: "medium"),
            .routine: .init(models: [], effort: "medium"),
            .demanding: .init(models: [], effort: "high"),
        ],
        .antigravity: [
            .mechanical: .init(
                models: ["gemini-4-hydrogen-low", "gemini-4-neon-low", "gemini-4-carbon-low"], effort: "low",
            ),
            .routine: .init(models: ["gemini-4-neon-medium", "gemini-4-neon-high"], effort: "medium"),
            .demanding: .init(models: ["gemini-4-neon-high", "gemini-4-neon-xhigh"], effort: "high"),
        ],
    ]

    /// The fallback rule behind the quota spread (`spreadsByQuota`, user decision 16.11.2026 replaces
    /// "stays on Claude" of 26.10.2026): only when the spread has no candidate, routine and demanding work
    /// runs on Claude unless the requester names a provider or account; never through standard or free models.
    static func staysOnOpus(_ taskClass: DelegationTaskClass?) -> Bool {
        taskClass == .routine || taskClass == .demanding
    }

    /// The provider the register may choose from for `taskClass` (nil inside: every provider), or nil
    /// when the register does not route it; `named` is the request's provider, nil for none. Mechanical
    /// work: every provider or the named one. Routine and demanding work: Claude's models only (user
    /// decisions 26.10. and 9.11.2026), so the register ranks Fable against Opus by value and quota; a
    /// request naming another provider keeps the fixed table (`.none`).
    static func registerProvider(_ taskClass: DelegationTaskClass, named: String?) -> String?? {
        guard staysOnOpus(taskClass) else { return .some(named) }
        let claude = WorkerProvider.claude.rawValue
        return (named ?? claude) == claude ? .some(claude) : nil
    }

    /// The class that applies: Jev's (already live and above its threshold) before the lead's hint.
    /// A justified model ends routing; the lead's class then only labels the brief.
    static func effectiveClass(
        explicit: Bool, jev: DelegationTaskClass?, lead: DelegationTaskClass?,
    ) -> (DelegationTaskClass?, Source) {
        if explicit {
            return (lead, .requester)
        }
        if let jev {
            return (jev, .jev)
        }
        return lead.map { ($0, .lead) } ?? (nil, .none)
    }

    /// The selection for the effective class, or nil with a note when the table or catalog cannot
    /// confirm it; `fallbackModel` is today's default for this worker.
    static func resolve(
        explicit: Bool, jev: DelegationTaskClass?, lead: DelegationTaskClass?, provider: WorkerProvider,
        fallbackModel: String, catalog: ModelCatalogState?,
    ) -> Outcome {
        let (taskClass, source) = effectiveClass(explicit: explicit, jev: jev, lead: lead)
        guard !explicit, let taskClass else { return .init(taskClass: taskClass, source: source) }
        guard let route = table[provider]?[taskClass] else {
            let note = "Aufgabenklasse \(taskClass.rawValue): keine Zuordnung für \(provider.title); "
                + "Standardwahl bleibt."
            return .init(taskClass: taskClass, source: source, note: note)
        }
        let models: [CodexModelOption] = if case let .available(snapshot) = catalog {
            snapshot.visibleModels
        } else {
            []
        }
        let wanted = route.models.isEmpty ? [fallbackModel] : route.models
        guard let option = wanted.lazy.compactMap({ id in models.first { $0.model == id } }).first else {
            let note = "Aufgabenklasse \(taskClass.rawValue): " + wanted.joined(separator: ", ")
                + " nicht im Workerkatalog; Standardwahl bleibt."
            return .init(taskClass: taskClass, source: source, note: note)
        }
        let offered = option.reasoningOptions.contains { $0.effort == route.effort }
        let effort = offered ? route.effort : WorkerModelCompatibility.workerEffort(for: option)
        let selection = SessionModelSelection(model: option.model, reasoningEffort: effort)
        return .init(taskClass: taskClass, source: source, selection: selection)
    }
}
