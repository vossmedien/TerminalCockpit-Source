import CockpitInboxFeature
import CompanionAPI
import CoreDomain
import CryptoKit
import Foundation

/// An iPhone answer whose question is no longer open at the Mac (answered, changed, gone) goes to the
/// session as a plain message instead of being thrown away: on 24./25.10.2026 25 of about 55 answers
/// ("Ja Go", "Zweitaccount !!", "Du hast hiermit die Freigabe") ended as "nicht mehr offen" and were lost.
@MainActor
enum CockpitCompanionLateAnswer {
    /// The message the session receives, naming the question it answers.
    static func message(questionID: String, answer: String) -> String {
        let words = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let topic = topic(questionID) else {
            return "Nachricht des Nutzers zu deiner letzten Frage: \(words)"
        }
        return "Nachricht des Nutzers zu deiner Frage „\(topic)“: \(words)"
    }

    /// The question's first meaningful line, without the Cockpit's own lead-ins, at most 120 characters.
    static func topic(_ questionID: String) -> String? {
        guard let text = questionID.split(separator: "|", maxSplits: 1).dropFirst().first else { return nil }
        let leadIns = ["wartet auf deine antwort", "fragt dich im terminal"]
        let line = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { line in
                !line.isEmpty && !leadIns.contains { line.lowercased().hasPrefix($0) }
            }
        guard let line else { return nil }
        let plain = line.replacingOccurrences(of: "**", with: "").split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        return plain.count > 120 ? String(plain.prefix(119)) + "…" : plain
    }

    /// The session the question belonged to: the command's own, else the one its ID begins with.
    static func sessionID(_ command: CompanionCommand) -> UUID? {
        command.sessionID ?? command.questionID?.split(separator: "|").first
            .flatMap { UUID(uuidString: String($0)) }
    }

    /// Only a typed answer, never a decision, and only when it provably did not go in: the question
    /// was answered, changed or gone, or the input was never free. An answer still on its way or whose
    /// native acceptance is unknown keeps its receipt; a second copy must not race it.
    static func applies(decision: Bool, text: String, failure: CockpitQuestionDelivery.Failure?) -> Bool {
        guard !decision, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        guard let failure else { return true }
        switch failure.kind {
        case .handled, .gone: return failure.text != CockpitQuestionDelivery.inFlightText
        case .unsent: return true
        case .failed: return false
        }
    }

    /// The native binding each mirrored question was asked in: a tile that switched thread or account
    /// meanwhile keeps its ID, and an old answer must not reach the new conversation. Kept across
    /// restarts: a question the phone still showed from before one was otherwise refused (FBA3B671,
    /// 25.10.2026, after the restart at 16:32).
    struct Binding: Equatable {
        let projectID: ProjectID, accountID: AccountID, threadID: String?

        init(_ session: WorkspaceSession) {
            (projectID, accountID, threadID) = (session.projectID, session.accountID, session.threadID)
        }

        init?(stored: String) {
            let parts = stored.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 3, let project = UUID(uuidString: parts[0]), let account = UUID(uuidString: parts[1])
            else { return nil }
            (projectID, accountID) = (ProjectID(rawValue: project), AccountID(rawValue: account))
            threadID = parts[2].isEmpty ? nil : parts[2]
        }

        var stored: String {
            [projectID.rawValue.uuidString, accountID.rawValue.uuidString, threadID ?? ""].joined(separator: "|")
        }
    }

    static let bindingsKey = "cockpit.companion.question-bindings"

    /// Ceiling: about 400 questions; beyond that the memory starts over and older closed questions are
    /// refused as before. A per-question LRU would keep more if that ever matters.
    static func binding(of questionID: String) -> Binding? {
        stored[key(questionID)].flatMap(Binding.init(stored:))
    }

    /// Read once, written only on a change: the question loop calls `remember` for every question each tick.
    private static var stored = UserDefaults.cockpit.dictionary(forKey: bindingsKey) as? [String: String] ?? [:]

    static func remember(_ questionID: String, session: WorkspaceSession) {
        let value = Binding(session).stored, digest = key(questionID)
        guard stored[digest] != value else { return }
        if stored.count > 400 {
            stored.removeAll()
        }
        stored[digest] = value
        UserDefaults.cockpit.set(stored, forKey: bindingsKey)
    }

    /// The question's text may be long; the stored key is its digest.
    static func key(_ questionID: String) -> String {
        SHA256.hash(data: Data(questionID.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}

extension CockpitRootView {
    /// The question is gone at the Mac: the late answer, else "nicht mehr offen" as before.
    func closedCompanionQuestionAnswer(
        _ command: CompanionCommand, text: String, decision: Bool, execution: CockpitCompanionExecution,
    ) async -> CompanionCommandResult.Reason? {
        if CockpitCompanionLateAnswer.applies(decision: decision, text: text, failure: nil),
           let answer = await companionTextWithImage(command, execution: execution, inline: true),
           let late = await deliverLateCompanionAnswer(command, text: answer, execution: execution) {
            return late
        }
        explain(command.commandID, Self.questionGone)
        return .alreadyProcessed
    }

    /// The answer did not go in (question changed or answered, input not free): the late answer,
    /// else the delivery's own verdict.
    func undeliveredCompanionAnswer(
        _ command: CompanionCommand, text: String, decision: Bool, execution: CockpitCompanionExecution,
    ) async -> CompanionCommandResult.Reason? {
        if CockpitCompanionLateAnswer.applies(
            decision: decision, text: text, failure: CockpitQuestionDelivery.peek(command.commandID),
        ), let late = await deliverLateCompanionAnswer(command, text: text, execution: execution) {
            _ = CockpitQuestionDelivery.take(command.commandID)
            return late
        }
        return verdict(for: command.commandID)
    }

    /// Delivers the late answer like an instruction typed on the iPhone; nil when it does not apply
    /// (no steering right, no such session), so the caller keeps its old refusal.
    func deliverLateCompanionAnswer(
        _ command: CompanionCommand, text: String, execution: CockpitCompanionExecution,
    ) async -> CompanionCommandResult.Reason?? {
        guard CockpitCompanion.shared.level >= .steer, let questionID = command.questionID,
              let id = CockpitCompanionLateAnswer.sessionID(command),
              let session = workspaceSessions.first(where: { $0.id.rawValue == id }),
              CockpitCompanionLateAnswer.binding(of: questionID) == .init(session),
              companionInstructionTargetIsCurrent(command, session: session) else { return nil }
        CockpitOrchestrationLog.logger.notice("companion late answer goes to \(session.project, privacy: .public)")
        let message = CockpitCompanionLateAnswer.message(questionID: questionID, answer: text)
        return await .some(instructFromCompanion(
            session, text: message, commandID: command.commandID, execution: execution.targeting(session),
        ))
    }
}
