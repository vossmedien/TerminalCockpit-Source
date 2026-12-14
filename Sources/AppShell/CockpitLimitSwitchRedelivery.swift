import CoreDomain
import CryptoKit
import Foundation
import OrchestrationFeature

/// TC#165: what a limit switch away from a refused subscription carries over. The user's message that the old
/// account refused, read before the switch: the switch restarts the tile and the next read forgets the refusal.
struct CockpitSubscriptionRedelivery: Equatable {
    /// The refused account and its name, for the one notice.
    let account: AccountID
    let alias: String
    /// When the tile's refusal was written: the answer is due within the minute after it.
    var refusedAt: Date?
    /// The refused user message; nil when the refusal answered none the journal still holds as the user's.
    let record: NativeInstructionRecord?
}

/// The one notice per switch and its wording, kept apart from the main actor so it can be proven.
enum CockpitSubscriptionSwitchNotice {
    enum Delivery: Equatable {
        /// Nothing of the user's to deliver again: the switch alone is reported.
        case none
        case delivered
        /// Still waiting in the journal when the minute ran out; it goes in when the run takes it.
        case queued
        case failed(String)
    }

    /// When the answer goes out at the latest: just within the minute after the refusal, and never before the
    /// new run had a few seconds to take the message.
    static func answerDeadline(refusedAt: Date?, now: Date = Date()) -> Date {
        max(now.addingTimeInterval(10), (refusedAt ?? now).addingTimeInterval(55))
    }

    /// Exactly one line: "gewechselt auf X und zugestellt" or what failed, with its reason.
    static func body(session: String, from: String, to: String, delivery: Delivery) -> String {
        let blocked = String(localized: "\(session): Abo auf \(from) gesperrt (Zahlung überfällig).", bundle: .main)
        return switch delivery {
        case .none:
            blocked + " " + String(localized: "Gewechselt auf \(to).", bundle: .main)
        case .delivered:
            blocked + " " + String(localized: "Gewechselt auf \(to) und Nachricht erneut zugestellt.", bundle: .main)
        case .queued:
            blocked + " " + String(
                localized: "Gewechselt auf \(to); die Nachricht ist eingereiht und noch nicht angenommen.",
                bundle: .main,
            )
        case let .failed(reason):
            blocked + " " + String(
                localized: "Gewechselt auf \(to), erneute Zustellung fehlgeschlagen: \(reason)", bundle: .main,
            )
        }
    }

    /// The intent of the message delivered again: derived from the original, so a second attempt (a repeated
    /// pass, a restart) finds the same journal entry and the message goes in at most once.
    static func intent(redelivering original: String) -> UUID {
        var bytes = Array(SHA256.hash(data: Data("tc165-redelivery:\(original)".utf8)).prefix(16))
        bytes[6] = bytes[6] & 0x0F | 0x50
        bytes[8] = bytes[8] & 0x3F | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15],
        ))
    }

    /// The user's own message the refusal answered: a user channel message to this tile, from the user, as the
    /// Mac, the iPhone or the lead chat sends it, queued before the refusal. Notes, reports and Cockpit
    /// notices are never sent again here.
    @MainActor static func refusedRecord(
        _ records: [NativeInstructionRecord], session: SessionID, messageID: String?, refusedAt: Date? = nil,
    ) -> NativeInstructionRecord? {
        guard let messageID, !messageID.isEmpty else { return nil }
        let latest = refusedAt?.addingTimeInterval(5) ?? .distantFuture
        let scopes: Set<String?> = [
            nil, ProjectLeadBinding.userInstructionScope, CockpitCompanionQueuedInstructions.directScope,
        ]
        return records.first {
            $0.receipt.target.sessionID == session && $0.receipt.nativeTurnID == "peer:\(messageID)"
                && $0.senderIdentifier == SessionInputSender.user.rawValue && $0.workDraft == nil
                && $0.receipt.launchPlan == nil && $0.receipt.goalRequest == nil
                && scopes.contains($0.receipt.authorizationScope) && $0.receipt.queuedAt <= latest
        }
    }

    /// Sessions and refusals already answered, so neither a repeated pass nor a second switch path speaks twice.
    @MainActor static var answered: Set<String> = []
}

extension CockpitRootView {
    /// Read before the switch stops the tile; nil unless this tile's own turn was refused there. Other tiles on
    /// the account switch as quietly as at a limit.
    func subscriptionRedelivery(_ session: WorkspaceSession) -> CockpitSubscriptionRedelivery? {
        guard limitSwitchSubscriptionBlocked(session),
              let refusal = ClaudeActivityMonitor.shared.subscriptionRefusals[session.id] else { return nil }
        return .init(
            account: session.accountID, alias: switchAccountAlias(session.accountID), refusedAt: refusal.at,
            record: CockpitSubscriptionSwitchNotice.refusedRecord(
                Array(NativeInstructionJournal.shared.records.values), session: session.id,
                messageID: refusal.messageID, refusedAt: refusal.at,
            ),
        )
    }

    /// The reason a switch away from a refused subscription failed, with the refusal named first.
    func subscriptionSwitchFailure(_ session: WorkspaceSession, reason: String) -> String {
        guard limitSwitchSubscriptionBlocked(session) else { return reason }
        let alias = switchAccountAlias(session.accountID)
        return String(localized: "Abo auf \(alias) gesperrt (Zahlung überfällig). \(reason)", bundle: .main)
    }

    /// After an applied switch: the refused message goes to the new run once, and the sender hears once.
    func redeliverAfterSubscriptionSwitch(
        _ session: WorkspaceSession, choice: CockpitLimitSwitch.Choice, refused: CockpitSubscriptionRedelivery?,
    ) {
        guard let refused else { return }
        let key = session.id.rawValue.uuidString + "|" + (refused.record?.receipt.intentID
            ?? "\(refused.account.rawValue.uuidString)@\(refused.refusedAt?.timeIntervalSince1970 ?? 0)")
        guard CockpitSubscriptionSwitchNotice.answered.insert(key).inserted else { return }
        let deadline = CockpitSubscriptionSwitchNotice.answerDeadline(refusedAt: refused.refusedAt)
        Task {
            let delivery = await redeliverRefusedMessage(session, record: refused.record, until: deadline)
            let body = CockpitSubscriptionSwitchNotice.body(
                session: session.session, from: refused.alias, to: choice.alias, delivery: delivery,
            )
            let line = "subscription switch \(session.id.rawValue.uuidString) answered: \(delivery)"
            CockpitOrchestrationLog.logger.notice("\(line, privacy: .public)")
            // Its own topic: an earlier closed notice of the same words does not swallow this one.
            let shown = CockpitSessionNotices.post(.init(
                kind: .limitSwitch, title: String(localized: "\(session.project): Konto gewechselt", bundle: .main),
                body: body,
            ), sessionID: session.id, topic: "subscription-switch|" + key)
            if !shown {
                CockpitOrchestrationLog.logger.notice("subscription switch notice held: project silenced")
            }
        }
    }

    private func redeliverRefusedMessage(
        _ session: WorkspaceSession, record: NativeInstructionRecord?, until deadline: Date,
    ) async -> CockpitSubscriptionSwitchNotice.Delivery {
        guard let record, let current = workspaceSessions.first(where: { $0.id == session.id }) else { return .none }
        let intent = CockpitSubscriptionSwitchNotice.intent(redelivering: record.receipt.intentID)
        let outcome: UserInstructionOutcome
        if record.receipt.projectLead != nil {
            guard let lead = orchestration?.projectLead(for: current.projectID), lead.sessionID == current.id else {
                return .failed(String(localized: "Die Kachel ist nicht mehr der Projekt-Lead.", bundle: .main))
            }
            outcome = await sendProjectLeadMessage(record.text, binding: lead, requestID: intent)
        } else {
            outcome = await instructAsUser(record.text, into: current, intentID: intent)
        }
        if case let .failed(detail) = outcome {
            return .failed(detail)
        }
        // Abfrageschleife: the journal has no completion event for one intent; bounded by the answer's deadline.
        repeat {
            switch nativeInstructionReceipt(intentID: intent.uuidString)?.phase {
            case .accepted?, .resultSubmitted?, .verified?: return .delivered
            case .rejected?, .failed?:
                return .failed(nativeInstructionReceipt(intentID: intent.uuidString)?.detail
                    ?? String(localized: "Die Eingabe wurde nicht angenommen.", bundle: .main))
            default: try? await Task.sleep(for: .seconds(1))
            }
        } while Date() < deadline
        return .queued
    }
}
