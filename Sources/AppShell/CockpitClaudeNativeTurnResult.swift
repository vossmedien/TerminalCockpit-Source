import ClaudeCLIAdapter
import CodexAPI
import Foundation

/// Native result evidence for one accepted Claude turn, read from its own transcript.
/// It observes output only; it never types, retries or claims task acceptance.
enum CockpitClaudeNativeTurnResult {
    /// Claude marks no final-answer phase, and the excerpt joins every real assistant text block
    /// of the turn; the answer is therefore never presented as explicitly final.
    static func result(
        _ turn: ClaudeTranscript.NativeTurn, threadID: String, observedAt: Date = Date(),
    ) -> CodexNativeTurnResult {
        let lookup: CodexNativeTurnResultLookup = switch turn.lookup {
        case .found: .found
        case .missing: .missing
        case .searchLimited: .searchLimited
        }
        let status: CodexNativeTurnResultStatus = switch turn.status {
        case .completed: .completed
        case .inProgress: .inProgress
        case .interrupted: .interrupted
        case .unknown: .unknown
        }
        let answer = turn.assistantText.map {
            CodexNativeTurnAnswer(text: $0, coverage: .legacyUnphased, clipped: turn.excerptClipped)
        }
        return CodexNativeTurnResult(
            threadID: threadID, turnID: turn.inputRecordID, lookup: lookup, status: status, response: answer,
            completedAt: turn.endedAt.map { Int64($0.timeIntervalSince1970) }, observedAt: observedAt,
        )
    }

    /// Bounded tail read off the main thread; nil when the conversation has no transcript yet.
    static func read(
        threadID: String, turnID: String, workingDirectory: URL, configurationDirectory: URL?,
    ) async -> CodexNativeTurnResult? {
        guard let conversation = UUID(uuidString: threadID) else { return nil }
        if ClaudePeerTranscript.peerMessageID(fromTurnID: turnID) != nil {
            let peerTurn = await Task.detached(priority: .utility) {
                ClaudePeerTranscript.readNativeTurn(
                    forPeerTurnID: turnID, sessionID: conversation, workingDirectory: workingDirectory,
                    configurationDirectory: configurationDirectory,
                )
            }.value
            return peerTurn.map { result($0, threadID: threadID) }
        }
        let transcript = await Task.detached(priority: .utility) {
            ClaudeTranscript.read(
                sessionID: conversation, workingDirectory: workingDirectory,
                configurationDirectory: configurationDirectory,
            )
        }.value
        guard let transcript else { return nil }
        let direct = transcript.nativeTurn(afterUserRecordID: turnID)
        if direct.lookup == .missing,
           let peerTurn = await Task.detached(priority: .utility, operation: {
               ClaudePeerTranscript.readNativeTurn(
                   forPeerTurnID: turnID, sessionID: conversation, workingDirectory: workingDirectory,
                   configurationDirectory: configurationDirectory,
               )
           }).value,
           peerTurn.lookup == .found {
            return result(peerTurn, threadID: threadID)
        }
        return result(direct, threadID: threadID)
    }
}
