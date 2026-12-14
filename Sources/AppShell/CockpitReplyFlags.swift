import ClaudeCLIAdapter
import CompanionAPI
import CoreDomain
import Diagnostics
import Foundation
import Observation

/// The reply convention's notice (ADR 0037): a turn that ended on "⚠︎ Nicht ausgeführt:",
/// "⚠︎ Abweichung:" or "⛔ Blocker:" brings one banner with its project, one iPhone push and a mark
/// on its tile, without "Wartet auf dich"; "❓ Entscheidung:" goes the way of every question. A lead's
/// reply without a marker that reports a failure and a way around it counts as a possible deviation.
/// Each goes once the user had the session in front or wrote to it, like the other notices.
@MainActor
@Observable
final class CockpitReplyFlags {
    struct Mark: Equatable {
        let found: ReplyMarker.Found
        let postedAt: Date
        /// Every iPhone push of the marks it replaced too; acknowledging the session withdraws them all.
        let milestoneIDs: [String]
    }

    struct Subject {
        let project: String
        let isLead: Bool
        let inFront: Bool
        /// When the user last wrote to the session: a mark older than that is answered, even before
        /// the half-minute sweep withdraws it, so the next one rings.
        var userTurnAt: Date?
    }

    typealias Part = CockpitSessionNotices.Part
    static let shared = CockpitReplyFlags()
    static let key = "cockpit.reply-flags.announced"
    /// Unseen marks survive a restart of the app, so the tile keeps its warning and the push can go.
    static let marksKey = "cockpit.reply-flags.marks"
    @ObservationIgnored private let defaults: UserDefaults
    private(set) var marks: [SessionID: Mark] = [:] {
        didSet { save() }
    }

    init(defaults: UserDefaults = .cockpit) {
        self.defaults = defaults
        marks = Self.load(defaults)
        save()
    }

    /// The tile's mark: "⚠︎ Abweichung".
    func label(for sessionID: SessionID) -> String? {
        marks[sessionID].map { $0.found.marker.symbol + " " + Self.title($0.found) }
    }

    static func title(_ found: ReplyMarker.Found) -> String {
        if found.isInferred {
            return String(localized: "Mögliche Abweichung", bundle: .main)
        }
        return switch found.marker {
        case .notDone: String(localized: "Nicht ausgeführt", bundle: .main)
        case .deviation: String(localized: "Abweichung vom Auftrag", bundle: .main)
        case .blocker: String(localized: "Blocker", bundle: .main)
        case .decision: String(localized: "Entscheidung", bundle: .main)
        }
    }

    /// One notice per marked turn, across restarts; a turn older than a notice's lifetime stays quiet.
    /// A turn that also asks (`question`) has its question card already.
    func announce(
        _ attention: [SessionID: ClaudeAttention], now: Date = Date(),
        notify: @MainActor (Part, SessionID, CompanionMilestone?) -> Void = CockpitReplyFlags.notify,
        subject: (SessionID) -> Subject?,
    ) {
        let flagged = attention.flatMap { sessionID, value in
            value.flags.compactMap { flag -> Flagged? in
                guard flag.found.marker != .decision,
                      value.question == nil || value.flagOccurrenceID != flag.occurrenceID,
                      let occurrence = flag.occurrenceID,
                      now.timeIntervalSince(flag.date ?? now) < CockpitSessionNotices.lifetime
                else { return nil }
                return Flagged(sessionID: sessionID, found: flag.found, occurrence: occurrence)
            }
        }
        announce(flagged, now: now, notify: notify, subject: subject)
    }

    struct Flagged {
        let sessionID: SessionID
        let found: ReplyMarker.Found
        /// The native record or call the notice is about; each rings once.
        let occurrence: String
    }

    /// A guess (`isInferred`) speaks for project leads only.
    func announce(
        _ flagged: [Flagged], now: Date = Date(),
        notify: @MainActor (Part, SessionID, CompanionMilestone?) -> Void = CockpitReplyFlags.notify,
        subject: (SessionID) -> Subject?,
    ) {
        // Keep every occurrence for its lifetime; a batch larger than 200 must not evict itself and
        // ring again on the next poll. Migrate the earlier ID-only list without repeating its notices.
        let stored = defaults.dictionary(forKey: Self.key) as? [String: Double] ?? [:]
        var announced = stored.filter { now.timeIntervalSince1970 - $0.value < CockpitSessionNotices.lifetime }
        for legacy in defaults.stringArray(forKey: Self.key) ?? [] {
            announced[legacy] = now.timeIntervalSince1970
        }
        for item in flagged {
            guard let subject = subject(item.sessionID), !item.found.isInferred || subject.isLead else { continue }
            let marker = item.sessionID.rawValue.uuidString + "|" + item.occurrence
            guard announced[marker] == nil else { continue }
            announced[marker] = now.timeIntervalSince1970
            let safe = ReplyMarker.Found(
                marker: item.found.marker, text: SensitiveValueRedactor().redactSecrets(item.found.text),
                isInferred: item.found.isInferred,
            )
            let title = subject.project + ": " + Self.title(safe)
            let body = String(NotificationPlainText.from(safe.text).prefix(300))
            // An unseen mark of the same kind already rang: a session in a goal loop ended 17 turns on
            // one deviation, 17 sounds and pushes for one situation (build 1978). The next ones update
            // tile and banner quietly until the mark is withdrawn; another marker rings.
            let standing = marks[item.sessionID].flatMap { mark in
                mark.found.marker == safe.marker && (subject.userTurnAt ?? .distantPast) <= mark.postedAt ? mark : nil
            }
            // In front of the user, the reply is on screen; the iPhone stays quiet. iPhones decode the
            // event as a closed list and show only title and body: an unknown one dropped every alert.
            let milestone = subject.inFront || standing != nil ? nil : CompanionMilestone(
                milestoneID: UUID().uuidString, event: .openSteps, sessionID: item.sessionID.rawValue,
                project: subject.project, title: title, body: body, at: now,
            )
            let part = Part(kind: .replyFlag, title: title, body: body, isQuiet: standing != nil)
            notify(part, item.sessionID, milestone)
            let earlier = marks[item.sessionID]?.milestoneIDs ?? []
            // A quiet update keeps the time its mark rang: the user's turn and the lifetime count from there.
            marks[item.sessionID] = Mark(
                found: safe, postedAt: standing?.postedAt ?? now,
                milestoneIDs: earlier + [milestone?.milestoneID].compactMap(\.self),
            )
        }
        if announced != stored {
            defaults.set(announced, forKey: Self.key)
        }
    }

    static func notify(_ part: CockpitSessionNotices.Part, sessionID: SessionID, milestone: CompanionMilestone?) {
        if let milestone {
            SessionChecklistNotices.pushToPhone(milestone)
        }
        CockpitSessionNotices.post(part, sessionID: sessionID)
    }

    /// The marks, and their iPhone pushes, go by the rules of the session notices, at the latest after
    /// their lifetime; a session working again is no sign the user saw it.
    func withdraw(
        states: [SessionID: CockpitSessionNotices.SessionState], userTurns: [SessionID: Date], now: Date = Date(),
        withdrawMilestone: @escaping @Sendable (String) async -> Void = CockpitReplyFlags.withdrawMilestone,
    ) {
        let gone = marks.filter { sessionID, mark in
            CockpitSessionNotices.withdraws(
                states[sessionID] ?? .gone, postedAt: mark.postedAt, now: now, hasRested: false,
                userTurnAt: userTurns[sessionID],
            )
        }
        for (sessionID, mark) in gone {
            marks[sessionID] = nil
            for milestoneID in mark.milestoneIDs {
                Task { await withdrawMilestone(milestoneID) }
            }
        }
    }

    nonisolated static func withdrawMilestone(_ milestoneID: String) async {
        let bridge = await CockpitCompanion.shared.bridge
        await bridge.withdrawMilestone(milestoneID)
    }

    private func save() {
        let plist = Dictionary(uniqueKeysWithValues: marks.map { sessionID, mark in
            (sessionID.rawValue.uuidString, [
                "marker": mark.found.marker.rawValue, "text": mark.found.text, "inferred": mark.found.isInferred,
                "postedAt": mark.postedAt.timeIntervalSince1970, "milestones": mark.milestoneIDs,
            ] as [String: Any])
        })
        defaults.set(plist, forKey: Self.marksKey)
    }

    private static func load(_ defaults: UserDefaults) -> [SessionID: Mark] {
        let plist = defaults.dictionary(forKey: marksKey) as? [String: [String: Any]] ?? [:]
        return Dictionary(uniqueKeysWithValues: plist.compactMap { key, value -> (SessionID, Mark)? in
            guard let id = UUID(uuidString: key),
                  let marker = (value["marker"] as? String).flatMap({ ReplyMarker(rawValue: $0) }),
                  let text = value["text"] as? String, let postedAt = value["postedAt"] as? Double
            else { return nil }
            let found = ReplyMarker.Found(
                marker: marker, text: SensitiveValueRedactor().redactSecrets(text),
                isInferred: value["inferred"] as? Bool ?? false,
            )
            return (SessionID(rawValue: id), Mark(
                found: found, postedAt: Date(timeIntervalSince1970: postedAt),
                milestoneIDs: value["milestones"] as? [String] ?? [],
            ))
        })
    }
}

extension CockpitRootView {
    func announceReplyFlags() {
        let leads = Set(orchestration?.state.settings.projectLeads?.map(\.sessionID) ?? [])
        CockpitReplyFlags.shared.announce(ClaudeActivityMonitor.shared.attention) { id in
            workspaceSessions.first { $0.id == id }.map {
                .init(
                    project: $0.project, isLead: leads.contains(id), inFront: isInFront(id),
                    userTurnAt: userTurnAt(id),
                )
            }
        }
    }
}

/// The reply convention as leads and workers read it: the lead's first request and every worker brief
/// carry it (ADR 0037). The lines come from `ReplyMarker`, which the Cockpit reads them back with.
enum ReplyConvention {
    static var instruction: String {
        let lines = ReplyMarker.allCases.map { "„\($0.line) …“" }
        let english = ReplyMarker.allCases.map { "„\($0.labels[1])“" }.joined(separator: ", ")
        return "Antwortkonvention: Führst du etwas Beauftragtes nicht oder anders aus, nutzt du einen Workaround, "
            + "triffst du auf einen Blocker oder brauchst du eine Entscheidung des Nutzers, beginnt deine Antwort "
            + "mit einer eigenen Zeile \(lines[0]), \(lines[1]) (auch für Workarounds), \(lines[2]) oder "
            + "\(lines[3]) und dem Kern in einem Satz; englisch \(english). Das Cockpit meldet diese Zeile dem "
            + "Nutzer, nur „\(ReplyMarker.decision.symbol) \(ReplyMarker.decision.labels[0])“ lässt die Session "
            + "auf ihn warten. Andere Antworten tragen keine "
            + "dieser Zeilen."
    }
}
