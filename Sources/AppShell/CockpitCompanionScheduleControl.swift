import AutomationDomain
import CompanionAPI
import Foundation
import SchedulingFeature

/// Root supplies the original ledger-authenticated command, request ID and fresh synchronous fences.
/// `authorize` rechecks the original steer permit, pairing, expiry, access, STOP and reserve.
/// `currentBinding` reads the current source identity thread-safely, including separate F/B generations.
/// This composes the existing controller; it advertises no capability and owns no queue or retry.
@MainActor
enum CockpitCompanionScheduleControl {
    static func execute(
        _ command: CompanionCommand, controller: SchedulingController, persistence: any SchedulingPersistence,
        authenticatedRequestID: UUID,
        authorize: @escaping @Sendable () throws -> Void,
        currentBinding: @escaping @Sendable () -> CompanionSessionBinding?,
    ) async -> CompanionCommandResult {
        guard command.action == .manageSchedule, command.commandID == authenticatedRequestID,
              let original = command.targetBinding, let mutation = command.scheduleMutation
        else { return result(command, phase: "rejected", reason: .malformed, detail: "Originaler Terminauftrag fehlt.")
        }
        if let rejection = CompanionCommandValidator.rejection(for: command, level: .steer, alreadyProcessed: false) {
            return result(command, phase: "rejected", reason: rejection, detail: "Originaler Terminauftrag abgelehnt.")
        }
        let validate = authorization(command, original: original, authorize: authorize, currentBinding: currentBinding)
        do { try validate() } catch {
            return result(command, phase: "rejected", reason: .notPermitted, detail: "Originalfreigabe nicht aktuell.")
        }
        let action: ScheduledAction?
        do { action = try await originalAction(mutation, projectID: original.projectID, persistence: persistence) }
        catch { return result(command, phase: "rejected", reason: .failed, detail: "Originalplan nicht lesbar.") }
        guard let action else {
            return result(
                command,
                phase: "rejected",
                reason: .targetGone,
                detail: "Originalplan oder Projekt geändert.",
            )
        }
        do {
            if mutation.operation == "runNow" {
                let run = try await controller.runNow(action, requestID: command.commandID, authorize: validate)
                return runResult(command, run: run)
            }
            try await mutate(action, mutation: mutation, controller: controller, authorize: validate)
            return result(command, phase: "verified", reason: nil, detail: "Planänderung in SQLite bestätigt.")
        } catch {
            // Once a write was attempted, its absence is not inferred from a thrown error.
            return result(
                command,
                phase: "unknown",
                reason: .alreadyProcessed,
                detail: "Planwirkung unbestätigt; Originalauftrag am Mac abgleichen, nicht erneut senden.",
            )
        }
    }

    private static func originalAction(
        _ mutation: CompanionScheduleMutation, projectID: UUID, persistence: any SchedulingPersistence,
    ) async throws -> ScheduledAction? {
        guard let action = try await persistence.schedule(id: mutation.scheduleID),
              action.revision == mutation.expectedRevision, action.authority.requestID == mutation.authorityID,
              self.projectID(action.target) == projectID else { return nil }
        return action
    }

    private static func authorization(
        _ command: CompanionCommand, original: CompanionSessionBinding,
        authorize: @escaping @Sendable () throws -> Void,
        currentBinding: @escaping @Sendable () -> CompanionSessionBinding?,
    ) -> @Sendable () throws -> Void {
        {
            try Task.checkCancellation()
            try authorize()
            guard currentBinding().map({ original.matches($0) }) == true,
                  CompanionCommandValidator.rejection(for: command, level: .steer, alreadyProcessed: false) == nil
            else { throw CompanionEnvelopeFailure.invalidIdentity }
        }
    }

    private static func mutate(
        _ original: ScheduledAction, mutation: CompanionScheduleMutation, controller: SchedulingController,
        authorize: @escaping @Sendable () throws -> Void,
    ) async throws {
        switch mutation.operation {
        case "pause": _ = try await controller.setStatus(.paused, for: original, authorize: authorize)
        case "resume", "restore": _ = try await controller.setStatus(.active, for: original, authorize: authorize)
        case "archive": _ = try await controller.setStatus(.archived, for: original, authorize: authorize)
        case "skipNext": _ = try await controller.skipNext(original, authorize: authorize)
        case "edit":
            var changed = original
            guard let title = mutation.title, let instruction = mutation.instruction else {
                throw CompanionEnvelopeFailure.invalidIdentity
            }
            changed.title = title
            changed.instruction = instruction
            if let updated = mutation.rule {
                changed.rule = try rule(updated)
            }
            _ = try await controller.save(changed, expectedRevision: original.revision, authorize: authorize)
        default: throw CompanionEnvelopeFailure.invalidIdentity
        }
    }

    private static func rule(_ input: CompanionScheduleRule) throws -> ScheduleRule {
        guard input.isValid else { throw CompanionEnvelopeFailure.invalidIdentity }
        switch input.kind {
        case "once": if let instant = input.instant {
                return .once(instant)
            }
        case "interval": if let seconds = input.seconds, let instant = input.instant {
                return .interval(seconds: seconds, anchor: instant)
            }
        default: return try clockRule(input)
        }
        throw CompanionEnvelopeFailure.invalidIdentity
    }

    private static func clockRule(_ input: CompanionScheduleRule) throws -> ScheduleRule {
        guard let hour = input.hour, let minute = input.minute else { throw CompanionEnvelopeFailure.invalidIdentity }
        switch input.kind {
        case "daily": return .daily(hour: hour, minute: minute)
        case "weekly": if let weekdays = input
            .weekdays {
                return .weekly(weekdays: weekdays, hour: hour, minute: minute)
            }
        case "monthly": if let day = input.day {
                return .monthly(day: day, hour: hour, minute: minute)
            }
        default: break
        }
        throw CompanionEnvelopeFailure.invalidIdentity
    }

    private static func projectID(_ target: ScheduledTarget) -> UUID? {
        switch target {
        case let .session(session): session.projectID.rawValue
        case let .project(project): project.rawValue
        case let .orchestrator(project): project?.rawValue
        }
    }

    private static func runResult(_ command: CompanionCommand, run: ScheduledRun) -> CompanionCommandResult {
        let terminalFailure = [.failed, .missed, .cancelled].contains(run.status)
        let unknown = run.status == .deliveryUnknown
        var outcome = result(
            command, phase: terminalFailure ? "rejected" : unknown ? "unknown" : "accepted",
            reason: terminalFailure ? .failed : unknown ? .alreadyProcessed : nil,
            detail: "Originalrun \(run.id): \(run.status.rawValue). Startannahme ist kein nativer Abschluss.",
        )
        outcome.receipt?.scheduleRunID = run.id
        outcome.receipt?.nativeReceiptID = run.receiptID
        outcome.receipt?.waitReason = run.reason
        return outcome
    }

    private static func result(
        _ command: CompanionCommand, phase: String, reason: CompanionCommandResult.Reason?, detail: String,
    ) -> CompanionCommandResult {
        var receipt = command.targetBinding.map {
            CompanionCommandReceipt(
                commandID: command.commandID, binding: $0, intentID: command.commandID.uuidString,
                phase: phase, updatedAt: Date(),
            )
        }
        receipt?.source = "SchedulingController/SQLite · Planverwaltung"
        receipt?.actionSlotID = command.scheduleMutation?.scheduleID.uuidString
        receipt?.waitReason = phase == "unknown" ? detail : nil
        receipt?.nextAction = phase == "unknown" ? "Originalen Macrun abgleichen; kein Retry" : nil
        return .init(
            commandID: command.commandID, outcome: reason == nil ? .executed : .rejected, reason: reason,
            handledAt: Date(), detail: detail, receipt: receipt, targetBinding: command.targetBinding,
        )
    }
}
