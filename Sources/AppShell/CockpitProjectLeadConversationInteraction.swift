import CockpitInboxFeature
import CodexAPI
import CoreDomain
import Foundation
import ReleaseChannelFeature
import SwiftUI

extension CockpitProjectLeadConversationPresentation {
    static func projectedPending(
        source: CockpitSessionHistoryItem.Source, records: [NativeInstructionRecord],
        history: [CockpitSessionHistoryItem] = [],
    ) -> [CockpitSessionHistoryItem] {
        var nativeUsers = history.filter {
            guard case .native(role: .user, retainedID: _) = $0.origin else { return false }
            return $0.source.referenceKey == source.referenceKey && $0.source.projectKey == source.projectKey
        }.sorted { $0.time.date < $1.time.date }
        return records.compactMap { record in
            // A journal phase alone never removes the user's message. Old identical text and
            // first-observed timestamps cannot prove that the native history contains this input.
            if let index = nativeUsers.firstIndex(where: { nativeHistoryContains(record, item: $0) }) {
                nativeUsers.remove(at: index)
                return nil
            }
            return CockpitSessionHistoryItem(
                source: source,
                origin: .outgoing(commandID: record.receipt.receiptID, delivery: delivery(for: record.receipt)),
                time: .native(record.receipt.queuedAt),
                // swiftlint:disable:next line_length
                markdown: "\(String(localized: "Receipt-ID", bundle: .main)): \(record.receipt.receiptID.uuidString)\n\(String(localized: "Intent-ID", bundle: .main)): \(record.receipt.intentID)\n\n\(record.text)",
            )
        }
    }

    private static func nativeHistoryContains(
        _ record: NativeInstructionRecord, item: CockpitSessionHistoryItem,
    ) -> Bool {
        guard record.receipt.sendingAt != nil,
              [.sending, .submitted, .accepted, .resultSubmitted, .verified, .unknown].contains(record.receipt.phase),
              case .native(role: .user, retainedID: _) = item.origin,
              case let .native(date) = item.time,
              date >= record.receipt.queuedAt,
              item.markdown == record.text else { return false }
        return true
    }

    /// Native submission/acceptance can advance without a busy turn changing its sidebar status.
    /// Wait-reason refreshes alone do not read history again.
    static func historyRefreshKey(_ records: [NativeInstructionRecord]) -> [String] {
        records.compactMap {
            let receipt = $0.receipt
            guard [.submitted, .accepted, .resultSubmitted, .verified, .unknown].contains(receipt.phase)
            else { return nil }
            return "\(receipt.receiptID)|\(receipt.phase)|\(receipt.nativeTurnID ?? "")"
        }.sorted()
    }

    static func delivery(for receipt: NativeInstructionReceipt) -> CockpitSessionHistoryItem.Delivery {
        // A message the project's lead handed on was not refused here: the new lead got it.
        if receipt.forwardedTo != nil {
            return .init(phase: .forwarded, detail: receipt.detail)
        }
        let phase: CockpitSessionHistoryItem.Delivery.Phase = switch receipt.phase {
        case .waiting: .waitingForInput
        case .sending, .submitted: .sending
        case .accepted, .resultSubmitted, .verified: .delivered
        case .unknown: .unclear
        case .rejected, .failed: .failed
        }
        return .init(phase: phase, detail: receipt.detail)
    }

    func setQuery(_ text: String) {
        let finishedSearch = !history.query.isEmpty && text.isEmpty
        history.query = text
        if isSearchingAll {
            readTask?.cancel()
        }
        if finishedSearch {
            refresh()
        }
    }

    func load(all: Bool, resets: Bool = false) {
        let previous = readTask
        previous?.cancel()
        readTask = Task {
            await previous?.value
            guard !Task.isCancelled else { return }
            if resets {
                history.reset()
            }
            isSearchingAll = all
            defer { isSearchingAll = false }
            await history.load(source: source, all: all, read: read)
        }
    }

    func searchEarlier() {
        if history.query.nonEmptyTrimmed != nil, !history.isComplete {
            load(all: true)
        } else {
            history.move(1)
        }
    }

    func refresh() {
        load(all: false, resets: true)
    }

    func submit(_ text: String) {
        guard inputAvailability.allowsSending, !isSending,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let recipientDraft = draft
        let reply = replyItem
        recipientDraft.reply = nil
        isSending = true
        Task {
            let id = UUID()
            let outcome = await send(text, reply, id)
            isSending = false
            pendingDelivery = CockpitChatPendingMessage(
                outcome: outcome, text: CockpitChatReplyPayload.make(text, reply: reply),
            )
            switch outcome {
            case .delivered:
                deliveryNotice = String(localized: "Zugestellt", bundle: .main)
                refresh()
            case .waitingForFreeInput: deliveryNotice = UserInstructionOutcome.waitingDetail
            case .awaitingAcceptance: deliveryNotice = UserInstructionOutcome.acceptanceDetail
            case let .deliveryUnclear(_, detail): deliveryNotice = detail
            case let .failed(detail):
                deliveryNotice = detail
                recipientDraft.text = recipientDraft.text.isEmpty ? text : text + "\n\n" + recipientDraft.text
                if recipientDraft.reply == nil {
                    recipientDraft.reply = reply.map(CockpitChatDraft.Reply.session)
                }
            }
        }
    }
}
