import CoreDomain
import Foundation
import OrchestrationFeature

extension CockpitRootView {
    /// Do not rebind a recipient with input that may already have reached the native side. A
    /// waiting input follows the same lead to its other account instead (see
    /// `carryAccountTransferredLeadInputs`), so an exhausted lead can still be moved. A transfer
    /// that drops the conversation keeps the strict rule.
    func requireAccountTransferLeadInputClear(_ source: WorkspaceSession, allowsCarry: Bool = true) throws {
        guard let binding = accountTransferLeadBinding(source) else { return }
        if let pending = Self.blockingAccountTransferLeadInput(
            NativeInstructionJournal.shared.records.values.map(\.receipt), binding: binding,
            allowsCarry: allowsCarry,
        ) {
            throw SessionAccountTransferError(
                .leadInput, "Originaleingabe \(pending.intentID) ist \(pending.phase.rawValue); bleibt erhalten.",
            )
        }
    }

    /// The binding an account transfer would leave: same lead, thread and history, other auth.
    func accountTransferLeadBinding(_ source: WorkspaceSession) -> ProjectLeadBinding? {
        guard let binding = orchestration?.projectLead(for: source.projectID),
              binding.sessionID == source.id, binding.accountID == source.accountID,
              binding.historyAccountID == source.effectiveHistoryAccountID,
              binding.threadID == source.threadID else { return nil }
        return binding
    }

    /// Any lead input that is not settled, including one that follows an account transfer.
    static func pendingAccountTransferLeadInput(
        _ receipts: [NativeInstructionReceipt], binding: ProjectLeadBinding,
    ) -> NativeInstructionReceipt? {
        receipts.first {
            $0.projectLead == binding && [.waiting, .sending, .submitted, .unknown].contains($0.phase)
        }
    }

    /// A send in flight or with an unproven outcome cannot follow. Everything else waits its turn.
    static func blockingAccountTransferLeadInput(
        _ receipts: [NativeInstructionReceipt], binding: ProjectLeadBinding, allowsCarry: Bool = true,
    ) -> NativeInstructionReceipt? {
        receipts.first {
            $0.projectLead == binding
                && [.waiting, .sending, .submitted, .unknown].contains($0.phase)
                && !(allowsCarry && $0.followsAccountTransfer)
        }
    }

    func rebindAccountTransferredProjectLead(from source: WorkspaceSession, to target: WorkspaceSession) async throws {
        do {
            try requireAccountTransferLeadInputClear(source)
            let original = accountTransferLeadBinding(source)
            try await rebindTransferredProjectLead(from: source, to: target)
            await carryAccountTransferredLeadInputs(from: original, to: target)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as SessionAccountTransferError {
            throw SessionAccountTransferError(
                .leadBinding, "Das Accountziel ist gespeichert. " + error.localizedDescription,
            )
        } catch {
            throw SessionAccountTransferError(.leadBinding, "Accountziel gespeichert; Lead-Zielbindung unbestätigt.")
        }
    }

    /// The conversation moves with its tile; its unsent input follows under the same intent, so a
    /// scoped notice keeps its authorization and the old conversation never receives it later.
    func carryAccountTransferredLeadInputs(from original: ProjectLeadBinding?, to target: WorkspaceSession) async {
        guard let original,
              let current = Self.accountTransferDestination(
                  from: original, to: orchestration?.projectLead(for: target.projectID),
                  account: target.accountID,
              ) else { return }
        let journal = NativeInstructionJournal.shared
        for record in Self.accountTransferCarryInputs(Array(journal.records.values), from: original) {
            do {
                _ = try await journal.rebindAccount(record.receipt.intentID, to: current)
            } catch {
                CockpitOrchestrationLog.logger.error(
                    "account transfer left lead input \(record.receipt.intentID, privacy: .public) unchanged",
                )
            }
        }
    }

    /// The lead an input follows: same lead, thread and history, only the active account moved.
    static func accountTransferDestination(
        from original: ProjectLeadBinding?, to current: ProjectLeadBinding?, account: AccountID,
    ) -> ProjectLeadBinding? {
        guard let original, let current, original.accountID != account,
              current.id == original.id, current.projectID == original.projectID,
              current.sessionID == original.sessionID,
              current.historyAccountID == original.historyAccountID,
              current.threadID == original.threadID, current.accountID == account
        else { return nil }
        return current
    }

    /// The old lead's unsent inputs; a sent one keeps its account and is never redirected.
    static func accountTransferCarryInputs(
        _ records: [NativeInstructionRecord], from original: ProjectLeadBinding,
    ) -> [NativeInstructionRecord] {
        records.filter { $0.receipt.projectLead == original && $0.receipt.phase == .waiting }
    }
}
