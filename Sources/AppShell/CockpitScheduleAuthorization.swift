import AutomationDomain
import CockpitInboxFeature
import CoreDomain
import Foundation
import PersistenceAPI
import SchedulingFeature

/// Revalidates queued automation against its persisted plan immediately before native input.
@MainActor
final class CockpitScheduleAuthorization {
    typealias Check = @MainActor @Sendable (
        ScheduledAction, ScheduledRun, NativeInstructionReceipt,
    ) async -> NativeInstructionReadiness

    private let persistence: any SchedulingPersistence
    private let nativeInstructions: (any NativeInstructionPersistence)?
    private let scheduling: SchedulingController?
    var liveCheck: Check?
    var instructionLiveCheck: Check?

    init(
        persistence: any SchedulingPersistence, nativeInstructions: (any NativeInstructionPersistence)? = nil,
        scheduling: SchedulingController? = nil,
    ) {
        self.persistence = persistence
        self.nativeInstructions = nativeInstructions
        self.scheduling = scheduling
    }

    func readiness(for receipt: NativeInstructionReceipt, now: Date = Date()) async -> NativeInstructionReadiness {
        if receipt.authorizationScope == ScheduledOrchestratorInstruction.authorizationScope {
            return await instructionReadiness(receipt, now: now)
        }
        guard let id = receipt.authorizationID, id == receipt.intentID else {
            return .reject("Der gespeicherte Planauftrag ist nicht eindeutig zugeordnet.")
        }
        do {
            guard let run = try await persistence.scheduledRun(id: id), !run.status.isTerminal,
                  let action = try await persistence.schedule(id: run.scheduleID),
                  action.status == .active || (run.manualRequestID != nil && action.status == .paused),
                  action.revision == run.scheduleRevision,
                  action.target == run.actionSnapshot.target,
                  action.sessionContext == run.actionSnapshot.sessionContext,
                  action.instruction == run.actionSnapshot.instruction,
                  action.mailSelection == run.actionSnapshot.mailSelection,
                  action.mailWorkRequest == run.actionSnapshot.mailWorkRequest,
                  action.authority == run.actionSnapshot.authority,
                  action.execution == run.actionSnapshot.execution else {
                return .reject("Der Plan wurde geändert, pausiert oder entfernt.")
            }
            guard max(now, Date()) <= run.claimedAt.addingTimeInterval(Double(action.deliveryWindowSeconds)) else {
                return .reject("Das Zustellungsfenster dieses Auftrags ist abgelaufen.")
            }
            guard targetMatches(receipt.target, action: action) else {
                return .reject("Die Zielidentität gehört nicht zum gespeicherten Auftrag.")
            }
            guard let liveCheck else { return .wait("Die Ausführung wird nach dem Neustart verbunden.") }
            return await liveCheck(action, run, receipt)
        } catch {
            return .wait("Der aktuelle Plan konnte noch nicht geprüft werden.")
        }
    }

    private func instructionReadiness(
        _ receipt: NativeInstructionReceipt, now: Date,
    ) async -> NativeInstructionReadiness {
        guard let id = receipt.authorizationID, let nativeInstructions, let scheduling else {
            return .wait("Der ursprüngliche Zeitplangrant wird noch verbunden.")
        }
        do {
            guard let record = try await nativeInstructions.nativeInstruction(intentID: receipt.intentID),
                  record.receipt == receipt, record.senderIdentifier == SessionInputSender.orchestrator.rawValue,
                  CockpitRootView.nativeInstructionPayloadDigest(
                      payloadIdentity: receipt.launchPlan?.contractDigest
                          ?? (receipt.goalRequest == nil ? "orchestrator-message/v1" : "orchestrator-goal/v1"),
                      text: record.text,
                  ) == receipt.payloadDigest,
                  let run = try await persistence.scheduledRun(id: id),
                  ScheduledOrchestratorInstruction.permitsExecution(receipt, run: run) else {
                return .reject("Die Eingabe gehört nicht zum ursprünglichen gespeicherten Zeitplanlauf.")
            }
            try await scheduling.requireInstructionExecutionAuthorization(receipt, run: run, now: now)
            guard let instructionLiveCheck else {
                return .wait("Die gebundene native Ausführung wird noch verbunden.")
            }
            let readiness = await instructionLiveCheck(run.actionSnapshot, run, receipt)
            guard try await nativeInstructions.nativeInstruction(intentID: receipt.intentID) == record else {
                return .reject("Der ursprüngliche Eingabebeleg wurde inzwischen geändert.")
            }
            // The live check may await a native read. Renew SQL authority after it, before transport.
            try await scheduling.requireInstructionExecutionAuthorization(receipt, run: run, now: now)
            return readiness
        } catch ScheduledInstructionAuthorizationError.invalidated {
            return .reject("Der ursprüngliche Zeitplan ist geändert, beendet oder nicht mehr freigegeben.")
        } catch {
            return .wait("Der aktuelle Zeitplangrant konnte noch nicht exklusiv geprüft werden.")
        }
    }

    private func targetMatches(_ target: NativeInstructionTarget, action: ScheduledAction) -> Bool {
        switch action.target {
        case let .session(expected):
            target.sessionID == expected.sessionID && target.projectID == expected.projectID
                && target.accountID == expected.accountID && target.threadID == expected.threadID
        case let .project(id):
            target
                .projectID == id &&
                (action.execution.accountID == nil || action.execution.accountID == target.accountID)
        case let .orchestrator(projectID):
            projectID == nil || projectID == target.projectID
        }
    }
}
