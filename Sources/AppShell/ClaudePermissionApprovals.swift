import ClaudeCLIAdapter
import CoreDomain
import Foundation
import Observation
import Synchronization

/// The permission requests the Claude hooks left open. The app writes the answer into the hook's
/// response file; the hook, not a keystroke, carries it back to Claude. A request without a current
/// hook revision never appears here, so an old tile keeps its normal terminal dialog.
@MainActor
@Observable
final class ClaudePermissionApprovals {
    static let shared = ClaudePermissionApprovals()

    private(set) var pending: [SessionID: ClaudePermissionRequest] = [:]
    /// When each open question's hook file was last written, by request ID, read off the main thread on every
    /// monitor pass (`refreshWritten`). Absent: not read yet; nil: the file could not be read.
    private var written: [String: Date?] = [:]
    @ObservationIgnored private var writtenPass = 0
    @ObservationIgnored private var appliedPass = 0

    func publish(_ requests: [SessionID: ClaudePermissionRequest]) {
        if requests != pending {
            pending = requests
            ClaudeQuestionHooks.publish(requests)
        }
        Task { await refreshWritten() }
    }

    /// Reads the open questions' file dates afresh, detached: `open` runs in the view path and must not touch
    /// the file system. A fresh URL each time, so no cached resource value stands for the file.
    func refreshWritten() async {
        writtenPass += 1
        let pass = writtenPass
        let files = pending.values.filter(\.isQuestion).map { ($0.requestID, $0.fileURL.path) }
        let dates = await Task.detached(priority: .utility) {
            Dictionary(files.map { id, path in
                let date = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.contentModificationDateKey])
                    .contentModificationDate
                return (id, date)
            }, uniquingKeysWith: { first, _ in first })
        }.value
        // A later pass that already landed wins; an earlier one still in flight must not overwrite it.
        guard pass > appliedPass else { return }
        appliedPass = pass
        if dates != written {
            written = dates
        }
    }

    /// The open requests the inbox lists. An AskUserQuestion fires the hook too: no permission (#76); the question
    /// the desk reads stands for it. One older than its session's last answer from the Cockpit is answered: Claude
    /// closed that dialog and ended the hook, whose request file stays for minutes. Listed, it stood anew as a
    /// waiting `tile-dialog` entry that no answer reached (TC#179). Until its file date is read, such a question
    /// waits for the next pass rather than standing as a ghost entry.
    func open(_ questions: CockpitQuestionCenter) -> [SessionID: ClaudePermissionRequest] {
        let asking = Set(questions.desk.map(\.sessionID))
        return pending.filter { id, request in
            guard request.isQuestion else { return true }
            guard !asking.contains(id) else { return false }
            guard let answered = questions.sessionBanners.input(of: id) else { return true }
            guard let read = written[request.requestID] else { return false }
            guard let date = read else { return true }
            return date > answered
        }
    }

    /// The hook request waiting on exactly this dialog: Claude's AskUserQuestion with the same questions.
    func waitingRequest(for question: CockpitQuestion) -> ClaudePermissionRequest? {
        guard let dialog = question.dialog, let request = pending[question.sessionID], request.isQuestion,
              request.questions.map(\.question) == dialog.steps.map(\.question) else { return nil }
        return request
    }

    /// Writes the decision and its journal line. The answer itself is only in the hook response,
    /// never in the journal, a log or argv. A question's answer goes only to its call still open in the
    /// transcript (`toolUseID` where the card knows it): one answered meanwhile in the tile takes none (TC#267).
    @discardableResult
    func respond(
        _ request: ClaudePermissionRequest, for session: SessionID, decision: ClaudePermissionRequest.Decision,
        answers: [String: String]? = nil, message: String? = nil, toolUseID: String? = nil,
        directory: URL = ClaudeUsageBridge.directory,
    ) -> Bool {
        let updatedInput: [String: Any]?
        if decision == .allow, request.isQuestion {
            guard let answers, let input = request.answeredInput(answers) else { return false }
            let standing = request.transcriptStanding()
            guard case let .open(call) = standing, toolUseID.map({ $0 == call }) ?? true else {
                // Answered in the tile: the hook would wait on for nothing; without its request it ends.
                if case .answered = standing {
                    withdraw(request, for: session)
                }
                return false
            }
            updatedInput = input
        } else if decision == .allow, request.isPlan {
            updatedInput = request.planInput
        } else {
            updatedInput = nil
        }
        do {
            try ClaudePermissionRequest.writeResponse(
                tile: session.rawValue, requestID: request.requestID, decision: decision,
                updatedInput: updatedInput, message: message, directory: directory,
            )
        } catch {
            return false
        }
        ClaudePermissionRequest.appendJournal(
            tile: session.rawValue, request: request, decision: decision, directory: directory,
        )
        // The hook only waits for the response file; removing the request keeps the next monitor
        // pass from publishing an already answered request again.
        withdraw(request, for: session)
        return true
    }

    private func withdraw(_ request: ClaudePermissionRequest, for session: SessionID) {
        ClaudePermissionRequest.removeRequest(at: request.fileURL)
        if pending[session]?.requestID == request.requestID {
            pending[session] = nil
            ClaudeQuestionHooks.publish(pending)
        }
    }

    /// The dialog card's answers for this exact hook request, keyed by Claude's question text.
    /// Nil unless every step of the request has an answer; a partial card must not answer half a
    /// native question programmatically.
    func hookAnswers(
        _ request: ClaudePermissionRequest, from answers: QuestionDialogAnswers,
        dialog: QuestionDialog, start: Int,
    ) -> [String: String]? {
        var result: [String: String] = [:]
        for question in request.questions {
            guard let index = dialog.steps.indices.dropFirst(start).first(where: {
                dialog.steps[$0].question == question.question
            }) else { return nil }
            let answer = answers.answer(index)
            let value = answer.typed.isEmpty ? answer.options.joined(separator: ", ") : answer.typed
            guard !value.isEmpty else { return nil }
            result[question.question] = value
        }
        return result.isEmpty ? nil : result
    }
}

/// The dialogs a PermissionRequest hook waits on, by session, as their questions; `CockpitQuestion.answerOptions`
/// reads it off the main actor (TC#267).
enum ClaudeQuestionHooks {
    private static let waiting = Mutex<[SessionID: [String]]>([:])

    static func publish(_ requests: [SessionID: ClaudePermissionRequest]) {
        let questions = requests.compactMapValues { $0.isQuestion ? $0.questions.map(\.question) : nil }
        waiting.withLock { $0 = questions }
    }

    static func holds(_ session: SessionID, questions: [String]) -> Bool {
        waiting.withLock { $0[session] == questions }
    }
}
