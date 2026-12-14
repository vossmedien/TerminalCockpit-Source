import Foundation

public extension ClaudeTranscript {
    /// Resolves one native user-record UUID without matching prompt text or global idle state.
    func nativeTurn(afterUserRecordID recordID: String) -> NativeTurn {
        let recordID = recordID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !recordID.isEmpty,
              let start = nativeTurnEvents.lastIndex(where: { event in
                  switch event {
                  case let .user(id, _, isPrompt): id == recordID && isPrompt
                  case let .queuedPrompt(id): id == recordID
                  default: false
                  }
              })
        else { return missingTurn(recordID) }
        return projectTurn(inputRecordID: recordID, after: start)
    }

    private func missingTurn(_ recordID: String) -> NativeTurn {
        .init(
            inputRecordID: recordID, assistantRecordID: nil, assistantText: nil, status: .unknown,
            lookup: isTailTruncated ? .searchLimited : .missing, endedAt: nil, excerptClipped: false,
            coverage: coverage,
        )
    }

    private func projectTurn(inputRecordID: String, after start: Int) -> NativeTurn {
        var answer = "", assistantRecordID: String?, clipped = false
        for event in nativeTurnEvents.dropFirst(start + 1) {
            switch event {
            case let .user(_, _, isPrompt) where isPrompt:
                return turn(inputRecordID, assistantRecordID, answer, .interrupted, nil, clipped)
            case let .assistant(id, text, date, endsTurn, isSynthetic):
                if !isSynthetic {
                    append(text, to: &answer, clipped: &clipped)
                    if text != nil {
                        assistantRecordID = id
                    }
                }
                if endsTurn, !isSynthetic {
                    return turn(inputRecordID, assistantRecordID, answer, .completed, date, clipped)
                }
            case let .turnDuration(date):
                return turn(inputRecordID, assistantRecordID, answer, .completed, date, clipped)
            default:
                continue
            }
        }
        let status: NativeTurn.Status = isTurnOutOfReach ? .unknown : .inProgress
        return turn(inputRecordID, assistantRecordID, answer, status, nil, clipped)
    }

    private var coverage: NativeTurn.Coverage {
        isTurnOutOfReach ? .turnOutOfReach : isTailTruncated ? .tailTruncated : .complete
    }

    private func turn(
        _ inputRecordID: String, _ assistantRecordID: String?, _ answer: String,
        _ status: NativeTurn.Status, _ endedAt: Date?, _ excerptClipped: Bool,
    ) -> NativeTurn {
        .init(
            inputRecordID: inputRecordID, assistantRecordID: assistantRecordID,
            assistantText: answer.isEmpty ? nil : answer, status: status, lookup: .found,
            endedAt: endedAt, excerptClipped: excerptClipped, coverage: coverage,
        )
    }

    private func append(_ text: String?, to answer: inout String, clipped: inout Bool) {
        guard let text else { return }
        let separator = answer.isEmpty ? 0 : 1
        let remaining = 32000 - answer.count - separator
        guard remaining > 0 else { clipped = true; return }
        if separator == 1 {
            answer.append("\n")
        }
        answer.append(contentsOf: text.prefix(remaining))
        clipped = clipped || text.count > remaining
    }

    /// Legacy marker lookup remains for callers that do not yet retain native record IDs.
    func response(after marker: String) -> (text: String?, isComplete: Bool)? {
        let needle = marker.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty,
              let start = messages.lastIndex(where: { $0.role == .user && $0.text.contains(needle) })
        else { return nil }
        let after = messages[(start + 1)...]
        let replies = after.prefix { $0.role == .assistant }
        let turn = replies.firstIndex(where: \.endsTurn).map { replies[...$0] } ?? replies[...]
        let ended = replies.contains(where: \.endsTurn) || after.contains { $0.role == .user } || !isWorking
        return (turn.last?.text, ended)
    }
}
