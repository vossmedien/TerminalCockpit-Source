import CompanionAPI
import Foundation
import UIKit

/// A command sent from this iPhone (an answer, a choice, an instruction), followed from the tap
/// to the Mac's verdict and kept across launches: before, its status sat small at the bottom of
/// a sheet the user had already closed, and a failed answer looked like one that went through.
struct TrackedDelivery: Codable, Identifiable, Equatable {
    /// The Mac's verdict as first seen here; kept, so "Zugestellt" never turns into an error when
    /// the Mac's result record expires or is replaced. Only a verdict that waits for a free input
    /// gives way to the Mac's later one.
    struct Verdict: Codable, Equatable {
        let executed: Bool
        let reason: CompanionCommandResult.Reason?
        let detail: String?
        /// The instruction waits in the session's input queue (`waitsForFreeInput`). Optional, so
        /// entries stored by an earlier build still decode.
        var waiting: Bool?
        var receipt: CompanionCommandReceipt?
        var targetBinding: CompanionSessionBinding?

        var isRestartUnknown: Bool {
            targetBinding != nil && reason == .alreadyProcessed && receipt == nil
        }

        var awaitsReconciliation: Bool {
            waiting == true || receipt?.isUnresolved == true || isRestartUnknown
        }
    }

    /// Without its picture; the identity is enough to read the Mac's result.
    var command: CompanionCommand
    /// "Antwort an ConversationCopilot"
    let label: String
    /// Which instance of the question this answers: the same ID can be asked again later.
    var questionAskedAt: Date?
    var uploadFailed = false
    /// True until this phone observes upload completion. Nil preserves older stored deliveries.
    var uploadPending: Bool?
    /// The connection preflight rejected this command before any transport upload. Nil for older receipts.
    var uploadNeverStarted: Bool?
    var dismissed = false
    var verdict: Verdict?
    /// A note about a failure or an unclear delivery was posted once. Optional, so entries stored
    /// by an earlier build still decode.
    var notified: Bool?
    /// When the Mac's verdict was first seen on this phone; a delivery fades out after that.
    var settledAt: Date?

    var id: UUID {
        command.commandID
    }
}

enum DeliveryState: Equatable {
    case sending
    /// In iCloud, the Mac has not taken it yet.
    case sent
    /// The Mac took the answer or instruction and waits for the session's input to be free.
    case waitingForInput
    case delivered
    /// Not an error: the question was answered or closed, or an earlier answer is on its way.
    case alreadyHandled(String)
    /// Whether it arrived is not known: no verdict in time, the Mac went offline, or the Mac could
    /// not confirm it. No retry, which could deliver it twice (ADR 0024); it stays until closed.
    case unclear(String)
    /// `retryable`: the Mac never ran it (expired, upload failed) or said it failed.
    case failed(String, retryable: Bool)

    var isOpen: Bool {
        switch self {
        case .sending, .sent, .waitingForInput: true
        default: false
        }
    }

    var isFailure: Bool {
        if case .failed = self {
            true
        } else {
            false
        }
    }

    var isUnclear: Bool {
        if case .unclear = self {
            true
        } else {
            false
        }
    }
}

/// A verdict that just arrived, for one haptic per verdict (not when the banner tidies up).
struct DeliveryVerdictEvent: Equatable {
    let id: UUID
    let delivered: Bool
}

extension CompanionCommand.Action {
    /// What the banner calls a command: "Antwort an ConversationCopilot".
    func deliveryLabel(target: String?) -> String {
        let target = target ?? String(localized: "die Session")
        switch self {
        case .answerQuestion, .chooseOption, .approveDelegation, .declineDelegation, .instructSession,
             .pauseSession, .resumeSession, .instructBoundSession, .pauseBoundSession, .resumeBoundSession,
             .summarizeSession, .cancelSessionSummary:
            return sessionDeliveryLabel(target: target)
        case .pauseOrchestration: return String(localized: "Orchestrierung pausieren")
        case .resumeOrchestration: return String(localized: "Orchestrierung fortsetzen")
        case .setOrchestrationMode: return String(localized: "Betriebsart ändern")
        case .chat, .startSession: return orchestrationDeliveryLabel
        case .projectChat: return String(localized: "Nachricht an den Projektkoordinator")
        case .updateInboxDisposition: return String(localized: "Mitteilung ändern")
        case .changeSessionModel: return String(localized: "Modell für \(target) ändern")
        case .repairSession: return String(localized: "Verbindung von \(target) reparieren")
        case .manageSchedule, .readSessionFile, .archiveWorkflowTask:
            return maintenanceDeliveryLabel(target: target)
        case .captureTask: return String(localized: "Aufgabe erfassen")
        case .boardVerdict: return String(localized: "Prüfurteil für \(target)")
        }
    }

    private func maintenanceDeliveryLabel(target: String) -> String {
        switch self {
        case .readSessionFile: String(localized: "Datei öffnen")
        case .archiveWorkflowTask: String(localized: "Arbeitsauftrag für \(target) archivieren")
        default: String(localized: "Zeitplan ändern")
        }
    }

    private var orchestrationDeliveryLabel: String {
        self == .startSession ? String(localized: "Neue Session starten")
            : String(localized: "Nachricht an den Orchestrator")
    }

    private func sessionDeliveryLabel(target: String) -> String {
        switch self {
        case .answerQuestion: String(localized: "Antwort an \(target)")
        case .chooseOption: String(localized: "Auswahl in \(target)")
        case .approveDelegation: String(localized: "Freigabe für \(target)")
        case .declineDelegation: String(localized: "Ablehnung für \(target)")
        case .instructSession, .instructBoundSession: String(localized: "Nachricht an \(target)")
        case .pauseSession, .pauseBoundSession: String(localized: "\(target) anhalten")
        case .resumeSession, .resumeBoundSession: String(localized: "\(target) fortsetzen")
        case .summarizeSession: String(localized: "Zusammenfassung von \(target)")
        case .cancelSessionSummary: String(localized: "Zusammenfassung von \(target) abbrechen")
        default: preconditionFailure("Standalone actions do not require a session label")
        }
    }
}

// MARK: - Receipts (TC#59)

extension CompanionDeliveryReceipt.Stage {
    /// Nothing more comes for this command.
    var isFinal: Bool {
        self == .delivered || self == .rejected || self == .unclear
    }
}

/// The steps of a command's way the banner shows: sent, read by the Mac, handed to the session.
struct DeliveryProgress: Equatable {
    enum Step: Equatable {
        case off, done, waiting, failed
    }

    let steps: [Step]
    /// The Mac's reading, shown once it is known (Mac clock against the phone's: an approximation).
    var readAfter: TimeInterval?

    init(state: DeliveryState, receipt: CompanionDeliveryReceipt?, createdAt: Date) {
        let read = receipt != nil
        switch state {
        case .sending: steps = [.waiting, .off, .off]
        case .sent: steps = read ? [.done, .done, .off] : [.done, .off, .off]
        case .waitingForInput: steps = [.done, .done, .waiting]
        case .delivered, .alreadyHandled: steps = [.done, .done, .done]
        case .unclear: steps = [.done, read ? .done : .waiting, .waiting]
        case .failed: steps = [.done, read ? .done : .off, .failed]
        }
        readAfter = receipt.map { max(0, $0.macReadAt.timeIntervalSince(createdAt)) }
    }
}

extension CompanionCommands {
    /// How long after sending the receipts zone is read with every refresh (the Mac reads fast for 120 s
    /// after a command, an answer may take minutes).
    static let receiptWindow: TimeInterval = 5 * 60
    static let receiptNoticesKey = "companion.receipt-notices"

    /// The banner's state: the Mac's verdict first; until it arrives, the Mac's receipt, which comes
    /// sooner (TC#59). A receipt never turns a kept verdict, and never retries anything by itself.
    func displayState(of delivery: TrackedDelivery, now: Date = Date()) -> DeliveryState {
        let state = state(of: delivery, now: now)
        guard !uploading.contains(delivery.id), currentVerdict(of: delivery) == nil,
              let receipt = sync.receipts[delivery.id] else { return state }
        return Self.state(
            of: receipt, answersQuestion: delivery.command.questionID != nil, fallback: state,
            pastDeadline: now > delivery.command.createdAt.addingTimeInterval(Self.verdictDeadline),
        )
    }

    func progress(of delivery: TrackedDelivery, now: Date = Date()) -> DeliveryProgress {
        DeliveryProgress(
            state: displayState(of: delivery, now: now), receipt: sync.receipts[delivery.id],
            createdAt: delivery.command.createdAt,
        )
    }

    static func state(
        of receipt: CompanionDeliveryReceipt, answersQuestion: Bool, fallback: DeliveryState, pastDeadline: Bool,
    ) -> DeliveryState {
        switch receipt.stage {
        // Read proves it arrived: an upload this phone could not confirm, or a stale heartbeat, says nothing more.
        case .read: pastDeadline ? fallback : .sent
        case .waiting: .waitingForInput
        case .delivered: .delivered
        case .rejected:
            .failed(receipt.reason?.label ?? String(localized: "Abgelehnt"), retryable: false)
        case .unclear:
            if answersQuestion {
                .alreadyHandled(CompanionCommandResult.Reason.alreadyProcessed.label)
            } else {
                .unclear(String(localized: "Schon erledigt oder Ausgang offen – bitte am Mac prüfen"))
            }
        }
    }

    /// A chat message's state from its receipt, while the Mac's result has not come.
    static func chatDelivery(_ receipt: CompanionDeliveryReceipt, isProjectChat: Bool) -> ChatDelivery {
        switch receipt.stage {
        case .read:
            isProjectChat ? .accepted(String(localized: "Beim Mac angekommen · noch nicht bei der Session"))
                : .received
        case .waiting: .accepted(String(localized: "Wartet auf freie Eingabe"))
        case .delivered: .received
        case .rejected: .failed(receipt.reason?.label ?? String(localized: "Abgelehnt"))
        case .unclear: .unclear(String(localized: "Schon erledigt oder Ausgang offen – bitte am Mac prüfen"))
        }
    }

    /// Commands of the last minutes still without a result or a final receipt: the receipts zone is read
    /// with each refresh while one waits; otherwise only after its silent push.
    func awaitsReceipt(now: Date = Date()) -> Bool {
        let recent = { (date: Date) in now.timeIntervalSince(date) < Self.receiptWindow }
        let ids = pending.values.filter { recent($0.command.createdAt) }.map(\.id)
            + deliveries.filter { recent($0.command.createdAt) && !$0.dismissed }.map(\.id)
            + outbox.filter { recent($0.plannedAt) && $0.commandID != nil }.map(\.plannedCommandID)
        return ids.contains { id in
            sync.results[id] == nil && sync.receipts[id]?.stage.isFinal != true
        }
    }

    func installReceipts() {
        sync.wantsReceipts = { [weak self] in self?.awaitsReceipt() ?? false }
        sync.onReceipts = { [weak self] receipts, visibleAt in
            guard let log = self?.measurementLog else { return }
            let background = UIApplication.shared.applicationState == .background
            for receipt in receipts {
                PushLog.recordReceipt(receipt, visibleAt: visibleAt, inBackground: background, in: log)
            }
        }
    }
}
