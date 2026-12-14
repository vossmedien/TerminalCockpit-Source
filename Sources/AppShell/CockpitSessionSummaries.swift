import CompanionAPI
import CoreDomain
import Foundation
import Observation
import OrchestrationFeature

/// Shared by windows and Companion. Results belong to an exact source, not to a reusable tile name.
@MainActor
@Observable
final class CockpitSessionSummaries {
    static let shared = CockpitSessionSummaries()
    private(set) var results: [SessionID: CompanionSessionSummary] = [:]
    @ObservationIgnored private var tasks: [SessionID: Task<Void, Never>] = [:]

    func result(for session: WorkspaceSession) -> CompanionSessionSummary? {
        guard let result = results[session.id], result.sourceAccountID == session.accountID.rawValue,
              result.sourceThreadID == session.threadID else { return nil }
        return result
    }

    func start(
        session: WorkspaceSession, target: CompanionSummaryTarget, requestID: UUID,
        generate: @escaping @MainActor (UUID) async throws -> (SessionSummaryHistory, String, String),
    ) throws {
        _ = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
        guard tasks[session.id] == nil else { throw SummaryError.alreadyRunning }
        guard let thread = session.threadID else { throw SummaryError.noHistory }
        results[session.id] = CompanionSessionSummary(
            requestID: requestID, sourceAccountID: session.accountID.rawValue, sourceThreadID: thread,
            capturedAt: Date(), provider: target.provider, account: target.account, model: target.model,
        )
        tasks[session.id] = Task {
            do {
                let (history, text, model) = try await generate(requestID)
                try Task.checkCancellation()
                guard results[session.id]?.requestID == requestID else { return }
                var result = results[session.id]
                result?.capturedAt = history.capturedAt
                result?.status = .completed
                result?.messageCount = history.messages.count
                result?.omittedMessageCount = history.omittedMessageCount
                result?.scope = history.scope
                result?.createdAt = Date()
                result?.model = model
                result?.text = text
                results[session.id] = result
            } catch {
                if results[session.id]?.requestID == requestID {
                    results[session.id]?.status = Task.isCancelled ? .cancelled : .failed
                    results[session.id]?.error = Task.isCancelled ? nil : SummaryError.message(error)
                }
            }
            tasks[session.id] = nil
        }
    }

    func cancel(_ session: WorkspaceSession, requestID: UUID) -> Bool {
        guard result(for: session)?.requestID == requestID, tasks[session.id] != nil else { return false }
        tasks[session.id]?.cancel()
        results[session.id]?.status = .cancelled
        return true
    }

    func cancelAll() {
        for (id, task) in tasks {
            task.cancel()
            results[id]?.status = .cancelled
        }
    }
}

enum SummaryError: Error, LocalizedError {
    case noHistory
    case emptyResponse
    case unavailable
    case alreadyRunning

    static func message(_ error: any Error) -> String {
        if let error = error as? OrchestrationError {
            switch error {
            case .invalidAssessment:
                return "Der Anbieter hat keine gültige Zusammenfassung geliefert. Bitte Kontingent und Modell prüfen."
            case .unavailable:
                return "Der Anbieter ist derzeit nicht erreichbar oder hat nicht rechtzeitig geantwortet."
            default: return error.localizedDescription
            }
        }
        return error.localizedDescription
    }

    var errorDescription: String? {
        switch self {
        case .noHistory: "Für diese Session ist noch kein lesbarer Verlauf verfügbar."
        case .emptyResponse: "Das Modell hat keine lesbare Zusammenfassung geliefert. Bitte erneut versuchen."
        case .unavailable: "Der ausgewählte Account oder das Modell ist nicht mehr verfügbar."
        case .alreadyRunning: "Die vorherige Generierung läuft noch oder wird gerade beendet. Bitte kurz warten."
        }
    }
}
