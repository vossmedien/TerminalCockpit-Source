import CockpitInboxFeature
import CodexAPI
import CompanionAPI
import CoreDomain
import CryptoKit
import Foundation
import ReleaseChannelFeature

/// Bounded read-only result publication for project-lead turns initiated by the paired iPhone.
@MainActor
final class CockpitCompanionProjectLeadReplies {
    struct Candidate: Equatable {
        let intentID: String
        let commandID: UUID
        let turnID: String
        let binding: CompanionSessionBinding
        var projectRequest: CompanionProjectChatRequest?
    }

    private struct Entry {
        var candidate: Candidate
        var message: CompanionChatMessage?
        var attemptedAt = Date.distantPast
        var generation = UUID()
        var task: Task<Void, Never>?
    }

    static let shared = CockpitCompanionProjectLeadReplies()
    static let maximumConcurrentReads = 2
    private var entries: [String: Entry] = [:]

    func refresh(
        _ candidates: [Candidate], now: Date = Date(),
        read: @escaping @MainActor (Candidate) async -> CompanionChatMessage?,
    ) {
        let current = Dictionary(candidates.map { ($0.intentID, $0) }, uniquingKeysWith: { first, _ in first })
        for (intentID, entry) in entries where current[intentID] != entry.candidate {
            entry.task?.cancel()
            entries[intentID] = nil
        }
        let slots = Self.maximumConcurrentReads - entries.values.lazy.filter { $0.task != nil }.count
        guard slots > 0 else { return }
        var started = 0
        for candidate in candidates {
            if let entry = entries[candidate.intentID] {
                guard entry.task == nil, entry.message == nil,
                      now.timeIntervalSince(entry.attemptedAt) >= 15 else { continue }
            }
            startRead(candidate, now: now, read: read)
            started += 1
            if started == slots {
                break
            }
        }
    }

    func messages() -> [CompanionChatMessage] {
        entries.values.compactMap(\.message).sorted { $0.createdAt < $1.createdAt }
    }

    private func startRead(
        _ candidate: Candidate, now: Date, read: @escaping @MainActor (Candidate) async -> CompanionChatMessage?,
    ) {
        let generation = UUID()
        var entry = entries[candidate.intentID] ?? Entry(candidate: candidate)
        entry.candidate = candidate
        entry.attemptedAt = now
        entry.generation = generation
        entry.task = Task { [weak self] in
            let message = await read(candidate)
            guard !Task.isCancelled else { return }
            self?.finish(message, candidate: candidate, generation: generation)
        }
        entries[candidate.intentID] = entry
    }

    private func finish(_ message: CompanionChatMessage?, candidate: Candidate, generation: UUID) {
        guard var entry = entries[candidate.intentID], entry.candidate == candidate,
              entry.generation == generation else {
            return
        }
        if let message, message.role == .coordinator, message.inReplyTo == candidate.commandID,
           message.targetBinding == candidate.binding,
           message.projectRequest == candidate.projectRequest,
           !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            entry.message = message
        }
        entry.task = nil
        entries[candidate.intentID] = entry
    }
}

extension CockpitRootView {
    /// Starts at most two read-only original-turn lookups. Missing, stale or changed bindings publish nothing.
    func refreshCompanionProjectLeadReplies(now: Date = Date()) {
        refreshBoundCompanionProjectFeedback()
        let candidates = NativeInstructionJournal.shared.records.values.compactMap { record ->
            CockpitCompanionProjectLeadReplies.Candidate? in
            let receipt = record.receipt
            // Other intent namespaces cannot match either original phone-command path.
            guard receipt.intentID == receipt.receiptID.uuidString else { return nil }
            guard let lead = receipt.projectLead ?? orchestration?.projectLead(for: receipt.target.projectID),
                  let session = projectLeadSession(lead),
                  let binding = companionPublishedBinding(for: session, now: now) else { return nil }
            let assignments = (orchestration?.state.settings.projectLeadAssignments ?? [])
                .filter { $0.id == receipt.receiptID && $0.projectID == receipt.target.projectID }
            let assignment = assignments.count == 1 ? assignments.first : nil
            let id = assignment?.provisioning?.requestID ?? receipt.receiptID
            let bridge = CockpitCompanion.shared.bridge
            let request = bridge.originalProjectRequest(of: id)
            var original = bridge.originalTargetBinding(of: id) ?? bridge.originalProjectReceipt(of: id)?.binding
            if let request {
                guard let target = Self.companionProjectOriginalBinding(
                    receipt, binding: binding, commandID: id, original: original,
                    request: request, assignment: assignment, now: now,
                ) else { return nil }
                var proof = CockpitCompanionProjectDetails.receipt(receipt, commandID: id, target: target)
                proof.projectRequest = request
                if bridge.originalProjectReceipt(of: id) != proof {
                    let accepted = [.accepted, .resultSubmitted, .verified].contains(receipt.phase)
                    let reason: CompanionCommandResult.Reason? = accepted ? nil
                        : receipt.phase == .rejected ? .notPermitted
                        : receipt.phase == .failed ? .failed : .alreadyProcessed
                    _ = bridge.settleWaitingCommand(id, reason: reason, detail: receipt.detail, receipt: proof)
                }
                guard bridge.originalProjectReceipt(of: id) == proof else { return nil }
                original = target
            }
            return Self.companionProjectReplyCandidate(
                receipt, binding: binding, commandID: id,
                original: original, request: request, assignment: assignment, now: now,
            )
        }.sorted { $0.intentID < $1.intentID }
        CockpitCompanionProjectLeadReplies.shared.refresh(candidates, now: now) { candidate in
            await companionProjectLeadReply(candidate)
        }
    }

    func companionProjectLeadReplyMessages() -> [CompanionChatMessage] {
        CockpitCompanionProjectLeadReplies.shared.messages()
    }

    private func companionProjectLeadReply(
        _ candidate: CockpitCompanionProjectLeadReplies.Candidate,
    ) async -> CompanionChatMessage? {
        guard let record = NativeInstructionJournal.shared.records[candidate.intentID],
              let lead = record.receipt.projectLead ?? orchestration?.projectLead(for: record.receipt.target.projectID),
              record.receipt.receiptID.uuidString == candidate.intentID,
              record.receipt.nativeTurnID == candidate.turnID,
              validProjectLeadChat(lead), let session = projectLeadSession(lead), !session.isClaudeSession,
              let sessionCommands,
              let first = await originalCompanionBinding(for: session, expectedLeadBindingID: lead.id),
              candidate.binding.sameOriginalRevision(as: first) else { return nil }
        guard let result = try? await sessionCommands.nativeTurnResult(
            accountID: lead.accountID, threadID: lead.threadID, turnID: candidate.turnID,
        ),
            result.lookup == .found, result.status == .completed,
            result.threadID == lead.threadID, result.turnID == candidate.turnID,
            result.answerCoverage == .explicitFinal,
            let text = result.answer?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
            let second = await originalCompanionBinding(for: session, expectedLeadBindingID: lead.id),
            candidate.binding.sameOriginalRevision(as: second),
            validProjectLeadChat(lead),
            NativeInstructionJournal.shared.records[candidate.intentID]?.receipt == record.receipt else {
            return nil
        }
        var message = CompanionChatMessage(
            messageID: Self.companionProjectLeadReplyID(intentID: candidate.intentID, turnID: candidate.turnID),
            role: .coordinator, source: .mac,
            text: result.answerClipped ? text + "\n\nAntwortausschnitt · vollständigen Verlauf am Mac lesen." : text,
            createdAt: result.observedAt,
            turnID: UUID(uuidString: candidate.turnID),
        )
        message.inReplyTo = candidate.commandID
        message.targetBinding = candidate.binding
        message.projectRequest = candidate.projectRequest
        return message
    }

    static func companionProjectOriginalBinding(
        _ receipt: NativeInstructionReceipt, binding: CompanionSessionBinding, commandID: UUID,
        original: CompanionSessionBinding?, request: CompanionProjectChatRequest?,
        assignment: ProjectLeadAssignment?, now: Date,
    ) -> CompanionSessionBinding? {
        guard binding.isCurrent(now: now),
              receipt.target.engineIdentifier == "codex",
              receipt.target.projectID.rawValue == binding.projectID,
              receipt.target.sessionID.rawValue == binding.sessionID,
              receipt.target.accountID.rawValue == binding.accountID,
              (receipt.target.threadID ?? receipt.observedThreadID) == binding.threadID,
              receipt.dispatchRuntimeRevision == binding.frontendGeneration else { return nil }
        if let lead = receipt.projectLead {
            guard lead.owns(receipt.target), lead.id == binding.leadBindingID,
                  lead.historyAccountID.rawValue == binding.historyAccountID else { return nil }
        }
        if let request {
            guard let assignment, assignment.id == request.assignmentID, assignment.id == receipt.receiptID,
                  assignment.projectID.rawValue == request.projectID,
                  assignment.provisioning?.requestID == commandID,
                  assignment.provisioning?.sessionID == assignment.provisioningSessionID,
                  assignment.provisioning?.sessionID.rawValue == binding.sessionID,
                  receipt.intentID == assignment.id.uuidString, receipt.launchState == .bound,
                  receipt.authorizationScope == ProjectLeadAssignment.instructionScope,
                  receipt.authorizationID == receipt.intentID,
                  receipt.launchPlan?.handoffID == assignment.id.uuidString,
                  receipt.launchPlan?.workingDirectory == request.projectPath,
                  request.revision == assignment.id.uuidString, request.contains(binding),
                  binding.leadBindingID == assignment.id,
                  binding.historyAccountID == receipt.target.accountID.rawValue else { return nil }
        } else {
            guard commandID == receipt.receiptID, receipt.intentID == commandID.uuidString,
                  let lead = receipt.projectLead, lead.id == binding.leadBindingID,
                  lead.historyAccountID.rawValue == binding.historyAccountID, original != nil else { return nil }
        }
        guard original.map({ $0.sameOriginalRevision(as: binding, now: now) }) ?? (request != nil)
        else { return nil }
        return original ?? binding
    }

    private static func companionProjectLeadReplyID(intentID: String, turnID: String) -> UUID {
        let digest = SHA256.hash(data: Data("project-lead-reply/v1|\(intentID)|\(turnID)".utf8))
        let bytes = Array(digest.prefix(16))
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15],
        ))
    }
}

private extension CompanionSessionBinding {
    /// Publication freshness belongs to the live observation; the reply keeps the original command binding.
    func sameOriginalRevision(as current: Self, now: Date = Date()) -> Bool {
        isValid && current.isCurrent(now: now)
            && projectID == current.projectID && projectPath == current.projectPath
            && sessionID == current.sessionID && accountID == current.accountID
            && historyAccountID == current.historyAccountID && threadID == current.threadID
            && frontendGeneration == current.frontendGeneration && backendGeneration == current.backendGeneration
            && revision == current.revision && leadBindingID == current.leadBindingID
    }
}
