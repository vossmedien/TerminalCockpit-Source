import CoreDomain
import Foundation
import OrchestrationFeature
import PersistenceAPI

/// The former collective guards of a worker launch and of its start text, split into single checks
/// with the same order and results; each failing check logs its own reason with the intent (06.12.2026).
extension CockpitRootView {
    enum BoundWorkerCheck {
        case bound(WorkspaceSession)
        case refused(NativeInstructionReadiness)
    }

    /// Every field in which the session no longer matches its stored plan; empty when it still does.
    static func plannedWorkerMismatches(
        _ receipt: NativeInstructionReceipt, session: WorkspaceSession,
    ) -> [WorkerLaunchMismatch] {
        guard let plan = receipt.launchPlan else { return [.init("launchPlan", plan: "fehlt", session: "-")] }
        let target = receipt.target
        var mismatches = WorkerLaunchMismatch.list([
            ("session", target.sessionID.rawValue.uuidString, session.id.rawValue.uuidString),
            ("project", target.projectID.rawValue.uuidString, session.projectID.rawValue.uuidString),
            ("account", target.accountID.rawValue.uuidString, session.accountID.rawValue.uuidString),
            ("path", plan.workingDirectory, session.path),
            ("model", plan.model, session.model),
            ("reasoning", plan.reasoningEffort, session.reasoning),
            (
                "permissions",
                WorkerLaunchMismatch.text(plan.permissions),
                WorkerLaunchMismatch.text(session.permissions),
            ),
        ])
        if session.isClaudeSession != (target.engineIdentifier == "claude") {
            mismatches.append(.init(
                "engine", plan: target.engineIdentifier, session: session.isClaudeSession ? "claude" : "codex",
            ))
        }
        if let observed = receipt.observedThreadID, observed != session.threadID {
            mismatches.append(.init("thread", plan: observed, session: session.threadID ?? "nil"))
        }
        return mismatches
    }

    func workerParentMismatches(_ plan: NativeInstructionLaunchPlan) -> [WorkerLaunchMismatch] {
        Self.workerParentMismatches(plan, parent: plan.parentSessionID.flatMap { id in
            workspaceSessions.first(where: { $0.id == id })
        })
    }

    /// Parent account and thread as planned versus the open parent; empty when the plan has no parent.
    static func workerParentMismatches(
        _ plan: NativeInstructionLaunchPlan, parent: WorkspaceSession?,
    ) -> [WorkerLaunchMismatch] {
        guard let id = plan.parentSessionID else { return [] }
        guard let parent else { return [.init("parentSession", plan: id.rawValue.uuidString, session: "nicht offen")] }
        var mismatches: [WorkerLaunchMismatch] = []
        if parent.accountID != plan.parentAccountID {
            mismatches.append(.init(
                "parentAccount", plan: plan.parentAccountID?.rawValue.uuidString ?? "nil",
                session: parent.accountID.rawValue.uuidString,
            ))
        }
        if parent.threadID != plan.parentThreadID {
            mismatches.append(.init(
                "parentThread", plan: plan.parentThreadID ?? "nil", session: parent.threadID ?? "nil",
            ))
        }
        return mismatches
    }

    /// Logs the failing check once per intent and check every 5 min (authorizations re-poll); the key
    /// leaves out the values so a changing thread does not grow the rate-limit table.
    static func logWorkerRefusal(_ check: String, intent: String, _ mismatches: [WorkerLaunchMismatch] = []) {
        let detail = mismatches.map(\.description).joined(separator: "; ")
        guard ConflictLog.claimsLogLine(site: "worker-refusal \(intent) \(check)") else { return }
        CockpitOrchestrationLog.logger.error(
            "worker refused \(intent, privacy: .public): \(check, privacy: .public) \(detail, privacy: .public)",
        )
    }

    /// Launch side: every failure is the journal's conflict, as in the former guard.
    func requireWorkerLaunchConfiguration(_ receipt: NativeInstructionReceipt, project: PersistedProject) throws {
        let intent = receipt.intentID
        let sessionID = receipt.target.sessionID
        func refuse(_ check: String, _ mismatches: [WorkerLaunchMismatch] = [], line: Int = #line) -> Error {
            Self.logWorkerRefusal("launch: " + check, intent: intent, mismatches)
            return NativeInstructionJournal.conflict(at: #fileID, line: line)
        }
        guard let plan = receipt.launchPlan else { throw refuse("launchPlan fehlt") }
        guard isPrimaryWindow else { throw refuse("nicht das Hauptfenster") }
        guard !CockpitRunningSessionMemory.isTerminating else { throw refuse("App beendet sich") }
        let parentMismatches = workerParentMismatches(plan)
        guard parentMismatches.isEmpty else { throw refuse("Eltern-Session weicht ab", parentMismatches) }
        let expected = try orchestratorWorkerPermissions(
            for: project.id, sessionID: sessionID, provider: WorkerProvider.requested(plan.providerIdentifier),
        )
        guard plan.permissions == expected else {
            let mismatch = WorkerLaunchMismatch(
                "permissions", plan: WorkerLaunchMismatch.text(plan.permissions),
                session: WorkerLaunchMismatch.text(expected),
            )
            throw refuse("Rechte weichen ab", [mismatch])
        }
        guard projectController.isReachable(project) else { throw refuse("Projekt nicht erreichbar") }
        guard !allWorkspaceSessions.contains(where: { $0.id == sessionID }) else {
            throw refuse("Kachel \(sessionID.rawValue.uuidString) ist schon offen")
        }
        let owner = windowRegistry.owner(of: sessionID)
        guard owner == currentWindowID else {
            throw refuse("Fenster-Eigentümer \(owner?.uuidString ?? "keiner") statt \(currentWindowID.uuidString)")
        }
    }

    /// Start-text side: a stop waits, a changed binding rejects, with the former texts.
    func boundWorkerSession(_ receipt: NativeInstructionReceipt) -> BoundWorkerCheck {
        func stop(_ check: String) -> BoundWorkerCheck {
            Self.logWorkerRefusal("handoff wait: " + check, intent: receipt.intentID)
            return .refused(.wait("Ausführung ist gestoppt."))
        }
        guard isPrimaryWindow else { return stop("nicht das Hauptfenster") }
        guard !CockpitRunningSessionMemory.isTerminating else { return stop("App beendet sich") }
        guard CockpitGlobalStopPolicy.shared.workPermit() != nil else { return stop("globaler Stopp") }
        func reject(_ check: String, _ mismatches: [WorkerLaunchMismatch] = []) -> BoundWorkerCheck {
            Self.logWorkerRefusal("handoff reject: " + check, intent: receipt.intentID, mismatches)
            return .refused(.reject("Die gebundene Worker-Konfiguration hat sich geändert."))
        }
        guard let plan = receipt.launchPlan else { return reject("launchPlan fehlt") }
        guard receipt.launchState == .bound else {
            return reject("launchState \(receipt.launchState?.rawValue ?? "nil") statt bound")
        }
        guard receipt.dispatchRuntimeRevision != nil else { return reject("Runtime-Revision fehlt") }
        let parentMismatches = workerParentMismatches(plan)
        guard parentMismatches.isEmpty else { return reject("Eltern-Session weicht ab", parentMismatches) }
        guard let session = workspaceSessions.first(where: { $0.id == receipt.target.sessionID }) else {
            return reject("Kachel \(receipt.target.sessionID.rawValue.uuidString) nicht offen")
        }
        let planMismatches = Self.plannedWorkerMismatches(receipt, session: session)
        guard planMismatches.isEmpty else { return reject("Session weicht vom Plan ab", planMismatches) }
        guard projectController.listedProjects.contains(where: {
            $0.id == session.projectID && projectController.isReachable($0)
        }) else { return reject("Projekt \(session.projectID.rawValue.uuidString) nicht gelistet/erreichbar") }
        return .bound(session)
    }
}

/// One field in which a planned worker and its live session (or parent) differ, for the refusal log.
/// Values are IDs, paths, model names and permission modes; never tokens or briefs.
struct WorkerLaunchMismatch: Equatable, Sendable, CustomStringConvertible {
    let field: String
    let plan: String
    let session: String

    init(_ field: String, plan: String, session: String) {
        self.field = field
        self.plan = plan
        self.session = session
    }

    var description: String {
        "\(field): plan=\(plan) session=\(session)"
    }

    static func list(_ fields: [(String, String, String)]) -> [Self] {
        fields.filter { $0.1 != $0.2 }.map { Self($0.0, plan: $0.1, session: $0.2) }
    }

    static func text(_ permissions: SessionPermissionConfiguration) -> String {
        "\(permissions.sandboxMode.rawValue)/\(permissions.approvalPolicy.rawValue)"
    }
}
