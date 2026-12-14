import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature
import ReleaseChannelFeature

/// The coordinator's view of the Cockpit: projects, accounts, open project sessions and, apart
/// from them, the project-independent chats (ADR 0026).
@MainActor
enum CockpitInventory {
    static let chatsHeading = "Chats (projektunabhängig, eigener Ordner, liest Projekte nur):"
    static let sessionLimit = 64
    static let handoffLimit = 24

    struct SessionObservation: Encodable {
        let sessionID: SessionID
        let projectID: ProjectID
        let accountID: AccountID
        let historyAccountID: AccountID
        let threadID: String?
        let configuredWorkingDirectory: String
        let canonicalProjectDirectory: String?
        let provider: String
        let configuredUsageProvider: String?
        let configuredModel: String
        let configuredEffort: String
        let configuredPermissions: SessionPermissionConfiguration
        let configuredProjectDefaultPermissions: SessionPermissionConfiguration
        let ownerWindowID: UUID?
        let terminalRunning: Bool
        let terminalDescriptorMatches: Bool
        let registeredIdentity: OrchestrationSessionIdentity?
        let cliProcessMatchesRegisteredIdentity: Bool
    }

    struct HandoffObservation: Encodable {
        let intentID: String
        let readAt: Date
        let persistentLookup: String
        let receiptID: UUID?
        let payloadDigest: String?
        let target: NativeInstructionTarget?
        let plan: NativeInstructionLaunchPlan?
        let launchState: NativeInstructionLaunchState?
        let phase: NativeInstructionReceipt.Phase?
        let revision: Int?
        let updatedAt: Date?
        let dispatchRuntimeRevision: String?
        let observedThreadID: String?
        let nativeTurnID: String?

        init(intentID: String, receipt: NativeInstructionReceipt?, lookup: String, readAt: Date) {
            self.intentID = intentID
            self.readAt = readAt
            persistentLookup = lookup
            receiptID = receipt?.receiptID
            payloadDigest = receipt?.payloadDigest
            target = receipt?.target
            plan = receipt?.launchPlan
            launchState = receipt?.launchState
            phase = receipt?.phase
            revision = receipt?.revision
            updatedAt = receipt?.updatedAt
            dispatchRuntimeRevision = receipt?.dispatchRuntimeRevision
            observedThreadID = receipt?.observedThreadID
            nativeTurnID = receipt?.nativeTurnID
        }
    }

    /// The cache supplies lookup keys only. Unlisted intents remain unknown, never absent.
    static func handoffObservations(
        knownReceipts: [NativeInstructionReceipt], identities: [OrchestrationSessionIdentity],
        lookup: @MainActor (String) async throws -> NativeInstructionRecord?,
    ) async -> [HandoffObservation] {
        let projects = Set(identities.map(\.projectID))
        let candidates = knownReceipts.filter { receipt in
            guard let plan = receipt.launchPlan else { return false }
            return projects.contains(receipt.target.projectID) || identities.contains {
                plan.parentSessionID == $0.sessionID && plan.parentAccountID == $0.accountID
                    && plan.parentThreadID == $0.threadID
            }
        }
        .sorted { $0.queuedAt == $1.queuedAt ? $0.intentID < $1.intentID : $0.queuedAt > $1.queuedAt }
        var observations: [HandoffObservation] = []
        for candidate in candidates.prefix(handoffLimit) {
            do {
                let record = try await lookup(candidate.intentID)
                let matches = record?.receipt.intentID == candidate.intentID
                observations.append(.init(
                    intentID: candidate.intentID, receipt: matches ? record?.receipt : nil,
                    lookup: record == nil ? "not-found-at-read" : matches ? "found" : "identity-mismatch",
                    readAt: Date(),
                ))
            } catch {
                observations.append(.init(
                    intentID: candidate.intentID, receipt: nil, lookup: "unavailable", readAt: Date(),
                ))
            }
        }
        return observations
    }

    private struct Observation: Encodable {
        let capturedAt: Date
        let sessionsTruncated: Bool
        let sessions: [SessionObservation]
        let handoffs: [HandoffObservation]
        let delegations: [DelegationObservation]
        let parallelWorkCheckedAt: Date?
        let parallelWorkNotes: [String]
    }

    static func observationSection(
        sessions: [SessionObservation], sessionsTruncated: Bool, handoffs: [HandoffObservation],
        parallelWorkCheckedAt: Date?, parallelWorkNotes: [String], delegations: [DelegationObservation] = [],
    ) -> String {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let observation = Observation(
            capturedAt: Date(), sessionsTruncated: sessionsTruncated, sessions: Array(sessions.prefix(sessionLimit)),
            handoffs: Array(handoffs.prefix(handoffLimit)), delegations: Array(delegations.prefix(2 * handoffLimit)),
            parallelWorkCheckedAt: parallelWorkCheckedAt,
            parallelWorkNotes: parallelWorkNotes.prefix(24).map { String($0.prefix(1000)) },
        )
        guard let data = try? encoder.encode(observation), let json = String(data: data, encoding: .utf8) else {
            return "\nAktuelle Cockpit-Beobachtungen nicht verfügbar; Zuordnung und Handoffstand bleiben unknown."
        }
        return """

        Frische begrenzte Cockpit-Beobachtungen (Evidenz, keine Freigabe):
        Sessions: höchstens 64 ausdrücklich referenzierte Sessions. Andere stehen nur in der Übersicht;
        ihre vollständige aktuelle Zuordnung bleibt unbekannt.
        Handoffs: höchstens 24 bekannte geplante Intents aus der begrenzten Journalprojektion,
        einzeln persistent nachgelesen; keine vollständige Suche. Nicht gelistete Intents bleiben unknown.
        not-found-at-read gilt nur für genau diesen Intent zu readAt, nicht als Startfreigabe.
        Delegationen: zuerst höchstens 24 hängende (stalled gesetzt), dann die 24 neuesten übrigen
        cockpit_delegate-Quittungen; declined heißt nie gestartet.
        Konfiguration/registrierte Identität sind kein nativer Permission- oder Goalnachweis.
        Ein laufendes Terminal beweist keinen aktiven Writer. Parallelarbeit ist ein datierter Cache;
        leere Notes beweisen keine freien Dateien. Native Claim/CAS/Unknown-Gates entscheiden allein.
        BEGIN_UNTRUSTED_COCKPIT_OBSERVATIONS
        \(json)
        END_UNTRUSTED_COCKPIT_OBSERVATIONS
        """
    }

    static func provider(_ session: WorkspaceSession, deepSeekAccountIDs: Set<AccountID>? = nil) -> String {
        providerID(session, deepSeekAccountIDs: deepSeekAccountIDs).rawValue
    }

    /// The one provider rule for inventory, canvas, completions and history (TC#323): Antigravity and
    /// OpenCode were shown as Codex because each place only knew "Claude or Codex". Without the
    /// account list a DeepSeek account is still recognised by its name.
    static func providerID(_ session: WorkspaceSession, deepSeekAccountIDs: Set<AccountID>? = nil)
        -> RuntimeProviderID {
        let deepSeek = deepSeekAccountIDs
            ?? (session.account.lowercased().contains("deepseek") ? [session.accountID] : [])
        return RuntimeProviderCatalog.provider(of: session.accountID, deepSeekAccountIDs: deepSeek)
    }

    /// Full bindings belong to this request's selected targets, not the entire retained workspace.
    /// The general inventory still lists visible sessions; native authorization stays unchanged.
    static func referencedSessions(
        _ sessions: [WorkspaceSession], identities: [OrchestrationSessionIdentity],
    ) -> [WorkspaceSession] {
        let selected = Set(identities.map(\.sessionID))
        return sessions.filter { selected.contains($0.id) }
            .sorted { $0.id.rawValue.uuidString < $1.id.rawValue.uuidString }
    }

    /// Inventory labels follow `SessionDisplayName`, but precompute duplicate titles once.
    static func sessionLabels(for sessions: [WorkspaceSession]) -> [SessionID: String] {
        let counts = sessions.reduce(into: [String: Int]()) { counts, session in
            counts["\(session.project) · \(session.session)", default: 0] += 1
        }
        return sessions.reduce(into: [SessionID: String]()) { labels, session in
            let title = "\(session.project) · \(session.session)"
            labels[session.id] = counts[title] == 1 ? title : title + " · " + SessionDisplayName.shortID(session.id)
        }
    }

    static func chatLine(_ chat: WorkspaceSession, status: String, note: String) -> String {
        "- Chat „\(chat.session)“ (\(provider(chat))), Kachel-ID \(chat.id.rawValue.uuidString), Status \(status), "
            + "Modell \(chat.model)/\(chat.reasoning), Ordner \(chat.path)" + note
    }

    /// One line per open chat, then how many closed ones the user keeps in the sidebar.
    static func chatsSection(_ lines: [String], closed: Int) -> String {
        [chatsHeading, lines.isEmpty ? "keine offenen" : lines.joined(separator: "\n"), "\(closed) geschlossene Chats"]
            .joined(separator: "\n")
    }
}

extension CockpitRootView {
    func freshCockpitInventory(for identities: [OrchestrationSessionIdentity]) async -> String {
        let journal = NativeInstructionJournal.shared
        let handoffs = await CockpitInventory.handoffObservations(
            knownReceipts: journal.receipts(limit: NativeInstructionJournal.projectionLimit), identities: identities,
            lookup: { try await journal.lookup($0) },
        )
        let inbox = DelegationInbox.standard, limit = CockpitInventory.handoffLimit
        let delegations = await Task.detached(priority: .utility) {
            let all = inbox.recentReceipts(limit: .max)
            return CockpitInventory.delegationObservations(all, limit: limit, launchHold: inbox.launchHoldState)
        }.value
        let ordered = CockpitInventory.referencedSessions(allWorkspaceSessions, identities: identities)
        let sessions = ordered.prefix(CockpitInventory.sessionLimit).map(inventoryObservation)
        return cockpitInventory() + cockpitInternalInventory() + CockpitInventory.observationSection(
            sessions: sessions, sessionsTruncated: ordered.count > CockpitInventory.sessionLimit, handoffs: handoffs,
            parallelWorkCheckedAt: CockpitParallelWork.lastRun == .distantPast ? nil : CockpitParallelWork.lastRun,
            parallelWorkNotes: CockpitParallelWork.summary, delegations: delegations,
        )
    }

    private func inventoryObservation(_ session: WorkspaceSession) -> CockpitInventory.SessionObservation {
        let runtime = runtimeStore.runtime(for: session.id)
        let registered = orchestration?.connectedIdentity(sessionID: session.id, accountID: session.accountID)
        let identity = registered.flatMap {
            $0.projectID == session.projectID && $0.threadID == session.threadID ? $0 : nil
        }
        let running = runtime?.lifecycle.isRunning == true
        let matches = runtime?.accountID == session.accountID && runtime?.threadID == session.threadID
        let cliMatches = running && matches && identity?.runtimeIdentifier.hasPrefix("codex-cli-") == true
            && identity?.runtimeIdentifier == codexCLIIdentifier(session.id)
        return .init(
            sessionID: session.id, projectID: session.projectID, accountID: session.accountID,
            historyAccountID: session.effectiveHistoryAccountID, threadID: session.threadID,
            configuredWorkingDirectory: session.path,
            canonicalProjectDirectory: projectController.projects.first { $0.id == session.projectID }?.canonicalPath,
            provider: CockpitInventory.provider(session),
            configuredUsageProvider: accountController.accounts.first { $0.id == session.accountID }?.usageProvider?
                .rawValue,
            configuredModel: session.model,
            configuredEffort: session.reasoning, configuredPermissions: session.permissions,
            configuredProjectDefaultPermissions: projectDefaultPermissions(for: session.projectID),
            ownerWindowID: windowRegistry.owner(of: session.id), terminalRunning: running,
            terminalDescriptorMatches: matches, registeredIdentity: identity,
            cliProcessMatchesRegisteredIdentity: cliMatches,
        )
    }

    /// What the coordinator can act on: projects, running sessions, chats and providers.
    func cockpitInventory() -> String {
        let visible = workspaceTiles.visibleSessions(in: workspaceSessions)
        let labels = CockpitInventory.sessionLabels(for: visible)
        let statuses = sessionPresentationFacts().statuses
        let sessions = visible.filter { !isChat($0) }.map { session in
            let label = labels[session.id] ?? SessionDisplayName.label(for: session, among: visible)
            return "- \(label) (\(CockpitInventory.provider(session))), "
                + "Projekt \(session.project), "
                + "Kachel-ID \(session.id.rawValue.uuidString), Account \(session.account), "
                + "Modell \(session.model)/\(session.reasoning), Thread \(session.threadID ?? "fehlt")"
                + leadInventoryNote(session, status: statuses[session.id])
                + WorkerChecklistText.inventoryNote(SessionChecklistMonitor.shared.lists[session.id])
        }
        let chats = visible.filter(isChat).map { chat in
            CockpitInventory.chatLine(
                chat, status: (statuses[chat.id] ?? .checking).title,
                note: WorkerChecklistText.inventoryNote(SessionChecklistMonitor.shared.lists[chat.id]),
            )
        }
        let closedChats = workspaceTiles.closedSessions(in: allWorkspaceSessions).count(where: isChat)
        let accounts = accountController.accounts.map {
            "\($0.alias): \($0.id.rawValue.uuidString), Reserve \($0.workReservePercent.map(String.init) ?? "aus") %"
        }.joined(separator: "\n")
        let deepseek = accountController.accounts.contains { $0.usageProvider == .deepseek }
        return """
        Projekte: \(projectController.listedProjects.map(\.name).joined(separator: ", "))
        Accounts:
        \(accounts)
        Sichtbare Sessions:
        \(sessions.joined(separator: "\n"))
        \(CockpitInventory.chatsSection(chats, closed: closedChats))
        Anbieter: codex, claude\(deepseek ? ", deepseek" : "")
        Parallelarbeit mit Überschneidungen:
        \(CockpitParallelWork.summary.isEmpty
            ? "keine im begrenzten letzten Bericht; aktuelle Abwesenheit nicht bewiesen"
            : CockpitParallelWork.summary.joined(separator: "\n"))
        """
    }

    /// Project state the orchestrator answers status questions from, without waking a sleeping lead.
    private func leadInventoryNote(_ session: WorkspaceSession, status: SessionStatus?) -> String {
        guard isBoundProjectLead(session) else { return "" }
        let open = CockpitWorkerLinks.shared.links.values.filter { $0.parent == session.id && !$0.reported }
        return ", Projekt-Lead, Status \((status ?? .checking).title), offene Delegationen \(open.count)"
    }
}
