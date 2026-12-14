import Foundation

/// What the release channel shows of the repository's candidate, built by the helper and the app from
/// `ReleaseChannelState`. `ended` keeps the outcome of a candidate the next assembly already replaced,
/// read from the channel's history, so a quick successor never hides how the awaited one ended.
public struct WaitConditionReleaseFact: Equatable, Sendable {
    public let label: String?
    public let phase: String?
    public let isOpen: Bool
    public let nextCandidateNumber: Int
    /// Label → `delivered` or `rejected`, from the history's `candidate.deliver` / `candidate.reject`.
    public let ended: [String: String]

    public init(
        label: String?, phase: String?, isOpen: Bool, nextCandidateNumber: Int, ended: [String: String] = [:],
    ) {
        self.label = label
        self.phase = phase
        self.isOpen = isOpen
        self.nextCandidateNumber = nextCandidateNumber
        self.ended = ended
    }

    /// The end of each candidate in the history: delivery names the label, a rejection "label: reason".
    public static func endedLabels(_ events: [(kind: String, detail: String)]) -> [String: String] {
        var ended: [String: String] = [:]
        for event in events {
            switch event.kind {
            case "candidate.deliver": ended[event.detail] = "delivered"
            case "candidate.reject":
                ended[String(event.detail.prefix { $0 != ":" })] = "rejected"
            default: continue
            }
        }
        return ended
    }

    /// A label's number: plain digits from a known build, or the `c<n>` the channel counts otherwise.
    public static func number(_ label: String) -> Int? {
        Int(label) ?? (label.hasPrefix("c") ? Int(label.dropFirst()) : nil)
    }
}

public extension WaitCondition {
    enum ReleaseAdmission: Equatable, Sendable {
        case wait
        case satisfiedNow(String)
        case unknown
    }

    /// The current candidate when it carries the label, a recorded end, or a numbered label still to
    /// come; any other label names a candidate nobody can observe any more.
    static func releaseAdmission(label: String, fact: WaitConditionReleaseFact) -> ReleaseAdmission {
        if fact.label == label {
            return fact.isOpen ? .wait : .satisfiedNow(fact.phase ?? "abgeschlossen")
        }
        if let ended = fact.ended[label] {
            return .satisfiedNow(ended)
        }
        guard let wanted = WaitConditionReleaseFact.number(label) else { return .unknown }
        if let current = fact.label.flatMap(WaitConditionReleaseFact.number), current >= wanted {
            return .unknown
        }
        return wanted >= fact.nextCandidateNumber ? .wait : .unknown
    }

    /// The awaited candidate's end, a later candidate in its place, or its current phase.
    static func releaseProgress(
        target: String, fact: WaitConditionReleaseFact?,
    ) -> (reached: String?, current: String?) {
        guard let fact else { return (nil, nil) }
        if fact.label == target {
            return fact.isOpen ? (nil, fact.phase) : (fact.phase ?? "abgeschlossen", nil)
        }
        if let ended = fact.ended[target] {
            return (ended, nil)
        }
        // A named label is only ever awaited while it is the current candidate (`releaseAdmission`), so
        // one that left the channel without a recorded end, past the history's reach, was replaced.
        guard let wanted = WaitConditionReleaseFact.number(target) else { return ("superseded", nil) }
        if let current = fact.label.flatMap(WaitConditionReleaseFact.number), current > wanted {
            return ("superseded", nil)
        }
        return (nil, "noch nicht zusammengestellt")
    }
}
