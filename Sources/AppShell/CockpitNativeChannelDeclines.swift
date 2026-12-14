import CoreDomain
import Foundation

/// The tile as the channel first saw it: binding, permissions and history account.
struct NativeChannelAuthority {
    let binding: SessionGoalBinding
    let permissions: SessionPermissionConfiguration
    let historyAccountID: AccountID

    init(_ session: WorkspaceSession) {
        binding = SessionGoalBinding(session)
        permissions = session.permissions
        historyAccountID = session.effectiveHistoryAccountID
    }

    func matches(_ session: WorkspaceSession) -> Bool {
        binding.matches(session) && session.permissions == permissions
            && session.effectiveHistoryAccountID == historyAccountID
    }
}

/// Channel inputs a check declined keep the queue's order for a minute, so a lasting wait never holds
/// the user's text (review 25.10.2026); then the channel tries again. Declined for good, a report to
/// the vsmBooking lead lost the channel to a passing journal update and waited behind a user text
/// held by a stale draft (build 1678, 25.10.2026). A decline lapses only once the queue's head had
/// its turn since: four reports that keep waiting would otherwise take the channel in turn, each
/// decline lapsing before the user's earlier text came up (review of build 1679).
@MainActor
enum NativeChannelDeclines {
    struct Decline {
        let at: Date
        let session: SessionID
        var headTried = false
    }

    static let lasts: TimeInterval = 60
    static var declines = [String: Decline]()

    static func decline(_ intentID: String, session: SessionID, now: Date = Date()) -> NativeChannelOutcome {
        declines[intentID] = Decline(at: now, session: session)
        return .typed
    }

    static func current(now: Date = Date()) -> Set<String> {
        declines = declines.filter { !$0.value.headTried || now.timeIntervalSince($0.value.at) < lasts }
        return Set(declines.keys)
    }

    /// A delivery pass tries `entry`; when it is the queue's head, the session's earlier declines may lapse.
    static func tries(_ entry: CockpitQueuedInput, queue: [CockpitQueuedInput], session: SessionID) {
        if entry.id == queue.first?.id {
            headTried(session)
        }
    }

    /// The session's queue head was tried: its earlier declines may lapse.
    static func headTried(_ session: SessionID) {
        for (id, decline) in declines where decline.session == session {
            declines[id]?.headTried = true
        }
    }

    static func clear(_ intentID: String) {
        declines[intentID] = nil
    }
}
