import CoreDomain
import Foundation

/// Counts distinct completed turns, never polling revisions or repeated reads of one reply.
public struct OrchestrationGoalLoop {
    private struct Episode {
        let goal: String
        let createdAt: Int64
        let reply: String
        let userTurn: Date?
        var turn: String
        var count: Int
    }

    private var episodes: [OrchestrationSessionIdentity: Episode] = [:]

    public init() {}

    public static func hasWaitingReply(_ messages: [String]) -> Bool {
        waitReply(messages) != nil
    }

    /// A pause intent cannot outlive the exact idle turn and its progress evidence.
    static func pauseIsCurrent(
        _ observed: OrchestrationRuntimeSnapshot,
        confirmed: OrchestrationRuntimeSnapshot,
    ) -> Bool {
        guard let turn = observed.lastCompletedTurnID, confirmed.identity == observed.identity,
              confirmed.goalStatus == "active", confirmed.goal == observed.goal,
              confirmed.nativeGoalCreatedAt == observed.nativeGoalCreatedAt,
              confirmed.turnListRead, confirmed.status == "idle", confirmed.activeTurnID == nil,
              confirmed.lastCompletedTurnID == turn, confirmed.previousTurnID == observed.previousTurnID,
              confirmed.revision == observed.revision, confirmed.recentMessages == observed.recentMessages,
              confirmed.lastUserTurnAt == observed.lastUserTurnAt, confirmed.questionOccurrenceID == nil,
              confirmed.nativeGoalUsage?.tokensUsed == observed.nativeGoalUsage?.tokensUsed,
              confirmed.backgroundWork == observed.backgroundWork,
              confirmed.backgroundWork?.running.isEmpty != false,
              let children = confirmed.subagents, children == observed.subagents, !children.hasMore,
              !children.items.contains(where: { $0.status == "active" }) else { return false }
        return waitReply(confirmed.recentMessages) != nil
    }

    public mutating func observe(_ snapshot: OrchestrationRuntimeSnapshot, isScheduledWait: Bool = false) -> String? {
        let identity = snapshot.identity
        guard !isScheduledWait, snapshot.goalStatus == "active", let createdAt = snapshot.nativeGoalCreatedAt,
              let goal = snapshot.goal, snapshot.turnListRead else {
            episodes[identity] = nil
            return nil
        }
        // A stop-hook's next check is not another completed repetition. Read its result first.
        guard snapshot.activeTurnID == nil else { return nil }
        guard let turn = snapshot.lastCompletedTurnID, snapshot.questionOccurrenceID == nil,
              snapshot.backgroundWork?.running.isEmpty != false,
              let children = snapshot.subagents, !children.hasMore,
              !children.items.contains(where: { $0.status == "active" }),
              let reply = Self.waitReply(snapshot.recentMessages) else {
            episodes[identity] = nil
            return nil
        }
        var episode = episodes[identity]
        if episode?.goal != goal || episode?.createdAt != createdAt || episode?.reply != reply
            || episode?.userTurn != snapshot.lastUserTurnAt {
            episode = Episode(
                goal: goal,
                createdAt: createdAt,
                reply: reply,
                userTurn: snapshot.lastUserTurnAt,
                turn: turn,
                count: 1,
            )
        } else if episode?.turn != turn {
            // Polling can skip a productive turn; only an exact native predecessor joins the episode.
            let count = snapshot.previousTurnID == episode?.turn ? (episode?.count ?? 0) + 1 : 1
            episode?.count = count
            episode?.turn = turn
        }
        episodes[identity] = episode
        guard (episode?.count ?? 0) >= 3 else { return nil }
        return String(
            localized: """
            Zielschleife abgebrochen: drei gleichlautende Warteantworten ohne Fortschritt. \
            Goal pausiert, nicht erfolgreich abgeschlossen.
            """,
            bundle: .main,
        )
    }

    public mutating func retain(_ identities: Set<OrchestrationSessionIdentity>) {
        episodes = episodes.filter { identities.contains($0.key) }
    }

    private static func waitReply(_ messages: [String]) -> String? {
        guard let last = messages.last, last.hasPrefix("Codex: ") else { return nil }
        let current = messages
            .suffix(from: messages.lastIndex(where: { $0.hasPrefix("User: ") }) ?? messages.startIndex)
        guard !current.contains(where: { $0.hasPrefix("Tool ") }) else { return nil }
        let reply = last.dropFirst("Codex: ".count).lowercased()
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return ["ich warte", "warte weiter", "i am waiting", "i’m waiting", "still waiting"]
            .contains(where: { reply.hasPrefix($0) }) ? reply : nil
    }
}
