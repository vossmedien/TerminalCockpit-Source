import CoreDomain
import Foundation
import OrchestrationFeature

extension CockpitRootView {
    func dispatchWorkPackage(_ id: OrchestrationWorkPackageID, revision: Int) async -> String {
        guard isPrimaryWindow, didBootstrapWorkspace, !CockpitRunningSessionMemory.isTerminating else {
            return "Das Hauptfenster ist noch nicht bereit; keine Eingabe begonnen."
        }
        let intentID = WorkPackageInstruction.intentID(id)
        do {
            if let record = try await NativeInstructionJournal.shared.lookup(intentID) {
                return workPackageDispatchDetail(record.receipt)
            }
            guard let package = orchestration?.state.workPackages.first(where: { $0.id == id }),
                  package.revision == revision, package.status == .planned,
                  let prepared = workPackageDispatchPreparation(id) else {
                return "Der geplante Auftrag oder seine Sessionzuordnung hat sich geändert."
            }
            let readiness = await workPackageDispatchReadiness(prepared.session, package: package)
            if case let .reject(reason) = readiness {
                return reason
            }
            guard orchestration?.state.workPackages.first(where: { $0.id == id }) == package else {
                return "Der Auftrag hat sich während der Versandvorbereitung geändert."
            }
            let receipt = await enqueueNativeInstruction(
                intentID: intentID, payloadIdentity: workPackagePayloadIdentity(
                    prepared.instruction,
                    session: prepared.session,
                ),
                text: prepared.instruction.text, into: prepared.session,
                authorizationID: intentID, authorizationScope: WorkPackageInstruction.authorizationScope,
                workDraft: prepared.instruction.draft,
            )
            if case let .wait(reason) = readiness, receipt.phase == .waiting {
                return workPackageDispatchDetail(receipt) + "\n" + reason
            }
            return workPackageDispatchDetail(receipt)
        } catch {
            return "Der dauerhafte Versandbeleg ist nicht verfügbar; keine Eingabe begonnen."
        }
    }

    func workPackageNativeAuthorization(_ receipt: NativeInstructionReceipt) async -> NativeInstructionReadiness {
        guard isPrimaryWindow, didBootstrapWorkspace, !CockpitRunningSessionMemory.isTerminating else {
            return .wait("Das Hauptfenster wird noch wiederhergestellt.")
        }
        let record: NativeInstructionRecord
        do {
            guard let stored = try await NativeInstructionJournal.shared.lookup(receipt.intentID) else {
                return .wait("Die dauerhafte Versandabsicht wird noch verbunden.")
            }
            record = stored
        } catch { return .wait("Der dauerhafte Versandbeleg konnte noch nicht gelesen werden.") }
        guard record.receipt == receipt, let draft = record.workDraft,
              receipt.authorizationScope == WorkPackageInstruction.authorizationScope,
              receipt.authorizationID == receipt.intentID,
              receipt.intentID == WorkPackageInstruction.intentID(draft.workPackageID),
              let prepared = workPackageDispatchPreparation(draft.workPackageID),
              let package = orchestration?.state.workPackages.first(where: { $0.id == draft.workPackageID }),
              package.status == .planned, prepared.instruction.draft == draft,
              prepared.instruction.text == record.text,
              Self.nativeInstructionPayloadDigest(
                  payloadIdentity: workPackagePayloadIdentity(prepared.instruction, session: prepared.session),
                  text: prepared.instruction.text,
              ) == receipt.payloadDigest else {
            return .reject("Der gespeicherte Auftrag oder seine Berechtigungen wurden geändert; kein erneuter Versand.")
        }
        return await workPackageDispatchReadiness(
            prepared.session, package: package, awaitingSubmission: receipt.phase == .sending,
        )
    }

    private func workPackageDispatchPreparation(_ id: OrchestrationWorkPackageID)
        -> (instruction: WorkPackageInstruction, session: WorkspaceSession)? {
        guard let controller = orchestration,
              let package = controller.state.workPackages.first(where: { $0.id == id }),
              let task = controller.state.tasks.first(where: { $0.id == package.parentTaskID }),
              controller.state.settings.selectedSessions.contains(package.owner),
              let session = workspaceSessions.first(where: { $0.id == package.owner.sessionID }),
              session.accountID == package.owner.accountID, session.projectID == package.owner.projectID,
              session.threadID == package.owner.threadID,
              let context = controller.currentContext(forSession: session.id),
              context.permissions == session.permissions,
              context.workingDirectory.standardizedFileURL.path == URL(fileURLWithPath: session.path)
              .standardizedFileURL.path,
              let instruction = try? WorkPackageInstruction(package: package, task: task, context: context)
        else { return nil }
        return (instruction, session)
    }

    private func workPackageDispatchDetail(_ receipt: NativeInstructionReceipt) -> String {
        let status = switch receipt.phase {
        case .waiting: "Dauerhaft vorgemerkt; wartet auf eine freie native Session."
        case .sending: "Versand läuft; kein zweiter Auftrag wird erzeugt."
        case .submitted: "Eingabe zugestellt; native Annahme noch offen."
        case .accepted: "Native Annahme belegt; Ergebnis noch offen."
        case .resultSubmitted: "Native Antwort vorgelegt; fachliche Abnahme offen."
        case .verified: "Versandbeleg abgeschlossen."
        case .unknown: "Versand ungeklärt; keine automatische Wiederholung."
        case .failed: "Versand fehlgeschlagen; keine automatische Wiederholung."
        case .rejected: "Versand verworfen; für einen neuen Auftrag ein neues Arbeitspaket anlegen."
        }
        return status + "\nVersandbeleg: " + receipt.receiptID.uuidString
            + (receipt.detail.map { "\n" + $0 } ?? "")
    }

    func workPackageDispatchStatus(_ id: OrchestrationWorkPackageID) -> WorkPackageDispatchStatus? {
        NativeInstructionJournal.shared.records[WorkPackageInstruction.intentID(id)]
            .map { .init(phase: $0.receipt.phase, detail: workPackageDispatchDetail($0.receipt)) }
    }

    private func workPackagePayloadIdentity(
        _ instruction: WorkPackageInstruction,
        session: WorkspaceSession,
    ) -> String {
        let identity = [instruction.payloadIdentity, session.model, session.reasoning]
        return ((try? JSONEncoder().encode(identity)) ?? Data()).base64EncodedString()
    }
}
