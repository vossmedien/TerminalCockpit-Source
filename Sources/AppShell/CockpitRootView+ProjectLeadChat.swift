import CodexAPI
import CoreDomain
import Foundation
import OrchestrationFeature
import PersistenceAPI
import SwiftUI

struct CockpitProjectLeadChatTarget: Identifiable {
    let project: PersistedProject
    let binding: ProjectLeadBinding?
    let assignmentID: UUID?
    var id: ProjectID {
        project.id
    }
}

extension CockpitRootView {
    func projectLeadHeader(_ projectID: ProjectID) -> some View {
        let binding = orchestration?.projectLead(for: projectID)
        let lead = binding.flatMap(projectLeadSession)
        let leadRecords = NativeInstructionJournal.shared.records.values.filter { record in
            record.receipt.projectLead == binding && binding != nil
        }
        return CockpitProjectLeadHeader(
            project: selectedProjectName ?? "Projekt", lead: lead,
            status: binding == nil ? automaticProjectLeadStatus(projectID) : projectLeadStatus(binding),
            candidates: workspaceSessions.filter { $0.projectID == projectID && $0.threadID?.isEmpty == false },
            contacts: (leadRecords + [automaticProjectLeadLaunchRecord(projectID)].compactMap(\.self))
                .sorted { $0.receipt.queuedAt > $1.receipt.queuedAt }.prefix(3).map(\.self),
            leadBinding: binding, historySourceKey: lead.map { historySource($0).referenceKey },
            unreadMessages: .shared,
            choose: bindProjectLead, chat: {
                guard let project = projectController.listedProjects.first(where: { $0.id == projectID })
                else { return }
                pendingProjectLeadChat = .init(
                    project: project, binding: binding,
                    assignmentID: orchestration?.state.settings.projectLeadAssignments?
                        .first(where: { $0.projectID == projectID })?.id,
                )
            },
            openSession: lead.map { session in { openRecentSession(session.id) } },
            repairConnection: repairProjectLeadConnection(binding: binding, lead: lead),
        ).id(projectID)
    }

    private func repairProjectLeadConnection(
        binding: ProjectLeadBinding?, lead: WorkspaceSession?,
    ) -> ((UUID) async throws -> String)? {
        guard let binding, let lead, !lead.isClaudeSession, !scopeStopped(lead),
              runtimeStore.runtime(for: lead.id)?.lifecycle.isRunning != true else { return nil }
        return { requestID in
            try await repairColdProjectLead(binding, lead: lead, requestID: requestID)
        }
    }

    func projectLeadChat(_ target: CockpitProjectLeadChatTarget) -> some View {
        Group {
            if projectController.listedProjects.contains(target.project),
               let binding = orchestration?.projectLead(for: target.project.id),
               let lead = projectLeadSession(binding) {
                projectLeadChatContent(binding, lead: lead)
            } else if target.binding == nil, projectLeadChatTargetIsCurrent(target) {
                CockpitProjectLeadChatView(
                    project: target.project.name, status: automaticProjectLeadStatus(target.project.id),
                    needsReopen: false, reopen: { _ in throw ProjectLeadBindingError.invalid }, conversation: {
                        CockpitProjectLeadFirstRequestView(
                            projectID: target.project.id,
                            receipt: automaticProjectLeadLaunchRecord(target.project.id)?.receipt,
                            send: { text, id in
                                await sendAutomaticProjectLeadRequest(
                                    text, projectID: target.project.id, requestID: id,
                                    sourceIsCurrent: { projectLeadChatTargetIsCurrent(target) },
                                )
                            }, deliveryState: instructionState,
                            queue: { queueProjectLeadMessage($0, projectID: target.project.id, requestID: $1) },
                        )
                    },
                )
            } else {
                projectLeadUnavailable(target)
            }
        }
        // A sheet does not reliably carry the window's environment.
        .environment(\.composerDictation, composerDictation)
    }

    private func projectLeadChatTargetIsCurrent(_ target: CockpitProjectLeadChatTarget) -> Bool {
        guard projectController.listedProjects.filter({ $0.id == target.project.id }) == [target.project],
              let controller = orchestration else { return false }
        if let binding = target.binding {
            return validProjectLeadChat(binding)
        }
        let assignments = (controller.state.settings.projectLeadAssignments ?? [])
            .filter { $0.projectID == target.project.id }
        guard assignments.count <= 1,
              target.assignmentID == nil || assignments.first?.id == target.assignmentID else { return false }
        guard let binding = controller.projectLead(for: target.project.id) else { return true }
        return target.assignmentID == nil || binding.id == target.assignmentID
    }

    private func automaticProjectLeadLaunchRecord(_ projectID: ProjectID) -> NativeInstructionRecord? {
        guard let controller = orchestration else { return nil }
        let assignments = (controller.state.settings.projectLeadAssignments ?? []).filter { $0.projectID == projectID }
        guard assignments.count == 1, let assignment = assignments.first, assignment.provisioning != nil,
              let record = NativeInstructionJournal.shared.records[assignment.id.uuidString],
              record.receipt.authorizationScope == ProjectLeadAssignment.instructionScope,
              record.receipt.target.projectID == projectID else { return nil }
        return record
    }

    private func projectLeadChatContent(_ binding: ProjectLeadBinding, lead: WorkspaceSession) -> some View {
        let source = historySource(lead)
        return CockpitProjectLeadChatView(
            project: lead.project, status: projectLeadStatus(binding),
            needsReopen: scopeStopped(lead) || runtimeStore.runtime(for: lead.id)?.lifecycle.isRunning != true,
            reopen: { id in try await reopenProjectLead(binding, requestID: id) },
            conversation: {
                CockpitProjectLeadReplyView(
                    receipt: NativeInstructionJournal.shared.records.values
                        .filter { $0.receipt.projectLead == binding }
                        .max { $0.receipt.queuedAt < $1.receipt.queuedAt }?.receipt,
                    activity: sidebarActivity(for: lead),
                    read: { receipt in try await readProjectLeadReply(receipt, binding: binding) },
                )
                projectLeadConversation(binding, lead: lead, source: source)
            },
        )
    }

    private func projectLeadConversation(
        _ binding: ProjectLeadBinding, lead: WorkspaceSession, source: CockpitSessionHistoryItem.Source,
    ) -> some View {
        CockpitProjectLeadConversationPresentation(
            source: source, inputAvailability: projectLeadChatInputAvailability(binding, lead: lead),
            read: { cursor in
                try Task.checkCancellation()
                guard validProjectLeadChat(binding) else { throw SummaryError.unavailable }
                let page = try await readChatHistoryPage(source, cursor: cursor)
                try Task.checkCancellation()
                guard validProjectLeadChat(binding) else { throw SummaryError.unavailable }
                CockpitProjectLeadUnreadMessages.shared.observeDetailPage(
                    page, for: binding, sourceKey: source.referenceKey, cursor: cursor,
                )
                return page
            },
            send: { text, reply, id in
                guard reply == nil || reply?.source.referenceKey == source.referenceKey else {
                    return .failed(detail: "Antwortbezug gehört zu einem anderen Thread.")
                }
                return await sendOrQueueProjectLeadMessage(
                    CockpitChatReplyPayload.make(text, reply: reply), binding: binding, requestID: id,
                )
            },
            deliveryState: instructionState, activity: { sidebarActivity(for: lead) },
            pendingRecords: {
                Self.projectLeadConversationRecords(
                    binding,
                    records: Array(NativeInstructionJournal.shared.records.values),
                )
            },
            openSession: { _ in
                guard validProjectLeadChat(binding) else { return }
                pendingProjectLeadChat = nil
                openRecentSession(lead.id)
            },
            draftKey: "project-lead|\(binding.projectID)|\(binding.id)|\(source.referenceKey)",
        ).id(source.referenceKey)
    }

    static func projectLeadConversationRecords(
        _ binding: ProjectLeadBinding, records: [NativeInstructionRecord],
    ) -> [NativeInstructionRecord] {
        records.filter {
            $0.senderIdentifier == SessionInputSender.user.rawValue
                && $0.receipt.projectLead == binding && binding.owns($0.receipt.target)
        }.sorted {
            $0.receipt.queuedAt == $1.receipt.queuedAt
                ? $0.receipt.intentID < $1.receipt.intentID : $0.receipt.queuedAt < $1.receipt.queuedAt
        }
    }

    func projectLeadChatInputAvailability(
        _ binding: ProjectLeadBinding, lead: WorkspaceSession,
    ) -> CockpitProjectLeadConversationPresentation.InputAvailability {
        guard validProjectLeadChat(binding),
              let threadID = lead.threadID, !threadID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .waiting(String(
                localized: "Der Projekt-Lead wird noch gebunden. Der Erstauftrag startet ihn sichtbar.",
                bundle: .main,
            ))
        }
        guard !scopeStopped(lead) else {
            return .waiting(String(
                localized: "Entwurf bleibt erhalten. Zum Senden den Originalthread fortsetzen.",
                bundle: .main,
            ))
        }
        guard runtimeStore.runtime(for: lead.id)?.lifecycle.isRunning == true else {
            return .queued(projectLeadQueuedReason(lead))
        }
        return .ready
    }

    func validProjectLeadChat(_ binding: ProjectLeadBinding) -> Bool {
        orchestration?.projectLead(for: binding.projectID) == binding && projectLeadSession(binding) != nil
    }

    func readProjectLeadReply(_ receipt: NativeInstructionReceipt, binding: ProjectLeadBinding) async throws
        -> CodexNativeTurnResult? {
        guard receipt.projectLead == binding, validProjectLeadChat(binding),
              let lead = projectLeadSession(binding), !lead.isClaudeSession,
              let sessionCommands, let turn = receipt.nativeTurnID,
              [.accepted, .resultSubmitted, .verified].contains(receipt.phase) else { return nil }
        let result = try await sessionCommands.nativeTurnResult(
            accountID: binding.accountID, threadID: binding.threadID, turnID: turn,
        )
        guard validProjectLeadChat(binding),
              NativeInstructionJournal.shared.records[receipt.intentID]?.receipt == receipt else {
            throw SummaryError.unavailable
        }
        return result
    }

    func reopenProjectLead(_ binding: ProjectLeadBinding, requestID: UUID) async throws -> String {
        guard validProjectLeadChat(binding), let session = projectLeadSession(binding) else {
            throw ProjectLeadBindingError.invalid
        }
        return try await reopenSessionForCoordinator(session, action: .init(
            kind: .reopenSession, handoffID: requestID.uuidString,
        ))
    }

    func projectLeadStatus(_ binding: ProjectLeadBinding?) -> String {
        guard let binding else { return "Projekt-Lead wird zugeordnet." }
        guard let lead = projectLeadSession(binding) else { return "Originalbindung nicht verfügbar · Lead prüfen." }
        if scopeStopped(lead) {
            return "Lead angehalten · Entwurf möglich; Senden erst nach Fortsetzen."
        }
        if case let .failed(failure) = lead.restoration {
            return failure.message
        }
        return projectLeadActivity(sidebarActivity(for: lead))
    }

    private func automaticProjectLeadStatus(_ projectID: ProjectID) -> String {
        switch orchestration?.projectLeadAssignmentStatus(for: projectID) {
        case .dormant: "Projekt-Lead bereit · startet beim Öffnen des Projektchats."
        case .provisioning: "Lead-Start offen · ursprünglicher Versuch wird geprüft."
        case .unresolved, .bound: "Lead-Zuordnung wird geprüft · Originalbindung bleibt erhalten."
        case .unassigned: "Projekt-Lead wird automatisch zugeordnet."
        case nil: "Projektkoordination noch nicht verfügbar."
        }
    }
}
