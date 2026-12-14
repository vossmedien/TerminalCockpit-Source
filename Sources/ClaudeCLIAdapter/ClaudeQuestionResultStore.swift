import Foundation

/// Read-only native result identities; transcript I/O and caching stay off the main actor.
public actor ClaudeQuestionResultStore {
    private struct Cached {
        let attributes: NSDictionary
        let answers: Set<String>
        let continued: [String: Bool]
    }

    /// Answered dialogs and replies a later prompt followed (`ClaudeQuestionResults.continuedReplies`).
    public struct Results: Equatable, Sendable {
        public let answered: Set<String>
        public let continued: [String: Bool]
    }

    private var cached: [URL: Cached] = [:]

    public init() {}

    public func answeredToolUseIDs(
        sessionID: UUID, workingDirectory: URL, configurationDirectory: URL?,
    ) -> Set<String> {
        results(
            sessionID: sessionID,
            workingDirectory: workingDirectory,
            configurationDirectory: configurationDirectory,
        )
        .answered
    }

    public func results(sessionID: UUID, workingDirectory: URL, configurationDirectory: URL?) -> Results {
        let none = Results(answered: [], continued: [:])
        let file = ClaudeTranscriptStore.transcriptURL(
            sessionID: sessionID, workingDirectory: workingDirectory,
            configurationDirectory: configurationDirectory,
        )
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path) as NSDictionary
        else { cached[file] = nil; return none }
        if let known = cached[file], known.attributes == attributes {
            return .init(answered: known.answers, continued: known.continued)
        }
        // Large legacy files remain unknown; use the existing incremental-reader pattern if this ceiling is reached.
        guard let size = attributes[FileAttributeKey.size] as? NSNumber, size.uint64Value <= 64 << 20,
              let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { return none }
        let answers = ClaudeQuestionResults.answeredToolUseIDs(in: data, sessionID: sessionID)
        let continued = ClaudeQuestionResults.continuedReplies(in: data, sessionID: sessionID)
        guard let current = try? FileManager.default.attributesOfItem(atPath: file.path) as NSDictionary,
              current == attributes else { return none }
        if cached[file] == nil, cached.count >= 64 {
            cached.removeAll()
        }
        cached[file] = .init(attributes: attributes, answers: answers, continued: continued)
        return .init(answered: answers, continued: continued)
    }
}
