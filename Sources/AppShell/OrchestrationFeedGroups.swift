import CoreDomain
import Foundation

/// One line of the timeline: a conversation, standing for `repeats` identical observations, or
/// something the Cockpit did.
enum OrchestrationFeedEntry: Identifiable, Equatable {
    case thread(OrchestrationFeedThread, repeats: Int)
    case event(OrchestrationChatMessage)

    var id: UUID {
        switch self {
        case let .thread(thread, _): thread.id
        case let .event(event): event.id
        }
    }

    var date: Date {
        switch self {
        case let .thread(thread, _): thread.lastActivity
        case let .event(event): event.createdAt
        }
    }
}

/// The timeline of one project (or of the Cockpit itself), newest first.
struct OrchestrationFeedGroup: Identifiable, Equatable {
    let title: String
    let entries: [OrchestrationFeedEntry]

    var id: String {
        title
    }

    var latest: Date {
        entries.first?.date ?? .distantPast
    }

    /// Groups conversations by project and Cockpit events under `cockpitTitle`. Observations the
    /// orchestrator did not deliver are dropped when empty and folded when they repeat.
    static func groups(
        threads: [OrchestrationFeedThread],
        events: [OrchestrationChatMessage],
        cockpitTitle: String,
        projectName: (OrchestrationTaskID) -> String,
    ) -> [Self] {
        var byProject: [String: [OrchestrationFeedEntry]] = [:]
        for (title, projectThreads) in Dictionary(grouping: threads, by: { projectName($0.taskID) }) {
            byProject[title] = folded(projectThreads)
        }
        let cockpit = events.filter(\.isTimelineEvent).map(OrchestrationFeedEntry.event)
        if !cockpit.isEmpty {
            byProject[cockpitTitle, default: []] += cockpit
        }
        return byProject
            .map { Self(title: $0.key, entries: $0.value.sorted { $0.date > $1.date }) }
            .sorted { $0.latest > $1.latest }
    }

    private static func folded(_ threads: [OrchestrationFeedThread]) -> [OrchestrationFeedEntry] {
        var entries: [OrchestrationFeedEntry] = []
        var observationIndex: [String: Int] = [:]
        for thread in threads.sorted(by: { $0.lastActivity > $1.lastActivity }) {
            guard thread.isBareObservation else {
                entries.append(.thread(thread, repeats: 1))
                continue
            }
            let key = (thread.root.reason + " " + thread.root.proposal).observationKey
            guard !key.isEmpty else { continue }
            if let index = observationIndex[key], case let .thread(newest, repeats) = entries[index] {
                entries[index] = .thread(newest, repeats: repeats + 1)
            } else {
                observationIndex[key] = entries.count
                entries.append(.thread(thread, repeats: 1))
            }
        }
        return entries
    }
}

extension OrchestrationFeedThread {
    /// An assessment nobody delivered, answered or asked about.
    var isBareObservation: Bool {
        root.deliveryState == .notRequested && replies.isEmpty && chat.isEmpty
    }

    /// The first meaningful line, for the one-line summary of the entry.
    var summary: String {
        let text = root.actionKind == .userReply ? root.proposal : root.reason
        let line = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty && !$0.hasPrefix("|") } ?? ""
        return line.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
    }
}

private extension String {
    /// Identical observations differ only in whitespace and case.
    var observationKey: String {
        lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
